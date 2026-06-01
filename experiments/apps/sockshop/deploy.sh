#!/bin/bash
# ============================================================
# SockShop Deployment Script
#
# Deploys Weaveworks Sock Shop into the 'application' namespace
# with LoadBalancer for Locust, Chaos Mesh sim-region labels,
# and PERMISSIVE Istio mTLS so HTTP services get Istio telemetry
# while DBs (no sidecar) can still receive plain TCP connections.
#
# Sidecar Strategy:
#   inject=true  : front-end, carts, catalogue, orders, payment,
#                  queue-master, shipping, user
#   inject=false : carts-db, catalogue-db, orders-db, user-db,
#                  session-db, rabbitmq  (non-HTTP protocols)
#
# Usage:
#   ./deploy.sh deploy     — Fresh install
#   ./deploy.sh teardown   — Remove Sock Shop (keep namespace)
#   ./deploy.sh redeploy   — Teardown + Deploy
#   ./deploy.sh label      — Re-apply sim-region labels only
#   ./deploy.sh verify     — Check Istio sidecar status & telemetry
# ============================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$SCRIPT_DIR/../../.."
NAMESPACE="application"
MANIFEST="$SCRIPT_DIR/sockshop.yaml"
ISTIO_MANIFEST="$SCRIPT_DIR/sockshop-istio-permissive.yaml"
LABEL_SCRIPT="$PROJECT_DIR/experiments/scripts/label_pods_region.sh"

GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()  { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $*"; }
ok()   { echo -e "${GREEN}[✓]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*"; exit 1; }

# ──────────────────────────────────────────────────
teardown() {
    log "Tearing down Sock Shop from namespace: $NAMESPACE"
    kubectl delete -f "$MANIFEST" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    kubectl delete svc frontend-external -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    # Clean up Istio policy
    kubectl delete -f "$ISTIO_MANIFEST" --ignore-not-found 2>/dev/null || true

    log "Waiting for pods to terminate..."
    local waited=0
    while kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | grep -qv "ocas-topology-probe\|test-pod"; do
        sleep 5; waited=$((waited+5))
        [ $waited -ge 120 ] && { warn "Pods slow to terminate — continuing."; break; }
    done
    ok "Sock Shop torn down."
}

# ──────────────────────────────────────────────────
verify() {
    log "=== SockShop Istio Sidecar Status ==="
    echo ""
    kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | \
        grep -v "ocas-topology-probe\|test-pod" | \
        awk '{
            split($2, a, "/");
            if (a[2]=="2") inject="[Istio injected 2/2]";
            else inject="[no sidecar  1/1]";
            printf "  %-45s  %s  %s\n", $1, $3, inject
        }'
    echo ""
    echo "Expected with Istio (2/2): carts, catalogue, front-end, orders, payment, queue-master, shipping, user"
    echo "Expected without (1/1):   carts-db, catalogue-db, orders-db, user-db, session-db, rabbitmq"
    echo ""
    log "Checking Prometheus for SockShop istio_requests_total data..."
    PROM_URL="${PROMETHEUS_URL:-http://prometheus.istio-system.svc.cluster.local:9090}"
    QUERY='sum(rate(istio_requests_total{destination_service_namespace="application"}[1m])) by (source_app, destination_app)'
    result=$(kubectl exec -n istio-system deploy/prometheus 2>/dev/null -- \
        wget -qO- "http://localhost:9090/api/v1/query?query=$(python3 -c "import urllib.parse; print(urllib.parse.quote('$QUERY'))" 2>/dev/null)" | \
        python3 -c "import json,sys; d=json.load(sys.stdin); [print(r['metric']['source_app'],'->',r['metric']['destination_app'],r['value'][1]) for r in d['data']['result']]" 2>/dev/null) || result=""
    if [ -n "$result" ]; then
        ok "Prometheus has SockShop service traffic data:"
        echo "$result" | head -10
    else
        warn "No Prometheus data yet — send some traffic first, or check after 2-3 minutes."
        warn "Quick test: FRONTEND_IP=\$(kubectl get svc frontend-external -n $NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
        warn "  curl http://\$FRONTEND_IP/ && curl http://\$FRONTEND_IP/catalogue"
    fi
}

# ──────────────────────────────────────────────────
deploy() {
    log "Deploying Sock Shop into namespace: $NAMESPACE"

    # Ensure namespace exists with Istio injection label
    kubectl create namespace "$NAMESPACE" 2>/dev/null || true
    kubectl label namespace "$NAMESPACE" istio-injection=enabled --overwrite

    # ── Step 1: Apply PERMISSIVE mTLS BEFORE pods start ────────────────
    # This must come first! Pods starting in STRICT mode would reject plain
    # HTTP from non-sidecar DB pods. PERMISSIVE allows both mTLS and plain HTTP.
    log "Applying PERMISSIVE PeerAuthentication + DestinationRule..."
    kubectl apply -f "$ISTIO_MANIFEST"
    sleep 3  # Allow Istio control plane to propagate policy
    ok "PERMISSIVE mTLS active — sidecars and plain HTTP/TCP will coexist."

    # ── Step 2: Apply main SockShop manifests ───────────────────────────
    log "Applying SockShop manifests..."
    kubectl apply -f "$MANIFEST" -n "$NAMESPACE"

    # Create external LoadBalancer for Locust
    kubectl apply -n "$NAMESPACE" -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: frontend-external
  namespace: ${NAMESPACE}
  labels:
    app: front-end
spec:
  type: LoadBalancer
  ports:
  - port: 80
    targetPort: 8079
    protocol: TCP
    name: http
  selector:
    name: front-end
EOF
    ok "frontend-external LoadBalancer created."

    # Disable built-in load test if it exists
    kubectl scale deployment load-test -n "$NAMESPACE" --replicas=0 2>/dev/null || true

    # ── Step 3: Wait for key pods ────────────────────────────────────────
    log "Waiting for front-end to become ready (up to 3 min)..."
    kubectl wait --for=condition=ready pod -l name=front-end \
        -n "$NAMESPACE" --timeout=180s 2>/dev/null || \
        warn "front-end not ready yet — check manually."

    log "Waiting for HTTP service pods (up to 3 min)..."
    for svc in catalogue carts payment user; do
        kubectl wait --for=condition=ready pod -l name=$svc \
            -n "$NAMESPACE" --timeout=180s 2>/dev/null || \
            warn "$svc not ready yet — continuing."
    done
    sleep 15

    # ── Step 4: Label pods with sim-region for Chaos Mesh ────────────────
    log "Labeling pods with sim-region for Chaos Mesh..."
    bash "$LABEL_SCRIPT" "$NAMESPACE"

    # ── Step 5: Verify Istio sidecar injection ────────────────────────────
    log "Verifying Istio sidecar injection..."
    injected_count=$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | \
        grep -v "ocas-topology-probe\|test-pod\|db\|rabbitmq\|session\|queue" | \
        grep " 2/2 " | wc -l || echo 0)

    if [ "$injected_count" -gt 0 ]; then
        ok "Istio sidecars confirmed on $injected_count HTTP-service pods (showing 2/2 containers)."
        ok "OCAS Analyzer will receive istio_requests_total from Prometheus for these services."
    else
        warn "Istio sidecars may not have injected yet. Expected 2/2 containers for:"
        warn "  carts, catalogue, front-end, orders, payment, queue-master, shipping, user"
        warn "Run './deploy.sh verify' to check status after pods settle."
    fi

    ok "Sock Shop deployed successfully!"
    log "Frontend IP:"
    kubectl get svc frontend-external -n "$NAMESPACE" \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null && echo ""

    echo ""
    log "==========================================================="
    log "IMPORTANT: Wait 2-3 min before running the threshold sweep."
    log "Prometheus needs traffic data to build service coupling map."
    log "Run './deploy.sh verify' after sending initial traffic."
    log "==========================================================="
}

# ──────────────────────────────────────────────────
case "${1:-deploy}" in
    deploy)   deploy ;;
    teardown) teardown ;;
    redeploy) teardown; deploy ;;
    label)    bash "$LABEL_SCRIPT" "$NAMESPACE" ;;
    verify)   verify ;;
    *)        echo "Usage: $0 [deploy|teardown|redeploy|label|verify]"; exit 1 ;;
esac
