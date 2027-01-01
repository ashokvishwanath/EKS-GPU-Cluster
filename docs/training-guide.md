# EKS GPU Cluster — Complete Training Guide

A deep-dive reference covering every concept, design decision, problem, and
solution in this project. Written to serve as source material for NotebookLM
audio overviews, study guides, and Q&A sessions.

---

## 1. What This Project Is and Why It Exists

This project creates a small, low-cost Amazon EKS (Elastic Kubernetes Service)
cluster that can run GPU-accelerated large language model (LLM) inference. The
goal is learning — understanding how to provision GPU infrastructure on AWS,
how to manage it safely using Infrastructure as Code, and how to run real AI
inference workloads on Kubernetes.

The cluster runs two open-source model servers: Ollama and vLLM. Both serve
TinyLlama, a small 1.1-billion parameter language model that fits comfortably
on a single NVIDIA T4 GPU. The T4 is available on the `g4dn.xlarge` EC2 instance
type.

Everything — from creating the VPC to running the model — is automated through
GitHub Actions. No manual AWS Console clicks are needed after the first-time
setup.

---

## 2. Core Concepts You Need to Know

### 2.1 Infrastructure as Code (IaC) with Terraform

Terraform is a tool that lets you describe AWS resources in text files (`.tf`
files) and then create, update, or delete those resources by running commands.
Instead of clicking through the AWS Console, you write code like:

```hcl
resource "aws_s3_bucket" "state" {
  bucket = "my-bucket-name"
}
```

Run `terraform apply` and Terraform creates the bucket. Run it again after
changing the name and Terraform updates it. This is called declarative
infrastructure — you describe what you want, not how to get there.

Terraform keeps track of what it has created in a **state file**. This file is
stored in an S3 bucket so that multiple people (or automated pipelines) can
share it.

### 2.2 Amazon EKS (Elastic Kubernetes Service)

Kubernetes is an open-source system for running containerised applications at
scale. It manages scheduling (deciding which machine runs which container),
health checking, scaling, and networking.

Amazon EKS is AWS's managed Kubernetes service. AWS runs the control plane
(the brain of Kubernetes — the API server, scheduler, and state store) and you
run the worker nodes (the machines that actually run your containers).

This project uses **EKS Auto Mode**, a newer feature where AWS also manages
the worker node lifecycle. You define node pools and AWS automatically
provisions, configures, and replaces the underlying EC2 instances.

### 2.3 Karpenter — Node Autoscaling

Karpenter is a Kubernetes node autoscaler built by AWS and included in EKS
Auto Mode. When a pod (a containerised workload) cannot be scheduled because
no suitable node exists, Karpenter automatically launches a new EC2 instance
that fits the pod's requirements. When the pod is gone and the node is idle,
Karpenter terminates the instance.

This is how the GPU node scales to zero. No pod needs a GPU → no GPU instance
is running → no GPU cost. A model server pod requests a GPU → Karpenter
launches a `g4dn.xlarge` → pod runs → inference happens.

### 2.4 GitHub Actions and CI/CD

GitHub Actions is an automation platform built into GitHub. You define
workflows in YAML files inside `.github/workflows/`. These workflows run on
GitHub-hosted virtual machines (called runners) in response to events such as
a pull request, a push to main, or a manual trigger.

This project uses GitHub Actions to:
- Validate and plan Terraform changes on every pull request (CI)
- Apply Terraform changes to AWS when code is merged to main (CD)
- Start and stop model servers on demand
- Check for infrastructure drift on a schedule
- Destroy the cluster at the end of a session

### 2.5 OIDC — No Stored AWS Keys

Normally, to give GitHub Actions access to AWS you would create an IAM user,
generate an access key and secret, and store them as GitHub secrets. This is
risky — secrets can be leaked, rotated incorrectly, or forgotten.

OpenID Connect (OIDC) is a better approach. GitHub acts as an identity
provider. When a workflow runs, GitHub issues a short-lived signed token that
proves "this is a run of workflow X in repository Y on branch Z". AWS
verifies the token and issues temporary credentials. No long-lived secrets are
stored anywhere.

This is what the bootstrap stack sets up: an OIDC provider in AWS IAM that
trusts tokens from `token.actions.githubusercontent.com`.

### 2.6 Terraform State and State Locking

Terraform's state file records every resource it manages — IDs, attributes,
relationships. Without it, Terraform doesn't know what exists and what doesn't.

Storing state locally works for one person but breaks down in a team or
automation context. This project stores state in S3 with **state locking**
using an S3-native lock file (the `use_lockfile = true` option, available from
Terraform 1.10+). When a Terraform run starts, it writes a lock file to S3.
Any other run that tries to start sees the lock and waits or fails. This
prevents two runs from corrupting state simultaneously.

---

## 3. Project Layout

```
EKS-GPU-Cluster/
├── terraform/
│   ├── bootstrap/      # One-time local setup: S3 bucket, OIDC, IAM roles
│   ├── platform/       # VPC and EKS cluster (applied by GitHub Actions)
│   └── gpu/            # GPU node pool, llm namespace, quota (applied by GitHub Actions)
├── k8s/
│   ├── ollama/         # Kubernetes manifests for Ollama model server
│   └── vllm/           # Kubernetes manifests for vLLM model server
├── scripts/
│   ├── plan-summary.sh # Runs terraform plan and prints a human-readable summary
│   └── model.sh        # Deploys, tests, and optionally stops a model server
├── .github/workflows/
│   ├── ci.yml          # Runs on every pull request: format, validate, lint, plan
│   ├── deploy.yml      # Applies platform and GPU stacks; requires approval
│   ├── destroy.yml     # Tears down the cluster and VPC; requires confirmation
│   ├── workload.yml    # Starts or stops a model server
│   └── drift.yml       # Detects infrastructure drift
└── docs/
    ├── runbook.md      # Quick reference for day-to-day operations
    └── training-guide.md  # This document
```

---

## 4. The Three Terraform Stacks in Detail

The infrastructure is split into three separate Terraform stacks. Each has its
own state file. This separation means you can destroy the cluster without
touching the IAM roles and state bucket, and you can update the GPU node pool
without re-creating the VPC.

### 4.1 Bootstrap Stack (`terraform/bootstrap`)

**Applied once, locally, by a human with admin AWS credentials.**

Creates:
- **S3 state bucket** — `eks-gpu-tfstate-{account_id}-ap-south-1`. Versioned,
  encrypted, TLS-only, with a lifecycle rule that expires old state versions
  after 90 days.
- **GitHub OIDC provider** — registers `token.actions.githubusercontent.com`
  as a trusted identity provider in AWS IAM.
- **Plan role** (`gha-eks-gpu-plan`) — assumed by CI runs on pull requests.
  Has `ReadOnlyAccess` only. Can view the EKS cluster for planning but cannot
  change anything.
- **Apply role** (`gha-eks-gpu-apply`) — assumed by CI runs deploying to the
  `production` environment. Has `PowerUserAccess` (broad AWS permissions minus
  IAM administration) plus a tightly scoped inline policy for the specific IAM
  actions EKS needs.
- **Optional budget** — an AWS Budgets alert that emails you when spend exceeds
  a threshold. Requires `TF_VAR_alert_email` to be set at apply time.

The OIDC trust policy is tightly scoped. The plan role only trusts tokens from
pull requests or the main branch. The apply role only trusts tokens from the
`production` environment.

### 4.2 Platform Stack (`terraform/platform`)

**Applied by GitHub Actions on every deploy.**

Creates:
- **VPC** — a Virtual Private Cloud with CIDR `10.40.0.0/16` across three
  availability zones. Has public subnets (for the NAT gateway and future load
  balancers) and private subnets (where the EKS nodes run). Nodes in private
  subnets reach the internet through the NAT gateway.
- **Single NAT gateway** — one NAT gateway shared across all AZs. This saves
  cost (each NAT gateway has an hourly charge) at the expense of availability:
  if the NAT gateway's AZ goes down, all nodes lose outbound internet access.
  Acceptable for a learning cluster.
- **EKS Auto Mode cluster** — named `eks-gpu-lab`. Kubernetes 1.37.
  Auto Mode means AWS manages node provisioning via Karpenter. The
  `general-purpose` node pool is enabled by default and handles system pods.
  The GPU pool is defined separately in the gpu stack.
- **IAM access entries** — explicit Kubernetes RBAC bindings for the apply
  role (cluster admin), the plan role (view only), and a local IAM user for
  `kubectl` access from a laptop.
- **CloudWatch log groups** — audit and authenticator logs, retained for 7 days.

### 4.3 GPU Stack (`terraform/gpu`)

**Applied by GitHub Actions after the platform stack, on every deploy.**

Creates:
- **GPU NodePool** (a Karpenter resource) — defines the rules for launching
  GPU nodes. Allows instance types `g4dn.xlarge`, `g4dn.2xlarge`, and
  `g5.xlarge`. Allows both spot and on-demand capacity. Requires amd64
  architecture. Labels nodes with `workload=gpu`. Taints nodes with
  `nvidia.com/gpu=true:NoSchedule` so only pods that explicitly tolerate the
  taint can run there. Removes idle nodes after 5 minutes. Expires nodes after
  7 days (forces node rotation for security patching).
- **`llm` namespace** — a dedicated Kubernetes namespace for model server pods.
  Enforces the `baseline` pod security standard, which blocks privileged
  containers.
- **Resource quota** — limits the `llm` namespace to 1 GPU and 0 load
  balancers. Prevents accidental runaway spend.

---

## 5. The Five GitHub Actions Workflows

### 5.1 CI (`ci.yml`)
**Trigger:** every pull request to `main`

Steps:
1. **Format check** — `terraform fmt -check` fails if any `.tf` file is not
   formatted according to Terraform's style rules.
2. **Validate** — `terraform validate` checks that the configuration is
   syntactically correct and internally consistent, without connecting to AWS.
3. **Lint** — `tflint` checks for common mistakes, deprecated syntax, and
   AWS-specific issues like invalid instance types.
4. **Security scan** — Trivy scans the Terraform code for misconfigurations
   rated HIGH or CRITICAL (e.g. public S3 buckets, unencrypted resources).
5. **Plan** — runs `terraform plan` for the platform and GPU stacks using the
   plan role (read-only). Prints a summary of changes to the job log and the
   pull request summary page.

### 5.2 Deploy (`deploy.yml`)
**Trigger:** push to `main` touching `terraform/platform/**` or
`terraform/gpu/**`, or manual dispatch with region selector.

The region selector allows deploying to any of eight AWS regions without
changing any code. The selected region is passed as `TF_VAR_region` to
Terraform and as `aws-region` to the AWS credential step.

Steps:
1. **Plan job** — runs plan-summary for both stacks using the plan role.
2. **Apply job** — waits for a human to approve the `production` environment
   gate, then applies platform and GPU stacks using the apply role.

The `production` environment in GitHub requires a reviewer before the apply
job starts. This is the human safety gate: no infrastructure changes without
explicit approval.

State is stored per region: `platform/{region}/terraform.tfstate` and
`gpu/{region}/terraform.tfstate`. Deploying to a new region creates a fresh
state file without touching any other region's state.

### 5.3 Destroy (`destroy.yml`)
**Trigger:** manual dispatch only. Requires typing `eks-gpu-lab` as a
confirmation input and selecting the target region.

Steps:
1. Checks whether the EKS cluster exists. If it's already gone, skips the GPU
   layer gracefully.
2. Deletes all deployments in the `llm` namespace (stops model servers and
   releases GPU nodes).
3. Destroys the GPU stack (removes the NodePool, namespace, and quota).
4. Waits for all GPU nodes to terminate (confirmed by watching for node
   deletion).
5. Destroys the platform stack (removes the EKS cluster, VPC, and NAT
   gateway).

The confirmation input (`eks-gpu-lab`) is a simple guard against accidentally
running the workflow. The `production` environment gate is a second guard.

### 5.4 Model Server (`workload.yml`)
**Trigger:** manual dispatch. Inputs: action (`ollama`, `vllm`, or `stop`) and
region.

Steps:
1. Authenticates to AWS and updates the local kubeconfig.
2. Runs `scripts/model.sh` with the selected action.

The script:
- Stops the other model server first (since only one GPU is available).
- Applies the Kubernetes manifest for the selected server.
- Waits up to 30 minutes for the deployment to roll out.
- If rollout fails, dumps pod events, node claims, and container logs for
  debugging, then exits with an error.
- On success, runs `nvidia-smi` inside the container to confirm the GPU is
  present.
- Port-forwards the service to localhost.
- Sends a test inference request to the OpenAI-compatible chat completions API.
- For Ollama specifically, checks that the model loaded onto the GPU and not
  CPU (Ollama silently falls back to CPU if no GPU is found).
- Prints `PASS` and exits.

### 5.5 Drift Check (`drift.yml`)
**Trigger:** manual dispatch with region selector.

Runs `terraform plan` with `--fail-on-changes`. If the plan shows any
differences between the state file and the real AWS resources, the job fails.
This detects manual changes made outside of Terraform (called "drift").

---

## 6. The Model Servers

### 6.1 Ollama

Ollama is an easy-to-use LLM serving tool designed for local and small-scale
use. It has a simple REST API and handles model downloads automatically.

In this project, Ollama runs in a Kubernetes Deployment with two containers:
- **Init container** — starts Ollama, waits for it to be ready, then pulls
  the TinyLlama model. This runs before the main container starts.
- **Main container** — runs Ollama with the pre-downloaded model available on
  a shared `emptyDir` volume.

The init container pattern is used because Ollama's model pull command needs
the server to be running. Using an init container means the main container
starts with the model already downloaded and ready.

The Deployment uses `Recreate` strategy instead of the default `RollingUpdate`.
This is because only one GPU exists. A rolling update would try to start the
new pod before the old one is gone, and both pods would compete for the single
GPU — the new pod would stay Pending.

Ollama exposes port 11434 and implements the OpenAI chat completions API at
`/v1/chat/completions`.

### 6.2 vLLM

vLLM is a production-grade LLM inference engine focused on high throughput. It
uses optimised CUDA kernels and a technique called PagedAttention to serve
models efficiently.

vLLM runs as a single container with these notable settings:
- `--dtype=float16` — the NVIDIA T4 does not support bfloat16 natively, so
  float16 is used instead. Using bfloat16 would cause an error.
- `--max-model-len=2048` — limits the context window to 2048 tokens. TinyLlama
  supports longer contexts but limiting it reduces GPU memory usage.
- `--gpu-memory-utilization=0.85` — reserves 85% of GPU memory for the model.
  Leaves some headroom for CUDA overhead.
- `enableServiceLinks: false` — prevents Kubernetes from injecting a
  `VLLM_PORT` environment variable. vLLM reads `VLLM_PORT` as its own
  configuration setting, which causes it to fail if the value is set
  incorrectly by Kubernetes service link injection.

vLLM uses a `startupProbe` with a 15-minute timeout because the first startup
requires downloading the model from HuggingFace, which takes several minutes.

vLLM exposes port 8000 and implements the OpenAI chat completions API at
`/v1/chat/completions`.

---

## 7. IAM Design — Least Privilege

The IAM design follows the principle of least privilege: each role gets only
the permissions it needs and nothing more.

### Plan role (`gha-eks-gpu-plan`)
- Attached policy: `ReadOnlyAccess` (AWS managed)
- Used by: CI runs on pull requests
- Can: read any AWS resource, run `terraform plan`
- Cannot: create, modify, or delete anything

### Apply role (`gha-eks-gpu-apply`)
- Attached policy: `PowerUserAccess` (AWS managed) — broad permissions
  excluding IAM administration
- Inline policy `platform-iam` adds back the specific IAM permissions EKS
  needs:
  - `iam:Get*` and `iam:List*` on all resources (read IAM)
  - `iam:CreateRole`, `iam:DeleteRole`, `iam:UpdateRole`, etc. — but only
    on roles matching `arn:aws:iam::*:role/eks-gpu-*`
  - `iam:AttachRolePolicy` and `iam:DetachRolePolicy` — but only on
    `eks-gpu-*` roles, and only for policies matching `AmazonEKS*` or
    `AmazonEC2ContainerRegistryPullOnly`
  - `iam:PassRole` — but only on `eks-gpu-*` roles, and only to the services
    `eks.amazonaws.com` and `ec2.amazonaws.com`

The `iam:PassRole` restriction to `eks-gpu-*` roles means the apply role
cannot grant itself or any other role permissions by passing an overly
privileged role to EKS or EC2. The restriction to specific services means
it cannot pass roles to unrelated services.

The pattern of scoping IAM write permissions to a naming prefix is a common
and effective guardrail. The bootstrap stack also protects itself: CI role
names do not start with `eks-gpu-`, so the apply role cannot modify the CI
roles themselves.

---

## 8. Problems Encountered and How They Were Solved

This section is valuable because real infrastructure projects always hit
unexpected problems. Understanding how to diagnose and fix them is as important
as knowing the happy path.

### Problem 1: `iam:PassRole` denied when creating the EKS cluster

**Error:**
```
AccessDeniedException: User: arn:aws:sts::787178085143:assumed-role/gha-eks-gpu-apply/GitHubActions
is not authorized to perform: iam:PassRole on resource: eks-gpu-lab-node
because no identity-based policy allows the iam:PassRole action
```

**Root cause:** The `PassPlatformRolesToEks` IAM statement only allowed
passing roles to `eks.amazonaws.com`. EKS Auto Mode also passes the node IAM
role to `ec2.amazonaws.com` when it launches the underlying EC2 instances.
The second service was not in the condition.

**Fix:** Added `ec2.amazonaws.com` to the `iam:PassedToService` condition
values in `terraform/bootstrap/github_oidc.tf`, then re-applied the bootstrap
stack locally.

**Lesson:** When EKS creates a node group or uses Auto Mode, it makes two
PassRole calls — one to the EKS service principal and one to the EC2 service
principal. Both must be allowed.

---

### Problem 2: GPU pod stuck in Pending — `VcpuLimitExceeded`

**Error:**
```
InsufficientCapacityError: creating instance, insufficient capacity,
VcpuLimitExceeded: You have requested more vCPU capacity than your
current vCPU limit of 0 allows for the instance bucket
```

**Root cause:** New AWS accounts have a default quota of 0 vCPUs for "Running
On-Demand G and VT instances". This is a safety limit to prevent accidental
GPU spend. The quota must be explicitly increased by opening a support case.

**Fix:** Submitted a quota increase request via AWS Service Quotas for the
`L-DB2E81BA` quota code (G and VT instances) in the target region, requesting
8 vCPUs (enough for two `g4dn.xlarge` instances).

**Important:** The quota increase request was auto-generated with no use-case
description. AWS almost always requires a business justification before
approving GPU quota on new accounts. Replying to the support case with a clear
description of the workload (EKS Auto Mode, LLM inference, learning/dev,
single g4dn.xlarge, scale-to-zero) is essential for timely approval.

**Lesson:** Always check EC2 service quotas before designing a GPU workload.
The quota code `L-DB2E81BA` covers all G and VT instance types. You need at
least 4 vCPUs for one `g4dn.xlarge`.

---

### Problem 3: `InsufficientInstanceCapacity` after quota was approved

**Error:**
```
InsufficientInstanceCapacity: We currently do not have sufficient g4dn.xlarge
capacity in the Availability Zone you requested (ap-south-1a).
```

**Root cause:** AWS approved the quota but the `ap-south-1` (Mumbai) region
had no physical `g4dn.xlarge` hardware available in any availability zone.
Quota approval and physical capacity are separate. Mumbai is a region with
historically constrained GPU inventory.

**Fixes applied (in order):**
1. Added `g4dn.2xlarge` and `g5.xlarge` as additional allowed instance types
   in the GPU NodePool, giving Karpenter 9 capacity pools to try (3 types × 3
   AZs) instead of 3.
2. Added `spot` as an allowed capacity type alongside `on-demand`. Spot
   instances draw from a separate capacity pool and are often available when
   on-demand is exhausted.
3. Long-term: moved to `us-east-1` by adding a region selector to all
   workflows. `us-east-1` has the most GPU inventory of any AWS region.

**Lesson:** `InsufficientInstanceCapacity` is a real-world problem, especially
in smaller regions. Mitigate it by allowing multiple instance types, multiple
availability zones, and spot capacity. Design your workload to tolerate
interruption if using spot.

---

### Problem 4: `FailedScheduling — label "workload" does not have known values`

**Error:**
```
FailedScheduling: Failed to schedule pod, incompatible requirements,
label "workload" does not have known values
```

**Root cause:** The Ollama and vLLM pods use `nodeSelector: workload: gpu` to
target GPU nodes. The GPU NodePool applies the label `workload=gpu` to nodes
it launches, but Karpenter only uses a label for scheduling decisions if that
label is declared as a `requirement` in the NodePool spec. Without the
requirement declaration, Karpenter treats the label as unknown and cannot match
pods that request it.

**Fix:** Added a requirement to the GPU NodePool:
```hcl
{
  key      = "workload"
  operator = "In"
  values   = ["gpu"]
}
```

This tells Karpenter: "nodes from this pool carry the label `workload=gpu`,
and pods requesting that label should be scheduled here."

**Lesson:** In Karpenter, there is a difference between a node label (applied
to the node after launch) and a scheduling requirement (used by Karpenter to
match pods to pools). Both are needed for custom labels.

---

### Problem 5: GitHub Actions `checkout` action not found

**Error:**
```
Unable to resolve action 'actions/checkout@3d3c42e5aac5ba808...', unable to find version
```

**Root cause:** A typo was introduced in the `actions/checkout` commit hash
when rewriting workflows. The hash `3d3c42e5aac5ba805825da76410c181273ba90b1`
was mistyped as `3d3c42e5aac5ba808**5**825da76410c181273**da**90b1` — two
characters were wrong.

**Fix:** Used `sed` to find and replace all occurrences of the wrong hash
across all four affected workflow files in a single command, then pushed.

**Lesson:** When pinning GitHub Actions to commit hashes (a security best
practice that prevents supply chain attacks), copy hashes carefully. Even a
one-character error causes the action to fail at the "Set up job" stage before
any real work begins.

---

### Problem 6: `Missing Required Value — The attribute "bucket" is required`

**Error:**
```
Error: Missing Required Value
on versions.tf line 5, in terraform: backend "s3" {}
The attribute "bucket" is required by the backend.
```

**Root cause:** When adding the region selector feature, the hardcoded S3
backend configuration was replaced with an empty `backend "s3" {}` block so
that all backend values could be passed at `terraform init` time via
`-backend-config` flags. The `plan-summary.sh` script was updated correctly
with all five flags (`bucket`, `region`, `key`, `encrypt`, `use_lockfile`),
but the `deploy.yml` workflow's apply steps were only updated with two of them
(`region` and `key`), leaving `bucket` missing.

**Fix:** Added the missing `bucket`, `encrypt`, and `use_lockfile` flags to
both the platform and GPU `init` commands in the deploy and destroy workflows.

**Lesson:** When splitting backend config across multiple places (workflow +
script), it is easy for them to get out of sync. A better pattern is to
centralise the backend config in one place — either always in the script or
always in the workflow, not both.

---

## 9. Region Strategy

### Why Not Always Use ap-south-1?

The original cluster was designed for `ap-south-1` (Mumbai) because it's close
to India and has lower latency for local access. However, Mumbai has
historically constrained GPU inventory. Even with quota approved, `g4dn.xlarge`
on-demand and spot capacity is frequently exhausted across all three
availability zones.

### The Region Selector Solution

Rather than hardcode a single region, the project was refactored to accept a
region as a workflow input. All four operational workflows (Deploy, Destroy,
Model server, Drift check) now show a dropdown with eight region options.
The default is `us-east-1`, which has the deepest GPU inventory in AWS.

### How State Isolation Works

The S3 state bucket (created by the bootstrap stack in `ap-south-1`) is a
single global bucket. State files are separated by path:

```
eks-gpu-tfstate-787178085143-ap-south-1/
├── bootstrap/terraform.tfstate        # Bootstrap stack (always ap-south-1)
├── platform/ap-south-1/terraform.tfstate
├── platform/us-east-1/terraform.tfstate
├── gpu/ap-south-1/terraform.tfstate
└── gpu/us-east-1/terraform.tfstate
```

Each region gets its own state path. Deploying to `us-east-1` and then
deploying to `ap-south-1` are completely independent — they never share or
overwrite each other's state.

The state bucket itself stays in `ap-south-1`. State files are small (a few
hundred KB) and do not need to be in the same region as the resources they
describe. Cross-region S3 reads are fast and cost essentially nothing.

---

## 10. Cost Management

### What Costs Money

| Resource | When billed | Approx. cost/hr (us-east-1) |
|---|---|---|
| EKS control plane | While cluster exists | $0.10 |
| NAT gateway | While cluster exists | $0.045 |
| NAT gateway data | Per GB transferred | $0.045/GB |
| CloudWatch logs | Per GB ingested | ~$0.01 |
| EKS Auto Mode general-purpose node | While system pods run | ~$0.05 |
| `g4dn.xlarge` on-demand | While model server is running | $0.526 |
| `g4dn.xlarge` spot | While model server is running | ~$0.16–0.25 |

### Cost Optimisation Decisions Made in This Project

1. **Scale-to-zero GPU node** — the GPU node only runs when a model server
   pod is scheduled. The NodePool's `consolidateAfter: 5m` setting removes the
   node 5 minutes after the last pod exits. This means you only pay for GPU
   time when you are actually using it.

2. **Single NAT gateway** — one NAT gateway instead of one per AZ saves
   approximately $0.09/hr. The trade-off is reduced availability (if the NAT
   gateway's AZ fails, all nodes lose outbound internet). Acceptable for a
   learning cluster.

3. **No customer-managed KMS key** — EKS encrypts Kubernetes secrets with an
   AWS-managed key by default. Adding a customer-managed key costs $1/month
   plus API call charges, and would require the apply role to have
   `iam:CreatePolicy` permission.

4. **7-day CloudWatch log retention** — keeping logs longer than necessary
   adds storage cost. 7 days is enough for debugging recent issues.

5. **Destroy between sessions** — the most important cost control. The EKS
   control plane alone costs $0.10/hr ($2.40/day). Running it overnight
   with no workload wastes money. The Destroy workflow tears everything down
   cleanly in about 15 minutes.

### Approximate Daily Costs

| Scenario | Cost/day |
|---|---|
| Cluster idle (no GPU node) | ~$4.00–4.50 |
| Cluster + 2hr GPU session (on-demand) | ~$5.50 |
| Cluster + 2hr GPU session (spot) | ~$4.80 |
| Fully destroyed | ~$0.00 |

---

## 11. Security Decisions

### No Long-Lived AWS Credentials

All AWS access from GitHub Actions uses OIDC-issued temporary credentials.
The credentials last for the duration of the job (maximum 2 hours for apply
jobs, 15 minutes for plan jobs) and cannot be reused after expiry.

### Actions Pinned to Commit Hashes

GitHub Actions are referenced by their SHA-256 commit hash rather than a
version tag. Version tags like `v4` are mutable — a malicious actor who
compromised the action's repository could move the tag to malicious code. A
commit hash is immutable. This is a supply chain security best practice.

### Pod Security Standards

The `llm` namespace enforces the `baseline` pod security standard. This
blocks privileged containers, containers that run as root with broad
capabilities, and other high-risk configurations. The model server containers
drop all Linux capabilities and disallow privilege escalation.

### No Service Account Token Mounting

Both model server pods set `automountServiceAccountToken: false`. By default,
Kubernetes mounts a service account token into every pod. This token can be
used to call the Kubernetes API. Since the model servers don't need Kubernetes
API access, mounting the token is unnecessary attack surface.

### No Service Links

Both pods set `enableServiceLinks: false`. Kubernetes normally injects
environment variables for every service in the namespace (e.g.
`KUBERNETES_SERVICE_HOST`, `KUBERNETES_SERVICE_PORT`, and variables for each
named service). For vLLM specifically, the injected `VLLM_PORT` variable
conflicts with vLLM's own configuration. Disabling service links also avoids
leaking internal cluster topology to containers that don't need it.

### State Bucket TLS-Only Policy

The S3 state bucket has a bucket policy that denies all requests that do not
use TLS. This prevents state files (which may contain sensitive resource
attributes) from being transmitted over unencrypted connections.

---

## 12. How to Explain This to Someone

### The 30-Second Version

"We built a system on AWS that lets you run AI models on a GPU. Instead of
clicking through the AWS Console, everything is defined in code using
Terraform. GitHub Actions automatically deploys the infrastructure when you
push code. The GPU turns off when you're not using it so you don't pay for
idle hardware. When you want to run a model, you trigger a workflow from GitHub
that starts the GPU, deploys the model server, and tests it."

### The 5-Minute Version

Start with the problem: running LLM inference needs a GPU, GPUs on AWS are
expensive, and setting them up manually is error-prone and hard to repeat.

Explain the solution in layers:
1. **Terraform** defines what AWS resources exist. It's like a blueprint.
2. **GitHub Actions** is the contractor that reads the blueprint and builds
   (or demolishes) the infrastructure.
3. **EKS** is the platform that runs the model servers as containers.
4. **Karpenter** is the smart scheduler that only rents the GPU when needed.
5. **Ollama/vLLM** are the model servers that expose a simple API for chat.

Walk through a session:
- Run the Deploy workflow → VPC and EKS cluster appear in AWS (~12 minutes)
- Run the Model server workflow with `ollama` → GPU node spins up, TinyLlama
  loads, test inference runs (~5 minutes)
- Send a question to the API from your laptop
- Run Model server with `stop` → GPU node disappears (~5 minutes)
- Run Destroy → everything gone (~15 minutes)
- Total GPU cost for the session: about $0.10

### Key Concepts for Explaining to Others

- **IaC (Infrastructure as Code):** treat infrastructure like software — version
  control, review, test, automate.
- **GitOps:** the Git repository is the single source of truth. Changes only
  happen through Git. No one logs into AWS and makes manual changes.
- **Least privilege:** every component only has the permissions it needs.
  The plan role can't change anything. The apply role can't modify itself.
- **Ephemeral infrastructure:** create it when you need it, destroy it when
  you don't. Cloud economics reward this pattern.
- **Scale to zero:** pay for compute only when it's doing work. The GPU node
  pool has zero instances running right now — it costs nothing.

---

## 13. First-Time Setup Checklist

If you were to set this up from scratch in a new AWS account:

1. Create an AWS account and configure the AWS CLI locally (`aws configure`).
2. Create a GitHub repository and clone it.
3. Create a `production` environment in GitHub Settings → Environments.
   - Add yourself as a required reviewer.
   - Restrict deployments to the `main` branch.
4. Apply the bootstrap Terraform stack locally:
   ```bash
   cd terraform/bootstrap
   export TF_VAR_alert_email="you@example.com"   # optional
   terraform init
   terraform apply
   ```
5. Add the S3 backend config to `terraform/bootstrap/backend.tf` and migrate
   state to S3:
   ```bash
   terraform init -migrate-state
   ```
6. Set the GitHub repository variables:
   ```bash
   gh variable set AWS_PLAN_ROLE_ARN --body "$(terraform output -raw plan_role_arn)"
   gh variable set AWS_APPLY_ROLE_ARN --body "$(terraform output -raw apply_role_arn)"
   ```
7. Request G-instance EC2 quota in your target region (at least 4 vCPUs for
   one `g4dn.xlarge`) and reply to the support case with a use-case description.
8. Push the code to `main`. The Deploy workflow will trigger automatically.
9. Approve the `production` environment gate in GitHub Actions.
10. Wait ~12 minutes for the cluster to be ready.
11. Run the Model server workflow with `ollama`.
12. When done: run Destroy to stop billing.

---

## 14. Glossary

| Term | Meaning |
|---|---|
| EKS | Amazon Elastic Kubernetes Service — AWS's managed Kubernetes platform |
| EKS Auto Mode | An EKS feature where AWS manages node provisioning via Karpenter |
| Karpenter | A Kubernetes node autoscaler that provisions EC2 instances on demand |
| NodePool | A Karpenter resource defining rules for launching a class of nodes |
| NodeClaim | A Karpenter resource representing a request for a specific node |
| OIDC | OpenID Connect — a protocol for identity federation (no stored secrets) |
| IaC | Infrastructure as Code — managing infrastructure through code and version control |
| Terraform | An open-source IaC tool by HashiCorp |
| State file | Terraform's record of what resources it manages |
| State locking | Preventing concurrent Terraform runs from corrupting state |
| VPC | Virtual Private Cloud — an isolated network in AWS |
| NAT gateway | Allows resources in private subnets to reach the internet |
| Spot instance | An EC2 instance using spare AWS capacity, up to 90% cheaper but interruptible |
| g4dn.xlarge | An EC2 instance type with 4 vCPUs, 16 GB RAM, and one NVIDIA T4 GPU |
| g5.xlarge | An EC2 instance type with 4 vCPUs, 16 GB RAM, and one NVIDIA A10G GPU |
| T4 GPU | NVIDIA Turing architecture GPU, 16 GB GDDR6, good for inference |
| A10G GPU | NVIDIA Ampere architecture GPU, 24 GB GDDR6, faster than T4 |
| TinyLlama | A 1.1-billion parameter language model, small enough for a single T4 |
| Ollama | A simple LLM serving tool with automatic model management |
| vLLM | A high-throughput LLM inference engine using PagedAttention |
| Pod | The smallest deployable unit in Kubernetes — one or more containers |
| Deployment | A Kubernetes resource that manages a set of identical pods |
| Namespace | A virtual cluster within Kubernetes for isolating resources |
| NodeSelector | A pod constraint specifying which nodes it may run on |
| Taint/Toleration | A mechanism for reserving nodes for specific workloads |
| emptyDir | A Kubernetes volume that lives for the life of a pod |
| InitContainer | A container that runs to completion before the main containers start |
| PowerUserAccess | An AWS managed policy granting broad permissions except IAM administration |
| iam:PassRole | An IAM action required to give a role to an AWS service |
| CIDR | Classless Inter-Domain Routing — a notation for IP address ranges |
| GitOps | Using Git as the single source of truth for infrastructure and application config |
