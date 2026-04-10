#!/bin/bash
# ============================================================
# Label all pods in a namespace with sim-region from their node
#
# WHY: Chaos Mesh v2.6.2's nodeSelectors silently fails to select
# pods for NetworkChaos injection. We use labelSelectors instead,
# which requires each pod to carry a sim-region label matching
# its hosting node's sim-region label.
#
# WHEN TO CALL: After any operation that creates new pods:
#   - Initial deployment
#   - kubectl rollout restart
#   - HPA scale-up
#   - Descheduler eviction + reschedule
#
# Usage: ./label_pods_region.sh <NAMESPACE>
# ============================================================

NAMESPACE="${1:-application}"

echo "🏷️  Labeling pods in namespace '$NAMESPACE' with sim-region from their nodes..."

LABELED=0
SKIPPED=0

kubectl get pods -n "$NAMESPACE" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.nodeName}{"\n"}{end}' | while IFS=$'\t' read -r pod node; do
  if [ -z "$pod" ] || [ -z "$node" ]; then continue; fi
  
  # Get the sim-region label from the node
  region=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.sim-region}' 2>/dev/null)
  
  if [ -n "$region" ]; then
    kubectl label pod "$pod" -n "$NAMESPACE" sim-region="$region" --overwrite 2>/dev/null
    echo "  ✅ $pod → sim-region=$region (node: $node)"
    LABELED=$((LABELED + 1))
  else
    echo "  ⚠️  $pod on $node has no sim-region label (infra node?), skipping."
    SKIPPED=$((SKIPPED + 1))
  fi
done

echo "✅ Pod labeling done."

# Also refresh the Chaos Mesh rules to pick up new pods
echo "🔄 Refreshing Chaos Mesh rules to pick up newly labeled pods..."
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHAOS_YAML="$SCRIPT_DIR/../chaos-mesh-latency.yaml"

if [ -f "$CHAOS_YAML" ]; then
  kubectl delete networkchaos aws-to-gcp gcp-to-aws -n "$NAMESPACE" --ignore-not-found 2>/dev/null
  sleep 3
  kubectl apply -f "$CHAOS_YAML"
  echo "✅ Chaos Mesh rules re-applied."
  
  # Verify selection
  sleep 10
  AWS_SEL=$(kubectl get networkchaos aws-to-gcp -n "$NAMESPACE" -o jsonpath='{.status.conditions[?(@.type=="Selected")].status}' 2>/dev/null)
  GCP_SEL=$(kubectl get networkchaos gcp-to-aws -n "$NAMESPACE" -o jsonpath='{.status.conditions[?(@.type=="Selected")].status}' 2>/dev/null)
  if [ "$AWS_SEL" == "True" ] && [ "$GCP_SEL" == "True" ]; then
    echo "🎉 Chaos Mesh latency injection ACTIVE (100ms × 2 = 200ms RTT)"
  else
    echo "⚠️  Chaos Mesh selection status: aws-to-gcp=$AWS_SEL, gcp-to-aws=$GCP_SEL"
  fi
else
  echo "⚠️  Chaos YAML not found at $CHAOS_YAML, skipping rule refresh."
fi
