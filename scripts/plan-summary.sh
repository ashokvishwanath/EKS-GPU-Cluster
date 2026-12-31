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
state_bucket="eks-gpu-tfstate-787178085143-ap-south-1"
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
