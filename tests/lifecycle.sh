#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

if [[ ${1:-} == mock ]]; then
  scenario=$2
  python() { printf 'Unexpected Python invocation\n' >> "$MOCK_LOG"; return 99; }
  python3() { python "$@"; }
  py() { python "$@"; }
  export TF_VAR_eks_admin_role_arn=arn:aws:iam::023266517049:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AdministratorAccess_0123456789abcdef
  export TF_VAR_eks_admin_public_cidr=8.8.8.8/32

  terraform() {
    printf 'terraform %s\n' "$*" >> "$MOCK_LOG"
    case "$*" in
      init*|validate*|plan*|apply*|output) ;;
      'show -json')
        if [[ "$scenario" == partial || "$scenario" == foreign || "$scenario" == ingress-failure || "$scenario" == cascade || "$scenario" == untracked-cluster ]]; then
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
      'state list') printf 'aws_eks_cluster.capstone\r\naws_vpc.capstone\r\n' ;;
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
    local phase=before arn=arn:aws:elasticloadbalancing:us-east-1:023266517049:loadbalancer/app/example/abcd
    if grep -q '^terraform apply ' "$MOCK_LOG"; then phase=after; fi
    case "$*" in
      *'sts get-caller-identity'*) printf '023266517049\r\n' ;;
      *'eks list-clusters'*)
        if [[ "$scenario" == stale ]]; then printf '|devops-capstone\r\n'
        elif [[ "$scenario" == paginated && "$*" != *'--next-token'* ]]; then printf 'page+/=|\r\n'
        elif [[ "$scenario" == repeated-page ]]; then printf 'repeat|\r\n'
        elif [[ "$phase" == before && "$scenario" =~ ^(partial|foreign|ingress-failure|cascade|untracked-cluster)$ ]]; then
          printf '|devops-capstone-demo-eks-cluster\r\n'
        else printf '|\r\n'; fi ;;
      *'eks describe-cluster'*'join('*)
        if [[ "$scenario" == stale ]]; then
          printf 'arn:aws:eks:us-east-1:023266517049:cluster/devops-capstone@false@true\r\n'
        else
          printf 'arn:aws:eks:us-east-1:023266517049:cluster/devops-capstone-demo-eks-cluster@true@false\r\n'
        fi ;;
      *'eks describe-cluster'*)
        if [[ "$scenario" =~ ^(partial|foreign|ingress-failure|cascade|untracked-cluster)$ ]]; then
          printf 'arn:aws:eks:us-east-1:023266517049:cluster/devops-capstone-demo-eks-cluster\tvpc-abcd\r\n'
        else
          printf '(ResourceNotFoundException)\n' >&2
          return 254
        fi ;;
      *'ec2 describe-vpcs'*)
        if [[ "$scenario" == ambiguous ]]; then printf '|vpc-abcd@true,vpc-aaaa@true\r\n'
        elif [[ "$scenario" == invalid ]]; then printf 'None\r\n'
        elif [[ "$scenario" == build || ( "$phase" == before && "$scenario" =~ ^(partial|foreign|ingress-failure|cascade|untracked-cluster)$ ) ]]; then
          printf '|vpc-abcd@true\r\n'
        else printf '|\r\n'; fi ;;
      *'describe-nodegroup'*) printf '2\r\n' ;;
      *'update-kubeconfig'*) ;;
      *'describe-security-groups'*)
        if [[ "$scenario" == ingress-failure ]]; then printf 'AccessDenied\n' >&2; return 254; fi
        printf '|\r\n' ;;
      *'describe-volumes'*)
        if [[ "$scenario" == aws-failure ]]; then printf 'AccessDenied\n' >&2; return 254; fi
        printf '|\r\n' ;;
      *'describe-load-balancers'*)
        if [[ "$scenario" == owned-elb && "$(grep -c '^aws .*describe-load-balancers' "$MOCK_LOG")" == 1 ]]; then
          printf '|%s@vpc-abcd,%s@vpc-ffff\r\n' "$arn" "${arn%/*}/ffff"
          return
        fi
        if [[ "$scenario" == incomplete-elb ]]; then
          printf '|arn:aws:elasticloadbalancing:us-east-1:023266517049:loadbalancer/app/example/abcd@vpc-abcd\r\n'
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

for scenario in build partial cascade empty foreign untracked-cluster stale ambiguous ingress-failure aws-failure paginated repeated-page invalid incomplete-elb owned-elb cancelled; do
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
        grep -q 'delete deployment --field-selector metadata.name=web' "$MOCK_LOG" &&
        grep -qx 'terraform state list -id=devops-capstone-demo-eks-cluster' "$MOCK_LOG" &&
        grep -qx 'terraform state list' "$MOCK_LOG" &&
        grep -qx 'terraform output -raw vpc_id' "$MOCK_LOG" ;;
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
