locals {
  # Reject CIDRs that overlap private, reserved, or special-use IPv4 space.
  non_public_ipv4_cidrs = [
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
    "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
    "192.88.99.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24",
    "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
  ]
}

variable "aws_account_id" {
  type = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id)) && var.aws_account_id != "000000000000"
    error_message = "Supply the expected AWS account ID."
  }
}

variable "eks_admin_public_cidr" {
  description = "Administrator's public IPv4 CIDR for the EKS API endpoint, typically a single IP with a /32 prefix."
  type        = string
  nullable    = false

  validation {
    condition = can(cidrnetmask(var.eks_admin_public_cidr)) && try(alltrue([
      for reserved in local.non_public_ipv4_cidrs : (
        # Neither CIDR's network address can lie inside the other CIDR.
        cidrhost("${cidrhost(var.eks_admin_public_cidr, 0)}/${split("/", reserved)[1]}", 0) != cidrhost(reserved, 0) &&
        cidrhost("${cidrhost(reserved, 0)}/${split("/", var.eks_admin_public_cidr)[1]}", 0) != cidrhost(var.eks_admin_public_cidr, 0)
      )
    ]), false)
    error_message = "Supply the administrator's public IPv4 CIDR. It must not overlap private or reserved address space."
  }
}

variable "eks_admin_role_arn" {
  description = "Permanent IAM role ARN for the existing IAM Identity Center administrator permission set, including the role path."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:role/aws-reserved/sso[.]amazonaws[.]com/([a-z0-9-]+/)?AWSReservedSSO_[A-Za-z0-9_+=,.@-]+_[0-9a-fA-F]{16}$", var.eks_admin_role_arn))
    error_message = "Supply the full IAM Identity Center administrator role ARN, including its aws-reserved/sso.amazonaws.com path."
  }
}
