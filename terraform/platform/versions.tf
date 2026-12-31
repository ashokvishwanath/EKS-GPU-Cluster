terraform {
  required_version = ">= 1.11.0"
  # Backend config (bucket, key, region) is supplied at init time via
  # -backend-config flags so this stack can be deployed to any region.
  backend "s3" {}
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
