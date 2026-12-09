#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
invocation_dir=$PWD
source "$repo_root/scripts/lib/lifecycle.sh"

require_commands terraform kubectl helm curl sed mktemp rm rmdir sleep
load_deployment_identity
application_manifest="$("$python_cli" "$repo_root/scripts/lib/identity.py" application)" ||
  fail 'Could not render the Argo CD Application.'
configure_terraform
prepare_plan_directory

terraform init -input=false
terraform validate
terraform plan -input=false -out="$plan_file"
confirm_plan 'Type yes to apply the saved plan: '
terraform apply -input=false "$plan_file"
terraform output

actual_cluster_name="$(terraform output -raw eks_cluster_name)"
actual_cluster_name=${actual_cluster_name%$'\r'}
node_group="$(terraform output -raw eks_node_group_name)"
node_group=${node_group%$'\r'}
[[ "$actual_cluster_name" == "$cluster_name" && -n "$node_group" ]] ||
  fail 'EKS outputs do not match the deployment identity.'
controller_role_arn="$(terraform output -raw aws_load_balancer_controller_role_arn)"
controller_role_arn=${controller_role_arn%$'\r'}
vpc_id="$(terraform output -raw vpc_id)"
vpc_id=${vpc_id%$'\r'}
role_pattern="^arn:aws:iam::$account_id:role/[A-Za-z0-9_+=,.@/-]+$"
[[ "$controller_role_arn" =~ $role_pattern ]] || fail 'Invalid controller IAM role ARN in Terraform outputs.'
[[ "$vpc_id" =~ ^vpc-[0-9a-f]+$ ]] || fail 'Invalid VPC ID in Terraform outputs.'
discovered_vpc="$(aws_inventory vpc)" || fail 'Could not verify the deployed VPC identity.'
[[ "${discovered_vpc%$'\r'}" == "$vpc_id" ]] || fail 'Deployed VPC does not match the deployment identity.'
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

helm repo add eks https://aws.github.io/eks-charts --force-update
helm upgrade --install "$controller_release" eks/aws-load-balancer-controller \
  --version 3.7.1 --kube-context "$kube_context" --namespace "$controller_namespace" \
  --set-string "clusterName=$cluster_name,region=$AWS_REGION,vpcId=$vpc_id" \
  --set serviceAccount.create=true \
  --set-string "serviceAccount.name=$controller_release" \
  --set-string "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn=$controller_role_arn" \
  --wait --timeout 10m
kubectl --context "$kube_context" -n "$controller_namespace" rollout status \
  "deployment/$controller_release" --timeout=5m

install_monitoring

helm repo add argo https://argoproj.github.io/argo-helm --force-update
helm upgrade --install "$argo_release" argo/argo-cd --version 10.20.6 \
  --kube-context "$kube_context" --namespace "$argo_namespace" --create-namespace \
  --wait --wait-for-jobs --timeout 10m
# Allow longer kubectl waits than the per-request timeout used for polling.
kubectl --context "$kube_context" wait --for=condition=Established \
  crd/applications.argoproj.io --timeout=2m

"${kube[@]}" apply -f - <<< "$application_manifest"
"${kube[@]}" -n "$argo_namespace" annotate "$application" argocd.argoproj.io/refresh=normal --overwrite

printf 'Waiting for the Argo CD Application to become Synced and Healthy.\n'
deadline=$((SECONDS + 600))
app_status=
while (( SECONDS < deadline )); do
  if app_status="$("${kube[@]}" -n "$argo_namespace" get "$application" \
    -o 'jsonpath={.metadata.annotations.argocd\.argoproj\.io/refresh}{"|"}{.status.sync.status}{"|"}{.status.health.status}')" &&
    [[ "${app_status%$'\r'}" == '|Synced|Healthy' ]]; then
    break
  fi
  sleep 5
done

if [[ "${app_status%$'\r'}" != '|Synced|Healthy' ]]; then
  "${kube[@]}" -n "$argo_namespace" get "$application" -o wide
  fail "Timed out waiting for Argo CD sync and health (last status: $app_status)."
fi

printf 'Waiting for the capstone Ingress to receive an ALB hostname.\n'
alb_hostname="$(wait_for_alb_hostname 600)"
application_url="http://$alb_hostname"
printf 'Checking HTTP responses at %s.\n' "$application_url"
wait_for_application_http "$application_url" 300

printf 'EKS %s (%s, account %s, VPC %s): %s/%s workers Ready.\n' \
  "$cluster_name" "$AWS_REGION" "$account_id" "$vpc_id" "$ready_nodes" "$desired_nodes"
printf 'AWS Load Balancer Controller chart 3.7.1 and Argo CD chart 10.20.6 are ready.\n'
printf 'Monitoring chart %s is ready. Run these commands locally in separate terminals:\n' "$monitoring_version"
printf '  Prometheus: kubectl --context %s -n %s port-forward svc/%s 9090:9090\n' "$kube_context" "$monitoring_namespace" "$prometheus_service"
printf '  Grafana:    kubectl --context %s -n %s port-forward svc/%s 3000:80\n' "$kube_context" "$monitoring_namespace" "$grafana_service"
printf 'Application %s: Synced and Healthy. HTTP 200 on /, /health and /version.\n' "$application_name"
printf 'Application URL: %s\n' "$application_url"
