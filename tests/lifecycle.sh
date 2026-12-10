#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

if [[ ${1:-} == mock ]]; then
  scenario=$2
  existing_cluster='^(partial|foreign|ingress-failure|cascade|untracked-cluster|interrupted|interrupted-no-kubeconfig|inaccessible|recovery-resources|recovery-incomplete|recovery-access|recovery-ambiguous|recovery-no-vpc|recovery-bootstrap)$'
  config="$(mktemp)"
  export CAPSTONE_DEPLOYMENT_CONFIG="$config"
  cat > "$config" <<'CONFIG'
aws_account_id=123456789012
aws_profile=test-profile
aws_region=us-east-1
state_bucket=test-capstone-state
gitops_repository=https://github.com/example/capstone.git
gitops_revision=main
CONFIG
  if [[ "$scenario" == config-missing ]]; then : > "$config"; fi
  # Use the parent runner to remove the config after lifecycle replaces the EXIT trap.
  printf 'mock-config %s\n' "$config" >> "$MOCK_LOG"
  git() {
    case "$*" in
      *'remote get-url origin')
        if [[ "$scenario" == fork-mismatch ]]; then printf 'https://github.com/fork/capstone.git\n'
        else printf 'git@github.com:example/capstone.git\n'; fi ;;
      'check-ref-format refs/heads/main') ;;
      *) return 99 ;;
    esac
  }
  python() { printf 'Unexpected Python invocation\n' >> "$MOCK_LOG"; return 99; }
  python3() { python "$@"; }
  py() { python "$@"; }
  export TF_VAR_eks_admin_role_arn=arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AdministratorAccess_0123456789abcdef
  export TF_VAR_eks_admin_public_cidr=8.8.8.8/32

  terraform() {
    printf 'terraform %s\n' "$*" >> "$MOCK_LOG"
    case "$*" in
      init*|validate*|plan*|apply*|output) ;;
      'show -json')
        if [[ "$scenario" =~ $existing_cluster ]]; then
          if ! grep -q '^terraform apply ' "$MOCK_LOG"; then
            printf '{"values":{}}\n'
            return
          fi
        fi
        printf '{}\n'
        ;;
      'state list '*aws_eks_cluster.main*|'state list '*aws_vpc.main*)
        printf 'Error: Unknown resource\nThe current state contains no resource %s.\n' "${@: -1}" >&2
        return 1 ;;
      'state list -id=devops-capstone-demo-eks-cluster')
        if [[ "$scenario" != untracked-cluster ]]; then printf 'aws_eks_cluster.capstone\r\n'; fi ;;
      'state list -id=vpc-abcd')
        if [[ "$scenario" != recovery-no-vpc ]]; then printf 'aws_vpc.capstone\r\n'; fi ;;
      'state list')
        printf 'aws_eks_cluster.capstone\r\naws_vpc.capstone\r\n'
        if [[ "$scenario" == inaccessible ]]; then printf 'aws_eks_node_group.general\n'; fi ;;
      'state show -no-color aws_eks_cluster.capstone')
        if [[ "$scenario" == recovery-bootstrap ]]; then printf 'bootstrap_cluster_creator_admin_permissions = true\n'
        else printf 'bootstrap_cluster_creator_admin_permissions = false\n'; fi ;;
      'output -raw vpc_id') printf 'vpc-abcd\n' ;;
      'output -raw eks_cluster_name') printf 'devops-capstone-demo-eks-cluster\n' ;;
      'output -raw eks_node_group_name') printf 'devops-capstone-demo-eks-general-nodes\n' ;;
      'output -raw aws_load_balancer_controller_role_arn')
        printf 'arn:aws:iam::123456789012:role/devops-capstone-demo-ingress-lbc-role-us-east-1\n' ;;
      *) return 99 ;;
    esac
  }

  aws() {
    printf 'aws %s\n' "$*" >> "$MOCK_LOG"
    local phase=before arn=arn:aws:elasticloadbalancing:us-east-1:123456789012:loadbalancer/app/example/abcd
    if grep -q '^terraform apply ' "$MOCK_LOG"; then phase=after; fi
    case "$*" in
      *'sts get-caller-identity'*)
        if [[ "$scenario" == wrong-account ]]; then printf '111111111111\r\n'
        else printf '123456789012\r\n'; fi ;;
      *'s3api head-bucket'*)
        [[ "$scenario" != wrong-bucket && "$*" == *'--expected-bucket-owner 123456789012'* ]] || return 254 ;;
      *'eks describe-cluster'*'computeConfig.enabled'*)
        printf 'arn:aws:eks:us-east-1:123456789012:cluster/devops-capstone-demo-eks-cluster\tvpc-abcd\tAPI\tNone\tsg-aaaa\tNone\t0\t0\r\n' ;;
      *'eks list-access-entries'*)
        if [[ "$scenario" == recovery-incomplete ]]; then printf 'None\r\n'
        elif [[ "$scenario" == recovery-access ]]; then printf '|arn:aws:iam::123456789012:role/example\r\n'
        else printf '|\r\n'; fi ;;
      *'eks list-nodegroups'*|*'eks list-fargate-profiles'*|*'describe-network-interfaces'*) printf '|\r\n' ;;
      *'eks list-clusters'*)
        if [[ "$scenario" == stale ]]; then printf '|devops-capstone\r\n'
        elif [[ "$scenario" == paginated && "$*" != *'--next-token'* ]]; then printf 'page+/=|\r\n'
        elif [[ "$scenario" == repeated-page ]]; then printf 'repeat|\r\n'
        elif [[ "$phase" == before && "$scenario" =~ $existing_cluster ]]; then
          printf '|devops-capstone-demo-eks-cluster\r\n'
        else printf '|\r\n'; fi ;;
      *'eks describe-cluster'*'join('*)
        if [[ "$scenario" == stale ]]; then
          printf 'arn:aws:eks:us-east-1:123456789012:cluster/devops-capstone@false@true\r\n'
        else
          printf 'arn:aws:eks:us-east-1:123456789012:cluster/devops-capstone-demo-eks-cluster@true@false\r\n'
        fi ;;
      *'eks describe-cluster'*)
        if [[ "$scenario" =~ $existing_cluster ]]; then
          printf 'arn:aws:eks:us-east-1:123456789012:cluster/devops-capstone-demo-eks-cluster\tvpc-abcd\r\n'
        else
          printf '(ResourceNotFoundException)\n' >&2
          return 254
        fi ;;
      *'ec2 describe-vpcs'*)
        if [[ "$scenario" == ambiguous || "$scenario" == recovery-ambiguous ]]; then printf '|vpc-abcd@true,vpc-aaaa@true\r\n'
        elif [[ "$scenario" == invalid ]]; then printf 'None\r\n'
        elif [[ "$scenario" == build || ( "$phase" == before && "$scenario" =~ $existing_cluster ) ]]; then
          printf '|vpc-abcd@true\r\n'
        else printf '|\r\n'; fi ;;
      *'describe-nodegroup'*) printf '2\r\n' ;;
      *'update-kubeconfig'*) [[ "$scenario" != interrupted-no-kubeconfig ]] ;;
      *'describe-security-groups'*)
        if [[ "$scenario" == ingress-failure ]]; then printf 'AccessDenied\n' >&2; return 254; fi
        printf '|\r\n' ;;
      *'describe-volumes'*)
        if [[ "$scenario" == aws-failure ]]; then printf 'AccessDenied\n' >&2; return 254; fi
        printf '|\r\n' ;;
      *'describe-load-balancers'*)
        if [[ "$scenario" == recovery-resources ]]; then printf '|%s\r\n' "$arn"; return; fi
        if [[ "$scenario" == owned-elb && "$(grep -c '^aws .*describe-load-balancers' "$MOCK_LOG")" == 1 ]]; then
          printf '|%s@vpc-abcd,%s@vpc-ffff\r\n' "$arn" "${arn%/*}/ffff"
          return
        fi
        if [[ "$scenario" == incomplete-elb ]]; then
          printf '|arn:aws:elasticloadbalancing:us-east-1:123456789012:loadbalancer/app/example/abcd@vpc-abcd\r\n'
        else printf '|\r\n'; fi ;;
      *'describe-instances'*|*'describe-nat-gateways'*|*'describe-addresses'*|*'describe-target-groups'*) printf '|\r\n' ;;
      *'describe-tags'*)
        if [[ "$scenario" == owned-elb ]]; then
          printf '|%s@true@true,%s@false@true\r\n' "$arn" "${arn%/*}/ffff"
        else printf '|\r\n'; fi ;;
      *) return 99 ;;
    esac
  }

  function aws.exe { aws "$@"; }

  kubectl() {
    printf 'kubectl %s\n' "$*" >> "$MOCK_LOG"
    case "$*" in
      *'config get-contexts'*|*'config view'*|*'config get-clusters'*|*'config get-users'*) ;;
      *'get namespace devops-capstone-demo'*) printf 'namespace/devops-capstone-demo\n' ;;
      *'get nodes '*) printf 'True\nTrue\n' ;;
      *'apply -f -'*) cat >> "$MOCK_LOG" ;;
      *'annotations.argocd'*) printf '|Synced|Healthy\n' ;;
      *'get ingress/web '*jsonpath*) printf 'demo.us-east-1.elb.amazonaws.com\n' ;;
      *'get crd applications.argoproj.io '*)
        if [[ "$scenario" == cascade ]]; then printf 'customresourcedefinition.apiextensions.k8s.io/applications.argoproj.io\n'; fi ;;
      *'get applications.argoproj.io/devops-capstone-demo-web '*deletionTimestamp*)
        printf '|\n' ;;
      *'get applications.argoproj.io/devops-capstone-demo-web '*destination*)
        printf 'devops-capstone|demo|devops-capstone-demo|https://kubernetes.default.svc|devops-capstone-demo-web|helm/devops-capstone-web\n' ;;
      *'get applications.argoproj.io/devops-capstone-demo-web --ignore-not-found -o name'*)
        grep -q 'delete applications.argoproj.io/devops-capstone-demo-web' "$MOCK_LOG" ;;
      *'patch applications.argoproj.io/devops-capstone-demo-web '*|*'delete applications.argoproj.io/devops-capstone-demo-web '*) ;;
      *'get deployment/web --ignore-not-found '*)
        if [[ "$scenario" != cascade ]] && ! grep -q 'delete deployment --field-selector metadata.name=web' "$MOCK_LOG"; then
          printf 'deployment.apps/web\n'
        fi ;;
      *'get deployment --field-selector metadata.name=web '*)
        if [[ "$scenario" != foreign ]]; then printf 'deployment.apps/web\n'; fi ;;
      *'delete deployment --field-selector metadata.name=web '*)
        [[ "$*" == *'app.kubernetes.io/instance=devops-capstone-demo-web'* ]] ;;
      *'get namespace argocd'*)
        if [[ "$scenario" =~ ^(interrupted|inaccessible|recovery-.*)$ ]]; then return 1; fi ;;
      *'get crd '*|*'get ingress/web '*|*'get configmap/'*|*'get service/web '*|*'get replicasets,pods '*) ;;
      *'delete namespace monitoring'*|*'rollout status'*|*'wait --for='*|*'annotate applications.'*) ;;
      *) return 99 ;;
    esac
  }

  helm() {
    printf 'helm %s\n' "$*" >> "$MOCK_LOG"
  }

  curl() { printf '200' >&2; }
  sleep() { :; }

  if [[ "$scenario" =~ ^(build|fork-mismatch|config-missing|wrong-account|wrong-bucket)$ ]]; then
    source "$repo_root/scripts/build.sh"
  else
    source "$repo_root/scripts/destroy.sh"
  fi
  exit
fi

export MOCK_LOG
MOCK_LOG="$(mktemp)"
trap 'rm -f -- "$MOCK_LOG"' EXIT

for scenario in build fork-mismatch config-missing wrong-account wrong-bucket partial cascade empty foreign \
  untracked-cluster stale ambiguous ingress-failure aws-failure paginated repeated-page invalid incomplete-elb \
  owned-elb cancelled interrupted interrupted-no-kubeconfig inaccessible recovery-resources recovery-incomplete recovery-access \
  recovery-ambiguous recovery-no-vpc recovery-bootstrap; do
  : > "$MOCK_LOG"
  status=0
  confirmation=yes
  if [[ "$scenario" == cancelled ]]; then confirmation=no; fi
  output="$(printf '%s\n' "$confirmation" | bash "$0" mock "$scenario" 2>&1)" || status=$?
  mock_config="$(sed -n 's/^mock-config //p' "$MOCK_LOG")"
  if [[ -n "$mock_config" ]]; then rm -f -- "$mock_config"; fi
  case "$scenario" in
    fork-mismatch|config-missing|wrong-account|wrong-bucket)
      [[ "$status" != 0 ]] && ! grep -Eq '^(terraform |kubectl |helm )' "$MOCK_LOG" ;;
    interrupted|interrupted-no-kubeconfig)
      [[ "$status" == 0 && "$output" == *'Terraform-only teardown'* &&
         "$output" == *'confirmed two empty inventories'* ]] &&
        [[ "$(grep -c '^aws .*eks list-access-entries' "$MOCK_LOG")" == 2 ]] &&
        ! grep -Eq '^(helm uninstall |kubectl .* delete )' "$MOCK_LOG" ;;
    inaccessible)
      [[ "$status" != 0 && "$output" == *'tracked access or compute'* ]] &&
        ! grep -Eq '^(terraform apply |helm uninstall )' "$MOCK_LOG" ;;
    recovery-resources|recovery-incomplete|recovery-access)
      [[ "$status" != 0 && "$output" == *'recovery eligibility'* ]] &&
        ! grep -Eq '^(terraform apply |helm uninstall )' "$MOCK_LOG" ;;
    recovery-ambiguous|recovery-no-vpc|recovery-bootstrap)
      [[ "$status" != 0 ]] && ! grep -Eq '^(terraform apply |helm uninstall )' "$MOCK_LOG" ;;
    build)
      [[ "$status" == 0 && "$output" == *'Application devops-capstone-demo-web: Synced and Healthy'* ]] &&
        grep -q 'helm/devops-capstone-web' "$MOCK_LOG" &&
        grep -q 'repoURL: "https://github.com/example/capstone.git"' "$MOCK_LOG" &&
        grep -q 'serviceAccount.name=aws-load-balancer-controller' "$MOCK_LOG" &&
        grep -q 'get ingress/web' "$MOCK_LOG" ;;
    partial)
      [[ "$status" == 0 && "$output" == *'confirmed two empty inventories'* ]] &&
        grep -q 'delete deployment --field-selector metadata.name=web' "$MOCK_LOG" &&
        grep -qx 'terraform state list -id=devops-capstone-demo-eks-cluster' "$MOCK_LOG" &&
        grep -qx 'terraform state list' "$MOCK_LOG" &&
        grep -qx 'terraform state list -id=vpc-abcd' "$MOCK_LOG" ;;
    cascade)
      [[ "$status" == 0 && "$output" == *'confirmed two empty inventories'* ]] &&
        grep -q 'resources-finalizer.argocd.argoproj.io' "$MOCK_LOG" &&
        grep -q 'delete applications.argoproj.io/devops-capstone-demo-web' "$MOCK_LOG" ;;
    empty)
      [[ "$status" == 0 && "$output" == *'confirmed two empty inventories'* ]] &&
        ! grep -q '^kubectl .* delete ' "$MOCK_LOG" ;;
    untracked-cluster)
      [[ "$status" != 0 && "$output" == *'Could not confirm ownership of EKS cluster'* ]] &&
        ! grep -Eq '^(terraform apply |kubectl |helm uninstall )' "$MOCK_LOG" ;;
    foreign|stale|ambiguous|repeated-page|invalid|cancelled)
      [[ "$status" != 0 ]] &&
        ! grep -Eq '^(terraform apply |kubectl .* delete )' "$MOCK_LOG" ;;
    owned-elb)
      [[ "$status" == 0 && "$output" == *'/abcd'* && "$output" != *'/ffff'* ]] &&
        [[ "$(grep -c '^aws .*describe-load-balancers' "$MOCK_LOG")" == 3 ]] ;;
    paginated)
      [[ "$status" == 0 && "$output" == *'confirmed two empty inventories'* ]] &&
        grep -q -- '--next-token=page+/=' "$MOCK_LOG" ;;
    ingress-failure)
      [[ "$status" != 0 && "$output" == *'Could not verify ingress cleanup'* ]] &&
        ! grep -Eq '^(terraform apply |helm uninstall )' "$MOCK_LOG" ;;
    aws-failure|incomplete-elb)
      [[ "$status" != 0 && "$output" != *'confirmed two empty inventories'* ]] &&
        grep -q '^aws .*describe-volumes' "$MOCK_LOG" ;;
  esac && ! grep -q 'Unexpected Python invocation' "$MOCK_LOG" && printf 'PASS %s\n' "$scenario" || {
    printf 'FAIL %s (status %s)\n%s\n' "$scenario" "$status" "$output" >&2
    cat "$MOCK_LOG" >&2
    exit 1
  }
done
