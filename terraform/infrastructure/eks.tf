resource "aws_iam_role" "eks_cluster" {
  name = "${local.name_prefix}-eks-control-plane-role-${data.aws_region.current.region}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "eks.amazonaws.com" }
    }]
  })

  tags = {
    Name      = "${local.name_prefix}-eks-control-plane-role-${data.aws_region.current.region}"
    Component = "eks"
    Purpose   = "control-plane-role"
  }
}

resource "aws_iam_role_policy_attachment" "eks_cluster" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "capstone" {
  name                          = local.eks_cluster_name
  version                       = "1.36"
  role_arn                      = aws_iam_role.eks_cluster.arn
  bootstrap_self_managed_addons = false

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  upgrade_policy {
    support_type = "STANDARD"
  }

  vpc_config {
    subnet_ids              = aws_subnet.private[*].id
    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = [var.eks_admin_public_cidr]
  }

  tags = {
    Name      = local.eks_cluster_name
    Component = "eks"
    Purpose   = "cluster"
  }

  depends_on = [aws_iam_role_policy_attachment.eks_cluster]
}

resource "aws_eks_access_entry" "administrator" {
  cluster_name  = aws_eks_cluster.capstone.name
  principal_arn = var.eks_admin_role_arn
  type          = "STANDARD"

  tags = {
    Name      = "${local.name_prefix}-eks-admin-access"
    Component = "eks"
    Purpose   = "admin-access"
  }
}

resource "aws_eks_access_policy_association" "administrator" {
  cluster_name  = aws_eks_access_entry.administrator.cluster_name
  principal_arn = aws_eks_access_entry.administrator.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }
}

resource "aws_iam_role" "eks_worker" {
  name = "${local.name_prefix}-eks-node-role-${data.aws_region.current.region}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })

  tags = {
    Name      = "${local.name_prefix}-eks-node-role-${data.aws_region.current.region}"
    Component = "eks"
    Purpose   = "node-role"
  }
}

resource "aws_iam_role_policy_attachment" "eks_worker" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEC2ContainerRegistryPullOnly",
  ])

  role       = aws_iam_role.eks_worker.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_iam_openid_connect_provider" "eks" {
  url            = aws_eks_cluster.capstone.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]

  tags = {
    Name      = "${local.name_prefix}-eks-oidc-provider"
    Component = "eks"
    Purpose   = "oidc-provider"
  }
}

resource "aws_iam_role" "eks_vpc_cni" {
  name = "${local.name_prefix}-eks-vpc-cni-role-${data.aws_region.current.region}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = aws_iam_openid_connect_provider.eks.arn }
      Condition = {
        StringEquals = {
          "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:aud" = "sts.amazonaws.com"
          "${trimprefix(aws_iam_openid_connect_provider.eks.url, "https://")}:sub" = "system:serviceaccount:kube-system:aws-node"
        }
      }
    }]
  })

  tags = {
    Name      = "${local.name_prefix}-eks-vpc-cni-role-${data.aws_region.current.region}"
    Component = "eks"
    Purpose   = "vpc-cni-role"
  }
}

resource "aws_iam_role_policy_attachment" "eks_vpc_cni" {
  role       = aws_iam_role.eks_vpc_cni.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_eks_addon" "vpc_cni" {
  cluster_name             = aws_eks_cluster.capstone.name
  addon_name               = "vpc-cni"
  service_account_role_arn = aws_iam_role.eks_vpc_cni.arn

  tags = {
    Name      = "${local.name_prefix}-eks-addon-vpc-cni"
    Component = "eks"
    Purpose   = "addon-vpc-cni"
  }

  depends_on = [aws_iam_role_policy_attachment.eks_vpc_cni]
}

resource "aws_launch_template" "general_nodes" {
  name = "${local.name_prefix}-eks-general-launch-template"

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = 20
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  tags = {
    Name      = "${local.name_prefix}-eks-general-launch-template"
    Component = "eks"
    Purpose   = "launch-template"
  }

  tag_specifications {
    resource_type = "instance"
    tags = merge(local.common_tags, {
      Name      = "${local.name_prefix}-eks-general-node"
      Component = "eks"
      Purpose   = "general-node"
    })
  }

  tag_specifications {
    resource_type = "volume"
    tags = merge(local.common_tags, {
      Name      = "${local.name_prefix}-eks-general-root-volume"
      Component = "eks"
      Purpose   = "general-root-volume"
    })
  }
}

resource "aws_eks_node_group" "general" {
  cluster_name    = aws_eks_cluster.capstone.name
  version         = aws_eks_cluster.capstone.version
  node_group_name = "${local.name_prefix}-eks-general-nodes"
  node_role_arn   = aws_iam_role.eks_worker.arn
  subnet_ids      = aws_subnet.private[*].id
  instance_types  = ["t3.medium"]
  capacity_type   = "ON_DEMAND"
  ami_type        = "AL2023_x86_64_STANDARD"

  scaling_config {
    desired_size = 2
    min_size     = 1
    max_size     = 3
  }

  launch_template {
    id      = aws_launch_template.general_nodes.id
    version = aws_launch_template.general_nodes.latest_version
  }

  tags = {
    Name      = "${local.name_prefix}-eks-general-nodes"
    Component = "eks"
    Purpose   = "node-group"
  }

  depends_on = [
    aws_iam_role_policy_attachment.eks_worker,
    aws_eks_addon.vpc_cni,
    aws_route_table_association.private,
    aws_route_table_association.public,
  ]
}

resource "aws_eks_addon" "core" {
  for_each = toset(["coredns", "kube-proxy"])

  cluster_name = aws_eks_cluster.capstone.name
  addon_name   = each.key

  tags = {
    Name      = "${local.name_prefix}-eks-addon-${each.key}"
    Component = "eks"
    Purpose   = "addon-${each.key}"
  }

  depends_on = [aws_eks_node_group.general]
}
