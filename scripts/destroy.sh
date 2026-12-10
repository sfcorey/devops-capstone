#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
invocation_dir=$PWD
source "$repo_root/scripts/lib/lifecycle.sh"

cleanup_application() {
  local crd app_state deleting finalizers patch remaining deadline namespace monitor_crd ownership resource kind name label_present
  local finalizer=resources-finalizer.argocd.argoproj.io
  local -a argo=("${kube[@]}" -n "$argo_namespace")
  local -a workloads=("${kube[@]}" -n "$app_namespace")

  crd="$("${kube[@]}" get crd applications.argoproj.io --ignore-not-found -o name)"
  if [[ -n "$crd" ]]; then
    app_state="$("${argo[@]}" get "$application" --ignore-not-found \
      -o 'jsonpath={.metadata.deletionTimestamp}{"|"}{.metadata.finalizers[*]}')"
    app_state=${app_state%$'\r'}
    if [[ -n "$app_state" ]]; then
      ownership="$("${argo[@]}" get "$application" -o 'jsonpath={.metadata.labels.app\.kubernetes\.io/part-of}{"|"}{.metadata.labels.devops-capstone\.io/environment}{"|"}{.spec.destination.namespace}{"|"}{.spec.destination.server}{"|"}{.spec.source.helm.releaseName}{"|"}{.spec.source.path}')"
      [[ "${ownership%$'\r'}" == "$project|$environment|$app_namespace|https://kubernetes.default.svc|$application_name|helm/$project-$workload_name" ]] ||
        fail "Cannot confirm ownership of Argo CD Application $application_name."
      IFS='|' read -r deleting finalizers <<< "$app_state"
      if [[ -z "$deleting" ]]; then
        "${argo[@]}" patch "$application" --type=merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
        case " $finalizers " in
          *" $finalizer "*|*" $finalizer/background "*) ;;
          *)
            if [[ -z "$finalizers" ]]; then
              printf -v patch '[{"op":"add","path":"/metadata/finalizers","value":["%s"]}]' "$finalizer"
            else
              printf -v patch '[{"op":"add","path":"/metadata/finalizers/-","value":"%s"}]' "$finalizer"
            fi
            "${argo[@]}" patch "$application" --type=json -p "$patch"
            ;;
        esac
        "${argo[@]}" delete "$application" --ignore-not-found --wait=false
      fi

      deadline=$((SECONDS + 300))
      while (( SECONDS < deadline )); do
        app_state="$("${argo[@]}" get "$application" --ignore-not-found -o name)"
        [[ -n "$app_state" ]] || break
        sleep 5
      done
      [[ -z "$app_state" ]] || fail 'Timed out waiting for Argo CD to cascade-delete the Application. Terraform destroy was not applied.'
    fi
  fi

  # Clean up named resources that could remain if the Application was already absent.
  namespace="$("${kube[@]}" get namespace "$app_namespace" --ignore-not-found -o name)"
  [[ -n "$namespace" ]] || return 0
  local -a app_resources=("ingress/$workload_name" "configmap/$workload_name-grafana-dashboard"
    "deployment/$workload_name" "service/$workload_name")
  monitor_crd="$("${kube[@]}" get crd servicemonitors.monitoring.coreos.com --ignore-not-found -o name)"
  if [[ -n "$monitor_crd" ]]; then
    app_resources+=("servicemonitors.monitoring.coreos.com/$workload_name")
  fi
  # Validate every matching name before deleting any fallback resource.
  local -a owned_resources=()
  for resource in "${app_resources[@]}"; do
    kind=${resource%/*}
    name=${resource#*/}
    remaining="$("${workloads[@]}" get "$resource" --ignore-not-found -o name)"
    [[ -n "$remaining" ]] || continue
    label_present="$("${workloads[@]}" get "$kind" --field-selector "metadata.name=$name" -l "$app_selector" -o name)"
    [[ -n "$label_present" ]] || fail "Cannot confirm ownership of $app_namespace/$resource."
    owned_resources+=("$resource")
  done
  for resource in "${owned_resources[@]}"; do
    kind=${resource%/*}
    name=${resource#*/}
    "${workloads[@]}" delete "$kind" --field-selector "metadata.name=$name" -l "$app_selector" \
      --ignore-not-found --wait=false
  done

  # A deleted Application alone does not prove that its workloads have gone.
  deadline=$((SECONDS + 300))
  while (( SECONDS < deadline )); do
    remaining="$("${workloads[@]}" get "${app_resources[@]}" \
      --ignore-not-found -o name)"
    remaining+="$("${workloads[@]}" get replicasets,pods \
      -l "$app_selector" -o name)"
    [[ -n "$remaining" ]] || return 0
    sleep 5
  done
  fail "Timed out waiting for capstone workloads to disappear: $remaining. Terraform destroy was not applied."
}

remove_capstone_kubeconfig() {
  local contexts active_context references clusters users

  # Inspect all configured contexts before deleting entries that may be shared.
  contexts="$(kubectl config get-contexts -o name)"
  contexts=${contexts//$'\r'/}
  if [[ $'\n'"$contexts"$'\n' == *$'\n'"$kube_context"$'\n'* ]]; then
    active_context="$(kubectl config view -o 'jsonpath={.current-context}')"
    if [[ "${active_context%$'\r'}" == "$kube_context" ]]; then
      kubectl config unset current-context
    fi
    kubectl config delete-context "$kube_context"
  fi

  references="$(kubectl config view -o 'jsonpath={range .contexts[*]}{.context.cluster}{"\n"}{end}')"
  references=${references//$'\r'/}
  if [[ $'\n'"$references"$'\n' != *$'\n'"$kube_context"$'\n'* ]]; then
    clusters="$(kubectl config get-clusters)"
    clusters=${clusters//$'\r'/}
    if [[ $'\n'"$clusters"$'\n' == *$'\n'"$kube_context"$'\n'* ]]; then
      kubectl config delete-cluster "$kube_context"
    fi
  fi

  references="$(kubectl config view -o 'jsonpath={range .contexts[*]}{.context.user}{"\n"}{end}')"
  references=${references//$'\r'/}
  if [[ $'\n'"$references"$'\n' != *$'\n'"$kube_context"$'\n'* ]]; then
    users="$(kubectl config get-users)"
    users=${users//$'\r'/}
    if [[ $'\n'"$users"$'\n' == *$'\n'"$kube_context"$'\n'* ]]; then
      kubectl config delete-user "$kube_context"
    fi
  fi
}

require_commands terraform kubectl helm sed mktemp rm rmdir sleep
load_deployment_identity
load_operator_config
configure_terraform
prepare_plan_directory

terraform init -input=false -backend-config="$backend_config"
terraform plan -destroy -input=false -out="$plan_file"
confirm_plan 'Type yes to clean up Kubernetes and apply the saved destruction plan: '

kube_context="arn:aws:eks:$AWS_REGION:$account_id:cluster/$cluster_name"
aws_inventory cluster-guard
vpc_id="$(aws_inventory vpc)" || fail 'Could not verify VPC ownership. Terraform destroy was not applied.'
vpc_id=${vpc_id%$'\r'}

# Filter state-list output locally. An address passed to Terraform must exist,
# which is not guaranteed after a rename or a partial teardown.
state_json="$(terraform show -json)"
cluster_addresses=
state_addresses=
if [[ "${state_json%$'\r'}" != '{}' ]]; then
  cluster_addresses="$(terraform state list -id="$cluster_name")" ||
    fail 'Could not verify EKS cluster identity in Terraform state. Terraform destroy was not applied.'
  state_addresses="$(terraform state list)" ||
    fail 'Could not read Terraform resource addresses. Terraform destroy was not applied.'
  cluster_addresses=${cluster_addresses//$'\r'/}
  state_addresses=${state_addresses//$'\r'/}
fi
unset state_json
vpc_addresses=
if [[ $'\n'"$state_addresses"$'\n' == *$'\n'aws_vpc.capstone$'\n'* ]]; then
  [[ -n "$vpc_id" ]] || fail 'The tracked VPC could not be discovered in AWS.'
  vpc_addresses="$(terraform state list -id="$vpc_id")" ||
    fail 'Could not read the tracked VPC identity. Terraform destroy was not applied.'
  [[ $'\n'"${vpc_addresses//$'\r'/}"$'\n' == *$'\n'aws_vpc.capstone$'\n'* ]] ||
    fail 'Discovered VPC disagrees with Terraform state. Terraform destroy was not applied.'
fi

cluster_exists=false
if cluster_details="$(aws_cleanup_check eks describe-cluster --name "$cluster_name" \
  --query 'cluster.[arn,resourcesVpcConfig.vpcId]' --output text 2>&1)"; then
  IFS=$'\t' read -r cluster_arn cluster_vpc <<< "${cluster_details%$'\r'}"
  [[ "$cluster_arn" == "$kube_context" &&
    $'\n'"$cluster_addresses"$'\n' == *$'\n'aws_eks_cluster.capstone$'\n'* ]] ||
    fail "Could not confirm ownership of EKS cluster $cluster_name in the Terraform state. Terraform destroy was not applied."
  cluster_exists=true
elif [[ "$cluster_details" == *'(ResourceNotFoundException)'* ]]; then
  printf 'EKS cluster %s is already absent.\n' "$cluster_name"
else
  printf '%s\n' "$cluster_details" >&2
  fail "Could not verify the EKS cluster $cluster_name. Terraform destroy was not applied."
fi

kubernetes_cleanup=false
if [[ "$cluster_exists" == true ]]; then
  [[ "$vpc_id" == "$cluster_vpc" && -n "${vpc_addresses:-}" ]] ||
    fail 'The EKS cluster VPC does not match the capstone VPC. Terraform destroy was not applied.'
  # Use an isolated kubeconfig so teardown cannot switch the user's active context.
  kube=(kubectl --kubeconfig "$temporary_kubeconfig" --context "$kube_context" --request-timeout=15s)
  if aws_capstone eks update-kubeconfig --name "$cluster_name" --alias "$kube_context" \
      --kubeconfig "$temporary_kubeconfig" &&
      "${kube[@]}" get namespace "$argo_namespace" --ignore-not-found -o name >/dev/null; then
    kubernetes_cleanup=true
    printf 'Removing the Argo CD Application, its Ingress and its managed workloads.\n'
    cleanup_application
  else
    prerequisites='^aws_eks_(access_entry|access_policy_association|node_group|fargate_profile)(\.|$)'
    while IFS= read -r address; do
      [[ ! "$address" =~ $prerequisites ]] ||
        fail 'Kubernetes access is required for a cluster with tracked access or compute. Terraform destroy was not applied.'
    done <<< "$state_addresses"
    cluster_state="$(terraform state show -no-color aws_eks_cluster.capstone)" ||
      fail 'Could not verify the recorded EKS bootstrap settings. Terraform destroy was not applied.'
    bootstrap_disabled='^[[:blank:]]*bootstrap_cluster_creator_admin_permissions[[:blank:]]*=[[:blank:]]*false[[:space:]]*$'
    bootstrap_verified=false
    while IFS= read -r line; do
      if [[ "$line" =~ $bootstrap_disabled ]]; then bootstrap_verified=true; fi
    done <<< "$cluster_state"
    unset cluster_state
    [[ "$bootstrap_verified" == true ]] ||
      fail 'Cluster creator administration was not verified as disabled. Terraform destroy was not applied.'
    verify_interrupted_cluster "$vpc_id" ||
      fail 'Could not establish interrupted-build recovery eligibility. Terraform destroy was not applied.'
    printf 'Verified an isolated incomplete EKS control plane and two empty AWS recovery inventories. Proceeding with Terraform-only teardown.\n'
  fi
fi

if [[ -n "$vpc_id" && "$vpc_id" != None ]]; then
  printf 'Verifying ALB, target group and security group cleanup in %s.\n' "$vpc_id"
  aws_inventory verify-ingress "$vpc_id" ||
    fail 'Could not verify ingress cleanup. Terraform destroy was not applied.'
else
  printf 'The capstone VPC is already absent.\n'
fi

if [[ "$kubernetes_cleanup" == true ]]; then
  helm uninstall "$controller_release" --kubeconfig "$temporary_kubeconfig" --kube-context "$kube_context" \
    --namespace "$controller_namespace" --ignore-not-found --wait --timeout 5m
  helm uninstall "$argo_release" --kubeconfig "$temporary_kubeconfig" --kube-context "$kube_context" \
    --namespace "$argo_namespace" --ignore-not-found --wait --timeout 5m
  uninstall_monitoring
fi

terraform apply -input=false "$plan_file"

# Terraform renders an absent state snapshot as an empty JSON object.
state_json="$(terraform show -json)"
if [[ "${state_json%$'\r'}" != '{}' ]]; then
  addresses="$(terraform state list)"
  # Data sources can appear under indexed module instances.
  data_address='^(module\.[^.[]+(\[([0-9]+|"([^"\\]|\\.)*")\])?\.)*data\.'
  remaining=()
  while IFS= read -r address; do
    address=${address%$'\r'}
    if [[ -n "$address" && ! "$address" =~ $data_address ]]; then
      remaining+=("$address")
    fi
  done <<< "$addresses"

  if (( ${#remaining[@]} > 0 )); then
    printf 'Managed resources remain in the infrastructure state:\n' >&2
    printf '  %s\n' "${remaining[@]}" >&2
    exit 1
  fi
fi

printf 'No managed resources remain in the infrastructure state. Verifying AWS independently.\n'
aws_inventory verify "$vpc_id"
printf 'AWS verification confirmed two empty inventories for the disposable deployment.\n'
# Resolve any relative KUBECONFIG paths from the directory used at startup.
cd -- "$invocation_dir"
remove_capstone_kubeconfig
