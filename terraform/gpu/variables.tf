variable "account_id" {
  description = "AWS account this stack may be applied to."
  type        = string
  default     = "787178085143"
}

variable "region" {
  description = "AWS region of the cluster."
  type        = string
  default     = "ap-south-1"
}

variable "cluster_name" {
  description = "Name of the EKS cluster created by the platform stack."
  type        = string
  default     = "eks-gpu-lab"
}

variable "gpu_instance_types" {
  description = "Instance types the GPU node pool may launch."
  type        = list(string)
  default     = ["g4dn.xlarge", "g4dn.2xlarge", "g5.xlarge"]
}

variable "max_gpus" {
  description = "Hard cap on GPUs, enforced by both the node pool and the namespace quota."
  type        = number
  default     = 1
}
