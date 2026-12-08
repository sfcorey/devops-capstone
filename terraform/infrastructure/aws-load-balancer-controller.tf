locals {
  aws_load_balancer_controller_name = "${local.eks_name}-eks-aws-load-balancer-controller"
}

resource "aws_iam_policy" "aws_load_balancer_controller" {
  name   = local.aws_load_balancer_controller_name
  policy = file("${path.module}/aws-load-balancer-controller-v3.7.1-iam-policy.json")

  tags = {
    Name = local.aws_load_balancer_controller_name
  }
}

resource "aws_iam_role" "aws_load_balancer_controller" {
  name = local.aws_load_balancer_controller_name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = aws_iam_openid_connect_provider.eks.arn }
      Condition = {
        StringEquals = {
          "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:aud" = "sts.amazonaws.com"
          "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:sub" = "system:serviceaccount:kube-system:aws-load-balancer-controller"
        }
      }
    }]
  })

  tags = {
    Name = local.aws_load_balancer_controller_name
  }
}

resource "aws_iam_role_policy_attachment" "aws_load_balancer_controller" {
  role       = aws_iam_role.aws_load_balancer_controller.name
  policy_arn = aws_iam_policy.aws_load_balancer_controller.arn
}
