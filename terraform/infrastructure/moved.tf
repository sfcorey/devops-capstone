moved {
  from = aws_vpc.main
  to   = aws_vpc.capstone
}

moved {
  from = aws_internet_gateway.main
  to   = aws_internet_gateway.capstone
}

moved {
  from = aws_nat_gateway.public
  to   = aws_nat_gateway.egress
}

moved {
  from = aws_eks_cluster.main
  to   = aws_eks_cluster.capstone
}

moved {
  from = aws_launch_template.eks_worker
  to   = aws_launch_template.general_nodes
}

moved {
  from = aws_eks_node_group.worker
  to   = aws_eks_node_group.general
}

moved {
  from = aws_eks_addon.worker
  to   = aws_eks_addon.core
}
