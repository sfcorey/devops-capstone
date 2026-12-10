terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

variable "aws_account_id" {
  type = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id)) && var.aws_account_id != "000000000000"
    error_message = "Supply the expected AWS account ID."
  }
}

variable "state_bucket" {
  type = string
}

provider "aws" {
  allowed_account_ids = [var.aws_account_id]
}

data "aws_region" "current" {}
