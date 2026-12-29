variable "account_id" {
  description = "AWS account this stack may be applied to. Guards against using the wrong profile."
  type        = string
  default     = "787178085143"
}

variable "region" {
  description = "AWS region for the Terraform state bucket."
  type        = string
  default     = "ap-south-1"
}

variable "github_subject_prefix" {
  description = "Immutable OIDC subject prefix, from: gh api repos/OWNER/REPO/actions/oidc/customization/sub"
  type        = string
  default     = "repo:ashokvishwanath@76594635/EKS-GPU-Cluster@1516197672"
}

variable "github_environment" {
  description = "Protected GitHub environment allowed to assume the apply role."
  type        = string
  default     = "production"
}
