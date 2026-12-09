#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

if [[ ${1:-} == mock ]]; then
  scenario=$2
  export CAPSTONE_PYTHON=mock_python
  export TF_VAR_eks_admin_role_arn=arn:aws:iam::023266517049:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AdministratorAccess_0123456789abcdef
  export TF_VAR_eks_admin_public_cidr=8.8.8.8/32

  terraform() {
    printf 'terraform %s\n' "$*" >> "$MOCK_LOG"
    case "$*" in
      init*|validate*|plan*|apply*|output) ;;
      'show -json')
        if [[ "$scenario" == partial || "$scenario" == foreign || "$scenario" == ingress-failure || "$scenario" == cascade ]]; then
          if ! grep -q '^terraform apply ' "$MOCK_LOG"; then
            printf '{"values":{}}\n'
            return
          fi
        fi
        printf '{}\n'
        ;;
      'state list -id='*) printf 'aws_eks_cluster.capstone\n' ;;
      'state list aws_vpc.capstone '*) printf 'aws_vpc.capstone\n' ;;
      'output -raw vpc_id') printf 'vpc-abcd\n' ;;
      'output -raw eks_cluster_name') printf 'devops-capstone-demo-eks-cluster\n' ;;
      'output -raw eks_node_group_name') printf 'devops-capstone-demo-eks-general-nodes\n' ;;
      'output -raw aws_load_balancer_controller_role_arn')
        printf 'arn:aws:iam::023266517049:role/devops-capstone-demo-ingress-lbc-role-us-east-1\n' ;;
      *) return 99 ;;
    esac
  }

  aws() {
    printf 'aws %s\n' "$*" >> "$MOCK_LOG"
    case "$*" in
      *'sts get-caller-identity'*) printf '023266517049\n' ;;
      *'eks describe-cluster'*)
        if [[ "$scenario" == partial || "$scenario" == foreign || "$scenario" == ingress-failure || "$scenario" == cascade ]]; then
          printf 'arn:aws:eks:us-east-1:023266517049:cluster/devops-capstone-demo-eks-cluster\tvpc-abcd\n'
        else
          printf '(ResourceNotFoundException)\n' >&2
          return 254
        fi ;;
      *'describe-nodegroup'*) printf '2\n' ;;
      *'update-kubeconfig'*) ;;
      *'describe-load-balancers'*|*'describe-target-groups'*|*'describe-security-groups'*) ;;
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
      *'get namespace argocd'*|*'get crd '*|*'get ingress/web '*|*'get configmap/'*|*'get service/web '*|*'get replicasets,pods '*) ;;
      *'delete namespace monitoring'*|*'rollout status'*|*'wait --for='*|*'annotate applications.'*) ;;
      *) return 99 ;;
    esac
  }

  helm() {
    printf 'helm %s\n' "$*" >> "$MOCK_LOG"
  }

  curl() { printf '200' >&2; }
  sleep() { :; }

  mock_python() {
    case "$1" in
      */identity.py) "${CAPSTONE_TEST_PYTHON:-python3}" "$@" ;;
      */aws_inventory.py)
        printf 'inventory %s\n' "$2" >> "$MOCK_LOG"
        case "$2:$scenario" in
          'cluster-guard:stale') return 10 ;;
          'vpc:ambiguous') return 11 ;;
          'verify:aws-failure') return 12 ;;
          'verify-ingress:ingress-failure') return 13 ;;
          'vpc:partial'|'vpc:foreign'|'vpc:build'|'vpc:ingress-failure'|'vpc:cascade') printf 'vpc-abcd\n' ;;
        esac ;;
      *) return 99 ;;
    esac
  }

  if [[ "$scenario" == build ]]; then
    source "$repo_root/scripts/build.sh"
  else
    source "$repo_root/scripts/destroy.sh"
  fi
  exit
fi

export MOCK_LOG
MOCK_LOG="$(mktemp)"
trap 'rm -f -- "$MOCK_LOG"' EXIT

for scenario in build partial cascade empty foreign stale ambiguous ingress-failure aws-failure cancelled; do
  : > "$MOCK_LOG"
  status=0
  confirmation=yes
  if [[ "$scenario" == cancelled ]]; then confirmation=no; fi
  output="$(printf '%s\n' "$confirmation" | bash "$0" mock "$scenario" 2>&1)" || status=$?
  case "$scenario" in
    build)
      [[ "$status" == 0 && "$output" == *'Application devops-capstone-demo-web: Synced and Healthy'* ]] &&
        grep -q 'helm/devops-capstone-web' "$MOCK_LOG" &&
        grep -q 'serviceAccount.name=aws-load-balancer-controller' "$MOCK_LOG" &&
        grep -q 'get ingress/web' "$MOCK_LOG" ;;
    partial)
      [[ "$status" == 0 && "$output" == *'confirmed two empty inventories'* ]] &&
        grep -q 'delete deployment --field-selector metadata.name=web' "$MOCK_LOG" ;;
    cascade)
      [[ "$status" == 0 && "$output" == *'confirmed two empty inventories'* ]] &&
        grep -q 'resources-finalizer.argocd.argoproj.io' "$MOCK_LOG" &&
        grep -q 'delete applications.argoproj.io/devops-capstone-demo-web' "$MOCK_LOG" ;;
    empty)
      [[ "$status" == 0 && "$output" == *'confirmed two empty inventories'* ]] &&
        ! grep -q '^kubectl .* delete ' "$MOCK_LOG" ;;
    foreign|stale|ambiguous|cancelled)
      [[ "$status" != 0 ]] &&
        ! grep -Eq '^(terraform apply |kubectl .* delete )' "$MOCK_LOG" ;;
    ingress-failure)
      [[ "$status" != 0 && "$output" == *'Could not verify ingress cleanup'* ]] &&
        ! grep -Eq '^(terraform apply |helm uninstall )' "$MOCK_LOG" ;;
    aws-failure)
      [[ "$status" != 0 && "$output" != *'confirmed two empty inventories'* ]] &&
        grep -q '^inventory verify$' "$MOCK_LOG" ;;
  esac && printf 'PASS %s\n' "$scenario" || {
    printf 'FAIL %s (status %s)\n%s\n' "$scenario" "$status" "$output" >&2
    cat "$MOCK_LOG" >&2
    exit 1
  }
done
