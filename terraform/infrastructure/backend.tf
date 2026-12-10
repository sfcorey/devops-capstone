terraform {
  backend "s3" {
    key          = "infrastructure/terraform.tfstate"
    encrypt      = true
    use_lockfile = true
  }
}
