# EKS GPU Cluster

A small, low-cost Amazon EKS cluster for learning LLM inference on GPUs, using
Ollama and vLLM with TinyLlama.

- **Infrastructure:** Terraform
- **CI/CD:** GitHub Actions with OIDC (no stored AWS keys)
- **Region:** `ap-south-1`
- **Compute:** EKS Auto Mode with a GPU node pool that scales to zero

> **Status:** under construction. Changes are made through pull requests.
