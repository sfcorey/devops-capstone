# Native Kubernetes manifests

These manifests illustrate the Namespace, Deployment, and Service behind the
application. They target `devops-capstone-example` and use the `web-example`
workload and selector. For a standalone exercise on a test cluster, apply them
by applying `examples/kubernetes/namespace.yaml` first, then applying the
Deployment and Service manifests in that directory. The example uses a published image
digest and a ClusterIP service. It has no ALB, ServiceMonitor, or Argo CD
Application. Remove the example namespace when you finish the exercise.

The EKS demo deployment is managed through the chart under
`helm/devops-capstone-web/`.
