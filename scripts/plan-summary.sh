#!/usr/bin/env bash
# Plans a stack and prints only resource actions, because CI logs are public.
# Usage: scripts/plan-summary.sh <platform|gpu> [--fail-on-changes]
set -euo pipefail

stack=${1:?usage: plan-summary.sh <platform|gpu> [--fail-on-changes]}
mode=${2:-}
cluster=eks-gpu-lab
dir="$(cd "$(dirname "$0")/.." && pwd)/terraform/$stack"

# The GPU stack talks to the Kubernetes API, so it can't plan without a cluster.
if [[ $stack == gpu ]]; then
  if ! out=$(aws eks describe-cluster --name "$cluster" 2>&1); then
    if grep -q ResourceNotFoundException <<<"$out"; then
      echo "Cluster $cluster does not exist yet; skipping the GPU plan."
      exit 0
    fi
    echo "$out" >&2
    exit 1
  fi
fi

log=$(mktemp)
trap 'rm -f "$log"' EXIT

terraform -chdir="$dir" init -input=false -lockfile=readonly >/dev/null

code=0
terraform -chdir="$dir" plan -input=false -lock=false -no-color -detailed-exitcode >"$log" 2>&1 || code=$?

if [[ $code -eq 1 ]]; then
  grep -A12 'Error:' "$log" >&2 || tail -20 "$log" >&2
  exit 1
fi

summary=$(grep -E '^  # .* (will be|must be) |^Plan:|^No changes' "$log" || true)
printf '%s plan\n%s\n' "$stack" "$summary"

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  # shellcheck disable=SC2016 # Literal Markdown fences.
  printf '### %s plan\n```text\n%s\n```\n' "$stack" "$summary" >>"$GITHUB_STEP_SUMMARY"
fi

if [[ $code -eq 2 && $mode == --fail-on-changes ]]; then
  echo "Drift detected in $stack." >&2
  exit 2
fi
