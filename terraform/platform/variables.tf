variable "account_id" {
  description = "AWS account this stack may be applied to."
  type        = string
  default     = "787178085143"
}

variable "region" {
  description = "AWS region for the cluster."
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "EKS cluster name. Also prefixes IAM roles, which CI may only manage under eks-gpu-*."
  type        = string
  default     = "eks-gpu-lab"

  validation {
    condition     = startswith(var.cluster_name, "eks-gpu-")
    error_message = "cluster_name must start with eks-gpu- to match the CI role permissions."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version."
  type        = string
  default     = "1.37"
}

variable "vpc_cidr" {
  description = "VPC CIDR block."
  type        = string
  default     = "10.40.0.0/16"
}

variable "azs" {
  description = "Availability zones. Defaults to the first three AZs in the selected region."
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b", "us-east-1c"]
}

variable "admin_user_name" {
  description = "IAM user granted cluster admin for local kubectl access."
  type        = string
  default     = "Imac-CLI-user"
}
