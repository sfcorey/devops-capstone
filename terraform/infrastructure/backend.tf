terraform {
  backend "s3" {
    bucket       = "devops-capstone-terraform-state-023266517049"
    key          = "infrastructure/terraform.tfstate"
    region       = "us-east-1"
    profile      = "capstone"
    encrypt      = true
    use_lockfile = true
  }
}
