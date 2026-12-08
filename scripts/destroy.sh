#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
bootstrap_backend="$repo_root/terraform/bootstrap/backend.tf"
expected_account_id="$(sed -nE 's/^[[:space:]]*bucket[[:space:]]*=[[:space:]]*"devops-capstone-terraform-state-([0-9]{12})"[[:space:]]*$/\1/p' "$bootstrap_backend")"

if [[ ! "$expected_account_id" =~ ^[0-9]{12}$ ]]; then
  printf 'Could not determine the expected AWS account from %s.\n' "$bootstrap_backend" >&2
  exit 1
fi

export AWS_PROFILE=capstone
export AWS_REGION=us-east-1
export AWS_DEFAULT_REGION="$AWS_REGION"

if command -v aws.exe >/dev/null 2>&1; then
  aws_cli=aws.exe
else
  aws_cli=aws
fi

account_id="$("$aws_cli" --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  sts get-caller-identity --query Account --output text)"
account_id="${account_id%$'\r'}"
if [[ "$account_id" != "$expected_account_id" ]]; then
  printf 'Expected AWS account %s, but authenticated to %s.\n' "$expected_account_id" "$account_id" >&2
  exit 1
fi

cd -- "$repo_root/terraform/infrastructure"

plan_dir="$(mktemp -d ./.terraform-plan.XXXXXXXX)"
plan_file="$plan_dir/execution.tfplan"
trap 'rm -f -- "$plan_file"; rmdir -- "$plan_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

terraform init -input=false
terraform plan -destroy -input=false -out="$plan_file"

printf 'Type yes to apply the saved destruction plan: '
if ! IFS= read -r confirmation || [[ "$confirmation" != yes ]]; then
  printf '\nCancelled.\n'
  exit 1
fi

terraform apply -input=false "$plan_file"

# Terraform renders an absent state snapshot as an empty JSON object.
state_json="$(terraform show -json)"
if [[ "$state_json" == '{}' ]]; then
  printf 'No managed resources remain in the infrastructure state.\n'
  exit 0
fi
unset state_json

addresses="$(terraform state list)"
# Data sources can appear under indexed module instances.
data_address='^(module\.[^.[]+(\[([0-9]+|"([^"\\]|\\.)*")\])?\.)*data\.'
remaining=()
while IFS= read -r address; do
  if [[ -n "$address" && ! "$address" =~ $data_address ]]; then
    remaining+=("$address")
  fi
done <<< "$addresses"

if (( ${#remaining[@]} > 0 )); then
  printf 'Managed resources remain in the infrastructure state:\n' >&2
  printf '  %s\n' "${remaining[@]}" >&2
  exit 1
fi

printf 'No managed resources remain in the infrastructure state.\n'
