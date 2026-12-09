data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  availability_zones = slice(sort(data.aws_availability_zones.available.names), 0, 2)
  public_cidrs       = ["10.0.1.0/24", "10.0.2.0/24"]
  private_cidrs      = ["10.0.101.0/24", "10.0.102.0/24"]
}

resource "aws_vpc" "capstone" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name      = local.vpc_name
    Component = "network"
    Purpose   = "vpc"
  }
}

resource "aws_subnet" "public" {
  count = length(local.public_cidrs)

  vpc_id                  = aws_vpc.capstone.id
  cidr_block              = local.public_cidrs[count.index]
  availability_zone       = local.availability_zones[count.index]
  map_public_ip_on_launch = false

  tags = {
    Name                     = "${local.name_prefix}-network-public-subnet-${local.availability_zones[count.index]}"
    Component                = "network"
    Purpose                  = "public-subnet"
    AvailabilityZone         = local.availability_zones[count.index]
    "kubernetes.io/role/elb" = "1"
  }
}

resource "aws_subnet" "private" {
  count = length(local.private_cidrs)

  vpc_id                  = aws_vpc.capstone.id
  cidr_block              = local.private_cidrs[count.index]
  availability_zone       = local.availability_zones[count.index]
  map_public_ip_on_launch = false

  tags = {
    Name                              = "${local.name_prefix}-network-private-subnet-${local.availability_zones[count.index]}"
    Component                         = "network"
    Purpose                           = "private-subnet"
    AvailabilityZone                  = local.availability_zones[count.index]
    "kubernetes.io/role/internal-elb" = "1"
  }
}

resource "aws_internet_gateway" "capstone" {
  vpc_id = aws_vpc.capstone.id

  tags = {
    Name      = "${local.name_prefix}-network-internet-gateway"
    Component = "network"
    Purpose   = "internet-gateway"
  }
}

resource "aws_eip" "nat" {
  count = length(local.public_cidrs)

  domain = "vpc"

  tags = {
    Name             = "${local.name_prefix}-network-nat-eip-${local.availability_zones[count.index]}"
    Component        = "network"
    Purpose          = "nat-eip"
    AvailabilityZone = local.availability_zones[count.index]
  }
}

resource "aws_nat_gateway" "egress" {
  count = length(local.public_cidrs)

  allocation_id     = aws_eip.nat[count.index].id
  connectivity_type = "public"
  subnet_id         = aws_subnet.public[count.index].id

  tags = {
    Name             = "${local.name_prefix}-network-nat-gateway-${local.availability_zones[count.index]}"
    Component        = "network"
    Purpose          = "nat-gateway"
    AvailabilityZone = local.availability_zones[count.index]
  }

  depends_on = [aws_internet_gateway.capstone]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.capstone.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.capstone.id
  }

  tags = {
    Name      = "${local.name_prefix}-network-public-route-table"
    Component = "network"
    Purpose   = "public-route-table"
  }
}

moved {
  from = aws_route_table.private
  to   = aws_route_table.private[0]
}

resource "aws_route_table" "private" {
  count = length(local.private_cidrs)

  vpc_id = aws_vpc.capstone.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.egress[count.index].id
  }

  tags = {
    Name             = "${local.name_prefix}-network-private-route-table-${local.availability_zones[count.index]}"
    Component        = "network"
    Purpose          = "private-route-table"
    AvailabilityZone = local.availability_zones[count.index]
  }
}

resource "aws_route_table_association" "public" {
  count = length(local.public_cidrs)

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  count = length(local.private_cidrs)

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}
