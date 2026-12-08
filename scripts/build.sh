#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
invocation_dir=$PWD
source "$repo_root/scripts/capstone-common.sh"

require_commands terraform kubectl helm sed mktemp rm rmdir sleep
configure_terraform
prepare_plan_directory

terraform init -input=false
terraform validate
terraform plan -input=false -out="$plan_file"
confirm_plan 'Type yes to apply the saved plan: '
terraform apply -input=false "$plan_file"
terraform output

cluster_name="$(terraform output -raw eks_cluster_name)"
cluster_name=${cluster_name%$'\r'}
node_group="$(terraform output -raw eks_node_group_name)"
node_group=${node_group%$'\r'}
[[ -n "$cluster_name" && -n "$node_group" ]] || fail 'Missing EKS cluster or node group output.'
cd -- "$invocation_dir"
kube_context="arn:aws:eks:$AWS_REGION:$account_id:cluster/$cluster_name"
aws_capstone eks update-kubeconfig --name "$cluster_name" --alias "$kube_context"

desired_nodes="$(aws_capstone eks describe-nodegroup --cluster-name "$cluster_name" \
  --nodegroup-name "$node_group" --query 'nodegroup.scalingConfig.desiredSize' --output text)"
desired_nodes=${desired_nodes%$'\r'}
[[ "$desired_nodes" =~ ^[1-9][0-9]*$ ]] || fail "Invalid desired worker count for $node_group: $desired_nodes"
kube=(kubectl --context "$kube_context" --request-timeout=15s)
node_selector="eks.amazonaws.com/nodegroup=$node_group"

printf 'Waiting for %s Ready nodes in %s.\n' "$desired_nodes" "$node_group"
deadline=$((SECONDS + 600))
ready_nodes=0
while (( SECONDS < deadline )); do
  # The API and EKS access entry can take time to become usable after apply.
  if ready_conditions="$("${kube[@]}" get nodes -l "$node_selector" \
    -o 'jsonpath={range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')"; then
    ready_nodes=0
    while IFS= read -r condition; do
      if [[ "${condition%$'\r'}" == True ]]; then
        ready_nodes=$((ready_nodes + 1))
      fi
    done <<< "$ready_conditions"
    if (( ready_nodes >= desired_nodes )); then
      break
    fi
  fi
  sleep 5
done
(( ready_nodes >= desired_nodes )) || fail "Timed out waiting for Ready worker nodes ($ready_nodes/$desired_nodes)."

helm repo add argo https://argoproj.github.io/argo-helm --force-update
helm upgrade --install argocd argo/argo-cd --version 10.20.6 \
  --kube-context "$kube_context" --namespace argocd --create-namespace \
  --wait --wait-for-jobs --timeout 10m
# Allow longer kubectl waits than the per-request timeout used for polling.
kubectl --context "$kube_context" wait --for=condition=Established \
  crd/applications.argoproj.io --timeout=2m

application=applications.argoproj.io/devops-capstone
"${kube[@]}" apply -f "$repo_root/gitops/application.yaml"
"${kube[@]}" -n argocd annotate "$application" argocd.argoproj.io/refresh=normal --overwrite

printf 'Waiting for the Argo CD Application to become Synced and Healthy.\n'
deadline=$((SECONDS + 600))
app_status=
while (( SECONDS < deadline )); do
  if app_status="$("${kube[@]}" -n argocd get "$application" \
    -o 'jsonpath={.metadata.annotations.argocd\.argoproj\.io/refresh}{"|"}{.status.sync.status}{"|"}{.status.health.status}')" &&
    [[ "${app_status%$'\r'}" == '|Synced|Healthy' ]]; then
    printf 'EKS %s (%s, account %s): %s/%s workers Ready.\n' \
      "$cluster_name" "$AWS_REGION" "$account_id" "$ready_nodes" "$desired_nodes"
    printf 'Argo CD 10.20.6 chart installed in argocd. Application devops-capstone in capstone: Synced and Healthy.\n'
    exit 0
  fi
  sleep 5
done

"${kube[@]}" -n argocd get "$application" -o wide
fail "Timed out waiting for Argo CD sync and health (last status: $app_status)."
