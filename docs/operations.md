# Demo operations

The supported target is a short-lived EKS deployment in the configured AWS account and `us-east-1`. Run the cloud procedures from the repository root in Bash or Windows Git Bash.

## Prerequisites and state

- Install AWS CLI v2, Terraform with S3 lockfile support, `kubectl` compatible with the configured EKS version, Helm and `curl`. The scripts use standard Bash utilities and do not require Python.
- Authenticate an IAM Identity Center profile named `capstone`. The operator needs access to both S3 state keys and lock objects, AWS provisioning and inventory APIs, and the EKS API. The scripts verify the caller account using the bootstrap backend bucket name. Consult the [S3 backend permissions](https://developer.hashicorp.com/terraform/language/backend/s3#permissions-required) for state and lock access.
- Build and destroy resolve a unique IAM Identity Center `AdministratorAccess` role by default and discover the caller's public IPv4 address as a `/32`. Set `TF_VAR_eks_admin_role_arn` to select the full IAM role ARN including its Identity Center path, or `TF_VAR_eks_admin_public_cidr` to supply an approved public IPv4 CIDR. Kubernetes API calls require working access from the allowlisted network.

```bash
aws sso login --profile capstone
aws sts get-caller-identity --profile capstone --region us-east-1
```

**Existing account.** Use the configured bucket and state keys. The lifecycle scripts initialize the infrastructure backend. To inspect an existing backend configuration from the corresponding root, use `terraform -chdir=terraform/infrastructure init` or `terraform -chdir=terraform/bootstrap init`. Initialize the bootstrap root separately when working on the state bucket.

**Fresh account or fork.** This is a configuration port. Review both `backend.tf` files, provider/profile/region settings, the lifecycle account-name check and IAM role assumptions. Align the GitOps repository and revision, the Helm image repository, and the vulnerability policy's exact repository and digest mapping. Ensure EKS workers can pull the published package. A new digest or changed review scope requires fresh evidence and policy review. [Bootstrap root](../terraform/bootstrap/) · [Infrastructure root](../terraform/infrastructure/) · [GitOps template](../gitops/applications/devops-capstone-demo-web.yaml) · [Image promotion policy](vulnerability-management.md#scan-triggers-and-promotion)

For a new account using the same region and bucket naming convention, first configure the backend files to point to the new account's bucket. In a temporary staging directory, initialize bootstrap with local state, review and apply the bucket plan, then add the S3 backend and migrate the local state. Use this sequence only for the first creation of that bucket.

```bash
bootstrap_dir="$(mktemp -d)"
cp terraform/bootstrap/{main.tf,outputs.tf,providers.tf,.terraform.lock.hcl} "$bootstrap_dir/"
terraform -chdir="$bootstrap_dir" init
terraform -chdir="$bootstrap_dir" plan -out=bootstrap.tfplan
terraform -chdir="$bootstrap_dir" apply bootstrap.tfplan
cp terraform/bootstrap/backend.tf "$bootstrap_dir/"
terraform -chdir="$bootstrap_dir" init -migrate-state
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap state list
```

Confirm the remote bootstrap state contains the bucket resources before retiring the sensitive staging directory, local state backups and saved plan. Initialize the infrastructure root after the bucket is ready. The state keys are `bootstrap/terraform.tfstate` and `infrastructure/terraform.tfstate`.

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

Inspect the saved plan, then type `yes` to apply it. Build updates kubeconfig with the cluster ARN as the context alias. It waits for managed workers, the controller, monitoring CRDs and workloads, and Argo CD. It renders the Application template locally, then Argo CD fetches the chart from the configured Git revision. Build finishes after the Application reports `Synced` and `Healthy` and the printed public ALB URL returns HTTP 200 on `/`, `/health` and `/version`.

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

Open Prometheus at `http://localhost:9090` and query `up{namespace="devops-capstone-demo",job="web"}`. Check that each expected target is up. Generate requests to `/` or `/version`, wait for scrapes and open **DevOps Capstone Demo Web Overview** at `http://localhost:3000`. The dashboard shows traffic, error rate, scrape health and latency. Health probes and scrapes are excluded from application metrics. Build verifies monitoring workload readiness. Target discovery and populated panels require these additional checks.

## Promote or roll back an image

1. Identify the successful publication run and its source commit. Record the GHCR repository and manifest digest from the job summary. Review the smoke test, Trivy report, SBOM and policy decision.
2. Follow the [digest authorization procedure](vulnerability-management.md#scan-triggers-and-promotion) and update `image.digest` in the [chart values](../helm/devops-capstone-web/values.yaml). Review the promotion change before it reaches `main`. Argo CD reconciles `main` independently of CI job status.
3. Verify Argo CD sync and health, rollout status, the new digest on the Deployment and running pods, public endpoints and scrape targets.

For rollback, verify the prior digest is still available and review its original evidence, current fix availability, disposition expiry and compatibility with current deployment settings. Restore the explicit digest through Git with any required policy review or authorization. Argo CD self-healing reconciles direct cluster edits back to the Git setting.

## Teardown and recovery

```bash
bash scripts/destroy.sh
```

Review the saved destroy plan, then type `yes`. The script checks the account, cluster, VPC and Terraform identities. Using a temporary kubeconfig, it confirms Application ownership and cascade-deletes the workload, checking matching labels before any fallback deletes. It gives the controller time to remove ingress resources before uninstalling the platform releases and applying the plan. It then requires zero managed Terraform addresses and two consecutive empty AWS inventories. On success it removes the demo context and any unshared matching cluster or user entries from kubeconfig.

If provisioning stops after Terraform applies, inspect the failure and either rerun build after resolving it or use the destroy script. If teardown stops before applying the plan, preserve remaining controllers and investigate expired credentials, API reachability, stale identities, ingress finalizers or remaining AWS resources. After a partial apply, correct the issue and rerun destroy to generate a fresh plan. Missing state, missing ownership tags or multiple matches can require operator investigation using state versions and AWS inventory. An empty-state rerun can still detect scoped leftovers and does not adopt or delete orphaned AWS resources. [Cleanup implementation](../scripts/destroy.sh) · [Mocked failure scenarios](../tests/lifecycle.sh)

### Ownership checks and independent AWS verification

The final script inventory checks the configured account and region for VPCs, EKS clusters, active or stopped EC2 instances, NAT gateways in non-deleted states, Elastic IP allocations, EBS volumes, application load balancers and target groups. The pre-destroy ingress check also covers matching ingress and backend security groups in the verified VPC. The queries paginate and fail on incomplete or ambiguous results.

- EC2-family discovery uses `Project=devops-capstone` and `Environment=demo`. With legacy detection enabled, an environmentless resource can match the project tag plus an exact historical name. Those names include `devops-capstone-vpc`, `devops-capstone-eks-worker`, `devops-capstone-eks-worker-root`, `devops-capstone-nat-{1,2}` and `devops-capstone-nat-eip-{1,2}`. EKS uses the current project/environment tags or the historical `devops-capstone` cluster name with the project tag and no environment tag.
- ALBs and target groups require a recognized cluster tag plus a recognized stack tag or known VPC identity. The current stack is `devops-capstone-demo/web`, and the legacy stack is `capstone/devops-capstone`. The ingress security group check uses the verified VPC, a recognized cluster tag and either an ingress stack tag or the controller's `backend-sg` resource tag. Legacy VPC or cluster names can be detected and rejected as stale before automated deletion. [Inventory rules](../scripts/lib/aws-inventory.sh)

For a separate read-only check, first confirm the account and record the VPC ID before teardown. Use the following after destruction. AWS CLI pagination is enabled by default. Review rows against the ownership rules above. The project-only filter intentionally includes legacy candidates and resources with other environment tags.

```bash
demo_aws() { aws --profile capstone --region us-east-1 --no-cli-pager "$@"; }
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

Running costs include the EKS control plane, two desired on-demand `t3.medium` nodes with encrypted 20 GiB gp3 roots, two NAT gateways, public IPv4 addresses, the ALB, and traffic-dependent NAT, ALB and transfer charges. S3 retains state versions and incurs storage and request charges. Prometheus and Grafana share worker capacity. Prometheus uses ephemeral storage with 24-hour and 1 GB retention limits, and Grafana persistence is disabled. [EKS pricing](https://aws.amazon.com/eks/pricing/) · [VPC pricing](https://aws.amazon.com/vpc/pricing/) · [ALB pricing](https://aws.amazon.com/elasticloadbalancing/pricing/)

Two AZs support multi-AZ ALB placement and allow workers to use separate failure domains. Private workers avoid direct public addressing. Each private subnet routes internet egress through its AZ's NAT gateway, reducing cross-AZ dependence and adding a second NAT hourly charge. Two AZs and two replicas do not on their own guarantee workload availability. A local Kubernetes cluster is enough to demonstrate chart rendering and reconciliation. A single NAT gateway can suit a short-lived AWS sandbox that accepts the shared egress dependency. A managed container service can suit a small API whose delivery requirements do not justify a dedicated Kubernetes platform.

## Phase 22 live acceptance

Record the date in UTC, source revision and deployed image digest, Argo CD and endpoint results, scrape target and dashboard evidence, teardown outcome, and the two AWS inventory checks. Redact credentials and environment-specific identifiers from shared evidence.
