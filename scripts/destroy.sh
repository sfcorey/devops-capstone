#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
invocation_dir=$PWD
source "$repo_root/scripts/capstone-common.sh"

cleanup_application() {
  local crd app_state deleting finalizers patch remaining deadline namespace
  local application=applications.argoproj.io/devops-capstone
  local finalizer=resources-finalizer.argocd.argoproj.io
  local -a argo=("${kube[@]}" -n argocd)
  local -a workloads=("${kube[@]}" -n capstone)

  crd="$("${kube[@]}" get crd applications.argoproj.io --ignore-not-found -o name)"
  if [[ -n "$crd" ]]; then
    app_state="$("${argo[@]}" get "$application" --ignore-not-found \
      -o 'jsonpath={.metadata.deletionTimestamp}{"|"}{.metadata.finalizers[*]}')"
    app_state=${app_state%$'\r'}
    if [[ -n "$app_state" ]]; then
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

  # A deleted Application alone does not prove that its workloads have gone.
  namespace="$("${kube[@]}" get namespace capstone --ignore-not-found -o name)"
  [[ -n "$namespace" ]] || return 0
  deadline=$((SECONDS + 300))
  while (( SECONDS < deadline )); do
    remaining="$("${workloads[@]}" get deployment/devops-capstone service/devops-capstone \
      --ignore-not-found -o name)"
    remaining+="$("${workloads[@]}" get replicasets,pods \
      -l app.kubernetes.io/name=devops-capstone -o name)"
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
configure_terraform
prepare_plan_directory

terraform init -input=false
terraform plan -destroy -input=false -out="$plan_file"
confirm_plan 'Type yes to clean up Kubernetes and apply the saved destruction plan: '

# The disposable cluster has this fixed name in Terraform, even after its output is gone.
cluster_name=devops-capstone
kube_context="arn:aws:eks:$AWS_REGION:$account_id:cluster/$cluster_name"
tracked_cluster=
state_json="$(terraform show -json)"
if [[ "${state_json%$'\r'}" != '{}' ]]; then
  tracked_cluster="$(terraform state list -id="$cluster_name" aws_eks_cluster.main)"
fi
unset state_json

remove_kubeconfig=false
if cluster_arn="$(aws_capstone eks describe-cluster --name "$cluster_name" --query cluster.arn --output text 2>&1)"; then
  [[ "${cluster_arn%$'\r'}" == "$kube_context" ]] || fail "Unexpected EKS cluster identity: $cluster_arn"
  if [[ -z "$tracked_cluster" ]]; then
    printf 'EKS cluster %s is outside the current Terraform state. Skipping its Kubernetes and kubeconfig cleanup.\n' "$cluster_name" >&2
  else
    remove_kubeconfig=true
    # Use an isolated kubeconfig so teardown cannot switch the user's active context.
    kube=(kubectl --kubeconfig "$temporary_kubeconfig" --context "$kube_context" --request-timeout=15s)
    if aws_capstone eks update-kubeconfig --name "$cluster_name" --alias "$kube_context" \
      --kubeconfig "$temporary_kubeconfig" &&
      "${kube[@]}" get namespace argocd --ignore-not-found -o name >/dev/null; then
      printf 'Removing the Argo CD Application and its managed workloads.\n'
      cleanup_application
      helm uninstall argocd --kubeconfig "$temporary_kubeconfig" --kube-context "$kube_context" \
        --namespace argocd --ignore-not-found --wait --timeout 5m
    else
      printf 'Warning: EKS cluster %s is inaccessible. Skipping Kubernetes cleanup and continuing with the approved Terraform plan.\n' "$cluster_name" >&2
    fi
  fi
elif [[ "$cluster_arn" == *'(ResourceNotFoundException)'* ]]; then
  remove_kubeconfig=true
  printf 'EKS cluster %s is already absent.\n' "$cluster_name"
else
  printf 'Warning: Could not check EKS cluster %s. Kubernetes cleanup was skipped.\n%s\n' "$cluster_name" "$cluster_arn" >&2
  if [[ -n "$tracked_cluster" ]]; then
    remove_kubeconfig=true
  fi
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

printf 'No managed resources remain in the infrastructure state.\n'
if [[ "$remove_kubeconfig" == true ]]; then
  # Resolve any relative KUBECONFIG paths from the directory used at startup.
  cd -- "$invocation_dir"
  remove_capstone_kubeconfig
fi
