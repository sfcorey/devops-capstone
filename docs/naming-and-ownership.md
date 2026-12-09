# Naming and resource ownership

The disposable environment uses project `devops-capstone` and environment `demo`.
[Deployment identity](../terraform/infrastructure/deployment-identity.conf) supplies
Terraform and both lifecycle scripts. It contains one literal `key=value`
assignment per line. AWS uses `devops-capstone-demo-<component>-<purpose>`,
with an AZ suffix for zonal networking and a region suffix for deployment-specific
IAM names. Terraform-managed resources use `Project`, `Environment`, `ManagedBy`,
`Lifecycle`, and resource-specific `Component`, `Purpose`, and `Name` tags
where supported. Zonal networking also has an `AvailabilityZone` tag.

The application namespace is `devops-capstone-demo`. The workload, Service,
Ingress, and ServiceMonitor use `web`. Argo CD renders chart `devops-capstone-web`
as release `devops-capstone-demo-web`, matching the Application name. The chart
shares stable `name` and `instance` selectors and applies project, component, and
environment labels. Grafana discovers the app dashboard via `grafana_dashboard=1`.
The dashboard queries the application namespace and Service job label.
Upstream Helm releases, IRSA service accounts, controller tags, and generated AWS
load balancer names follow their upstream conventions.

Use `bash scripts/build.sh` and `bash scripts/destroy.sh` with the AWS CLI,
Terraform, kubectl, Helm, and the existing shell utilities available. The build
script renders the Application from the identity file and the GitOps template.
The template's chart must exist
on the configured Git revision. Run the mocked Windows Git Bash compatible
lifecycle suite with `bash tests/lifecycle.sh`. For standalone rendering, pass the
Application's release, namespace, and three `valuesObject` entries to Helm.

Teardown validates the AWS account, state and VPC identities and checks Kubernetes
ownership before fallback deletion. It waits for controller-managed ingress
resources to clear before destroying infrastructure. Afterward it requires two
empty AWS inventories for the project and environment in the configured account
and region. It also recognizes the initial deployment's legacy names when
paired with the historical ownership tags. Stale or ambiguous identities may
require operator investigation. Keep ownership tags on the resources so an
empty-state rerun can still find them. Avoid reusing this ownership tag pair
on unrelated resources. The AWS inventory uses paginated read-only calls and can
require list and describe access even after Terraform state is empty.

The persistent S3 bucket and `bootstrap/terraform.tfstate` are managed separately
under `terraform/bootstrap/`. The disposable state key is
`infrastructure/terraform.tfstate`. Both keys, the bucket, and the AWS
authentication settings are unchanged. The [native manifest examples](../examples/kubernetes/)
are isolated from the GitOps workload.
