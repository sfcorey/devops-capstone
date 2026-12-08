terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region  = "us-east-1"
  profile = "capstone"

  default_tags {
    tags = {
      Project = local.project
    }
  }
}
