# Native Kubernetes manifests

These manifests illustrate the Namespace, Deployment, and Service behind the
application. They target `devops-capstone-example` and use the `web-example`
workload and selector. From the repository root with your context set to a
test cluster, create the namespace before applying the workload and Service.

```bash
kubectl apply -f examples/kubernetes/namespace.yaml
kubectl apply -f examples/kubernetes/deployment.yaml -f examples/kubernetes/service.yaml
```

The example pins a historical GHCR digest that predates the currently
promoted Debian Distroless image. The current image's scan and disposition
evidence applies to the reviewed GitOps digest. The workflow does not smoke-test
this historical example image. The example uses a ClusterIP
Service and has no ALB, ServiceMonitor or Argo CD Application. Remove
`devops-capstone-example` from the test cluster when the exercise is complete.

The [Helm chart](../../helm/devops-capstone-web/) manages the current EKS demo
workload through Argo CD.
