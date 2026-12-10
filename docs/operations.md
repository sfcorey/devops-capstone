# Demo operations

The supported target is a short-lived EKS deployment in the commercial AWS
partition, with its state bucket in the same account and region. Run commands
from the repository root in Bash or Windows Git Bash.

## Operator configuration and authentication

Install AWS CLI v2, Terraform with S3 lockfile and backend account allowlist
support, Git, Helm, curl and a kubectl version compatible with the cluster. Copy the
[configuration example](../deployment.local.conf.example) to the ignored
`deployment.local.conf` and replace its placeholders. Supply literal,
unquoted values for the following fields.

| Setting | Value |
|---|---|
| aws_account_id | Expected 12-digit AWS account |
| aws_profile | Authenticated IAM Identity Center profile |
| aws_region | Region for infrastructure and the state bucket |
| state_bucket | Existing or intended S3 backend bucket name |
| gitops_repository | HTTPS GitHub URL for the checkout's origin |
| gitops_revision | Git branch, tag or commit to reconcile |

The lifecycle checks the caller account with STS and the bucket owner with
S3 HeadBucket. The AWS providers enforce an account allowlist. The generated
backend configuration applies the same allowlist to both S3 backends. The
operator needs state and lock access, bucket listing for HeadBucket, and
permissions to provision and inventory AWS resources. The EKS API must be
reachable from the administrator network. By default, the scripts discover
one IAM Identity Center `AdministratorAccess` role and use the caller?s public
IPv4 address as a `/32`. Override discovery with `TF_VAR_eks_admin_role_arn` or
`TF_VAR_eks_admin_public_cidr`. Keep credentials outside Git.
[State and lock permissions](https://developer.hashicorp.com/terraform/language/backend/s3#permissions-required)

Load the operator settings before running the manual commands below. Set
`CAPSTONE_DEPLOYMENT_CONFIG` to use a different local configuration file.

```bash
repo_root="$PWD"
source scripts/lib/lifecycle.sh
load_operator_config
aws sso login --profile "$AWS_PROFILE"
verify_aws_account
```

## Backend initialization

The S3 backend keys are `bootstrap/terraform.tfstate` and
`infrastructure/terraform.tfstate`. Both roots retain native S3 lockfiles.
The lifecycle generates a temporary partial backend file before initializing
the infrastructure root. The file contains the bucket, region, profile and
allowed account. Keep the same settings for build and destroy.

**Existing account.** Enter the existing bucket, profile, region and account
in the local configuration. Verify ownership, then explicitly reinitialize the
local backend metadata against those same values.

```bash
verify_state_bucket
write_backend_config "$repo_root/deployment.tfbackend"
terraform -chdir=terraform/bootstrap init -reconfigure -input=false -backend-config=../../deployment.tfbackend
terraform -chdir=terraform/infrastructure init -reconfigure -input=false -backend-config=../../deployment.tfbackend
```

Confirm the configured bucket and both keys match the existing remote state
before running `init -reconfigure`. Review any backend target change separately.
The generated `deployment.tfbackend` file is ignored.

**First deployment in a fresh account.** Create the state bucket from a
staged bootstrap root using local state. Review the plan before applying it,
then verify bucket ownership before migrating bootstrap state to S3.

```bash
bootstrap_dir="$(mktemp -d)"
cp terraform/bootstrap/{main.tf,outputs.tf,providers.tf,.terraform.lock.hcl} "$bootstrap_dir/"
terraform -chdir="$bootstrap_dir" init
terraform -chdir="$bootstrap_dir" plan -out=bootstrap.tfplan
terraform -chdir="$bootstrap_dir" apply bootstrap.tfplan
verify_state_bucket
write_backend_config "$repo_root/deployment.tfbackend"
cp terraform/bootstrap/backend.tf "$bootstrap_dir/"
terraform -chdir="$bootstrap_dir" init -migrate-state -backend-config="$repo_root/deployment.tfbackend"
terraform -chdir=terraform/bootstrap init -input=false -backend-config=../../deployment.tfbackend
terraform -chdir=terraform/bootstrap state list
```

Confirm the remote bootstrap state contains the bucket resources before
retiring the staging directory, plan and local backups. Run build to
initialize the disposable infrastructure state in the new bucket.

**Fork setup.** Set the GitOps repository to the fork. Build checks this
setting against `origin` before provisioning. CI derives the GHCR package from
the fork?s GitHub repository. Before provisioning, set the chart?s image
repository and digest to the fork?s [reviewed artifact](vulnerability-management.md#scan-triggers-and-promotion).
Configure read-only access for private Git or GHCR sources outside Git.
If the release branch changes, align the CI triggers with the GitOps target.

## Identity and ownership

[Deployment identity](../terraform/infrastructure/deployment-identity.conf) provides literal `key=value` assignments to Terraform and the scripts. The project is `devops-capstone`, the environment is `demo`, and the workload is `web`. AWS names use `devops-capstone-demo-<component>-<purpose>` with AZ suffixes for zonal networking and region suffixes for IAM names. Terraform uses `Project`, `Environment`, `ManagedBy`, `Lifecycle`, and resource-specific `Component`, `Purpose` and `Name` tags where supported. Zonal network resources also use `AvailabilityZone`.

| Boundary | Current identity and ownership |
|---|---|
| AWS foundation | Terraform owns `devops-capstone-demo-network-vpc` and `devops-capstone-demo-eks-cluster`, the managed workers, add-ons and IAM. Controller-generated AWS resource names follow AWS conventions. |
| Platform releases | The scripts install `aws-load-balancer-controller` in `kube-system`, `monitoring` in `monitoring`, and `argocd` in `argocd`. The controller uses the matching IRSA service account. |
| GitOps application | The script renders and registers `devops-capstone-demo-web` in `argocd`. Argo CD renders `devops-capstone-web` with release name `devops-capstone-demo-web` in namespace `devops-capstone-demo`. |
| Application resources | The Deployment, Service, Ingress and ServiceMonitor use `web`. Stable name and instance labels drive selectors. Project, component and environment labels record ownership. The dashboard uses `grafana_dashboard=1`, and its queries use the application namespace and Service job label. |

Terraform `moved` blocks retain address history from the naming refactor. Review the plan for AWS resource replacements or stale identities before proceeding. Keep the ownership tags and avoid assigning the demo project and environment pair to unrelated resources.

## Build and validate

```bash
bash scripts/build.sh
```

Review the saved plan and type `yes` to apply it. Build uses the cluster
ARN as the kubeconfig context alias. It waits for the workers and platform
releases before registering the Application. Success requires Argo CD
`Synced` and `Healthy` status and HTTP 200 on `/`, `/health` and `/version`
through the public ALB.

For an offline chart render with Helm installed, supply the same release, namespace and identity values as the Application.

```bash
helm template devops-capstone-demo-web helm/devops-capstone-web \
  --namespace devops-capstone-demo \
  --set-string project=devops-capstone,environment=demo,nameOverride=web
```

Use the exact context printed by build. With `context` set to that value and `app_url` set to the printed HTTP URL, verify the endpoints and inspect the image pin.

```bash
for path in / /health /version; do curl -fsS "${app_url}${path}"; done
kubectl --context "$context" -n argocd get applications.argoproj.io devops-capstone-demo-web
kubectl --context "$context" -n devops-capstone-demo rollout status deployment/web
kubectl --context "$context" -n devops-capstone-demo get deployment web \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

### Monitoring

In separate terminals, set the same `context` and run the port-forwards. Use the Grafana credentials provisioned by the monitoring release and keep them out of shared captures.

```bash
kubectl --context "$context" -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090
kubectl --context "$context" -n monitoring port-forward svc/monitoring-grafana 3000:80
```

Query `up{namespace="devops-capstone-demo",job="web"}` at
`http://localhost:9090` and confirm each expected target is up. Send
requests to `/` or `/version`, then check traffic, errors, scrape health and
latency in **DevOps Capstone Demo Web Overview** at `http://localhost:3000`.
Health probes and scrapes are excluded from request metrics.

## Promote or roll back an image

1. Identify the successful publication run and its source commit. Record the GHCR repository and manifest digest from the job summary. Review the smoke test, Trivy report, SBOM and policy decision.
2. Follow the [digest authorization procedure](vulnerability-management.md#scan-triggers-and-promotion) and update `image.digest` in the [chart values](../helm/devops-capstone-web/values.yaml). Review the promotion change before it reaches the configured GitOps revision. Argo CD reconciles that revision independently of CI job status.
3. Verify Argo CD sync and health, rollout status, the new digest on the Deployment and running pods, public endpoints and scrape targets.

For rollback, verify the prior digest is still available and review its original evidence, current fix availability, disposition expiry and compatibility with current deployment settings. Restore the explicit digest through Git with any required policy review or authorization. Argo CD self-healing reconciles direct cluster edits back to the Git setting.

## Teardown and recovery

```bash
bash scripts/destroy.sh
```

Review the saved destroy plan and type `yes`. The script checks the AWS
account and matches the cluster and VPC against Terraform state. It uses a
temporary kubeconfig to verify and cascade-delete the Application. Fallback
deletion requires matching ownership labels. The ingress controller stays
up until its AWS resources clear. The script then uninstalls the platform
releases, applies the saved plan and checks for zero managed state addresses
and two consecutive empty AWS inventories. On success it removes the demo
kubeconfig context and any matching unshared cluster or user entries.

If provisioning stops after Terraform applies, inspect the failure and either rerun build after resolving it or use the destroy script. If teardown stops before applying the plan, preserve remaining controllers and investigate expired credentials, API reachability, stale identities, ingress finalizers or remaining AWS resources. After a partial apply, correct the issue and rerun destroy to generate a fresh plan. Missing state, missing ownership tags or multiple matches can require operator investigation using state versions and AWS inventory. An empty-state rerun can still detect scoped leftovers and does not adopt or delete orphaned AWS resources. [Cleanup implementation](../scripts/destroy.sh) Â· [Mocked failure scenarios](../tests/lifecycle.sh)

### Interrupted control-plane provisioning

If the cluster is tracked and Kubernetes access fails, destroy attempts
Terraform-only recovery for an isolated, incomplete control plane. The
cluster and VPC must match both AWS and Terraform state, including a
state lookup by VPC ID when outputs were never recorded. Terraform state
must show that bootstrap creator administration was disabled and contain
no EKS access entry, access policy association, managed node group or Fargate profile.

The recovery path requires two complete, empty AWS inventories, five seconds
apart. It checks API-only EKS authentication, live access entries, managed
node groups, Fargate profiles, Auto Mode and remote node or pod networks.
It also checks VPC compute, all VPC load balancer types and target groups,
unexpected security groups and network interfaces, and identifiable or
ambiguous Kubernetes EBS volumes. Expected EKS control-plane and
Terraform NAT networking can remain. Successful AWS API responses provide
the evidence for recovery. A Kubernetes authentication failure alone and
an empty Terraform output are insufficient. If results are ambiguous,
permission is denied, or an unexpected resource is present, restore access
or investigate before retrying. Avoid running build and destroy concurrently.

Mocked tests cover this path. The earlier interrupted-build recovery was
manual. The [live acceptance run](acceptance.md) exercised normal teardown
after a successful build.

### Ownership checks and independent AWS verification

The final script inventory checks the configured account and region for VPCs, EKS clusters, active or stopped EC2 instances, NAT gateways in non-deleted states, Elastic IP allocations, EBS volumes, application load balancers and target groups. The pre-destroy ingress check also covers matching ingress and backend security groups in the verified VPC. The queries paginate and fail on incomplete or ambiguous results.

- EC2-family discovery uses `Project=devops-capstone` and `Environment=demo`. With legacy detection enabled, an environmentless resource can match the project tag plus an exact historical name. Those names include `devops-capstone-vpc`, `devops-capstone-eks-worker`, `devops-capstone-eks-worker-root`, `devops-capstone-nat-{1,2}` and `devops-capstone-nat-eip-{1,2}`. EKS uses the current project/environment tags or the historical `devops-capstone` cluster name with the project tag and no environment tag.
- ALBs and target groups require a recognized cluster tag plus a recognized stack tag or known VPC identity. The current stack is `devops-capstone-demo/web`, and the legacy stack is `capstone/devops-capstone`. The ingress security group check uses the verified VPC, a recognized cluster tag and either an ingress stack tag or the controller's `backend-sg` resource tag. Legacy VPC or cluster names can be detected and rejected as stale before automated deletion. [Inventory rules](../scripts/lib/aws-inventory.sh)

For a separate read-only check, first confirm the account and record the VPC ID before teardown. Use the following after destruction. AWS CLI pagination is enabled by default. Review rows against the ownership rules above. The project-only filter intentionally includes legacy candidates and resources with other environment tags.

```bash
demo_aws() { aws --profile "$AWS_PROFILE" --region "$AWS_REGION" --no-cli-pager "$@"; }
demo_aws sts get-caller-identity
demo_aws ec2 describe-vpcs --filters Name=tag:Project,Values=devops-capstone
demo_aws ec2 describe-instances --filters Name=tag:Project,Values=devops-capstone \
  Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped
demo_aws ec2 describe-nat-gateways --filter Name=tag:Project,Values=devops-capstone \
  Name=state,Values=pending,available,deleting,failed
demo_aws ec2 describe-addresses --filters Name=tag:Project,Values=devops-capstone
demo_aws ec2 describe-volumes --filters Name=tag:Project,Values=devops-capstone
demo_aws eks list-clusters
demo_aws elbv2 describe-load-balancers --query 'LoadBalancers[?Type==`application`].[LoadBalancerArn,VpcId]'
demo_aws elbv2 describe-target-groups --query 'TargetGroups[].[TargetGroupArn,VpcId]'
```

In the initialized infrastructure root, `terraform -chdir=terraform/infrastructure show -json` reports `{}` when there is no state snapshot. If a snapshot remains, use `terraform -chdir=terraform/infrastructure state list` and confirm it contains no managed resources. Data source addresses can remain. Keep raw Terraform state output private.

For each returned cluster or ELB candidate, set `cluster_name` or `resource_arn` to the returned value and inspect tags. If the previous `vpc_id` is available, query it separately and inspect any remaining security groups.

```bash
demo_aws eks describe-cluster --name "$cluster_name" --query 'cluster.[arn,tags]'
demo_aws elbv2 describe-tags --resource-arns "$resource_arn"
demo_aws ec2 describe-vpcs --filters "Name=vpc-id,Values=$vpc_id"
demo_aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc_id"
```

Repeat the checks after AWS has converged and save dated, redacted results. An API error or incomplete response is not an empty inventory. These queries cover the resource classes above. Terraform state contributes the managed-resource check, including IAM. The script's success statement does not establish account-wide absence of resources or charges.

## Cost and architecture tradeoffs

The disposable environment comprises the workload, monitoring and GitOps components, EKS, workers and their root disks, networking, the controller-created ingress resources, and deployment IAM. The protected S3 bucket, state keys and history are persistent. The IAM Identity Center setup, Git repository and GHCR images sit outside demo teardown.

Running costs include the EKS control plane, two desired on-demand `t3.medium` nodes with encrypted 20 GiB gp3 roots, two NAT gateways, public IPv4 addresses, the ALB, and traffic-dependent NAT, ALB and transfer charges. S3 retains state versions and incurs storage and request charges. Prometheus and Grafana share worker capacity. Prometheus uses ephemeral storage with 24-hour and 1 GB retention limits, and Grafana persistence is disabled. [EKS pricing](https://aws.amazon.com/eks/pricing/) Â· [VPC pricing](https://aws.amazon.com/vpc/pricing/) Â· [ALB pricing](https://aws.amazon.com/elasticloadbalancing/pricing/)

Two AZs support multi-AZ ALB placement and allow workers to use separate failure domains. Private workers avoid direct public addressing. Each private subnet routes internet egress through its AZ's NAT gateway, reducing cross-AZ dependence and adding a second NAT hourly charge. Two AZs and two replicas do not on their own guarantee workload availability. A local Kubernetes cluster is enough to demonstrate chart rendering and reconciliation. A single NAT gateway can suit a short-lived AWS sandbox that accepts the shared egress dependency. A managed container service can suit a small API whose delivery requirements do not justify a dedicated Kubernetes platform.

## Phase 22 live acceptance

The [December 10 acceptance record](acceptance.md) captures deployment,
observability and teardown checks. For subsequent runs, record the date,
source revision, image digest, Argo CD and endpoint results, monitoring
evidence, and both AWS inventory results. Redact credentials and
environment-specific identifiers before sharing evidence.
