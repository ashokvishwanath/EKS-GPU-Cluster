terraform {
  required_version = ">= 1.11.0"

  backend "s3" {
    bucket       = "eks-gpu-tfstate-787178085143-ap-south-1"
    key          = "platform/terraform.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project   = "eks-gpu-cluster"
      Stack     = "platform"
      ManagedBy = "terraform"
    }
  }
}
