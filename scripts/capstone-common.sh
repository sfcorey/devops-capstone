#!/usr/bin/env bash

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

require_commands() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || fail "Required command not found: $tool"
  done
}

aws_capstone() {
  "$aws_cli" --profile "$AWS_PROFILE" --region "$AWS_REGION" \
    --no-cli-pager "$@"
}

validate_public_cidr() {
  local cidr=$1 octet ip=0 prefix reserved length network
  local -a octets reserved_cidrs=(
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8
    169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24
    192.88.99.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24
    203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
  )
  [[ "$cidr" =~ ^((0|[1-9][0-9]{0,2})\.){3}(0|[1-9][0-9]{0,2})/(0|[1-9][0-9]?)$ ]] || return 1
  prefix=${cidr#*/}
  (( prefix <= 32 )) || return 1
  IFS=. read -r -a octets <<< "${cidr%/*}"
  for octet in "${octets[@]}"; do
    (( octet <= 255 )) || return 1
    ip=$(( (ip << 8) | octet ))
  done

  # Match Terraform's reserved-range overlap check, including wider overrides.
  for reserved in "${reserved_cidrs[@]}"; do
    IFS=. read -r -a octets <<< "${reserved%/*}"
    network=$(( (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3] ))
    length=${reserved#*/}
    if (( prefix < length )); then
      length=$prefix
    fi
    if (( (ip >> (32 - length)) == (network >> (32 - length)) )); then
      return 1
    fi
  done
  return 0
}

configure_terraform() {
  local bootstrap_backend="$repo_root/terraform/bootstrap/backend.tf"
  local expected_account_id role_pattern roles role public_ip
  local -a matches=()

  export AWS_PROFILE=capstone AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1
  aws_cli=aws
  if command -v aws.exe >/dev/null 2>&1; then
    aws_cli=aws.exe
  fi
  require_commands "$aws_cli"

  expected_account_id="$(sed -nE 's/^[[:space:]]*bucket[[:space:]]*=[[:space:]]*"devops-capstone-terraform-state-([0-9]{12})"[[:space:]]*$/\1/p' "$bootstrap_backend")"
  [[ "$expected_account_id" =~ ^[0-9]{12}$ ]] ||
    fail "Could not determine the expected AWS account from $bootstrap_backend."
  account_id="$(aws_capstone sts get-caller-identity --query Account --output text)" ||
    fail "Could not verify the AWS account for profile $AWS_PROFILE."
  account_id=${account_id%$'\r'}
  [[ "$account_id" == "$expected_account_id" ]] ||
    fail "Expected AWS account $expected_account_id, but authenticated to $account_id."

  role_pattern="^arn:aws:iam::${account_id}:role/aws-reserved/sso[.]amazonaws[.]com/([a-z0-9-]+/)?AWSReservedSSO_AdministratorAccess_[0-9a-fA-F]{16}$"
  if [[ ! -v TF_VAR_eks_admin_role_arn ]]; then
    # Filter by RoleName to avoid passing an IAM path that Git Bash can convert.
    # The ARN check below still requires the full IAM Identity Center path.
    roles="$(aws_capstone iam list-roles \
      --query "Roles[?starts_with(RoleName, 'AWSReservedSSO_AdministratorAccess_')].Arn" --output text)" ||
      fail 'Could not list IAM Identity Center roles. Check iam:ListRoles access or supply TF_VAR_eks_admin_role_arn.'
    while IFS= read -r role; do
      role=${role%$'\r'}
      if [[ "$role" =~ $role_pattern ]]; then
        matches+=("$role")
      fi
    done <<< "${roles//$'\t'/$'\n'}"
    (( ${#matches[@]} == 1 )) ||
      fail "Expected exactly one IAM Identity Center AdministratorAccess role in account $account_id; found ${#matches[@]}. Set TF_VAR_eks_admin_role_arn to select it explicitly."
    TF_VAR_eks_admin_role_arn=${matches[0]}
  fi
  [[ "$TF_VAR_eks_admin_role_arn" =~ $role_pattern ]] ||
    fail "TF_VAR_eks_admin_role_arn must be the full IAM Identity Center AdministratorAccess role ARN in account $account_id."

  if [[ ! -v TF_VAR_eks_admin_public_cidr ]]; then
    require_commands curl
    public_ip="$(curl --ipv4 --fail --silent --show-error --max-time 15 https://checkip.amazonaws.com)" ||
      fail 'Could not discover the public IPv4 address. Set TF_VAR_eks_admin_public_cidr to override discovery.'
    TF_VAR_eks_admin_public_cidr="${public_ip%$'\r'}/32"
  fi
  validate_public_cidr "$TF_VAR_eks_admin_public_cidr" ||
    fail 'TF_VAR_eks_admin_public_cidr must be a public IPv4 CIDR with no private or reserved overlap.'
  export TF_VAR_eks_admin_role_arn TF_VAR_eks_admin_public_cidr
}

prepare_plan_directory() {
  # Keep all Terraform operations in the disposable infrastructure root.
  cd -- "$repo_root/terraform/infrastructure"
  plan_dir="$(mktemp -d ./.terraform-plan.XXXXXXXX)"
  plan_file="$plan_dir/execution.tfplan"
  temporary_kubeconfig="$plan_dir/kubeconfig"
  trap 'cd -- "$repo_root/terraform/infrastructure" && rm -f -- "$plan_file" "$temporary_kubeconfig" && rmdir -- "$plan_dir"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

confirm_plan() {
  local confirmation
  printf '%s' "$1"
  if ! IFS= read -r confirmation || [[ "$confirmation" != yes ]]; then
    printf '\nCancelled.\n'
    exit 1
  fi
}

install_monitoring() {
  local -a monitor_kube=(kubectl --context "$kube_context" --namespace monitoring)
  local prometheus_workload=statefulset/prometheus-monitoring-kube-prometheus-prometheus

  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update ||
    fail 'Could not register the Prometheus Helm repository. GitOps registration was stopped.'
  helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
    --version 94.6.0 --namespace monitoring --create-namespace --kube-context "$kube_context" \
    --values "$repo_root/monitoring/values.yaml" --wait --wait-for-jobs --timeout 10m ||
    fail 'Monitoring Helm installation or upgrade failed. GitOps registration was stopped.'
  kubectl --context "$kube_context" wait --for=condition=Established \
    crd/servicemonitors.monitoring.coreos.com --timeout=2m ||
    fail 'The ServiceMonitor CRD did not become established. GitOps registration was stopped.'

  # Helm waits for chart workloads, but the operator creates the Prometheus StatefulSet.
  "${monitor_kube[@]}" wait --for=create "$prometheus_workload" --timeout=2m ||
    fail 'The Prometheus StatefulSet did not appear. GitOps registration was stopped.'
  "${monitor_kube[@]}" rollout status deployment/monitoring-kube-prometheus-operator \
    deployment/monitoring-grafana deployment/monitoring-kube-state-metrics \
    daemonset/monitoring-prometheus-node-exporter "$prometheus_workload" --timeout=5m ||
    fail 'Monitoring workloads did not become ready. GitOps registration was stopped.'
}

uninstall_monitoring() {
  helm uninstall monitoring --namespace monitoring --kubeconfig "$temporary_kubeconfig" \
    --kube-context "$kube_context" --ignore-not-found --wait --timeout 5m ||
    fail 'Monitoring Helm uninstall failed. Terraform destroy was not applied.'
  kubectl --kubeconfig "$temporary_kubeconfig" --context "$kube_context" \
    delete namespace monitoring --ignore-not-found --wait=true --timeout=5m ||
    fail 'Monitoring namespace cleanup failed. Terraform destroy was not applied.'
  # Helm retains CRDs from crds/. They are cluster-wide and can be shared by other releases.
  printf 'Monitoring release and namespace removed. Shared monitoring CRDs were left for cluster teardown.\n'
}

wait_for_alb_hostname() {
  local deadline=$((SECONDS + $1)) hostname
  local hostname_pattern="^[a-zA-Z0-9][a-zA-Z0-9-]*[.](elb[.]${AWS_REGION}|${AWS_REGION}[.]elb)[.]amazonaws[.]com$"
  while (( SECONDS < deadline )); do
    if hostname="$("${kube[@]}" -n capstone get ingress/devops-capstone --ignore-not-found \
      -o 'jsonpath={.status.loadBalancer.ingress[0].hostname}')"; then
      hostname=${hostname%$'\r'}
      if [[ "$hostname" =~ $hostname_pattern ]]; then
        printf '%s\n' "$hostname"
        return 0
      fi
    fi
    sleep 5
  done
  fail 'Timed out waiting for an ALB hostname on ingress capstone/devops-capstone.'
}

wait_for_application_http() {
  local url=$1 deadline=$((SECONDS + $2)) path status pending
  while (( SECONDS < deadline )); do
    pending=
    for path in / /health /version; do
      # Capture only the status code and discard the body using Bash redirection.
      if ! status="$(curl --disable --silent --connect-timeout 3 --max-time 8 \
        --write-out '%{stderr}%{http_code}' "$url$path" 2>&1 >/dev/null)" ||
        [[ "$status" != 200 ]]; then
        pending+=" $path (${status:-no response})"
      fi
    done
    [[ -n "$pending" ]] || return 0
    sleep 5
  done
  fail "Timed out waiting for HTTP 200 at $url. Outstanding checks:${pending:- none completed}"
}

aws_cleanup_check() {
  # These queries contain AWS tag paths, never local filesystem arguments.
  MSYS2_ARG_CONV_EXCL='*' AWS_MAX_ATTEMPTS=1 aws_capstone \
    --cli-connect-timeout 5 --cli-read-timeout 10 "$@"
}

list_ingress_aws_resources() {
  local cluster=$1 vpc=$2 deadline=$3 stack=capstone/devops-capstone
  local albs groups arns arn tags security_groups security_group
  local cluster_tag="Key=='elbv2.k8s.aws/cluster' && Value=='$cluster'"
  local stack_tag="Key=='ingress.k8s.aws/stack' && Value=='$stack'"
  local backend_tag="Key=='elbv2.k8s.aws/resource' && Value=='backend-sg'"

  albs="$(aws_cleanup_check elbv2 describe-load-balancers \
    --query "LoadBalancers[?VpcId=='$vpc' && Type=='application'].LoadBalancerArn" --output text)" || return 1
  groups="$(aws_cleanup_check elbv2 describe-target-groups \
    --query "TargetGroups[?VpcId=='$vpc'].TargetGroupArn" --output text)" || return 1
  arns="$albs"$'\n'"$groups"
  while IFS= read -r arn; do
    arn=${arn%$'\r'}
    [[ -n "$arn" && "$arn" != None ]] || continue
    (( SECONDS < deadline )) || return 1
    if ! tags="$(aws_cleanup_check elbv2 describe-tags --resource-arns "$arn" \
      --query "TagDescriptions[?Tags[?$cluster_tag] && Tags[?$stack_tag]].ResourceArn" --output text 2>&1)"; then
      # A resource can disappear between the inventory and tag lookups.
      case "$tags" in
        *'(LoadBalancerNotFound)'*|*'(TargetGroupNotFound)'*) continue ;;
        *) printf '%s\n' "$tags" >&2; return 1 ;;
      esac
    fi
    tags=${tags%$'\r'}
    if [[ -n "$tags" && "$tags" != None ]]; then
      printf '%s\n' "$arn"
    fi
  done <<< "${arns//$'\t'/$'\n'}"

  # The controller's shared backend group has a cluster tag but no Ingress stack tag.
  security_groups="$(aws_cleanup_check ec2 describe-security-groups \
    --filters "Name=vpc-id,Values=$vpc" "Name=tag:elbv2.k8s.aws/cluster,Values=$cluster" \
    --query "SecurityGroups[?Tags[?$stack_tag] || Tags[?$backend_tag]].GroupId" --output text)" || return 1
  while IFS= read -r security_group; do
    security_group=${security_group%$'\r'}
    if [[ -n "$security_group" && "$security_group" != None ]]; then
      printf '%s\n' "$security_group"
    fi
  done <<< "${security_groups//$'\t'/$'\n'}"
}

wait_for_alb_cleanup() {
  local cluster=$1 vpc=$2 deadline=$((SECONDS + $3)) remaining= empty_checks=0
  [[ "$cluster" =~ ^[a-zA-Z0-9_-]+$ && "$vpc" =~ ^vpc-[0-9a-f]+$ ]] ||
    fail 'Invalid cluster or VPC for ALB cleanup verification. Terraform destroy was not applied.'
  printf 'Verifying ALB, target group and security group cleanup in %s.\n' "$vpc"
  while (( SECONDS < deadline )); do
    remaining="$(list_ingress_aws_resources "$cluster" "$vpc" "$deadline")" ||
      fail 'Could not verify ALB cleanup through AWS APIs. Terraform destroy was not applied.'
    if [[ -z "$remaining" ]]; then
      # Require consecutive empty inventories to allow for deletion propagation.
      empty_checks=$((empty_checks + 1))
      if (( empty_checks == 2 && SECONDS < deadline )); then
        return 0
      fi
    else
      empty_checks=0
    fi
    sleep 5
  done
  fail "Timed out verifying ALB cleanup in $vpc. Remaining resources: ${remaining:-unknown}. Terraform destroy was not applied."
}
