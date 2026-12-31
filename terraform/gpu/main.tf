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
              values   = ["spot", "on-demand"]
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
      "services.loadbalancers"  = "0"
    }
  }
}
