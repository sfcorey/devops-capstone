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
