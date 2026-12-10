# DevOps Capstone

A reproducible cloud-native DevOps reference implementation for AWS. A small Flask API provides a workload for demonstrating infrastructure as code, container security gates, immutable artifact delivery, GitOps reconciliation, observability and verified environment cleanup.

The EKS environment is designed for short-lived demonstrations. The application has three public JSON endpoints and an internal Prometheus scrape endpoint.

## Architecture

```mermaid
flowchart LR
    Operator["Operator"] --> Lifecycle["Bash lifecycle scripts"]
    Lifecycle --> Terraform["Terraform"]
    Terraform --> S3["Persistent S3 state and locks"]
    Terraform --> EKS["EKS and private workers across two AZs"]
    Lifecycle --> Addons["Helm installs Argo CD, monitoring and the AWS Load Balancer Controller"]
    Lifecycle --> Argo["Argo CD Application"]
    Source["Application and container inputs"] --> CI["GitHub Actions tests, scans and SBOM"]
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

Terraform owns the AWS foundation and IAM. The lifecycle scripts install platform components and register the Application. GitHub Actions owns image validation and publication. A Git change selects the release digest, and Argo CD renders the application Helm chart and reconciles Kubernetes resources. The AWS Load Balancer Controller owns the AWS resources derived from the Ingress. Prometheus and Grafana discover the scrape and dashboard configuration supplied by the application chart.

## Engineering decisions

| Decision | Operational benefit and tradeoff |
|---|---|
| Publish the tested image and deploy by registry digest | Connects the scan and release to an exact artifact. A reviewed Git change makes promotion and rollback traceable. |
| Gate publication and record vulnerability decisions | Preserves scanner evidence and gives risk acceptances explicit scope, owners and expiry. |
| Use private workers and per-AZ egress | Keeps worker interfaces private and reduces dependence on another AZ for internet egress. Two NAT gateways increase idle cost. |
| Keep the demo disposable and verify AWS independently of Terraform state | Makes short-lived environments practical and helps detect leftover load balancers, compute and networking resources. |
| Expose application metrics internally | Makes request rate, latency and errors visible without adding a public scrape route. Ephemeral monitoring fits short demo sessions. |

**Stack** · AWS EKS, VPC, S3 and ALB · Terraform and Bash · Docker, Debian Distroless and GHCR · Python 3.13, Flask and Gunicorn · GitHub Actions, Bandit and Trivy · Kubernetes, Helm and Argo CD · Prometheus and Grafana

## Repository map

| Path | Responsibility |
|---|---|
| [Application](app.py) and [Dockerfile](Dockerfile) | Flask endpoints, Gunicorn runtime and container build |
| [Terraform](terraform/) and [lifecycle scripts](scripts/) | AWS foundation, platform bootstrap and teardown |
| [Helm](helm/) and [GitOps](gitops/) | Application resources and Argo CD registration template |
| [Monitoring](monitoring/) | Platform monitoring values |
| [CI workflow](.github/workflows/ci.yml), [security](security/) and [tests](tests/) | Validation, publication and vulnerability review inputs |
| [Kubernetes examples](examples/kubernetes/) | Isolated native manifest exercise with a historical image pin |

## Run and test locally

From the repository root in Bash, use `python` from a Python 3.13 installation. The Flask development server listens on loopback at port 8080.

```bash
python -m venv .venv
source .venv/bin/activate
python -m pip install --require-hashes --only-binary=:all: -r requirements.lock
python app.py
```

In Windows Git Bash, activate with `source .venv/Scripts/activate`. If the Windows launcher selects a different Python, create the environment with `py -3.13 -m venv .venv`.

Alternatively, build the Gunicorn container with Docker. Use an amd64 builder or Docker emulation to match the deployed architecture.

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

The Python suites cover API behavior, metrics, vulnerability policy and image publication logic. The Bash suite mocks cloud and cluster commands. GitHub Actions also smoke-tests the image when the workflow builds one.

## AWS demo lifecycle

For the configured AWS account, `bash scripts/build.sh` provisions the environment and checks readiness. `bash scripts/destroy.sh` removes the stack, checks Terraform state and independently inventories AWS for scoped leftovers. Both require confirmation of a saved Terraform plan. The state bucket and its history persist after demo teardown. See the [operations runbook](docs/operations.md) for setup, cost drivers, validation and cleanup.

The demo demonstrates scoped AWS access, hardened container execution, policy-gated publication and internal monitoring. A production design would also need TLS, enforced release approval and image verification, continuous vulnerability review, independent risk approval and durable monitoring with alert routing. See [vulnerability management](docs/vulnerability-management.md) for the current security model.

## Live acceptance evidence

Phase 22 will record dated deployment, image identity, observability and teardown evidence in the [operations runbook](docs/operations.md#phase-22-live-acceptance).
