#!/usr/bin/env bash

inventory_error() {
  printf 'AWS ownership verification failed: %s\n' "$*" >&2
  return 1
}

# Fetch one service page at a time. A framed response distinguishes an empty
# collection from missing output, and each page is subject to the same deadline.
aws_rows() {
  local service=$1 operation=$2 collection=$3 rows=$4 pagination=$5
  shift 5
  local token_field token_option token= response payload row
  local -a next_page=() records
  local -A seen_tokens=()
  case "$pagination" in
    ec2) token_field=NextToken; token_option=--next-token ;;
    eks) token_field=nextToken; token_option=--next-token ;;
    elb) token_field=NextMarker; token_option=--marker ;;
    none) token_field=NextToken ;;
    *) inventory_error "Unknown pagination mode: $pagination"; return 1 ;;
  esac
  local query="type($collection) == 'array' && join('|', [$token_field || '', join(',', $rows)]) || 'INVALID'"
  while (( SECONDS < inventory_deadline )); do
    response="$(aws_cleanup_check --no-paginate "$service" "$operation" "$@" "${next_page[@]}" \
      --query "$query" --output text)" ||
      { inventory_error "$service $operation failed"; return 1; }
    (( SECONDS < inventory_deadline )) ||
      { inventory_error 'AWS inventory deadline expired during a request'; return 1; }
    response=${response%$'\r'}
    if [[ ! "$response" =~ ^([a-zA-Z0-9_/+=.:-]*)[|]([a-zA-Z0-9_:/@.,+-]*)$ ]]; then
      inventory_error "Invalid response from $service $operation"
      return 1
    fi
    token=${BASH_REMATCH[1]}
    payload=${BASH_REMATCH[2]}
    if [[ -n "$payload" ]]; then
      [[ ",$payload," != *',,'* ]] ||
        { inventory_error "Empty row from $service $operation"; return 1; }
      IFS=, read -r -a records <<< "$payload"
      for row in "${records[@]}"; do printf '%s\n' "$row"; done
    fi
    [[ -n "$token" ]] || return 0
    if [[ "$pagination" == none || -v "seen_tokens[$token]" ]]; then
      inventory_error "Incomplete or repeated page from $service $operation"
      return 1
    fi
    seen_tokens[$token]=1
    next_page=("$token_option=$token")
  done
  inventory_error "Timed out reading $service $operation"
}

# The EC2 APIs filter by project first. These expressions further constrain
# ownership to the demo environment or the specific historical name and tags.
ec2_owned_tags() {
  local legacy_values=$1
  printf "(Tags[?Key=='Project' && Value=='%s'] && (Tags[?Key=='Environment' && Value=='%s']" "$project" "$environment"
  if [[ "$legacy_names" == true ]]; then
    printf " || (!(Tags[?Key=='Environment']) && Tags[?Key=='Name' && contains(%s, Value)])" "$legacy_values"
  fi
  printf '))'
}

inventory_vpcs() {
  local owner
  owner="$(ec2_owned_tags "['$project-vpc']")"
  aws_rows ec2 describe-vpcs Vpcs \
    "map(&join('@', [VpcId, to_string(!!(Tags[?Key=='Environment' && Value=='$environment'] && Tags[?Key=='Name' && Value=='$vpc_name']))]), Vpcs[?$owner])" ec2 \
    --filters "Name=tag:Project,Values=$project"
}

discover_owned_vpc() {
  local rows
  rows="$(inventory_vpcs)" || return 1
  [[ -n "$rows" ]] || return 0
  if [[ "$rows" == *$'\n'* ]]; then
    inventory_error 'Ambiguous VPC discovery for this deployment'
  elif [[ "$rows" =~ ^(vpc-[0-9a-f]+)@true$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif [[ "$rows" =~ ^vpc-[0-9a-f]+@false$ ]]; then
    inventory_error "Owned VPC ${rows%@*} has a stale deployment name"
  else
    inventory_error 'Invalid VPC discovery response'
  fi
}

inventory_eks() {
  local rows name response arn owned legacy
  local -A seen=()
  local demo="cluster.tags.Project == '$project' && cluster.tags.Environment == '$environment'"
  local old="cluster.tags.Project == '$project' && !contains(keys(cluster.tags || cluster.{unused: name}), 'Environment')"
  local query="join('@', [cluster.arn, to_string($demo), to_string($old)])"
  rows="$(aws_rows eks list-clusters clusters clusters eks)" || return 1
  [[ -n "$rows" ]] || return 0
  while IFS= read -r name; do
    [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ && ! -v "seen[$name]" ]] ||
      { inventory_error 'Invalid or duplicate EKS cluster name'; return 1; }
    seen[$name]=1
    (( SECONDS < inventory_deadline )) ||
      { inventory_error 'Timed out reading EKS cluster ownership'; return 1; }
    response="$(aws_cleanup_check eks describe-cluster --name "$name" --query "$query" --output text)" ||
      { inventory_error "Could not describe EKS cluster $name"; return 1; }
    (( SECONDS < inventory_deadline )) ||
      { inventory_error 'AWS inventory deadline expired during a request'; return 1; }
    response=${response%$'\r'}
    arn="arn:aws:eks:$AWS_REGION:$account_id:cluster/$name"
    [[ "$response" =~ ^([^@]+)@(true|false)@(true|false)$ && "${BASH_REMATCH[1]}" == "$arn" ]] ||
      { inventory_error "Ambiguous EKS identity for $name"; return 1; }
    owned=${BASH_REMATCH[2]}
    legacy=${BASH_REMATCH[3]}
    if [[ "$name" == "$cluster_name" && "$owned" != true ]]; then
      inventory_error "EKS cluster $name uses the deployment name without its ownership tags"
      return 1
    fi
    if [[ "$owned" == true || ( "$legacy_names" == true && "$legacy" == true && "$name" == "$project" ) ]]; then
      printf '%s\n' "$name"
    fi
  done <<< "$rows"
}

guard_eks_identity() {
  local clusters
  clusters="$(inventory_eks)" || return 1
  [[ -z "$clusters" || "$clusters" == "$cluster_name" ]] ||
    inventory_error "Owned EKS cluster has a stale deployment name: $clusters"
}

inventory_elb() {
  local known_vpcs=$1 clusters=$2 only_vpc=${3:-} loads groups row arn vpc response cluster_known stack_known
  local cluster_list="'$cluster_name'" stack_list="'$app_namespace/$workload_name'"
  local load_filter="Type=='application'" group_filter=''
  local -a candidates=() batch
  local -A resource_vpcs=() requested=()
  [[ "$legacy_names" == false ]] || { cluster_list+=",'$project'"; stack_list+=",'capstone/$project'"; }
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    cluster_list+=",'$row'"
  done <<< "$clusters"
  if [[ -n "$only_vpc" ]]; then
    load_filter+=" && VpcId=='$only_vpc'"
    group_filter="[?VpcId=='$only_vpc']"
  fi
  loads="$(aws_rows elbv2 describe-load-balancers LoadBalancers \
    "map(&join('@', [LoadBalancerArn, VpcId]), LoadBalancers[?$load_filter])" elb)" || return 1
  groups="$(aws_rows elbv2 describe-target-groups TargetGroups \
    "map(&join('@', [TargetGroupArn, VpcId || 'none']), TargetGroups$group_filter)" elb)" || return 1
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    if [[ ! "$row" =~ ^(arn:aws:elasticloadbalancing:[a-z0-9-]+:[0-9]{12}:(loadbalancer/app|targetgroup)/[a-zA-Z0-9_/-]+)@(vpc-[0-9a-f]+|none)$ ]]; then
      inventory_error "Invalid ELB inventory row: $row"
      return 1
    fi
    arn=${BASH_REMATCH[1]}
    vpc=${BASH_REMATCH[3]}
    [[ "$arn" == "arn:aws:elasticloadbalancing:$AWS_REGION:$account_id:"* ]] ||
      { inventory_error "ELB resource is outside the verified account or region: $arn"; return 1; }
    [[ ! -v "resource_vpcs[$arn]" ]] ||
      { inventory_error "Duplicate ELB resource: $arn"; return 1; }
    candidates+=("$arn")
    resource_vpcs[$arn]=$vpc
  done <<< "$loads"$'\n'"$groups"

  local start
  for ((start=0; start<${#candidates[@]}; start+=20)); do
    batch=("${candidates[@]:start:20}")
    requested=()
    for arn in "${batch[@]}"; do requested[$arn]=1; done
    response="$(aws_rows elbv2 describe-tags TagDescriptions \
      "map(&join('@', [ResourceArn, to_string(!!(Tags[?Key=='elbv2.k8s.aws/cluster' && contains([$cluster_list], Value)])), to_string(!!(Tags[?Key=='ingress.k8s.aws/stack' && contains([$stack_list], Value)]))]), TagDescriptions)" none \
      --resource-arns "${batch[@]}")" || return 1
    if [[ -n "$response" ]]; then
      while IFS= read -r row; do
        [[ "$row" =~ ^([^@]+)@(true|false)@(true|false)$ ]] ||
          { inventory_error 'Invalid ELB tag inventory'; return 1; }
        arn=${BASH_REMATCH[1]}
        cluster_known=${BASH_REMATCH[2]}
        stack_known=${BASH_REMATCH[3]}
        [[ -v "requested[$arn]" ]] ||
          { inventory_error 'Unexpected or duplicate ELB tag result'; return 1; }
        unset 'requested[$arn]'
        vpc=${resource_vpcs[$arn]}
        if [[ "$cluster_known" == true && ( "$stack_known" == true || "$known_vpcs" == *"|$vpc|"* ) ]]; then
          printf '%s\n' "$arn"
        fi
      done <<< "$response"
    fi
    (( ${#requested[@]} == 0 )) ||
      { inventory_error 'Incomplete ELB tag inventory'; return 1; }
  done
}

inventory_ingress() {
  local vpc=$1 groups cluster_values="'$cluster_name'"
  [[ "$vpc" =~ ^vpc-[0-9a-f]+$ ]] || { inventory_error 'Invalid ingress VPC ID'; return 1; }
  [[ "$legacy_names" == false ]] || cluster_values+=",'$project'"
  local owner="VpcId=='$vpc' && Tags[?Key=='elbv2.k8s.aws/cluster' && contains([$cluster_values], Value)]"
  local purpose="(Tags[?Key=='ingress.k8s.aws/stack'] || Tags[?Key=='elbv2.k8s.aws/resource' && Value=='backend-sg'])"
  groups="$(aws_rows ec2 describe-security-groups SecurityGroups \
    "map(&GroupId, SecurityGroups[?$owner && $purpose])" ec2 \
    --filters "Name=vpc-id,Values=$vpc")" || return 1
  print_inventory_ids 'sg-[0-9a-f]+' "$groups" || return 1
  inventory_elb "|$vpc|" '' "$vpc"
}

# The recovery path treats any unmanaged VPC compute or ingress as ambiguous,
# even without controller tags. Only the EKS control-plane and default groups
# and network interfaces created by EKS or Terraform's NAT gateways are expected.
inventory_interrupted_cluster() {
  local vpc=$1 details arn live_vpc mode bootstrap group auto remote_nodes remote_pods
  details="$(aws_cleanup_check eks describe-cluster --name "$cluster_name" --query \
    'cluster.[arn,resourcesVpcConfig.vpcId,accessConfig.authenticationMode,accessConfig.bootstrapClusterCreatorAdminPermissions,resourcesVpcConfig.clusterSecurityGroupId,computeConfig.enabled,length((remoteNetworkConfig.remoteNodeNetworks || `[]`)),length((remoteNetworkConfig.remotePodNetworks || `[]`))]' \
    --output text)" || return 1
  IFS=$'\t' read -r arn live_vpc mode bootstrap group auto remote_nodes remote_pods <<< "${details%$'\r'}"
  [[ "$arn" == "$kube_context" && "$live_vpc" == "$vpc" && "$mode" == API &&
     ( "$bootstrap" == False || "$bootstrap" == None ) &&
     "$group" =~ ^sg-[0-9a-f]+$ && ( "$auto" == False || "$auto" == None ) &&
     "$remote_nodes" == 0 && "$remote_pods" == 0 ]] ||
    { inventory_error 'EKS does not match an isolated control plane.'; return 1; }

  aws_rows eks list-access-entries accessEntries accessEntries eks --cluster-name "$cluster_name" || return 1
  aws_rows eks list-nodegroups nodegroups nodegroups eks --cluster-name "$cluster_name" || return 1
  aws_rows eks list-fargate-profiles fargateProfileNames fargateProfileNames eks --cluster-name "$cluster_name" || return 1
  aws_rows ec2 describe-instances Reservations \
    'map(&InstanceId, Reservations[].Instances[])' ec2 \
    --filters "Name=vpc-id,Values=$vpc" \
    'Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped' || return 1
  aws_rows elbv2 describe-load-balancers LoadBalancers \
    "map(&LoadBalancerArn, LoadBalancers[?VpcId=='$vpc'])" elb || return 1
  aws_rows elbv2 describe-target-groups TargetGroups \
    "map(&TargetGroupArn, TargetGroups[?VpcId=='$vpc'])" elb || return 1
  aws_rows elb describe-load-balancers LoadBalancerDescriptions \
    "map(&LoadBalancerName, LoadBalancerDescriptions[?VPCId=='$vpc'])" elb || return 1
  aws_rows ec2 describe-security-groups SecurityGroups \
    "map(&GroupId, SecurityGroups[?GroupName!='default' && GroupId!='$group'])" ec2 \
    --filters "Name=vpc-id,Values=$vpc" || return 1
  aws_rows ec2 describe-network-interfaces NetworkInterfaces \
    "map(&NetworkInterfaceId, NetworkInterfaces[?!(RequesterManaged && (Description=='Amazon EKS $cluster_name' || InterfaceType=='nat_gateway'))])" ec2 \
    --filters "Name=vpc-id,Values=$vpc" || return 1
  # Detached Kubernetes volumes may lack a VPC ID or cluster name. Treat
  # ambiguous Kubernetes volume tags in the region as a recovery blocker.
  aws_rows ec2 describe-volumes Volumes \
    "map(&VolumeId, Volumes[?Tags[?Key=='CSIVolumeName' || Key=='kubernetes.io/created-for/pv/name' || Key=='ebs.csi.aws.com/cluster' || Key=='kubernetes.io/cluster/$cluster_name']])" ec2
}

verify_interrupted_cluster() {
  local inventory_deadline=$((SECONDS + 120)) remaining
  remaining="$(inventory_interrupted_cluster "$1")" || return 1
  [[ -z "$remaining" ]] || { inventory_error "Potential Kubernetes resources remain: $remaining"; return 1; }
  sleep 5
  remaining="$(inventory_interrupted_cluster "$1")" || return 1
  [[ -z "$remaining" ]] || { inventory_error "Potential Kubernetes resources remain: $remaining"; return 1; }
}

print_inventory_ids() {
  local pattern=$1 rows=$2 id
  local -A seen=()
  [[ -n "$rows" ]] || return 0
  while IFS= read -r id; do
    [[ "$id" =~ ^($pattern)$ && ! -v "seen[$id]" ]] ||
      { inventory_error 'Invalid or duplicate AWS resource identifier'; return 1; }
    seen[$id]=1
    printf '%s\n' "$id"
  done <<< "$rows"
}

inventory_ec2_resources() {
  local operation=$1 collection=$2 records=$3 id=$4 pattern=$5 old_names=$6 pagination=$7
  shift 7
  local rows owner option=--filters
  [[ "$operation" != describe-nat-gateways ]] || option=--filter
  owner="$(ec2_owned_tags "$old_names")"
  rows="$(aws_rows ec2 "$operation" "$collection" "map(&$id, ($records)[?$owner])" "$pagination" \
    "$option" "Name=tag:Project,Values=$project" "$@")" || return 1
  print_inventory_ids "$pattern" "$rows"
}

inventory_remaining() {
  local previous_vpc=$1 rows row known_vpcs='|' clusters tracked
  rows="$(inventory_vpcs)" || return 1
  if [[ -n "$rows" ]]; then
    while IFS= read -r row; do
      [[ "$row" =~ ^(vpc-[0-9a-f]+)@(true|false)$ ]] ||
        { inventory_error 'Invalid VPC inventory'; return 1; }
      row=${BASH_REMATCH[1]}
      [[ "$known_vpcs" != *"|$row|"* ]] ||
        { inventory_error 'Duplicate VPC inventory result'; return 1; }
      known_vpcs+="$row|"
      printf '%s\n' "$row"
    done <<< "$rows"
  fi
  if [[ -n "$previous_vpc" && "$known_vpcs" != *"|$previous_vpc|"* ]]; then
    [[ "$previous_vpc" =~ ^vpc-[0-9a-f]+$ ]] ||
      { inventory_error 'Invalid previously verified VPC ID'; return 1; }
    tracked="$(aws_rows ec2 describe-vpcs Vpcs 'map(&VpcId, Vpcs)' ec2 \
      --filters "Name=vpc-id,Values=$previous_vpc")" || return 1
    [[ -z "$tracked" || "$tracked" == "$previous_vpc" ]] ||
      { inventory_error 'Ambiguous response for the previously verified VPC'; return 1; }
    if [[ -n "$tracked" ]]; then printf '%s\n' "$tracked"; fi
    known_vpcs+="$previous_vpc|"
  fi
  clusters="$(inventory_eks)" || return 1
  if [[ -n "$clusters" ]]; then printf '%s\n' "$clusters"; fi
  inventory_ec2_resources describe-instances Reservations 'Reservations[].Instances[]' InstanceId \
    'i-[0-9a-f]+' "['$project-eks-worker']" ec2 \
    'Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped' || return 1
  inventory_ec2_resources describe-nat-gateways NatGateways NatGateways NatGatewayId \
    'nat-[0-9a-f]+' "['$project-nat-1','$project-nat-2']" ec2 \
    'Name=state,Values=pending,available,deleting,failed' || return 1
  inventory_ec2_resources describe-addresses Addresses Addresses AllocationId \
    'eipalloc-[0-9a-f]+' "['$project-nat-eip-1','$project-nat-eip-2']" none || return 1
  inventory_ec2_resources describe-volumes Volumes Volumes VolumeId \
    'vol-[0-9a-f]+' "['$project-eks-worker-root']" ec2 || return 1
  inventory_elb "$known_vpcs" "$clusters"
}

wait_for_empty_inventory() {
  local discover=$1 vpc=$2 remaining consecutive=0
  while (( SECONDS < inventory_deadline )); do
    remaining="$("$discover" "$vpc")" || return 1
    if [[ -n "$remaining" ]]; then
      consecutive=0
      printf 'Capstone resources still visible:\n%s\n' "$remaining" >&2
    else
      consecutive=$((consecutive + 1))
      if (( consecutive == 2 && SECONDS < inventory_deadline )); then return 0; fi
    fi
    sleep 5
  done
  inventory_error 'Timed out waiting for two empty AWS inventories'
}

aws_inventory() {
  local inventory_deadline=$((SECONDS + 90))
  case "$1" in
    vpc) discover_owned_vpc ;;
    cluster-guard) guard_eks_identity ;;
    verify-ingress|verify)
      inventory_deadline=$((SECONDS + 600))
      if [[ "$1" == verify-ingress ]]; then
        wait_for_empty_inventory inventory_ingress "$2"
      else
        wait_for_empty_inventory inventory_remaining "$2"
      fi ;;
    *) inventory_error "Unknown inventory operation: $1" ;;
  esac
}
