# Step-by-Step Implementation Guide

This guide walks you from an empty laptop to a running EKS GPU cluster that serves
an LLM (llama3.1:8b through Ollama), driven entirely by GitHub Actions. Follow
it alongside the video, pausing at each step and running every command yourself.

Placeholders you will replace are written in ALL_CAPS:

| Placeholder | Meaning |
|---|---|
| `YOUR_ACCOUNT_ID` | Your 12-digit AWS account ID |
| `YOUR_GITHUB_USER` | Your GitHub username |
| `YOUR_USER_ID` | Numeric GitHub user (owner) ID |
| `YOUR_REPO_ID` | Numeric GitHub repository ID |
| `YOUR_IAM_USER_NAME` | Name of your admin IAM user |
| `YOUR_PUBLIC_IP` | Your current public IPv4 address |

## Prerequisites

Install the required tools with Homebrew. Every command below assumes macOS.

```bash
brew install awscli
brew install terraform
brew install gh
brew install kubectl
brew install git
brew install jq
```

Verify versions. Terraform must be 1.11.0 or newer:

```bash
aws --version
terraform version
gh --version
kubectl version --client
git --version
jq --version
```

You also need:

- An AWS account with billing enabled and an IAM user with administrative access
  (an access key and secret for that user). You will use these credentials once,
  locally, to bootstrap the pipeline; after that, GitHub Actions uses OIDC and
  no AWS keys are stored anywhere.
- A GitHub account (the repository can live in your personal account; no GitHub
  organization is required).

## Step 1 — Configure AWS CLI

Configure a profile with the access key of your admin IAM user:

```bash
aws configure
```

Answer the prompts with your own values. Example session:

```
AWS Access Key ID [None]: YOUR_AWS_ACCESS_KEY_ID
AWS Secret Access Key [None]: YOUR_AWS_SECRET_ACCESS_KEY
Default region name [None]: us-east-1
Default output format [None]: json
```

Verify the credentials work and record your account ID:

```bash
aws sts get-caller-identity
```

Expected output shape:

```json
{
    "UserId": "AIDAXXXXXXXXXXXXXXXX",
    "Account": "123456789012",
    "Arn": "arn:aws:iam::123456789012:user/YOUR_IAM_USER_NAME"
}
```

Save the account ID in a shell variable; you will paste it into several files:

```bash
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "$AWS_ACCOUNT_ID"
```

## Step 2 — Create GitHub Repository

Authenticate the GitHub CLI. Choose HTTPS and login through the browser:

```bash
gh auth login
```

Verify:

```bash
gh auth status
```

Create a private repository and clone it:

```bash
gh repo create EKS-GPU-Cluster --private --clone
cd EKS-GPU-Cluster
```

## Step 3 — Set Up Production Environment in GitHub

Every deploy, model-server run and destroy in this project runs as a GitHub
Actions job bound to a protected environment named `production`. The production
environment is a named container for deployment secrets and protection rules.
Binding a job to it makes the workflow *pause* until a required reviewer
approves the run. That approval is the only gate standing between a GitHub click
and real AWS spend, so it is what stops an accidental or malicious run from
applying infrastructure.

Create it in the browser:

1. Open the repository on GitHub.
2. Go to **Settings -> Environments -> New environment**.
3. Name it exactly `production` and click **Configure environment**.
4. Under **Required reviewers**, click **Add reviewer**, and add yourself.
5. Under **Deployment branches and tags**, select **Selected branches and tags**,
   add a branch rule for `main`, and set the rollout to **All branches and tags**
   within that selection so only runs from `main` are allowed.

Leave the environment's variables and secrets empty; this project uses repository
*variables* for role ARNs, which are not secret.

## Step 4 — Create Repository Structure

Create the directory tree:

```bash
mkdir -p terraform/bootstrap terraform/platform terraform/gpu
mkdir -p k8s/ollama k8s/vllm
mkdir -p scripts docs
mkdir -p .github/workflows
```

Create `.gitignore` in the repository root with this content:

```gitignore
# Terraform (.terraform.lock.hcl is intentionally committed)
**/.terraform/*
*.tfstate
*.tfstate.*
*.tfplan
tfplan
crash.log
crash.*.log
*.tfvars
*.tfvars.json
!*.tfvars.example
override.tf
override.tf.json
*_override.tf
*_override.tf.json
.terraformrc
terraform.rc
# Credentials and secrets
.env
.env.*
!.env.example
*.pem
*.key
.aws/
kubeconfig
kubeconfig.*
*.kubeconfig
# OS and editor
.DS_Store
.idea/
.vscode/
*.swp
*.log
```

Also create `.trivyignore` in the repository root (the CI security scan reads
it; see Step 11):

```
# Accepted for a short-lived learning cluster. Review before production use.
# State bucket uses SSE-S3 rather than a paid customer-managed KMS key.
AWS-0132
# EKS already encrypts Kubernetes data with an AWS-owned key.
AWS-0039
# GitHub-hosted runners need the public endpoint; IAM gates every request.
AWS-0040
AWS-0041
# Nodes need outbound access for container images and models.
AWS-0104
# Ollama and vLLM write caches to the container file system.
KSV-0014
```

## Step 5 — Bootstrap Stack (One-Time Local Setup)

The bootstrap stack runs once, from your laptop, with your admin credentials.
It creates everything the pipeline itself needs: the S3 bucket that holds
Terraform state for all later stacks, and the two IAM roles GitHub Actions will
assume through OIDC. After this step you never apply Terraform locally again;
CI does it, under roles far narrower than your admin user.

Because the state bucket does not exist yet, this stack cannot store its state
in that bucket. It starts with local state, and you migrate it into the bucket
immediately after the first apply.

Create `terraform/bootstrap/versions.tf`:

```hcl
terraform {
  required_version = ">= 1.11.0"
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
      Stack     = "bootstrap"
      ManagedBy = "terraform"
    }
  }
}
```

Create `terraform/bootstrap/variables.tf`. Replace every placeholder:

```hcl
variable "account_id" {
  description = "AWS account this stack may be applied to. Guards against using the wrong profile."
  type        = string
  default     = "YOUR_ACCOUNT_ID"
}
variable "region" {
  description = "AWS region for the Terraform state bucket."
  type        = string
  default     = "ap-south-1"
}
variable "github_subject_prefix" {
  description = "Immutable OIDC subject prefix, from: gh api repos/OWNER/REPO/actions/oidc/customization/sub"
  type        = string
  default     = "repo:YOUR_GITHUB_USER@YOUR_USER_ID/EKS-GPU-Cluster@YOUR_REPO_ID"
}
variable "github_environment" {
  description = "Protected GitHub environment allowed to assume the apply role."
  type        = string
  default     = "production"
}
```

Find the two numeric IDs for the subject prefix:

```bash
gh api user --jq '.id'
gh api repos/YOUR_GITHUB_USER/EKS-GPU-Cluster --jq '.id'
```

The first command prints `YOUR_USER_ID`; the second prints `YOUR_REPO_ID`. If
your repository has not enabled custom subject claim formats, the subject may
instead use the default form; confirm the exact prefix your workflows emit with:

```bash
gh api repos/YOUR_GITHUB_USER/EKS-GPU-Cluster/actions/oidc/customization/sub
```

The trust policy below appends `:pull_request`, `:ref:refs/heads/main` or
`:environment:production` to this prefix, so the prefix must match the emitted
subject exactly or the role assumption will fail.

Create `terraform/bootstrap/state.tf`:

```hcl
resource "aws_s3_bucket" "state" {
  bucket = "eks-gpu-tfstate-${var.account_id}-${var.region}"
  lifecycle {
    prevent_destroy = true
  }
}
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}
resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}
resource "aws_s3_bucket_public_access_block" "state" {
  bucket                = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
  depends_on = [aws_s3_bucket_versioning.state]
}
data "aws_iam_policy_document" "state_tls_only" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}
resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = data.aws_iam_policy_document.state_tls_only.json
  depends_on = [aws_s3_bucket_public_access_block.state]
}
```

Create `terraform/bootstrap/github_oidc.tf`:

```hcl
locals {
  # Platform role names must start with this prefix. The CI roles deliberately
  # do not, so the apply role cannot modify itself or the plan role.
  platform_role_arn = "arn:aws:iam::${var.account_id}:role/eks-gpu-*"
  github_subjects = {
    plan = [
      "${var.github_subject_prefix}:pull_request",
      "${var.github_subject_prefix}:ref:refs/heads/main",
    ]
    apply = ["${var.github_subject_prefix}:environment:${var.github_environment}"]
  }
}
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}
data "aws_iam_policy_document" "github_trust" {
  for_each = local.github_subjects
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = each.value
    }
  }
}
resource "aws_iam_role" "github" {
  for_each             = local.github_subjects
  name                 = "gha-eks-gpu-${each.key}"
  description          = "GitHub Actions Terraform ${each.key} role"
  assume_role_policy   = data.aws_iam_policy_document.github_trust[each.key].json
  max_session_duration = 7200
}
# Plan: read-only. Plans run with -lock=false, so no state writes are needed.
resource "aws_iam_role_policy_attachment" "plan_read_only" {
  role       = aws_iam_role.github["plan"].name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}
# Apply: PowerUserAccess excludes IAM administration; the policy below adds back
# only what the EKS platform needs.
resource "aws_iam_role_policy_attachment" "apply_power_user" {
  role       = aws_iam_role.github["apply"].name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}
data "aws_iam_policy_document" "apply_iam" {
  statement {
    sid       = "ReadIam"
    actions   = ["iam:Get*", "iam:List*"]
    resources = ["*"]
  }
  statement {
    sid = "ManagePlatformRoles"
    actions = [
      "iam:CreateRole",
      "iam:DeleteRole",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:UpdateAssumeRolePolicy",
      "iam:UpdateRole",
      "iam:UpdateRoleDescription",
    ]
    resources = [local.platform_role_arn]
  }
  statement {
    sid       = "AttachOnlyEksPolicies"
    actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
    resources = [local.platform_role_arn]
    condition {
      test     = "ArnLike"
      variable = "iam:PolicyARN"
      values = [
        "arn:aws:iam::aws:policy/AmazonEKS*",
        "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly",
      ]
    }
  }
  statement {
    sid       = "PassPlatformRolesToEks"
    actions   = ["iam:PassRole"]
    resources = [local.platform_role_arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["eks.amazonaws.com", "ec2.amazonaws.com"]
    }
  }
}
resource "aws_iam_role_policy" "apply_iam" {
  name   = "platform-iam"
  role   = aws_iam_role.github["apply"].id
  policy = data.aws_iam_policy_document.apply_iam.json
}
```

Read this file once before applying. Three design decisions matter:

- The plan role gets `ReadOnlyAccess` and can never change anything, including
  state, because plans run unlocked.
- The apply role gets `PowerUserAccess`, which cannot administer IAM at all, so
  it cannot escalate itself or touch unrelated roles.
- The inline policy adds back exactly the IAM actions EKS needs, scoped to role
  names starting with `eks-gpu-`. The apply role can therefore create the
  cluster and node roles the platform stack defines, and pass them only to
  `eks.amazonaws.com` and `ec2.amazonaws.com`. It can attach only AWS-managed
  `AmazonEKS*` policies and the ECR pull policy.

Create `terraform/bootstrap/outputs.tf`:

```hcl
output "state_bucket" {
  description = "S3 bucket holding Terraform state for every stack."
  value       = aws_s3_bucket.state.id
}
output "plan_role_arn" {
  description = "Read-only role assumed by pull request plans and drift checks."
  value       = aws_iam_role.github["plan"].arn
}
output "apply_role_arn" {
  description = "Role assumed by deployments from the protected GitHub environment."
  value       = aws_iam_role.github["apply"].arn
}
```

Optionally add `terraform/bootstrap/budget.tf`, which lives in the bootstrap
stack so the alert survives cluster teardown. It stays disabled until you pass
an email; nothing is committed:

```hcl
# Lives in bootstrap so the alert survives cluster teardown.
variable "alert_email" {
  description = "Budget alert recipient. Pass with TF_VAR_alert_email; do not commit it. Null disables the budget."
  type        = string
  default     = null
}
variable "monthly_budget_usd" {
  description = "Account-wide monthly budget in USD."
  type        = number
  default     = 50
}
resource "aws_budgets_budget" "monthly" {
  count = var.alert_email == null ? 0 : 1

  name         = "eks-gpu-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"
  dynamic "notification" {
    for_each = {
      ACTUAL     = 50
      FORECASTED = 100
    }
    content {
      comparison_operator        = "GREATER_THAN"
      notification_type          = notification.key
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = [var.alert_email]
    }
  }
}
```

Apply the bootstrap stack:

```bash
cd terraform/bootstrap
terraform init
terraform apply
```

Type `yes` when prompted. Then put the state into the bucket it just created.
Create `terraform/bootstrap/backend.tf`:

```hcl
terraform {
  backend "s3" {
    bucket       = "eks-gpu-tfstate-YOUR_ACCOUNT_ID-ap-south-1"
    key          = "bootstrap/terraform.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true
  }
}
```

Migrate the local state into the remote backend:

```bash
terraform init -migrate-state
```

Answer `yes` to copying the state. Confirm and return to the repository root:

```bash
terraform state list
cd ../..
```

## Step 6 — Set GitHub Repository Variables

Give the workflows the role ARNs they will assume. Set repository variables
(not secrets; they are not sensitive):

```bash
gh variable set AWS_PLAN_ROLE_ARN --body "$(terraform output -raw plan_role_arn)"
gh variable set AWS_APPLY_ROLE_ARN --body "$(terraform output -raw apply_role_arn)"
```

If you already left the bootstrap directory, run them through `terraform
-chdir`:

```bash
gh variable set AWS_PLAN_ROLE_ARN --body "$(terraform -chdir=terraform/bootstrap output -raw plan_role_arn)"
gh variable set AWS_APPLY_ROLE_ARN --body "$(terraform -chdir=terraform/bootstrap output -raw apply_role_arn)"
```

Verify:

```bash
gh variable list
```

Expected output shape:

```
AWS_APPLY_ROLE_ARN    arn:aws:iam::YOUR_ACCOUNT_ID:role/gha-eks-gpu-apply
AWS_PLAN_ROLE_ARN     arn:aws:iam::YOUR_ACCOUNT_ID:role/gha-eks-gpu-plan
```

## Step 7 — Platform Stack

The platform stack creates the VPC and the EKS cluster. Unlike bootstrap, its
backend block is empty; every `terraform init` passes bucket, key and region
through `-backend-config` flags. That is what lets one stack deploy into any
region without editing code, and it is why every CI command in this guide
carries five backend flags.

Create `terraform/platform/versions.tf`:

```hcl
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
```

Create `terraform/platform/variables.tf`. Replace `YOUR_ACCOUNT_ID` and
`YOUR_IAM_USER_NAME` (the IAM user from Step 1; this user gets cluster admin so
your local `kubectl` works):

```hcl
variable "account_id" {
  description = "AWS account this stack may be applied to."
  type        = string
  default     = "YOUR_ACCOUNT_ID"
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
  default     = "YOUR_IAM_USER_NAME"
}
```

The cluster name validation is not cosmetic: the bootstrap apply role may only
create and pass IAM roles named `eks-gpu-*`, so a cluster name outside that
prefix would fail during apply with an IAM permission error.

Create `terraform/platform/main.tf`:

```hcl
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
```

Notes on what this does:

- `compute_config.enabled = true` switches the cluster to EKS Auto Mode, so
  AWS manages core add-ons and the default `general-purpose` node pool. The GPU
  pool is deliberately left to the gpu stack.
- `single_nat_gateway = true` is the biggest cost saving in the VPC; one NAT
  gateway serves all private subnets.
- Access entries name the CI apply role as cluster admin, the CI plan role as
  view-only, and your IAM user as admin, so cluster access never depends on
  which principal happened to create the cluster.

Create `terraform/platform/outputs.tf`:

```hcl
output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}
output "cluster_endpoint" {
  description = "EKS API server endpoint."
  value       = module.eks.cluster_endpoint
}
output "vpc_id" {
  description = "VPC id hosting the cluster."
  value       = module.vpc.vpc_id
}
output "configure_kubectl" {
  description = "Command that configures local kubectl access."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}
```

Generate the lock file and download modules without touching a backend (the
real backend flags arrive later, in CI):

```bash
cd terraform/platform
terraform init -backend=false
cd ../..
```

## Step 8 — GPU Stack

The gpu stack owns everything that only makes sense once a cluster exists: the
Karpenter GPU node pool, the `llm` namespace, and a quota that hard-caps GPU
usage. It talks to the Kubernetes API through a provider configured to fetch
tokens with `aws eks get-token`, so it runs fine on GitHub-hosted runners.

Create `terraform/gpu/versions.tf`:

```hcl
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
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.38, < 4.0"
    }
  }
}
provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id]
}
data "aws_eks_cluster" "this" {
  name = var.cluster_name
}
provider "kubernetes" {
  host                   = data.aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
  # Fetches a fresh token per run, so nothing sensitive is stored in state.
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--region", var.region, "--cluster-name", var.cluster_name, "--output", "json"]
  }
}
```

Create `terraform/gpu/variables.tf`. Replace `YOUR_ACCOUNT_ID`:

```hcl
variable "account_id" {
  description = "AWS account this stack may be applied to."
  type        = string
  default     = "YOUR_ACCOUNT_ID"
}
variable "region" {
  description = "AWS region of the cluster."
  type        = string
  default     = "us-east-1"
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
```

Create `terraform/gpu/main.tf`:

```hcl
resource "kubernetes_manifest" "gpu_node_pool" {
  manifest = {
    apiVersion = "karpenter.sh/v1"
    kind       = "NodePool"
    metadata = {
      name = "gpu"
    }
    spec = {
      template = {
        metadata = {
          labels = { workload = "gpu" }
        }
        spec = {
          nodeClassRef = {
            group = "eks.amazonaws.com"
            kind  = "NodeClass"
            name  = "default"
          }
          requirements = [
            {
              key      = "node.kubernetes.io/instance-type"
              operator = "In"
              values   = var.gpu_instance_types
            },
            {
              key      = "karpenter.sh/capacity-type"
              operator = "In"
              # Spot is tried first (cheaper); on-demand is the fallback.
              values = ["spot", "on-demand"]
            },
            {
              key      = "kubernetes.io/arch"
              operator = "In"
              values   = ["amd64"]
            },
            # Declares the workload label as a known requirement so Karpenter
            # can match pods that use nodeSelector: workload: gpu.
            {
              key      = "workload"
              operator = "In"
              values   = ["gpu"]
            },
          ]
          # Keeps non-GPU pods from holding an expensive node open.
          taints = [{
            key    = "nvidia.com/gpu"
            value  = "true"
            effect = "NoSchedule"
          }]
          expireAfter            = "168h"
          terminationGracePeriod = "5m"
        }
      }
      # Removes the GPU node about five minutes after its last pod exits.
      disruption = {
        consolidationPolicy = "WhenEmpty"
        consolidateAfter    = "5m"
        budgets             = [{ nodes = "1" }]
      }
      limits = {
        "nvidia.com/gpu" = tostring(var.max_gpus)
      }
    }
  }
}
resource "kubernetes_namespace_v1" "llm" {
  metadata {
    name = "llm"
    labels = {
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/warn"    = "baseline"
    }
  }
}
resource "kubernetes_resource_quota_v1" "gpu" {
  metadata {
    name      = "gpu"
    namespace = kubernetes_namespace_v1.llm.metadata[0].name
  }
  spec {
    hard = {
      "requests.nvidia.com/gpu" = tostring(var.max_gpus)
      "services.loadbalancers"  = "1"
    }
  }
}
```

How the cost controls work together: the node pool limits itself to
`max_gpus`, the namespace quota independently caps GPU requests and load
balancers, the `nvidia.com/gpu` taint keeps ordinary pods off GPU nodes, and
`consolidateAfter = "5m"` makes Karpenter delete the GPU node roughly five
minutes after the last model pod exits. Zero running pods means zero GPU nodes
and zero GPU charges.

Generate the lock file:

```bash
cd terraform/gpu
terraform init -backend=false
cd ../..
```

## Step 9 — Kubernetes Manifests

Create `k8s/ollama/ollama.yaml`. Replace `YOUR_PUBLIC_IP` in
`loadBalancerSourceRanges` with your own current public IPv4 address, which you
can get with:

```bash
curl https://checkip.amazonaws.com
```

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ollama
  namespace: llm
  labels:
    app: ollama
spec:
  replicas: 1
  # The single GPU cannot be shared by old and new pods during a rollout.
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: ollama
  template:
    metadata:
      labels:
        app: ollama
    spec:
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      nodeSelector:
        workload: gpu
      tolerations:
        - key: nvidia.com/gpu
          operator: Exists
          effect: NoSchedule
      initContainers:
        - name: pull-model
          image: ollama/ollama:0.40.26
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: [ALL]
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -e
              ollama serve &
              until ollama list >/dev/null 2>&1; do sleep 1; done
              ollama pull llama3.1:8b
          resources:
            requests: { cpu: 500m, memory: 1Gi }
            limits: { memory: 4Gi }
          volumeMounts:
            - { name: models, mountPath: /root/.ollama }
      containers:
        - name: ollama
          image: ollama/ollama:0.40.26
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: [ALL]
          ports:
            - { name: http, containerPort: 11434 }
          resources:
            requests: { cpu: "1", memory: 4Gi, nvidia.com/gpu: "1" }
            limits: { memory: 8Gi, nvidia.com/gpu: "1" }
          readinessProbe:
            httpGet: { path: /api/tags, port: http }
            periodSeconds: 5
          livenessProbe:
            httpGet: { path: /, port: http }
            initialDelaySeconds: 30
            periodSeconds: 20
          volumeMounts:
            - { name: models, mountPath: /root/.ollama }
      volumes:
        - name: models
          emptyDir:
            sizeLimit: 10Gi
---
apiVersion: v1
kind: Service
metadata:
  name: ollama
  namespace: llm
spec:
  selector:
    app: ollama
  ports:
    - { name: http, port: 11434, targetPort: http }
---
# Public NLB — restricted to your IP only.
# Update the load-balancer-source-ranges annotation if your IP changes.
apiVersion: v1
kind: Service
metadata:
  name: ollama-public
  namespace: llm
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-type: "external"
    service.beta.kubernetes.io/aws-load-balancer-scheme: "internet-facing"
    service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: "ip"
spec:
  type: LoadBalancer
  selector:
    app: ollama
  ports:
    - { name: http, port: 11434, targetPort: http, protocol: TCP }
  loadBalancerSourceRanges:
    - "YOUR_PUBLIC_IP/32"
```

What each interesting field does:

- `strategy: Recreate` kills the old pod before creating the new one, because
  one GPU cannot be shared by two pods requesting it.
- `nodeSelector: workload: gpu` plus the `nvidia.com/gpu` toleration schedule
  the pod onto the tainted GPU node Karpenter creates for it.
- The init container runs `ollama serve` in the background, waits for it to be
  ready, then pulls `llama3.1:8b` into the shared `models` volume so the main
  container starts with the model already present.
- Both containers drop all Linux capabilities and run under the runtime default
  seccomp profile; the pod does not mount a service account token.
- `loadBalancerSourceRanges` makes the network load balancer reachable only
  from your IP. When your IP changes, update this file, commit, and rerun the
  model server workflow.

Create `k8s/vllm/vllm.yaml` for the alternative server (used by the same
workflow):

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: vllm
  namespace: llm
  labels:
    app: vllm
spec:
  replicas: 1
  # The single GPU cannot be shared by old and new pods during a rollout.
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: vllm
  template:
    metadata:
      labels:
        app: vllm
    spec:
      automountServiceAccountToken: false
      # Otherwise Kubernetes injects VLLM_PORT, which vLLM reads as its own setting.
      enableServiceLinks: false
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      nodeSelector:
        workload: gpu
      tolerations:
        - key: nvidia.com/gpu
          operator: Exists
          effect: NoSchedule
      containers:
        - name: vllm
          image: vllm/vllm-openai:v0.36.0
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: [ALL]
          args:
            - --model=TinyLlama/TinyLlama-1.1B-Chat-v1.0
            - --served-model-name=tinyllama
            # The T4 has no native bfloat16 support.
            - --dtype=float16
            - --max-model-len=2048
            - --gpu-memory-utilization=0.85
          env:
            - { name: HF_HOME, value: /models }
          ports:
            - { name: http, containerPort: 8000 }
          resources:
            requests: { cpu: "2", memory: 8Gi, nvidia.com/gpu: "1" }
            limits: { memory: 12Gi, nvidia.com/gpu: "1" }
          # Allows up to 15 minutes for the model download and engine startup.
          startupProbe:
            httpGet: { path: /health, port: http }
            periodSeconds: 10
            failureThreshold: 90
          readinessProbe:
            httpGet: { path: /health, port: http }
            periodSeconds: 5
          livenessProbe:
            httpGet: { path: /health, port: http }
            periodSeconds: 20
          volumeMounts:
            - { name: models, mountPath: /models }
            - { name: shm, mountPath: /dev/shm }
      volumes:
        - name: models
          emptyDir:
            sizeLimit: 20Gi
        - name: shm
          emptyDir:
            medium: Memory
            sizeLimit: 2Gi
---
apiVersion: v1
kind: Service
metadata:
  name: vllm
spec:
  selector:
    app: vllm
  ports:
    - { name: http, port: 8000, targetPort: http }
```

## Step 10 — Scripts

Create `scripts/plan-summary.sh`. Replace `YOUR_ACCOUNT_ID` in the
`state_bucket` line:

```bash
#!/usr/bin/env bash
# Plans a stack and prints only resource actions, because CI logs are public.
# Usage: scripts/plan-summary.sh <platform|gpu> [region] [--fail-on-changes]
set -euo pipefail
stack=${1:?usage: plan-summary.sh <platform|gpu> [region] [--fail-on-changes]}
# Second arg is region if it doesn't start with --, otherwise default.
if [[ ${2:-} != --* && -n ${2:-} ]]; then
  region=$2
  mode=${3:-}
else
  region=${AWS_DEFAULT_REGION:-us-east-1}
  mode=${2:-}
fi
cluster=eks-gpu-lab
state_bucket="eks-gpu-tfstate-YOUR_ACCOUNT_ID-ap-south-1"
dir="$(cd "$(dirname "$0")/.." && pwd)/terraform/$stack"
# The GPU stack talks to the Kubernetes API, so it can't plan without a cluster.
if [[ $stack == gpu ]]; then
  if ! out=$(aws eks describe-cluster --name "$cluster" --region "$region" 2>&1); then
    if grep -q ResourceNotFoundException <<<"$out"; then
      echo "Cluster $cluster does not exist yet in $region; skipping the GPU plan."
      exit 0
    fi
    echo "$out" >&2
    exit 1
  fi
fi
log=$(mktemp)
trap 'rm -f "$log"' EXIT
terraform -chdir="$dir" init -input=false -lockfile=readonly \
  -backend-config="bucket=$state_bucket" \
  -backend-config="region=ap-south-1" \
  -backend-config="key=$stack/$region/terraform.tfstate" \
  -backend-config="encrypt=true" \
  -backend-config="use_lockfile=true" \
  >/dev/null
code=0
terraform -chdir="$dir" plan \
  -input=false -lock=false -no-color -detailed-exitcode \
  -var="region=$region" \
  >"$log" 2>&1 || code=$?
if [[ $code -eq 1 ]]; then
  grep -A12 'Error:' "$log" >&2 || tail -20 "$log" >&2
  exit 1
fi
summary=$(grep -E '^  # .* (will be|must be) |^Plan:|^No changes' "$log" || true)
printf '%s plan (%s)\n%s\n' "$stack" "$region" "$summary"
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  # shellcheck disable=SC2016 # Literal Markdown fences.
  printf '### %s plan (%s)\n```text\n%s\n```\n' "$stack" "$region" "$summary" >>"$GITHUB_STEP_SUMMARY"
fi
if [[ $code -eq 2 && $mode == --fail-on-changes ]]; then
  echo "Drift detected in $stack ($region)." >&2
  exit 2
fi
```

Details worth noticing: the five `-backend-config` flags (bucket, region, key,
encrypt, use_lockfile) are passed on every init because the stacks carry an
empty backend block; the key embeds both the stack name and the target region,
which is how one bucket serves many regional deployments; plans run with
`-lock=false` because the read-only CI role cannot write lock files; and
`--fail-on-changes` turns the exit code 2 from `-detailed-exitcode` into a
drift failure, which only the drift workflow passes.

Create `scripts/model.sh`:

```bash
#!/usr/bin/env bash
# Starts and tests one model server, or stops both. Uses the current kubectl context.
# Usage: scripts/model.sh <ollama|vllm|stop>
set -euo pipefail
action=${1:?usage: model.sh <ollama|vllm|stop>}
root=$(cd "$(dirname "$0")/.." && pwd)
ns=llm
stop() {
  kubectl delete -n "$ns" -f "$root/k8s/$1/$1.yaml" --ignore-not-found --wait
  kubectl wait -n "$ns" --for=delete pod -l "app=$1" --timeout=3m
}
case $action in
  ollama) other=vllm port=11434 ;;
  vllm) other=ollama port=8000 ;;
  stop)
    stop ollama
    stop vllm
    echo "Stopped. The GPU node is removed after about 5 idle minutes."
    exit 0
    ;;
  *)
    echo "Unknown action: $action" >&2
    exit 1
    ;;
esac
# Only one GPU is available, so release it first.
stop "$other"
kubectl apply -f "$root/k8s/$action/$action.yaml"
if ! kubectl rollout status -n "$ns" "deployment/$action" --timeout=30m; then
  kubectl get pods,events -n "$ns" >&2
  kubectl get nodeclaims >&2
  kubectl logs -n "$ns" "deployment/$action" --all-containers --tail=50 >&2 || true
  exit 1
fi
echo "--- GPU ---"
kubectl exec -n "$ns" "deployment/$action" -c "$action" -- nvidia-smi
kubectl port-forward -n "$ns" "service/$action" "$port:$port" >/dev/null &
forward=$!
trap 'kill "$forward" 2>/dev/null || true' EXIT
# Both servers expose the OpenAI-compatible chat API.
echo "--- Inference ---"
reply=$(curl -sS --fail --retry 10 --retry-delay 2 --retry-connrefused --max-time 180 \
  "http://127.0.0.1:$port/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d '{"model":"llama3.1:8b","max_tokens":64,"messages":[{"role":"user","content":"What is a GPU? Answer in one sentence."}]}' |
  jq -er '.choices[0].message.content | select(length > 0)')
echo "$reply"
if [[ $action == ollama ]]; then
  # Ollama silently falls back to CPU, so check where the model was loaded.
  echo "--- Placement ---"
  placement=$(kubectl exec -n "$ns" deployment/ollama -c ollama -- ollama ps)
  echo "$placement"
  grep -q '100% GPU' <<<"$placement" || { echo "Model is not fully on the GPU." >&2; exit 1; }
fi
echo "PASS: $action served a response from the GPU node."
```

The script deletes the *other* server first because only one GPU exists, waits
for the rollout for up to 30 minutes (the first run includes pulling the model
into an empty volume), dumps pods, events, node claims and logs on failure,
checks the GPU with `nvidia-smi`, then runs a real chat completion and, for
Ollama, verifies with `ollama ps` that the model reports `100% GPU` placement
rather than a silent CPU fallback.

Make both scripts executable:

```bash
chmod +x scripts/plan-summary.sh scripts/model.sh
```

## Step 11 — GitHub Actions Workflows

Before the file contents, one convention used throughout. Every `uses:` line
pins an action by full-length commit hash rather than by tag:

- `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1`
- `hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e`
- `aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739`

Tags are mutable pointers: anyone with rights to a repository can move `v4` to
a different commit, and a compromised action runs with your workflow's
permissions. A commit hash is the immutable content address of one exact
snapshot of the code, so a workflow that pins by hash executes the same code
every time regardless of what happens to the tags afterwards. Copy each hash
character for character; one wrong digit makes GitHub unable to resolve the
action and the workflow fails immediately with "unable to find version".

Create `.github/workflows/ci.yml`:

```yaml
name: CI
on:
  pull_request:
    branches: [main]
permissions:
  contents: read
concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: true
env:
  TF_IN_AUTOMATION: "true"
  TF_INPUT: "false"
jobs:
  validate:
    runs-on: ubuntu-latest
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_version: 1.17.3
          terraform_wrapper: false
      - uses: terraform-linters/setup-tflint@6ffdbaa3be476b3431f7275c26966ef32ff60337 # v6.3.2
        with:
          tflint_version: v0.66.0
      - name: Format
        run: terraform fmt -check -recursive -diff terraform
      - name: Validate
        run: |
          for stack in bootstrap platform gpu; do
            terraform -chdir="terraform/$stack" init -backend=false -lockfile=readonly
            terraform -chdir="terraform/$stack" validate
          done
      - name: Lint
        run: tflint --chdir=terraform --recursive
      - name: Security scan
        uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25 # v0.36.0
        with:
          scan-type: config
          scan-ref: .
          # Downloaded modules ship example manifests that are never deployed.
          skip-dirs: "**/.terraform"
          severity: HIGH,CRITICAL
          exit-code: "1"
          trivyignores: .trivyignore
  plan:
    needs: validate
    # Fork pull requests get no AWS access.
    if: >-
      github.event.pull_request.head.repo.full_name == github.repository
      && vars.AWS_PLAN_ROLE_ARN != ''
    runs-on: ubuntu-latest
    timeout-minutes: 15
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_version: 1.17.3
          terraform_wrapper: false
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: ${{ vars.AWS_PLAN_ROLE_ARN }}
          aws-region: us-east-1
      - name: Plan platform
        run: ./scripts/plan-summary.sh platform us-east-1
      - name: Plan GPU layer
        run: ./scripts/plan-summary.sh gpu us-east-1
```

The validate job needs no AWS credentials at all: it formats, validates and
scans all three stacks with `init -backend=false`. The plan job only runs for
pull requests opened from the same repository, because fork pull requests
cannot assume your roles, and it plans read-only against `us-east-1`.

Create `.github/workflows/deploy.yml`. Replace `YOUR_ACCOUNT_ID` in both
backend-config bucket values:

```yaml
name: Deploy
# Every run waits for approval on the production environment before applying.
on:
  workflow_dispatch:
    inputs:
      region:
        description: AWS region to deploy into
        required: true
        type: choice
        default: us-east-1
        options:
          - us-east-1
          - us-east-2
          - us-west-2
          - eu-west-1
          - eu-central-1
          - ap-south-1
          - ap-southeast-1
          - ap-northeast-1
  push:
    branches: [main]
    paths:
      - terraform/platform/**
      - terraform/gpu/**
permissions:
  contents: read
  id-token: write
concurrency:
  group: production
  cancel-in-progress: false
env:
  TF_IN_AUTOMATION: "true"
  TF_INPUT: "false"
  # Push-triggered runs default to us-east-1; dispatch runs use the input.
  REGION: ${{ inputs.region || 'us-east-1' }}
jobs:
  plan:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_version: 1.17.3
          terraform_wrapper: false
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: ${{ vars.AWS_PLAN_ROLE_ARN }}
          aws-region: ${{ env.REGION }}
      - run: ./scripts/plan-summary.sh platform "$REGION"
      - run: ./scripts/plan-summary.sh gpu "$REGION"
  apply:
    needs: plan
    runs-on: ubuntu-latest
    timeout-minutes: 60
    environment: production
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_version: 1.17.3
          terraform_wrapper: false
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: ${{ vars.AWS_APPLY_ROLE_ARN }}
          aws-region: ${{ env.REGION }}
          role-duration-seconds: 7200
      - name: Apply platform
        env:
          TF_VAR_region: ${{ env.REGION }}
        run: |
          terraform -chdir=terraform/platform init -lockfile=readonly \
            -backend-config="bucket=eks-gpu-tfstate-YOUR_ACCOUNT_ID-ap-south-1" \
            -backend-config="region=ap-south-1" \
            -backend-config="key=platform/$REGION/terraform.tfstate" \
            -backend-config="encrypt=true" \
            -backend-config="use_lockfile=true"
          terraform -chdir=terraform/platform apply -auto-approve -lock-timeout=5m
      - name: Apply GPU layer
        env:
          TF_VAR_region: ${{ env.REGION }}
        run: |
          terraform -chdir=terraform/gpu init -lockfile=readonly \
            -backend-config="bucket=eks-gpu-tfstate-YOUR_ACCOUNT_ID-ap-south-1" \
            -backend-config="region=ap-south-1" \
            -backend-config="key=gpu/$REGION/terraform.tfstate" \
            -backend-config="encrypt=true" \
            -backend-config="use_lockfile=true"
          terraform -chdir=terraform/gpu apply -auto-approve -lock-timeout=5m
```

The apply job carries `environment: production`, so GitHub pauses it until you
approve it under the rules you configured in Step 3. It assumes the apply role
for up to two hours (`role-duration-seconds: 7200`), which is long enough for
a first cluster build. Note that every `terraform init` passes all five
backend-config flags; forgetting one produces "Missing Required Value: bucket
required".

Create `.github/workflows/destroy.yml`. Replace `YOUR_ACCOUNT_ID` in both
backend-config bucket values:

```yaml
name: Destroy
on:
  workflow_dispatch:
    inputs:
      confirm:
        description: Type eks-gpu-lab to destroy the cluster and VPC
        required: true
        type: string
      region:
        description: AWS region to destroy
        required: true
        type: choice
        default: us-east-1
        options:
          - us-east-1
          - us-east-2
          - us-west-2
          - eu-west-1
          - eu-central-1
          - ap-south-1
          - ap-southeast-1
          - ap-northeast-1
permissions:
  contents: read
  id-token: write
concurrency:
  group: production
  cancel-in-progress: false
env:
  TF_IN_AUTOMATION: "true"
  TF_INPUT: "false"
  REGION: ${{ inputs.region }}
jobs:
  destroy:
    if: github.ref == 'refs/heads/main' && inputs.confirm == 'eks-gpu-lab'
    runs-on: ubuntu-latest
    timeout-minutes: 60
    environment: production
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_version: 1.17.3
          terraform_wrapper: false
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: ${{ vars.AWS_APPLY_ROLE_ARN }}
          aws-region: ${{ env.REGION }}
          role-duration-seconds: 7200
      - name: Destroy GPU layer
        env:
          TF_VAR_region: ${{ env.REGION }}
        run: |
          if out=$(aws eks describe-cluster --name eks-gpu-lab 2>&1); then
            aws eks update-kubeconfig --name eks-gpu-lab --region "$REGION"
            kubectl delete deployment --all -n llm --ignore-not-found --wait
            terraform -chdir=terraform/gpu init -lockfile=readonly \
              -backend-config="bucket=eks-gpu-tfstate-YOUR_ACCOUNT_ID-ap-south-1" \
              -backend-config="region=ap-south-1" \
              -backend-config="key=gpu/$REGION/terraform.tfstate" \
              -backend-config="encrypt=true" \
              -backend-config="use_lockfile=true"
            terraform -chdir=terraform/gpu destroy -auto-approve -lock-timeout=5m
            kubectl wait --for=delete node -l karpenter.sh/nodepool=gpu --timeout=15m
          elif grep -q ResourceNotFoundException <<<"$out"; then
            echo "Cluster is already gone; skipping the GPU layer."
          else
            echo "$out" >&2
            exit 1
          fi
      - name: Destroy platform
        env:
          TF_VAR_region: ${{ env.REGION }}
        run: |
          terraform -chdir=terraform/platform init -lockfile=readonly \
            -backend-config="bucket=eks-gpu-tfstate-YOUR_ACCOUNT_ID-ap-south-1" \
            -backend-config="region=ap-south-1" \
            -backend-config="key=platform/$REGION/terraform.tfstate" \
            -backend-config="encrypt=true" \
            -backend-config="use_lockfile=true"
          terraform -chdir=terraform/platform destroy -auto-approve -lock-timeout=5m
```

The typed confirmation `eks-gpu-lab` plus the production approval means
destroying needs two deliberate human actions. Destroy order matters: delete
the deployments first so Karpenter scales the GPU nodes away, destroy the gpu
stack, wait for the GPU nodes to disappear, and only then tear down the VPC
and cluster.

Create `.github/workflows/workload.yml`:

```yaml
name: Model server
on:
  workflow_dispatch:
    inputs:
      action:
        description: Start and test one model server, or stop both
        required: true
        type: choice
        options: [stop, ollama, vllm]
      region:
        description: AWS region the cluster is running in
        required: true
        type: choice
        default: us-east-1
        options:
          - us-east-1
          - us-east-2
          - us-west-2
          - eu-west-1
          - eu-central-1
          - ap-south-1
          - ap-southeast-1
          - ap-northeast-1
permissions:
  contents: read
  id-token: write
concurrency:
  group: production
  cancel-in-progress: false
env:
  REGION: ${{ inputs.region }}
jobs:
  run:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    timeout-minutes: 60
    environment: production
    env:
      ACTION: ${{ inputs.action }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: ${{ vars.AWS_APPLY_ROLE_ARN }}
          aws-region: ${{ env.REGION }}
      - run: aws eks update-kubeconfig --name eks-gpu-lab --region "$REGION"
      - run: ./scripts/model.sh "$ACTION"
```

Create `.github/workflows/drift.yml`:

```yaml
name: Drift check
on:
  workflow_dispatch:
    inputs:
      region:
        description: AWS region to check for drift
        required: true
        type: choice
        default: us-east-1
        options:
          - us-east-1
          - us-east-2
          - us-west-2
          - eu-west-1
          - eu-central-1
          - ap-south-1
          - ap-southeast-1
          - ap-northeast-1
permissions:
  contents: read
  id-token: write
env:
  TF_IN_AUTOMATION: "true"
  TF_INPUT: "false"
  REGION: ${{ inputs.region || 'us-east-1' }}
jobs:
  drift:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
        with:
          terraform_version: 1.17.3
          terraform_wrapper: false
      - uses: aws-actions/configure-aws-credentials@789683517d297d8e6dae7a179e3ab5483a61a739 # v6.3.3
        with:
          role-to-assume: ${{ vars.AWS_PLAN_ROLE_ARN }}
          aws-region: ${{ env.REGION }}
      - run: ./scripts/plan-summary.sh platform "$REGION" --fail-on-changes
      - run: ./scripts/plan-summary.sh gpu "$REGION" --fail-on-changes
```

The drift check assumes only the read-only plan role, so it can detect but
never repair.

## Step 12 — Request GPU Quota

New AWS accounts have a running-GPU vCPU quota of zero in every region, so
the first GPU node launch will fail with `VcpuLimitExceeded` until you raise
it. Request a quota increase for the "Running On-Demand G and VT instances"
quota, whose code is `L-DB2E81BA`, in the region where you will deploy the
cluster:

```bash
aws service-quotas request-service-quota-increase \
  --service-code ec2 \
  --quota-code L-DB2E81BA \
  --region us-east-1 \
  --desired-value 8
```

A value of 8 covers the largest instance type in the pool (g4dn.2xlarge uses
8 vCPUs) with headroom for retries.

The request opens an AWS support case, and it stays pending until a human reads
it. Reply to that case with a justification; without one the request typically
sits unanswered for days. Track and reply from:

```
https://console.aws.amazon.com/support/home
```

Paste this text into the case reply, adjusting the instance types if you
changed them:

```
Hello,

I am requesting an increase in the "Running On-Demand G and VT instances"
quota (L-DB2E81BA) for learning and evaluation of GPU workloads on Amazon
EKS. I am building a small, single-node training and inference environment
for an LLM serving project, using g4dn.xlarge and g4dn.2xlarge instances
(NVIDIA T4 GPUs) in us-east-1.

The cluster runs at most one GPU node at a time, which I start and stop
manually through a CI pipeline and destroy at the end of each session, so the
expected steady-state usage is 0 to 8 vCPUs of G-family capacity. The
requested limit of 8 vCPUs accommodates one g4dn.2xlarge node plus retries
when capacity is unavailable.

No production workloads or external customers depend on this environment.

Thank you.
```

Approvals usually arrive within a few hours to two business days. Check the
current value with:

```bash
aws service-quotas get-service-quota \
  --service-code ec2 \
  --quota-code L-DB2E81BA \
  --region us-east-1 \
  --query 'Quota.Value'
```

Two launch failures look similar but mean different things:

- `VcpuLimitExceeded` is a *quota* failure: your account is not allowed that
  many GPU vCPUs in the region. The fix is the quota increase above.
- `InsufficientInstanceCapacity` is a *physical hardware* failure: AWS has no
  free GPU servers in that availability zone right now. No quota change helps.
  Add more instance types to `gpu_instance_types`, keep spot enabled so
  Karpenter can fall back, or move to a region with deeper GPU capacity such
  as `us-east-1`.

## Step 13 — First Deploy

Commit and push everything:

```bash
git add .
git commit -m "feat: initial EKS GPU cluster"
git push origin main
```

Then trigger the first deployment from the browser:

1. Open the repository on GitHub and go to **Actions**.
2. Select **Deploy** in the left sidebar.
3. Click **Run workflow**, choose branch `main`, and set the region to
   **us-east-1**.
4. Click **Run workflow**, open the run, and when the `apply` job reports that
   it is waiting, click **Approve and deploy** on the production environment
   review.

The platform apply takes roughly ten minutes, the gpu layer another one or
two; expect the whole run to finish in about 12 minutes. If it fails at the
GPU node stage with `VcpuLimitExceeded`, your quota is still pending; rerun
the Deploy workflow after the support case is resolved.

## Step 14 — Start Model Server

Start Ollama from the browser:

1. Go to **Actions -> Model server**.
2. Click **Run workflow**, choose branch `main`, set **action** to `ollama`,
   and set the region to **us-east-1**.
3. Approve the production environment review.
4. Watch the run until the final line prints `PASS: ollama served a response
   from the GPU node.`

The first run takes several minutes: Karpenter must launch the GPU node, the
init container must download the 4.7 GB llama3.1:8b model, and the readiness
probe gates the rollout.

With your local admin IAM credentials, configure kubectl and read the public
load balancer hostname:

```bash
aws eks update-kubeconfig --region us-east-1 --name eks-gpu-lab
kubectl get svc ollama-public -n llm -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'
```

The output looks like `k8s-llm-ollama-public-xxxxxxxxxx-xxxxxxxx.elb.us-east-1.amazonaws.com`.
The NLB hostname is generated anew each time the service is recreated, so it
changes on every stop/start cycle; fetch it again and update your client each
session.

## Step 15 — Configure Cline in VS Code

1. Open VS Code, open the Extensions view, search for **Cline**, and install
   it.
2. Open the Cline panel and open its settings.
3. Set **API Provider** to **OpenAI Compatible**.
4. Set **Base URL** to the NLB hostname from Step 14, with the API path and
   port:

   ```
   http://NLB_HOSTNAME:11434/v1
   ```

   For example: `http://k8s-llm-ollama-public-xxxxxxxxxx-xxxxxxxx.elb.us-east-1.amazonaws.com:11434/v1`

5. Set **API Key** to `ollama`. The server does not check the key, but the
   field must not be empty.
6. Set the model to use **Custom Model ID**, and enter:

   ```
   llama3.1:8b
   ```

7. Save and send Cline a short task.

The first request takes around 30 seconds while Ollama loads the model
weights into GPU memory; subsequent requests answer quickly.

## Step 16 — End of Session (IMPORTANT — stops billing)

Run both workflows at the end of every session, in this order.

Stop the model server so the GPU node is released:

1. **Actions -> Model server -> Run workflow**, set **action** to `stop`,
   region **us-east-1**, and approve the production gate.

Then destroy the cluster and VPC:

2. **Actions -> Destroy -> Run workflow**, type `eks-gpu-lab` in the
   confirmation field, set region **us-east-1**, and approve the production
   gate.

Verify locally that nothing is still running:

```bash
aws ec2 describe-instances --region us-east-1 \
  --filters \
    "Name=tag:aws:eks:cluster-name,Values=eks-gpu-lab" \
    "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId'
```

An empty list `[]` means billing has stopped. If you leave the cluster up
overnight with no GPU node attached, it still costs roughly $4.50 per day from
the control plane, NAT gateway, and load balancer; leaving the model server
running multiplies that many times over.

## Step 17 — Next Session (12 minutes to get back up)

1. Run **Deploy** with region **us-east-1** and approve the production gate.
2. Run **Model server** with action **ollama**, region **us-east-1**, and
   approve.
3. Fetch the new NLB hostname and update the Cline **Base URL**:

   ```bash
   kubectl get svc ollama-public -n llm -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'
   ```

4. Done. Send Cline a task and confirm the first response arrives.

## Common Errors Reference

| Error Message | Root Cause | Fix |
|---|---|---|
| `VcpuLimitExceeded` | GPU quota is 0 in your account | Request quota increase for `L-DB2E81BA`, reply to the support case with the justification from Step 12 |
| `InsufficientInstanceCapacity` | No physical GPU hardware in that AZ | Add more instance types (`g4dn.2xlarge`, `g5.xlarge`), enable spot, try `us-east-1` |
| `iam:PassRole denied` on node role | `ec2.amazonaws.com` missing from `PassedToService` | Add `ec2.amazonaws.com` to the `PassPlatformRolesToEks` condition values |
| Failed to schedule pod, label `workload` unknown | `workload` not declared as Karpenter requirement | Add `workload In ["gpu"]` to the NodePool requirements |
| `Missing Required Value: bucket required` | backend-config flags missing from `terraform init` | Pass all 5 flags: `bucket`, `region`, `key`, `encrypt`, `use_lockfile` |
| `Unable to resolve action, unable to find version` | Wrong commit hash in workflow | Copy the exact hash; one wrong character breaks it |
| `tinyllama does not support tools` | TinyLlama has no tool calling API | Switch to `llama3.1:8b` |
| NLB not reachable | Your IP changed | Update `loadBalancerSourceRanges` in `ollama.yaml` |
