# Runbook

## Architecture

| Stack | Contents | Applied by |
|---|---|---|
| `terraform/bootstrap` | State bucket, GitHub OIDC, CI roles, optional budget | Local AWS CLI |
| `terraform/platform` | VPC, NAT gateway, EKS Auto Mode cluster, access entries | GitHub Actions |
| `terraform/gpu` | GPU node pool, `llm` namespace, GPU quota | GitHub Actions |

The GPU pool allows one `g4dn.xlarge` (NVIDIA T4, 16 GB). A node starts only
when a model server requests a GPU, and is removed after about five idle minutes.

## First-time bootstrap

Do this before merging the first infrastructure pull request.

1. Create the `production` environment in GitHub, with a required reviewer and
   deployments limited to `main`.
2. Apply the bootstrap stack. The email is optional and must not be committed.

   ```bash
   cd terraform/bootstrap
   export TF_VAR_alert_email="you@example.com"
   terraform init
   terraform apply
   ```

3. Add `terraform/bootstrap/backend.tf`, then run `terraform init -migrate-state`:

   ```hcl
   terraform {
     backend "s3" {
       bucket       = "eks-gpu-tfstate-787178085143-ap-south-1"
       key          = "bootstrap/terraform.tfstate"
       region       = "ap-south-1"
       encrypt      = true
       use_lockfile = true
     }
   }
   ```

4. Set the repository variables:

   ```bash
   gh variable set AWS_PLAN_ROLE_ARN --body "$(terraform output -raw plan_role_arn)"
   gh variable set AWS_APPLY_ROLE_ARN --body "$(terraform output -raw apply_role_arn)"
   ```

Keep `TF_VAR_alert_email` set on later bootstrap applies, or the budget is removed.

## Each session

Run these from the GitHub Actions tab on `main`. All but the drift check need
approval on the `production` environment.

1. **Deploy** creates the cluster.
2. **Model server** with `ollama` or `vllm` starts that server and tests it.
3. Use the model from your Mac:

   ```bash
   aws eks update-kubeconfig --region ap-south-1 --name eks-gpu-lab
   kubectl port-forward -n llm service/ollama 11434:11434   # or service/vllm 8000:8000
   curl http://localhost:11434/v1/chat/completions \
     -H 'Content-Type: application/json' \
     -d '{"model":"tinyllama","messages":[{"role":"user","content":"Hello"}]}'
   ```

4. **Model server** with `stop` releases the GPU.
5. **Destroy** removes the cluster and VPC. Type `eks-gpu-lab` to confirm.

## Cost

Approximate On-Demand prices in `ap-south-1`, excluding tax, storage, logs and
data transfer:

| State | Per hour |
|---|---|
| Cluster with a GPU node | $1.01 |
| Cluster, GPU scaled to zero | $0.39 |
| Destroyed | State storage only |

Stopping the model does not stop the cluster and NAT charges. Run **Destroy**.

## Troubleshooting

| Symptom | Check |
|---|---|
| GPU pod stays `Pending` | `kubectl describe pod -n llm`, then `kubectl describe nodeclaims` |
| `VcpuLimitExceeded` | The EC2 "Running On-Demand G and VT instances" quota must be at least 4 |
| `InsufficientInstanceCapacity` | Retry later, or add `g6.xlarge` to `gpu_instance_types` |
| `exceeded quota` | The other model server is still running; run **Model server** with `stop` |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | Compare the role trust policy with `gh api repos/OWNER/REPO/actions/oidc/customization/sub` |
| State lock error | Confirm no run is active, then `terraform force-unlock LOCK_ID` |
| Destroy stalls on the VPC | Look for leftover network interfaces or load balancers in the VPC |
