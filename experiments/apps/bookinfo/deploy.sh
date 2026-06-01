#!/bin/bash
# ============================================================
# Bookinfo Deploy/Teardown for OCAS Experiments
#
# Deploys Istio Bookinfo into the 'application' namespace
# (same namespace as Online Boutique for OCAS compatibility).
#
# Usage:
#   ./deploy.sh          — Deploy Bookinfo
#   ./deploy.sh teardown — Remove Bookinfo
# ============================================================

set -e

NAMESPACE="application"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Colors
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
NC='\033[0m'
log()  { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()   { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }

# ============================================================
# Teardown
# ============================================================
teardown() {
    log "Tearing down Bookinfo from namespace '$NAMESPACE'..."
    
    # Delete the bookinfo resources
    kubectl delete -f https://raw.githubusercontent.com/istio/istio/master/samples/bookinfo/platform/kube/bookinfo.yaml \
        -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    
    # Delete the external service
    kubectl delete svc productpage-external -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    
    # Delete chaos mesh rules
    kubectl delete networkchaos aws-to-gcp gcp-to-aws -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    
    # Wait for pods to terminate
    log "Waiting for pods to terminate..."
    sleep 15
    
    ok "Bookinfo teardown complete."
}

# ============================================================
# Deploy
# ============================================================
deploy() {
    log "Deploying Istio Bookinfo into namespace '$NAMESPACE'..."

    # Ensure namespace exists and has Istio injection
    kubectl create namespace "$NAMESPACE" 2>/dev/null || true
    kubectl label namespace "$NAMESPACE" istio-injection=enabled --overwrite

    # Deploy Bookinfo
    log "Applying Bookinfo manifests..."
    kubectl apply -f https://raw.githubusercontent.com/istio/istio/master/samples/bookinfo/platform/kube/bookinfo.yaml \
        -n "$NAMESPACE"

    # Create a LoadBalancer service for productpage (needed for Locust)
    log "Creating external LoadBalancer service for productpage..."
    cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: productpage-external
  namespace: $NAMESPACE
spec:
  type: LoadBalancer
  selector:
    app: productpage
  ports:
  - port: 80
    targetPort: 9080
    protocol: TCP
EOF

    # Wait for all pods to be ready
    log "Waiting for all Bookinfo pods to be ready..."
    kubectl wait --for=condition=ready pod -l app=productpage -n "$NAMESPACE" --timeout=120s || true
    kubectl wait --for=condition=ready pod -l app=details -n "$NAMESPACE" --timeout=120s || true
    kubectl wait --for=condition=ready pod -l app=reviews -n "$NAMESPACE" --timeout=120s || true
    kubectl wait --for=condition=ready pod -l app=ratings -n "$NAMESPACE" --timeout=120s || true
    sleep 10

    ok "All Bookinfo pods ready."

    # Label pods with sim-region for Chaos Mesh
    log "Labeling pods with sim-region..."
    LABEL_SCRIPT="$SCRIPT_DIR/../../scripts/label_pods_region.sh"
    if [ -f "$LABEL_SCRIPT" ]; then
        bash "$LABEL_SCRIPT" "$NAMESPACE"
    else
        warn "label_pods_region.sh not found at $LABEL_SCRIPT, trying alternate path..."
        bash "$SCRIPT_DIR/../../../experiments/scripts/label_pods_region.sh" "$NAMESPACE" 2>/dev/null || true
    fi

    # Apply Chaos Mesh latency rules
    CHAOS_YAML="$SCRIPT_DIR/../../chaos-mesh-latency.yaml"
    if [ -f "$CHAOS_YAML" ]; then
        log "Applying Chaos Mesh latency rules..."
        kubectl apply -f "$CHAOS_YAML"
        sleep 10
        ok "Chaos Mesh rules applied."
    else
        warn "Chaos Mesh YAML not found at $CHAOS_YAML"
    fi

    # Get external IP
    log "Waiting for LoadBalancer IP..."
    for i in $(seq 1 30); do
        EXTERNAL_IP=$(kubectl get svc productpage-external -n "$NAMESPACE" \
            -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
        if [ -n "$EXTERNAL_IP" ]; then
            break
        fi
        sleep 5
    done

    echo ""
    ok "Bookinfo deployed successfully!"
    echo ""
    echo "  Services:"
    kubectl get deployments -n "$NAMESPACE" --no-headers | awk '{printf "    %s (%s/%s ready)\n", $1, $2, $2}'
    echo ""
    echo "  External URL: http://${EXTERNAL_IP:-pending}:80/productpage"
    echo "  Test with:    curl http://${EXTERNAL_IP:-pending}:80/productpage"
    echo ""
    echo "  Pod count: $(kubectl get pods -n $NAMESPACE --no-headers | wc -l)"
}

# ============================================================
# Main
# ============================================================
case "${1:-deploy}" in
    teardown|remove|delete)
        teardown
        ;;
    deploy|install|*)
        deploy
        ;;
esac
