locals {
  cluster_admins = {
    ci_apply = "arn:aws:iam::${var.account_id}:role/gha-eks-gpu-apply"
    local    = "arn:aws:iam::${var.account_id}:user/${var.admin_user_name}"
  }

  access_policy_prefix = "arn:aws:eks::aws:cluster-access-policy"
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.cluster_name
  cidr = var.vpc_cidr

  azs             = var.azs
  private_subnets = [for i, _ in var.azs : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnets  = [for i, _ in var.azs : cidrsubnet(var.vpc_cidr, 8, i + 48)]

  # One NAT gateway keeps cost down; losing its AZ cuts outbound access.
  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.31.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Public so GitHub-hosted runners can reach it; IAM still gates every request.
  endpoint_public_access  = true
  endpoint_private_access = true

  # Only general-purpose: the GPU pool is defined in the gpu stack.
  compute_config = {
    enabled    = true
    node_pools = ["general-purpose"]
  }

  # EKS already envelope-encrypts Kubernetes data with an AWS-owned key.
  # Skipping the customer key, IRSA and custom tag policy avoids extra cost and
  # keeps the CI role from needing iam:CreatePolicy.
  create_kms_key               = false
  encryption_config            = null
  enable_irsa                  = false
  enable_auto_mode_custom_tags = false

  iam_role_name                 = "${var.cluster_name}-cluster"
  iam_role_use_name_prefix      = false
  node_iam_role_name            = "${var.cluster_name}-node"
  node_iam_role_use_name_prefix = false

  enabled_log_types                      = ["audit", "authenticator"]
  cloudwatch_log_group_retention_in_days = 7

  # Explicit entries, so access does not depend on who created the cluster.
  enable_cluster_creator_admin_permissions = false
  access_entries = merge(
    {
      for name, arn in local.cluster_admins : name => {
        principal_arn = arn
        policy_associations = {
          admin = {
            policy_arn   = "${local.access_policy_prefix}/AmazonEKSClusterAdminPolicy"
            access_scope = { type = "cluster" }
          }
        }
      }
    },
    {
      ci_plan = {
        principal_arn = "arn:aws:iam::${var.account_id}:role/gha-eks-gpu-plan"
        policy_associations = {
          view = {
            policy_arn   = "${local.access_policy_prefix}/AmazonEKSAdminViewPolicy"
            access_scope = { type = "cluster" }
          }
        }
      }
    }
  )
}
