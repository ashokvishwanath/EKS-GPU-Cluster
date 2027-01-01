# EKS GPU Cluster — Deep Dive Training Guide

## How to Use This Document

This guide is written as a deep narrative conversation designed for NotebookLM's
Audio Overview feature. Every concept is explained in plain English, connected to
the next, and grounded in real problems and real solutions from building this
project. Upload this file along with README.md and docs/runbook.md to NotebookLM,
then generate the Audio Overview. The hosts will walk through the entire story
from first principles to production-ready infrastructure.

---

## Part 1 — The Problem We Are Solving

Imagine you want to run an AI model yourself. Not send your data to OpenAI or
Anthropic, but actually run the model on your own hardware in the cloud. You want
to understand what a GPU does, why AI models need one, and how the whole system
fits together from the hardware level up to the point where you are chatting with
the model in a browser.

The challenge is that GPUs are expensive. A single NVIDIA T4 GPU on AWS costs
about 53 cents per hour on-demand, or around 16 cents per hour on spot pricing.
If you leave it running all day, that is about $13 to $38 per day just for the
GPU, before you count the cluster management overhead, networking, and storage.

So the question becomes: how do you build a system where the GPU only runs when
you actually need it, turns itself off automatically when you are done, and can
be brought back up quickly when you want to use it again? And how do you do all
of this in a way that is automated, reproducible, and safe — meaning you cannot
accidentally break it, leak credentials, or leave it running and get a surprise
bill?

That is exactly what this project solves. It builds a GPU-enabled Kubernetes
cluster on Amazon Web Services that scales the GPU node to zero when idle,
deploys large language models on demand, and manages everything through code
checked into a Git repository. No clicking through the AWS console. No manual
steps that are hard to repeat. Just code, automation, and a 12-minute deploy.

---

## Part 2 — The Building Blocks

Before diving into what was built, it is important to understand the five
technologies that make it work. Each one solves a specific problem, and
understanding why each one was chosen makes the whole system click.

### Terraform — Infrastructure as Code

Terraform is a tool that lets you describe AWS resources in text files and then
create, update, or delete those resources by running a command. Instead of
clicking through the AWS console to create a network, a cluster, and a set of
IAM roles, you write code that describes what you want, and Terraform figures out
how to make it real.

This matters for several reasons. First, the infrastructure is now version
controlled — just like application code. You can see the history of every
change, roll back to a previous version, and review changes in a pull request
before applying them. Second, it is reproducible. Running the same Terraform
code in a fresh AWS account produces the exact same infrastructure. Third, it is
auditable. When something breaks, you can look at the code and understand exactly
what exists and why.

Terraform works by maintaining a state file — a JSON document that records every
resource it manages. When you run terraform apply, Terraform reads the state file,
compares it to the code, figures out the difference, and makes the minimum set of
changes needed to bring reality in line with the code. This state file is stored
in an S3 bucket so that automated pipelines can share it.

State locking is critical when multiple processes might run Terraform at the same
time. This project uses S3-native lock files, a feature available from Terraform
1.10 onwards. When a Terraform run starts, it writes a lock file to S3. Any other
run that tries to start sees the lock and waits or fails. This prevents two
concurrent runs from corrupting the state file.

### Amazon EKS — Managed Kubernetes

Kubernetes is an open-source system for running containerised applications.
Containers are lightweight, isolated processes — think of them as a self-contained
box that includes everything an application needs to run: the code, the runtime,
the libraries, and the configuration. Kubernetes manages scheduling those
containers across a fleet of machines, handles failures, scales workloads up and
down, and manages networking between them.

Amazon EKS, which stands for Elastic Kubernetes Service, is AWS's managed
Kubernetes offering. AWS runs the control plane — the brain of Kubernetes, which
includes the API server, the scheduler, and the distributed state store called
etcd. You run the worker nodes — the actual machines that run your containers.
This division means you never have to worry about patching or scaling the
Kubernetes control plane itself.

This project uses a newer feature called EKS Auto Mode, where AWS also manages
the worker node lifecycle through Karpenter. You define what kinds of nodes you
need, and EKS Auto Mode provisions, configures, and replaces the underlying EC2
instances automatically.

### Karpenter — Intelligent Node Autoscaling

Karpenter is a Kubernetes node autoscaler built by AWS. It watches for pods that
cannot be scheduled because no suitable node exists, and automatically launches
EC2 instances that fit those pods' requirements. When the pods are gone and the
node is idle, Karpenter terminates the instance.

This is the key to the scale-to-zero behaviour. When no model server pod is
running, there is no GPU node. When you start Ollama or vLLM, the pod requests
a GPU. Karpenter sees the pending pod, reads the node pool configuration, picks
an appropriate GPU instance type, and launches it. The pod gets scheduled, the
model loads, and inference starts. When you stop the model server, the pod is
deleted, the GPU becomes idle, and Karpenter removes the node five minutes later.

Karpenter is smarter than older Kubernetes autoscalers because it looks at the
actual pod requirements rather than simple CPU and memory thresholds. It can
choose from multiple instance types and availability zones, prefer spot instances
over on-demand when available, and make fleet-level decisions to minimise cost.

### GitHub Actions — Automated Pipelines

GitHub Actions is an automation platform built into GitHub. You define workflows
in YAML files. Those workflows run on GitHub-hosted virtual machines in response
to events: a pull request, a push to the main branch, or a manual trigger.

This project uses GitHub Actions for everything operational. Creating the cluster,
destroying it, deploying model servers, checking for infrastructure drift — all of
it happens through GitHub Actions workflows. The workflows authenticate to AWS
using OIDC, which eliminates the need for stored credentials entirely.

### OIDC — No Stored Secrets

OpenID Connect, or OIDC, is a protocol for identity federation. The traditional
way to give GitHub Actions access to AWS is to create an IAM user, generate an
access key and secret key, and store them as GitHub secrets. This is risky.
Secrets can be leaked in logs, rotated incorrectly, or forgotten and left active
for years.

OIDC works differently. GitHub acts as an identity provider. When a workflow
runs, GitHub issues a short-lived signed token that proves "this is a run of
workflow X in repository Y on branch Z triggered by event W". AWS verifies the
signature using GitHub's public keys, confirms the claims match the trust policy,
and issues temporary credentials. Those credentials expire when the job ends.
Nothing sensitive is ever stored anywhere.

The trust policy in this project is tightly scoped. The plan role — used for
read-only operations on pull requests — only trusts tokens claiming to come from
a pull request or the main branch. The apply role — used for making changes to
AWS — only trusts tokens claiming to come from the production deployment
environment, which itself requires a human reviewer to approve before the job can
start.

---

## Part 3 — The Architecture in Detail

The infrastructure is split into three separate Terraform stacks. This separation
is intentional. Each stack has its own state file, can be applied independently,
and has a different change frequency and risk profile.

### Stack One — Bootstrap

The bootstrap stack is applied once, locally, by a human with administrator-level
AWS credentials. It creates the foundations that everything else depends on.

The S3 state bucket stores all Terraform state files for the project. It is
versioned, encrypted at rest, requires TLS for all connections, and has a
lifecycle rule that expires old state versions after 90 days. The bucket name
includes the AWS account ID to ensure global uniqueness across all AWS accounts.

The GitHub OIDC provider registers GitHub's token endpoint as a trusted identity
provider in AWS IAM. This is the plumbing that makes keyless authentication
possible.

Two IAM roles are created. The plan role is used by CI on pull requests. It has
AWS's ReadOnlyAccess managed policy, which means it can describe and list any
resource but cannot create, modify, or delete anything. The apply role is used
for deployments. It has PowerUserAccess — a broad policy that covers most AWS
services but explicitly excludes IAM administration — plus a carefully crafted
inline policy that adds back only the specific IAM permissions EKS needs.

The inline IAM policy is worth examining in detail because it demonstrates the
principle of least privilege. The apply role can read any IAM resource. It can
create, delete, and update IAM roles, but only those whose names match the
pattern eks-gpu-star. It can attach and detach role policies, but only on
eks-gpu-star roles, and only for policies whose ARNs match AmazonEKS-star or
AmazonEC2ContainerRegistryPullOnly. And it can call iam:PassRole — the action
required to hand a role to an AWS service — but only on eks-gpu-star roles, and
only to two specific services: eks.amazonaws.com and ec2.amazonaws.com.

That last restriction on PassRole is subtle but important. PassRole is a powerful
permission. It allows you to grant a role to an AWS service, which then acts with
that role's permissions. Without restrictions, a role with PassRole could
potentially grant itself elevated permissions by passing an overly powerful role
to a service. By restricting PassRole to roles matching eks-gpu-star and only to
EKS and EC2 service principals, the attack surface is tightly bounded.

The CI role names themselves — gha-eks-gpu-plan and gha-eks-gpu-apply — do not
start with eks-gpu, so the apply role cannot modify the CI roles. This prevents
a privilege escalation where the apply role changes its own trust policy or
permissions.

### Stack Two — Platform

The platform stack creates the networking and the Kubernetes cluster. It is
applied by GitHub Actions on every deployment.

The VPC has a CIDR block of 10.40.0.0/16, spread across three availability zones.
Private subnets host the EKS worker nodes. Public subnets host the NAT gateway
and any load balancers. The single NAT gateway is a cost-conscious decision —
one NAT gateway costs $0.045 per hour, while having one per availability zone
would cost three times as much. The trade-off is that if the NAT gateway's
availability zone goes down, all nodes lose outbound internet access. For a
learning cluster, that trade-off is acceptable.

The EKS cluster uses Auto Mode with only the general-purpose node pool enabled
by default. The GPU pool is defined in the third stack. This separation means
you can destroy and recreate the GPU configuration without touching the cluster
or the VPC.

CloudWatch logging captures audit and authenticator events for seven days. Audit
logs record every API call to the Kubernetes control plane, which is essential
for security investigation. Seven days is a balance between having enough history
to debug recent issues and not accumulating unnecessary storage costs.

Access entries explicitly grant Kubernetes RBAC permissions to the CI apply role,
the CI plan role, and a local IAM user for kubectl access from a laptop. The
cluster creator is intentionally not given automatic admin access — all access is
explicit and auditable.

### Stack Three — GPU

The GPU stack creates the Karpenter NodePool that governs GPU node provisioning,
the Kubernetes namespace for model servers, and a resource quota that limits what
can run in that namespace.

The NodePool configuration is where Karpenter's intelligence is directed. It
specifies three allowed instance types: g4dn.xlarge, g4dn.2xlarge, and g5.xlarge.
These were chosen after encountering real-world capacity constraints in the
Mumbai region. By listing multiple instance types, Karpenter has nine capacity
pools to try — three instance types across three availability zones — rather than
being stuck waiting for a single instance type to become available.

Both spot and on-demand capacity types are allowed. Karpenter prefers spot
because it is up to 70 percent cheaper. On-demand is the fallback for when spot
capacity is unavailable. The node gets labelled workload:gpu so that model server
pods can target it with a node selector.

The taint nvidia.com/gpu=true:NoSchedule is applied to every GPU node. A taint
is a Kubernetes mechanism that repels pods from a node unless those pods
explicitly declare a toleration for the taint. This ensures that regular
workloads — system pods, monitoring, anything not specifically designed for GPU
use — never accidentally schedule on the expensive GPU node and keep it running
when it should be idle.

The resource quota limits the llm namespace to one GPU and zero load balancers by
default. The load balancer limit was later changed to one when the public NLB for
Cline access was added. The GPU limit means even if someone accidentally creates
multiple GPU-requesting pods, only one will actually get a GPU. The others will
stay pending rather than consuming additional GPU nodes and running up the bill.

---

## Part 4 — The Five Workflows

### CI — The Safety Gate for Every Change

Every pull request to the main branch triggers the CI workflow. It runs four
checks before any merge is allowed.

Format check ensures every Terraform file is formatted according to Terraform's
canonical style. This sounds trivial but prevents debates about whitespace and
makes diffs easier to read.

Validate checks that the Terraform configuration is syntactically correct and
internally consistent. It does not connect to AWS — it just checks that the code
makes sense. Variable references resolve, resource types exist, required
arguments are present.

Lint goes deeper than validate. TFLint checks for AWS-specific issues: instance
types that do not exist, deprecated resource arguments, missing required tags.
It catches mistakes that Terraform's own validation misses.

Security scan uses Trivy to check for misconfigurations rated HIGH or CRITICAL.
Things like S3 buckets with public access enabled, security groups open to the
world, unencrypted storage. The project has a .trivyignore file for findings that
are intentional — like the EKS cluster having a public endpoint, which is
necessary for GitHub Actions runners to reach it.

The plan step runs terraform plan for the platform and GPU stacks using the
plan role. It prints a summary of what would change, which becomes part of the
pull request for reviewers to check.

### Deploy — Bringing the Cluster to Life

The Deploy workflow runs on pushes to main that touch the platform or GPU Terraform
directories, or when triggered manually. The manual trigger includes a region
selector — a dropdown with eight AWS regions, defaulting to us-east-1.

This region selector was added after encountering persistent GPU capacity
shortages in Mumbai. Rather than hardcode a region, the workflow accepts it as
an input and passes it to Terraform as the TF_VAR_region environment variable.
Terraform picks this up automatically and deploys into whichever region was
selected.

State isolation works through per-region S3 paths. Deploying to us-east-1 writes
state to platform/us-east-1/terraform.tfstate. Deploying to ap-south-1 writes to
platform/ap-south-1/terraform.tfstate. The state bucket itself stays in Mumbai —
it does not need to be in the same region as the resources it describes, and
keeping one bucket avoids proliferation.

The workflow has two jobs. The plan job runs immediately and produces the change
summary. The apply job waits for a human to approve the production environment
gate. Only after approval does it actually apply the changes. This human review
step is intentional — it ensures no infrastructure changes happen without
someone seeing what is about to change.

### Destroy — Safe Teardown

The Destroy workflow requires two forms of confirmation: typing eks-gpu-lab into
a text field, and approving the production environment gate. Both are required.
The text confirmation prevents accidentally running it. The environment gate
ensures a human reviews it.

The teardown order matters. Kubernetes workloads must be cleaned up before
Terraform can delete the cluster. If the Ollama deployment is still running when
Terraform tries to delete the VPC, the deletion will fail because there are active
network interfaces attached to load balancers and pod network addresses.

So the workflow first deletes all deployments in the llm namespace, then destroys
the GPU Terraform stack which removes the NodePool and waits for all GPU nodes to
terminate, then destroys the platform stack which removes the cluster and VPC.

The workflow also handles the case where the cluster is already gone — perhaps
it was manually deleted or a previous destroy partially succeeded. It checks
whether the cluster exists before attempting to run kubectl commands, and skips
the GPU layer gracefully if the cluster is not found.

### Model Server — On-Demand Inference

The Model server workflow is the day-to-day operational tool. It takes two inputs:
an action (ollama, vllm, or stop) and a region. It authenticates to AWS, gets
cluster credentials, and runs the model.sh script.

The script stops the other model server first. This is because only one GPU is
available. If Ollama is running and you want to start vLLM, trying to start vLLM
first would leave both competing for the GPU. By stopping the existing server
first, the GPU is freed before the new one starts.

After deploying the manifest, the script waits up to 30 minutes for the rollout
to complete. If it fails, it dumps pod events, node claim status, and container
logs before exiting. This makes debugging much faster — all the relevant
information is in one place in the workflow log.

On success, it runs nvidia-smi inside the container to confirm the GPU is
present and recognised. For Ollama specifically, it also checks the output of
ollama ps to confirm the model loaded onto the GPU and not CPU. Ollama silently
falls back to CPU if no GPU is found — this check catches that subtle failure.

### Drift Check — Keeping Reality Honest

Infrastructure drift happens when someone makes a manual change in the AWS
console or CLI that is not reflected in the Terraform code. Over time, drift
accumulates and the code stops being an accurate description of reality.

The drift check workflow runs terraform plan with a flag that fails if any changes
are detected. If reality matches the code, the plan shows no changes and the
workflow passes. If someone created a security group rule manually, or changed an
instance type through the console, the plan will show those differences and the
workflow fails, alerting the team to investigate.

---

## Part 5 — The Model Servers

### Ollama

Ollama is a simple, self-contained LLM serving tool. It handles model downloads
automatically, manages model lifecycle, and exposes an API that is compatible
with OpenAI's chat completions format. The same code that calls GPT-4 can call
Ollama with minimal changes.

The Kubernetes Deployment for Ollama uses an init container pattern. Before the
main container starts, an init container starts the Ollama server, waits for it
to become ready, and pulls the model. This way the main container starts with the
model already on disk and ready to load into GPU memory.

The deployment uses Recreate strategy instead of RollingUpdate. Normally
Kubernetes updates deployments by starting new pods before stopping old ones —
this gives zero-downtime rollouts. But with only one GPU, this would leave both
the old and new pods competing for the same GPU. The new pod would stay pending
until the old one was deleted. Recreate stops the old pod first, then starts the
new one. There is a brief outage during updates, but that is acceptable given
there is only one GPU.

### vLLM

vLLM is a production-grade inference engine built for high throughput. It
implements an optimisation called PagedAttention that manages GPU memory more
efficiently than naive implementations, allowing more concurrent requests to be
processed.

The configuration in this project includes several important tunings. The dtype
is set to float16 because the NVIDIA T4 does not natively support bfloat16.
Using the wrong data type would cause an error at startup. The maximum model
length is capped at 2048 tokens to reduce GPU memory usage. GPU memory
utilisation is set to 85 percent, leaving headroom for CUDA runtime overhead.

The enableServiceLinks setting is false. By default, Kubernetes injects
environment variables for every service in a namespace. One of those variables
would be VLLM_PORT. vLLM reads VLLM_PORT as its own configuration setting and
interprets the Kubernetes-injected value incorrectly, causing it to fail. Disabling
service links prevents this injection entirely.

vLLM uses a startup probe with a 15-minute timeout because the first startup
requires downloading the model from HuggingFace, which can take several minutes
on a fresh pod. Regular liveness and readiness probes take over after startup
completes.

---

## Part 6 — Real Problems, Real Solutions

This section is the most valuable part of the entire guide. Real infrastructure
projects do not go smoothly. Understanding how to diagnose and fix problems is
more important than knowing the happy path. Every problem here was encountered
and solved while building this exact project.

### The PassRole Problem

The first deploy attempt failed with an access denied error. The message said the
apply role was not authorised to perform iam:PassRole on the EKS node role.

The apply role had a PassRole statement, but it was restricted to passing roles
only to the eks.amazonaws.com service principal. The assumption was that EKS
would need this to create the cluster and attach the node role.

What was not known was that EKS Auto Mode makes two separate PassRole calls. The
first is to eks.amazonaws.com when creating the cluster. The second is to
ec2.amazonaws.com when Karpenter actually launches EC2 instances for the node
pools. The node IAM role's trust policy confirms this — it trusts ec2.amazonaws.com
to assume it, because EC2 instances need to assume the role to get their
Kubernetes node credentials.

The fix was simple: add ec2.amazonaws.com to the iam:PassedToService condition
values. The lesson is that when EKS creates infrastructure, it does not make all
its IAM calls through one service principal. The EKS service sets up the cluster,
but EC2 is ultimately the service launching the instances.

### The Quota Approval Problem

After fixing the PassRole issue, the cluster deployed successfully. But when
trying to start the model server, the GPU pod stayed in Pending state indefinitely.
The events showed VcpuLimitExceeded — the EC2 quota for Running On-Demand G and
VT instances was zero.

This is a default on new AWS accounts. G-family instances, which include the GPU
types like g4dn, are quota-gated at zero vCPUs to prevent new accounts from
accidentally running expensive hardware. The quota must be explicitly increased
by opening a support case.

The quota increase request was submitted through the AWS Service Quotas console.
But it sat in pending status for days. The reason was that the support case was
auto-generated with no use-case description — just "this support case was created
by Service Quotas". AWS requires a business justification before approving GPU
quota increases, and without one the case sits unreviewed.

After adding a proper justification — explaining EKS Auto Mode, LLM inference,
single g4dn.xlarge, scale-to-zero, learning and development purpose — the quota
was approved. The lesson is that when requesting resource quota increases,
especially for expensive compute like GPUs, always include a clear use case. The
AWS team reviewing the request needs to understand what you are trying to do.

### The Capacity Problem

Quota approved, but the pod still would not start. This time the error was
different: InsufficientInstanceCapacity. AWS has the quota recorded but does not
have physical hardware available in any availability zone in the region.

This is a fundamentally different problem from quota. Quota is an account-level
limit that AWS can raise instantly by updating a database record. Physical
capacity requires actual hardware to be available in a specific data centre. The
Mumbai region — ap-south-1 — has historically constrained GPU inventory.

Three changes were made to work around this. First, additional instance types
were added to the NodePool: g4dn.2xlarge and g5.xlarge alongside the original
g4dn.xlarge. This gives Karpenter nine capacity pools to try — three instance
types across three availability zones — instead of three. Second, spot capacity
was added alongside on-demand. Spot instances draw from a separate capacity pool
and are often available when on-demand is not. Third, when spot and on-demand
were both exhausted in Mumbai, the decision was made to support multiple regions
through a workflow input, defaulting to us-east-1 which has the deepest GPU
inventory.

The lesson is that GPU availability in AWS is not uniform across regions.
us-east-1 and us-west-2 have the most GPU inventory. Smaller regions like
ap-south-1 frequently have shortages. Always design GPU workloads to allow
multiple instance types and multiple availability zones, and consider spot in
addition to on-demand.

### The Karpenter Label Problem

After adding the instance type fallbacks, the pod started being nominated for
nodes but then failed scheduling with a message about label "workload" having
unknown values.

The GPU node pool is configured to label every node it launches with
workload:gpu. The pod uses nodeSelector: workload: gpu to target GPU nodes.
This should work — the node has the label, the pod wants the label. But Karpenter
was not making the connection.

The issue is that Karpenter distinguishes between node labels — attributes applied
to a node after it is launched — and scheduling requirements — constraints that
Karpenter uses to decide which node pool should handle a pod. For Karpenter to
use a custom label as a scheduling signal, that label must be declared as a
requirement in the NodePool spec, not just as a template label.

The fix was to add a requirement to the NodePool:

```yaml
- key: workload
  operator: In
  values: ["gpu"]
```

This tells Karpenter: this node pool owns pods that request workload:gpu.
Without this declaration, Karpenter sees the node selector on the pod but does
not know which node pool should satisfy it, so it reports the label as having
unknown values.

### The Commit Hash Typo

When refactoring the workflows to add the region selector, the actions/checkout
commit hash was retyped manually instead of copied. Two characters were wrong.
The result was that every workflow failed at the very first step — Set up job —
with an error saying the action version could not be found.

GitHub Actions best practice is to pin actions to their commit hash rather than
a version tag. Version tags like v4 are mutable pointers — the repository owner
can move them to point to different code. A commit hash is immutable. If the
action's repository is compromised, the compromised code cannot be injected into
existing workflows that pin to a specific hash. But this security benefit comes
with the operational cost that hashes must be copied exactly.

The fix was a single sed command to find and replace all occurrences of the wrong
hash across all affected workflow files simultaneously.

### The Missing Backend Config Problem

The most recent issue came from the region-selector refactor. Making the backend
configuration dynamic required removing the hardcoded bucket, key, and region
from the Terraform versions files and passing them at init time via
-backend-config flags. The plan-summary.sh script was updated correctly with all
five required flags. But the deploy.yml workflow's apply step was only updated
with two of them — key and region — leaving out bucket, encrypt, and use_lockfile.

Terraform's S3 backend requires at minimum a bucket name. Without it, init fails
immediately with "Missing Required Value — The attribute bucket is required."

The fix was to add the missing flags to both the deploy and destroy workflows.
The lesson is that when backend configuration is split between a script and a
workflow, they can easily get out of sync. Centralising backend config in one
place — either always in the script or always in the workflow — is safer.

---

## Part 7 — Choosing the Right Model

The project initially used TinyLlama, a 1.1-billion parameter model. It is
tiny — about 600 megabytes — and loads instantly. It was a good choice for
proving the infrastructure works and for keeping costs minimal during the many
debugging sessions.

But TinyLlama has no support for tool calling. Tool calling is the mechanism by
which AI coding assistants like Cline send structured function calls to the model.
Cline uses tools to ask clarifying questions, read files, write code, and run
commands. Without tool support, the model returns raw JSON function call
definitions instead of executing them, which is useless for coding assistance.

The switch to llama3.1:8b — a 4.7-gigabyte model — fixes this. llama3.1:8b
supports tool calling and is capable enough for useful coding assistance. It fits
comfortably on the T4's 16 gigabytes of GPU memory.

The first inference request after startup takes about 30 seconds because the
model has to be loaded from disk into GPU memory. After that first load,
subsequent requests are fast. This initial delay is normal and expected.

For production coding assistance, frontier models like Claude Sonnet or GPT-4o
are significantly more capable than any 8-billion parameter model running
locally. The value of running llama3.1:8b locally is privacy — your code never
leaves your AWS account — and learning — you understand every layer of the system
from the GPU hardware to the API response.

---

## Part 8 — Accessing the Model

### Port Forwarding

The simplest way to access the Ollama API from a laptop is kubectl port-forward.
This creates an encrypted tunnel from a local port on your machine through the
Kubernetes API server to the pod. It requires no changes to the cluster and has
no security implications.

```bash
kubectl port-forward -n llm service/ollama 11434:11434
```

After this command, any request to localhost:11434 is forwarded to the Ollama
pod. This approach is ephemeral — it only works while the command is running —
and it requires the laptop to have kubectl configured with cluster credentials.

### Public Load Balancer

For more permanent access, a Network Load Balancer can be provisioned by creating
a Kubernetes Service of type LoadBalancer. AWS detects this service and
automatically provisions an NLB, configures target groups pointing at the pod's
IP address, and updates DNS.

The ollama-public service uses annotations to control NLB behaviour. The
aws-load-balancer-type annotation set to external tells the AWS Load Balancer
Controller to create an NLB rather than a classic load balancer. The
aws-load-balancer-scheme set to internet-facing makes it publicly accessible. The
aws-load-balancer-nlb-target-type set to ip routes traffic directly to pod IP
addresses rather than to node IP addresses, which is more efficient.

The loadBalancerSourceRanges field restricts access to a single IP address —
specifically the public IP of the laptop being used. This is critical because
Ollama has no built-in authentication. Without this restriction, anyone who
discovered the NLB hostname could send inference requests and run up your AWS
bill.

The NLB hostname changes every time the service is recreated — which happens on
every new deployment. This means the Base URL in Cline must be updated after
each session. This is a known limitation of the current design.

---

## Part 9 — Cost Management in Practice

The cost structure of this project is worth understanding in detail because the
decisions made here apply to any cloud infrastructure project.

The EKS control plane costs exactly 10 cents per hour, 24 hours a day, every
day the cluster exists. There is no discount for idle time. This is the baseline
cost of having a Kubernetes cluster at all.

The NAT gateway costs 4.5 cents per hour plus data processing fees. Every byte
that passes from a private subnet node to the internet goes through the NAT
gateway and is charged. On a cluster with active workloads pulling container
images and downloading model weights, this adds up.

The GPU node costs between 16 and 53 cents per hour depending on whether spot
or on-demand pricing applies. But it only costs anything when a model server pod
is scheduled. An idle cluster with no model server running has zero GPU cost.

The practical implication is clear: destroy the cluster between sessions. A
cluster sitting idle overnight accumulates about $3.50 in control plane and NAT
gateway costs with no benefit. The Deploy workflow brings everything back in
about 12 minutes. The trade-off is 12 minutes of setup time in exchange for
eliminating unnecessary spend.

The Destroy workflow is designed to make this habit easy. It requires typing the
cluster name as confirmation, approving the production environment gate, and
selecting the region. After that it tears everything down automatically. The
bootstrap resources — the state bucket and IAM roles in Mumbai — cost less than
one cent per month and are intentionally left in place so future sessions do not
require repeating the first-time setup.

---

## Part 10 — The Region Strategy

### Why Mumbai Became Problematic

The project was originally designed for ap-south-1, the Mumbai region. Mumbai is
geographically close and has lower network latency for users in India. But Mumbai
has limited GPU inventory. Even with quota approved, g4dn.xlarge instances were
frequently unavailable across all three availability zones simultaneously.

This is not a Mumbai-specific problem — it reflects the general principle that
GPU hardware is scarce. AWS has more GPU inventory in us-east-1 and us-west-2
because those regions have the most data centres and the most hardware investment.
Smaller or newer regions have less redundant inventory.

### The Region Selector Solution

Rather than hardcode us-east-1 as a replacement for Mumbai, the project was
refactored to support any of eight regions through a workflow input. The solution
has three parts.

First, the Terraform backend configuration was made dynamic. The versions files
for the platform and GPU stacks now have an empty backend "s3" {} block. All
five required backend configuration values — bucket, key, region, encrypt, and
use_lockfile — are passed at terraform init time through -backend-config flags.
The key includes the target region: platform/us-east-1/terraform.tfstate for a
us-east-1 deployment, platform/ap-south-1/terraform.tfstate for Mumbai.

Second, the TF_VAR_region environment variable passes the selected region to
Terraform so it deploys into the correct region.

Third, the GitHub Actions aws-region configuration uses the selected region so
that the workflow authenticates to the correct regional endpoint.

This design means you can have clusters in multiple regions simultaneously, each
with its own independent state, using the same codebase and the same state bucket.

---

## Part 11 — Security in Depth

Security was considered at every layer of this project, not as an afterthought.

GitHub Actions are pinned to commit hashes rather than version tags. This
prevents supply chain attacks where a compromised action repository changes what
code runs in your pipelines.

The production environment in GitHub requires a human reviewer before any
deployment can proceed. This means even if someone pushes malicious Terraform
code to the main branch, it cannot be applied automatically — a human must
approve the deployment.

Pod security standards enforce the baseline policy on the llm namespace. This
blocks privileged containers, prevents root escalation, and requires seccomp
profiles. Both model server pods drop all Linux capabilities and disallow
privilege escalation.

Service account tokens are not mounted in either model server pod. By default,
Kubernetes mounts a token that can be used to call the Kubernetes API. Since
model servers do not need Kubernetes API access, mounting the token is unnecessary
attack surface. Disabling it follows the principle of minimal exposure.

Service links are disabled in both model server pods. Kubernetes normally injects
environment variables describing every service in the namespace. This information
is not needed by the model servers and leaks internal cluster topology. For vLLM
specifically, the injected VLLM_PORT variable would cause the model server to
misconfigure itself — a concrete harm avoided by this setting.

The S3 state bucket policy denies all connections that do not use TLS. State
files contain resource attributes that could include sensitive values like
generated passwords or certificate data. Requiring TLS ensures this data is
never transmitted unencrypted.

The apply role cannot modify itself or the plan role. The role naming pattern
ensures this: CI roles start with gha-eks-gpu, while the apply role can only
modify roles matching eks-gpu-star. Since gha-eks-gpu does not match eks-gpu-star,
the CI roles are protected from modification by the apply role.

---

## Part 12 — The Complete Session Workflow

Understanding the full lifecycle of a session brings together everything covered
in this guide.

Before the first session ever, the bootstrap stack was applied locally. This
created the S3 state bucket, the GitHub OIDC provider, and the two CI roles.
The repository variables AWS_PLAN_ROLE_ARN and AWS_APPLY_ROLE_ARN were set to
point at the apply and plan role ARNs. The production environment was configured
in GitHub with a required reviewer and deployment restricted to the main branch.
A quota increase for G-instance types was requested in the target region.

At the start of a session, the Deploy workflow is triggered manually from the
GitHub Actions tab. The region us-east-1 is selected from the dropdown. The plan
job runs immediately, showing what Terraform will create. When the apply job
reaches the production environment gate, it pauses and waits. The required
reviewer — you — approves the deployment. Terraform applies the platform stack,
creating the VPC and EKS cluster. Then it applies the GPU stack, creating the
node pool, namespace, and quota. After about 12 minutes, the cluster is ready.

The Model server workflow is triggered with the ollama action and us-east-1
region. After production environment approval, the workflow authenticates to AWS,
gets cluster credentials, and runs the model script. The script applies the
Ollama Kubernetes manifest. The pod is created in the llm namespace. Karpenter
sees the pending pod requesting a GPU. It selects a g4dn.xlarge or g5.xlarge
in whichever availability zone has capacity. EC2 launches the instance. The node
joins the cluster. The pod is scheduled. The init container pulls llama3.1:8b.
The main container starts. The model loads into GPU memory. The workflow confirms
the GPU with nvidia-smi. It sends a test inference request. The model responds.
The NLB is provisioned. The workflow prints PASS.

The NLB hostname is now available. The Base URL in Cline is updated. Coding
assistance requests flow from VS Code through the NLB to the Ollama pod to the
GPU and back.

When the session is done, the Model server workflow is triggered with the stop
action. Ollama is deleted. The GPU becomes idle. Five minutes later Karpenter
removes the GPU node. The Destroy workflow is triggered with the confirmation
text and region. After production approval, it removes the Kubernetes workloads,
waits for nodes to drain, destroys the GPU Terraform stack, then destroys the
platform stack. VPC and cluster are gone. Billing for the expensive resources
stops.

The state files in S3 are now empty. The bootstrap resources continue to exist,
costing essentially nothing. When the next session begins, the exact same process
repeats. The cluster is always fresh. The configuration is always exactly what
the code says it should be.

---

## Part 13 — What This Project Teaches

This project is a microcosm of how modern cloud infrastructure is built and
operated at scale. Every concept here — Infrastructure as Code, GitOps, least
privilege IAM, Kubernetes node autoscaling, ephemeral infrastructure, supply
chain security — applies directly to how companies like Netflix, Airbnb, and
Spotify operate their cloud infrastructure, just at a much larger scale.

Understanding Terraform and Kubernetes together is one of the most valuable
skill combinations in cloud engineering today. Terraform handles the provisioning
of cloud resources. Kubernetes handles the orchestration of workloads on those
resources. The two tools complement each other perfectly.

Understanding OIDC and the principle of no stored credentials is increasingly
important as cloud security matures. The era of long-lived access keys stored
in secret managers is giving way to identity federation and short-lived tokens.

Understanding GPU infrastructure — how GPUs are provisioned, how workloads target
them, how costs are managed, how capacity constraints affect design — is uniquely
valuable as AI workloads become central to every organisation's technology stack.

And understanding how to debug real problems — reading error messages carefully,
forming hypotheses about root causes, making targeted fixes, and learning from
each failure — is the skill that separates engineers who can build things from
those who can only follow tutorials.

This project demonstrates all of these skills working together in a real,
deployable system. Every line of code, every workflow, every IAM policy, and
every Kubernetes manifest was written for a reason, debugged when it broke, and
refined based on what was learned. That is how real infrastructure is built.
