locals {
  deployment_identity = {
    for match in [for line in compact(split("\n", replace(file("${path.module}/deployment-identity.conf"), "\r", ""))) : regex("^([a-z_]+)=([a-z][a-z0-9]*(-[a-z0-9]+)*)$", line)] :
    match[0] => match[1]
  }
  project          = local.deployment_identity.project
  environment      = local.deployment_identity.environment
  name_prefix      = "${local.project}-${local.environment}"
  vpc_name         = "${local.name_prefix}-${local.deployment_identity.aws_vpc_suffix}"
  eks_cluster_name = "${local.name_prefix}-${local.deployment_identity.aws_cluster_suffix}"
  common_tags = {
    Project     = local.project
    Environment = local.environment
    ManagedBy   = "terraform"
    Lifecycle   = "disposable"
  }
}

data "aws_region" "current" {}
