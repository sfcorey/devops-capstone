output "vpc_id" {
  description = "ID of the capstone VPC."
  value       = aws_vpc.main.id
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
  value       = aws_nat_gateway.public[*].id
}

output "private_route_table_ids" {
  description = "Private route table IDs in availability zone order."
  value       = aws_route_table.private[*].id
}
