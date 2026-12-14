
terraform {
  backend "s3" {
    bucket       = "aiops-closed-loop-013228785520-use1-tfstate"
    key          = "app/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
