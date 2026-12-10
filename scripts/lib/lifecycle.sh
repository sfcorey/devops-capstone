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

load_deployment_identity() {
  local line key value
  local -A fields=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ -n "$line" ]] || continue
    [[ "$line" =~ ^([a-z_]+)=([a-z][a-z0-9]*(-[a-z0-9]+)*)$ ]] ||
      fail 'Invalid deployment identity line. Expected key=value.'
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    case "$key" in
      project|environment|workload|aws_cluster_suffix|aws_vpc_suffix|controller_namespace|controller_service_account|argo_namespace) ;;
      legacy_environmentless_names)
        [[ "$value" == true || "$value" == false ]] || fail "Invalid boolean for $key." ;;
      *) fail "Unknown deployment identity key: $key." ;;
    esac
    [[ ! -v "fields[$key]" ]] || fail "Duplicate deployment identity key: $key."
    fields[$key]=$value
  done < "$repo_root/terraform/infrastructure/deployment-identity.conf" ||
    fail 'Could not read the disposable deployment identity.'
  (( ${#fields[@]} == 9 )) || fail 'Incomplete deployment identity.'

  project=${fields[project]}
  environment=${fields[environment]}
  app_namespace="$project-$environment"
  workload_name=${fields[workload]}
  application_name="$app_namespace-$workload_name"
  (( ${#application_name} <= 53 )) || fail 'Application identity exceeds the Helm release name limit.'
  chart_name="$project-$workload_name"
  cluster_name="$app_namespace-${fields[aws_cluster_suffix]}"
  vpc_name="$app_namespace-${fields[aws_vpc_suffix]}"
  legacy_names=${fields[legacy_environmentless_names]}
  application="applications.argoproj.io/$application_name"
  app_selector="app.kubernetes.io/name=$workload_name,app.kubernetes.io/instance=$application_name,app.kubernetes.io/part-of=$project,devops-capstone.io/environment=$environment"
  controller_release=${fields[controller_service_account]}
  controller_namespace=${fields[controller_namespace]}
  argo_namespace=${fields[argo_namespace]}
  argo_release=$argo_namespace
  monitoring_release=monitoring
  monitoring_namespace=monitoring
  monitoring_version=94.6.0
  prometheus_service="$monitoring_release-kube-prometheus-prometheus"
  grafana_service="$monitoring_release-grafana"
}

render_application() {
  local manifest
  manifest="$(sed -e 's/\r$//' \
    -e 's/${application}/'"$application_name"'/g' \
    -e 's/${argo_namespace}/'"$argo_namespace"'/g' \
    -e 's/${project}/'"$project"'/g' \
    -e 's/${environment}/'"$environment"'/g' \
    -e 's/${namespace}/'"$app_namespace"'/g' \
    -e 's/${workload}/'"$workload_name"'/g' \
    -e 's/${chart}/'"$chart_name"'/g' \
    -e 's|${gitops_repository}|'"$gitops_repository"'|g' \
    -e 's|${gitops_revision}|'"$gitops_revision"'|g' \
    "$repo_root/gitops/applications/$application_name.yaml")" || return 1
  [[ -n "$manifest" && "$manifest" != *'${'* ]] || return 1
  printf '%s\n' "$manifest"
}

source "$repo_root/scripts/lib/aws-inventory.sh"

load_operator_config() {
  local config=${CAPSTONE_DEPLOYMENT_CONFIG:-"$repo_root/deployment.local.conf"}
  local line key value
  local -A fields=()
  [[ -r "$config" ]] || fail 'Create deployment.local.conf from deployment.local.conf.example.'
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^([a-z_]+)=([A-Za-z0-9._:/-]+)$ ]] ||
      fail 'Invalid operator configuration. Use literal key=value lines.'
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    case "$key" in
      aws_account_id|aws_profile|aws_region|state_bucket|gitops_repository|gitops_revision) ;;
      *) fail 'Unknown operator configuration key.' ;;
    esac
    [[ ! -v "fields[$key]" ]] || fail "Duplicate operator configuration key: $key."
    fields[$key]=$value
  done < "$config"
  (( ${#fields[@]} == 6 )) || fail 'Incomplete operator configuration.'

  expected_account_id=${fields[aws_account_id]}
  state_bucket=${fields[state_bucket]}
  gitops_repository=${fields[gitops_repository]}
  gitops_revision=${fields[gitops_revision]}
  [[ "$expected_account_id" =~ ^[0-9]{12}$ && "$expected_account_id" != 000000000000 ]] ||
    fail 'Set the expected 12-digit AWS account in the operator configuration.'
  [[ "${fields[aws_profile]}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ &&
     "${fields[aws_region]}" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] ||
    fail 'Invalid AWS profile or region.'
  [[ "$state_bucket" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ &&
     "$state_bucket" != your-unique-state-bucket ]] || fail 'Set the S3 state bucket.'
  [[ "$gitops_repository" =~ ^https://github[.]com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ &&
     "$gitops_revision" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] ||
    fail 'Supply a GitHub HTTPS repository and a Git revision.'
  export AWS_PROFILE="${fields[aws_profile]}" AWS_REGION="${fields[aws_region]}"
  export AWS_DEFAULT_REGION="$AWS_REGION"
  export TF_VAR_aws_account_id="$expected_account_id" TF_VAR_state_bucket="$state_bucket"
}

verify_gitops_origin() {
  local origin slug
  origin="$(git -C "$repo_root" remote get-url origin)" || fail 'A GitHub origin is required.'
  origin=${origin%$'\r'}
  origin=${origin%/}
  case "$origin" in
    https://github.com/*) slug=${origin#https://github.com/} ;;
    git@github.com:*) slug=${origin#git@github.com:} ;;
    ssh://git@github.com/*) slug=${origin#ssh://git@github.com/} ;;
    *) fail 'Git origin must use a GitHub HTTPS or SSH repository URL.' ;;
  esac
  origin=${gitops_repository#https://github.com/}
  [[ "${slug%.git}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail 'Invalid GitHub origin.'
  slug=${slug%.git}
  origin=${origin%.git}
  [[ "${slug,,}" == "${origin,,}" ]] || fail 'Configured GitOps repository does not match Git origin.'
  git check-ref-format "refs/heads/$gitops_revision" || fail 'Invalid GitOps revision.'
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

verify_aws_account() {
  aws_cli=aws
  if command -v aws.exe >/dev/null 2>&1; then
    aws_cli=aws.exe
  fi
  require_commands "$aws_cli"

  account_id="$(aws_capstone sts get-caller-identity --query Account --output text)" ||
    fail "Could not verify the AWS account for profile $AWS_PROFILE."
  account_id=${account_id%$'\r'}
  [[ "$account_id" == "$expected_account_id" ]] ||
    fail "Expected AWS account $expected_account_id, but authenticated to $account_id."
}

verify_state_bucket() {
  aws_cleanup_check s3api head-bucket --bucket "$state_bucket" --expected-bucket-owner "$account_id" ||
    fail 'Could not verify the S3 state bucket and its owner.'
}

write_backend_config() {
  printf 'bucket = "%s"\nregion = "%s"\nprofile = "%s"\nallowed_account_ids = ["%s"]\n' \
    "$state_bucket" "$AWS_REGION" "$AWS_PROFILE" "$expected_account_id" > "$1"
}

configure_terraform() {
  local role_pattern roles role public_ip
  local -a matches=()
  verify_aws_account
  verify_state_bucket

  role_pattern="^arn:aws:iam::${account_id}:role/aws-reserved/sso[.]amazonaws[.]com/([a-z0-9-]+/)?AWSReservedSSO_AdministratorAccess_[0-9a-fA-F]{16}$"
  if [[ ! -v TF_VAR_eks_admin_role_arn ]]; then
    # Query by role name because Git Bash rewrites IAM paths in CLI arguments.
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
  backend_config="$plan_dir/remote.tfbackend"
  trap 'cd -- "$repo_root/terraform/infrastructure" && rm -f -- "$plan_file" "$temporary_kubeconfig" "$backend_config" && rmdir -- "$plan_dir"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  write_backend_config "$backend_config"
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
  local -a monitor_kube=(kubectl --context "$kube_context" --namespace "$monitoring_namespace")
  local prometheus_workload=statefulset/prometheus-$prometheus_service

  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update ||
    fail 'Could not register the Prometheus Helm repository. GitOps registration was stopped.'
  helm upgrade --install "$monitoring_release" prometheus-community/kube-prometheus-stack \
    --version "$monitoring_version" --namespace "$monitoring_namespace" --create-namespace --kube-context "$kube_context" \
    --values "$repo_root/monitoring/kube-prometheus-stack/values.yaml" --wait --wait-for-jobs --timeout 10m ||
    fail 'Monitoring Helm installation or upgrade failed. GitOps registration was stopped.'
  kubectl --context "$kube_context" wait --for=condition=Established \
    crd/servicemonitors.monitoring.coreos.com --timeout=2m ||
    fail 'The ServiceMonitor CRD did not become established. GitOps registration was stopped.'

  # Helm waits for chart workloads, but the operator creates the Prometheus StatefulSet.
  "${monitor_kube[@]}" wait --for=create "$prometheus_workload" --timeout=2m ||
    fail 'The Prometheus StatefulSet did not appear. GitOps registration was stopped.'
  "${monitor_kube[@]}" rollout status "deployment/$monitoring_release-kube-prometheus-operator" \
    "deployment/$grafana_service" "deployment/$monitoring_release-kube-state-metrics" \
    "daemonset/$monitoring_release-prometheus-node-exporter" "$prometheus_workload" --timeout=5m ||
    fail 'Monitoring workloads did not become ready. GitOps registration was stopped.'
}

uninstall_monitoring() {
  helm uninstall "$monitoring_release" --namespace "$monitoring_namespace" --kubeconfig "$temporary_kubeconfig" \
    --kube-context "$kube_context" --ignore-not-found --wait --timeout 5m ||
    fail 'Monitoring Helm uninstall failed. Terraform destroy was not applied.'
  # Leave the namespace and shared CRDs to cluster teardown.
  printf 'Monitoring release removed. Its namespace and shared CRDs remain for cluster teardown.\n'
}

wait_for_alb_hostname() {
  local deadline=$((SECONDS + $1)) hostname
  local hostname_pattern="^[a-zA-Z0-9][a-zA-Z0-9-]*[.](elb[.]${AWS_REGION}|${AWS_REGION}[.]elb)[.]amazonaws[.]com$"
  while (( SECONDS < deadline )); do
    if hostname="$("${kube[@]}" -n "$app_namespace" get "ingress/$workload_name" --ignore-not-found \
      -o 'jsonpath={.status.loadBalancer.ingress[0].hostname}')"; then
      hostname=${hostname%$'\r'}
      if [[ "$hostname" =~ $hostname_pattern ]]; then
        printf '%s\n' "$hostname"
        return 0
      fi
    fi
    sleep 5
  done
  fail "Timed out waiting for an ALB hostname on ingress $app_namespace/$workload_name."
}

wait_for_application_http() {
  local url=$1 deadline=$((SECONDS + $2)) path status pending
  while (( SECONDS < deadline )); do
    pending=
    for path in / /health /version; do
      # Preserve the HTTP status on stderr while discarding the response body.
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
