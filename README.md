# EKS GPU Cluster

A small, low-cost Amazon EKS cluster for learning LLM inference on GPUs, using
Ollama and vLLM with TinyLlama.

- **Infrastructure:** Terraform
- **CI/CD:** GitHub Actions with OIDC (no stored AWS keys)
- **Region:** `ap-south-1`
- **Compute:** EKS Auto Mode with a GPU node pool that scales to zero

## Layout

| Path | Purpose |
|---|---|
| `terraform/bootstrap` | State bucket, GitHub OIDC and CI roles |
| `terraform/platform` | VPC and EKS cluster |
| `terraform/gpu` | GPU node pool, namespace and quota |
| `k8s` | Ollama and vLLM deployments |
| `scripts` | Plan summary and model server test |
| `.github/workflows` | CI, deploy, model server, drift check and destroy |

See the [runbook](docs/runbook.md) for setup, daily use, costs and troubleshooting.

> **Cost warning:** the cluster is billed while it exists, even with no GPU node.
> Run the **Destroy** workflow after each session.
