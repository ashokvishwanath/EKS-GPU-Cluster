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
