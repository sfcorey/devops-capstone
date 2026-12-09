locals {
  ingress_controller_role_name   = "${local.name_prefix}-ingress-lbc-role-${data.aws_region.current.region}"
  ingress_controller_policy_name = "${local.name_prefix}-ingress-lbc-policy-${data.aws_region.current.region}"
}

resource "aws_iam_policy" "aws_load_balancer_controller" {
  name   = local.ingress_controller_policy_name
  policy = file("${path.module}/aws-load-balancer-controller-v3.7.1-iam-policy.json")

  tags = {
    Name      = local.ingress_controller_policy_name
    Component = "ingress"
    Purpose   = "lbc-policy"
  }
}

resource "aws_iam_role" "aws_load_balancer_controller" {
  name = local.ingress_controller_role_name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = aws_iam_openid_connect_provider.eks.arn }
      Condition = {
        StringEquals = {
          "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:aud" = "sts.amazonaws.com"
          "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:sub" = "system:serviceaccount:${local.deployment_identity.controller_namespace}:${local.deployment_identity.controller_service_account}"
        }
      }
    }]
  })

  tags = {
    Name      = local.ingress_controller_role_name
    Component = "ingress"
    Purpose   = "lbc-role"
  }
}

resource "aws_iam_role_policy_attachment" "aws_load_balancer_controller" {
  role       = aws_iam_role.aws_load_balancer_controller.name
  policy_arn = aws_iam_policy.aws_load_balancer_controller.arn
}
