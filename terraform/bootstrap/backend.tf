terraform {
  backend "s3" {
    bucket       = "eks-gpu-tfstate-787178085143-ap-south-1"
    key          = "bootstrap/terraform.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true
  }
}
