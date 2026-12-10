# DevOps Capstone

An AWS reference implementation for building, verifying and deploying a container by digest, then tearing down its infrastructure. A Flask API runs on a disposable EKS cluster with three public JSON endpoints and an internal Prometheus scrape endpoint.

## Architecture

```mermaid
flowchart LR
    Operator["Operator"] --> Config["Explicit account, backend and GitOps settings"]
    Config --> Lifecycle["Bash lifecycle scripts"]
    Lifecycle --> Terraform["Terraform"]
    Terraform --> S3["Persistent S3 state and locks"]
    Terraform --> EKS["EKS and private workers across two AZs"]
    Lifecycle --> Addons["Helm installs Argo CD, monitoring and the AWS Load Balancer Controller"]
    Lifecycle --> Argo["Argo CD Application"]
    Source["Application and container inputs"] --> CI["GitHub Actions tests, image scans and SBOM"]
    GitHistory["Git history"] --> Secrets["Gitleaks secret scan"]
    Secrets -->|Required for publication| GHCR
    CI --> GHCR["GHCR validated image"]
    CI --> Digest["Published registry digest"]
    Digest --> Promotion["Operator promotes digest in Git"]
    Promotion --> Argo
    Argo --> Chart["Application Helm chart"]
    Chart --> Web["Kubernetes Service and Flask pods"]
    EKS --> Web
    GHCR -->|Pulled by digest| Web
    Addons --> Controller["AWS Load Balancer Controller"]
    Chart --> Ingress["Kubernetes Ingress"]
    Ingress --> Controller
    Controller -->|Provisions| ALB["Public HTTP ALB"]
    Client["External client"] --> ALB
    ALB -->|Routes to pod IPs| Web
    Chart --> Monitor["ServiceMonitor and dashboard ConfigMap"]
    Monitor --> Prometheus["Prometheus"]
    Monitor --> Grafana["Grafana"]
    Prometheus -->|Scrapes internal metrics| Web
    Grafana -->|Queries| Prometheus
```

Terraform owns the VPC, EKS, IAM and S3 state. The lifecycle scripts install platform charts and register the Argo CD Application. CI validates and publishes the image to GHCR. Argo CD reconciles the digest selected in Git. The AWS Load Balancer Controller reconciles the public ALB from the Ingress.

## Engineering decisions

| Decision | Operational benefit and tradeoff |
|---|---|
| Publish the tested image and deploy by registry digest | Connects the scan and release to an exact artifact. A reviewed Git change makes promotion and rollback traceable. |
| Gate publication and record vulnerability decisions | Preserves scanner evidence and gives risk acceptances explicit scope, owners and expiry. |
| Use private workers and per-AZ egress | Keeps worker interfaces private and reduces dependence on another AZ for internet egress. Two NAT gateways increase idle cost. |
| Keep the demo disposable and verify AWS independently of Terraform state | Finds scoped AWS resources that Terraform state alone can miss, including controller-created load balancers. |
| Expose application metrics internally | Makes request rate, latency and errors visible without adding a public scrape route. Ephemeral monitoring fits short demo sessions. |

**Stack** · AWS EKS, VPC, S3 and ALB · Terraform and Bash · Docker, Debian Distroless and GHCR · Python 3.13, Flask and Gunicorn · GitHub Actions, Gitleaks, Bandit and Trivy · Kubernetes, Helm and Argo CD · Prometheus and Grafana

## Repository map

| Path | Responsibility |
|---|---|
| [Application](app.py) and [Dockerfile](Dockerfile) | Flask endpoints, Gunicorn runtime and container build |
| [Terraform](terraform/), [lifecycle scripts](scripts/) and [operator config example](deployment.local.conf.example) | AWS foundation, explicit target selection, platform bootstrap and teardown |
| [Helm](helm/) and [GitOps](gitops/) | Application resources and Argo CD registration template |
| [Monitoring](monitoring/) | Platform monitoring values |
| [CI workflow](.github/workflows/ci.yml), [security](security/) and [tests](tests/) | Validation, publication and vulnerability review inputs |
| [Kubernetes examples](examples/kubernetes/) | Isolated native manifest exercise with a historical image pin |

## Run and test locally

Run from the repository root in Bash with Python 3.13. The Flask development server binds to loopback on port 8080.

```bash
python -m venv .venv
source .venv/bin/activate
python -m pip install --require-hashes --only-binary=:all: -r requirements.lock
python app.py
```

In Windows Git Bash, activate with `source .venv/Scripts/activate`. If the Windows launcher selects a different Python, create the environment with `py -3.13 -m venv .venv`.

To match the deployed runtime, build the amd64 Gunicorn image with Docker.

```bash
docker build --platform linux/amd64 -t devops-capstone:local .
docker run --rm --platform linux/amd64 -p 127.0.0.1:8080:8080 devops-capstone:local
```

From another terminal, try `curl -fsS http://127.0.0.1:8080/health`. Other routes are `/`, `/version` and `/metrics`. The version endpoint reports the application version and defaults to `1.0.0`. Check the deployed image digest for release identity.

```bash
python -m unittest discover -v
python -m unittest discover -s tests -p 'test_*.py' -v
bash tests/lifecycle.sh
```

The Python suites cover the API, metrics, vulnerability policy and publication logic. The Bash suite mocks AWS and Kubernetes. CI smoke-tests each image it builds.

## AWS demo lifecycle

Copy the [operator configuration example](deployment.local.conf.example) to `deployment.local.conf` and set the AWS and GitOps targets. The [operations runbook](docs/operations.md) covers account and backend setup, fork deployment, and image promotion.

`bash scripts/build.sh` provisions the environment and checks readiness. `bash scripts/destroy.sh` verifies cleanup through Terraform state and independent AWS inventories. Both require confirmation of a saved plan. For interrupted EKS provisioning, destroy can recover without Kubernetes access when state and two AWS inventories establish that the control plane is isolated. The state bucket and its history persist after teardown.

Publication requires the redacted Gitleaks scan to pass. Production use would also require TLS, enforced release approval and image verification, ongoing vulnerability review, independent risk approval, and durable monitoring with alert routing. [Security controls and limitations](docs/vulnerability-management.md)

## Live acceptance evidence

The December 10, 2026 live run passed backend reconfiguration, EKS deployment,
digest verification, monitoring and automated teardown. Both replicas ran the
approved image. Teardown left no managed resources in the infrastructure state,
and both automated AWS inventories were empty. All four bootstrap resources
were retained. [Acceptance record](docs/acceptance.md) · [Grafana and Prometheus evidence](docs/acceptance.md#visual-acceptance-evidence)
