# Capstone engineering acceptance

**December 10, 2026 · Passed.** The live run used the existing AWS account
and state bucket in `us-east-1`. It covered backend reconfiguration,
automated provisioning, deployment by digest, observability and teardown.

## Release and security evidence

| Check | Result |
|---|---|
| Image build and publication | Commit `62cd035` passed [GitHub Actions run 48629813512](https://github.com/sfcorey/devops-capstone/actions/runs/48629813512). |
| GitOps revision | Local HEAD and the Argo CD revision matched exactly at `1e9c49dd3c2bdf9cff89a08d63a063661b3f3fb3`. |
| Runtime image | Both running application containers reported `ghcr.io/sfcorey/devops-capstone@sha256:4fac10a8a870c83fcb712c9adcaf802d7b12d39ba3501003a86c488c73c7e58e`. |
| Vulnerability policy | The image had 221 findings, including 49 gate-relevant findings. The policy reported zero blockers or errors under the [documented dispositions](vulnerability-management.md#december-10-2026-reassessment). |

## Backend and deployment

- The lifecycle loaded the ignored local operator configuration and verified
  the AWS account and S3 bucket owner. Both existing Terraform roots were
  reconfigured against the same remote state keys without migration. Bootstrap
  state retained all four managed resources.
- Automated build completed with two EKS workers Ready, all 23 pods Running
  with zero restarts, and both application replicas Ready. The AWS Load
  Balancer Controller, Argo CD and monitoring stack were operational. The
  Argo CD Application was `Synced` and `Healthy`.
- The public ALB returned HTTP 200 on `/`, `/health` and `/version`. The
  public `/metrics` path returned HTTP 404.

## Observability

Both application targets were UP in Prometheus, with scrape durations of
2–3 ms. All six custom Grafana panels displayed data. The dashboard capture
showed 114 requests, split 36 and 78 across the two replicas, with a 0%
observed HTTP 5xx rate and 100% observed scrape availability. Average
application latency was approximately 0.09 ms. Estimated P95 was
approximately 4.75 ms, with precision limited by histogram bucket
resolution. These observations support functional acceptance only.

### Visual acceptance evidence

![Grafana dashboard with six application panels](acceptance-assets/2026-12-10-grafana-dashboard.webp)

*Grafana recorded 114 requests across two replicas, with zero observed HTTP 5xx responses.*

![Prometheus application scrape targets both UP](acceptance-assets/2026-12-10-prometheus-targets.webp)

*Prometheus reported both application targets UP, with 2 ms and 3 ms scrape durations.*

## Teardown

Automated destroy completed without manual intervention. Terraform destroyed
all 36 managed disposable resources, and the infrastructure state held no
managed resources afterward. Both independent automated AWS inventories
returned empty, and the script removed the capstone-specific kubeconfig
entries.

A separate AWS CLI check in `us-east-1` found no remaining EKS clusters,
active EC2 instances, NAT gateways, load balancers, target groups, Elastic
IPs, EBS volumes, owned snapshots, network interfaces, non-default VPCs,
VPC endpoints, Auto Scaling groups, or RDS instances or clusters. The S3
bucket inventory showed only the intended persistent state bucket. Bootstrap
state still held all four managed resources.

## Scope

The live run verified normal build and teardown in the existing account.
The [interrupted-build recovery suite](../tests/lifecycle.sh) uses mocked AWS
and Kubernetes calls. The regional inventory records resource cleanup for
the listed checks. The acceptance scope excludes performance and load
testing, a second AWS account, billing reconciliation and production
certification.
