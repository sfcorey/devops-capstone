output "vpc_id" {
  description = "ID of the capstone VPC."
  value       = aws_vpc.capstone.id
}

output "public_subnet_ids" {
  description = "Public subnet IDs in availability zone order."
  value       = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  description = "Private subnet IDs in availability zone order."
  value       = aws_subnet.private[*].id
}

output "availability_zones" {
  description = "Availability zones used by the public and private subnets."
  value       = local.availability_zones
}

output "nat_gateway_ids" {
  description = "Public NAT gateway IDs in availability zone order."
  value       = aws_nat_gateway.egress[*].id
}

output "private_route_table_ids" {
  description = "Private route table IDs in availability zone order."
  value       = aws_route_table.private[*].id
}

output "eks_cluster_name" {
  description = "Name of the EKS cluster."
  value       = aws_eks_cluster.capstone.name
}

output "eks_cluster_endpoint" {
  description = "Kubernetes API endpoint of the EKS cluster."
  value       = aws_eks_cluster.capstone.endpoint
}

output "eks_cluster_version" {
  description = "Kubernetes version of the EKS cluster."
  value       = aws_eks_cluster.capstone.version
}

output "eks_node_group_name" {
  description = "Name of the managed EKS worker node group."
  value       = aws_eks_node_group.general.node_group_name
}

output "aws_load_balancer_controller_role_arn" {
  description = "ARN of the IRSA role for the AWS Load Balancer Controller."
  value       = aws_iam_role.aws_load_balancer_controller.arn
}
