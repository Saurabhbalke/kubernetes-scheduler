#!/bin/bash
# ============================================================
# Bookinfo Pod Affinity Baseline Test Runner
#
# Usage:
#   ./run_bookinfo_affinity.sh 100 steady 1   # Single run
#   ./run_bookinfo_affinity.sh 100 steady     # 3 runs
#   ./run_bookinfo_affinity.sh all            # Full 18-test matrix
# ============================================================
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."
RESULTS_BASE="$BASE_DIR/results/v4/bookinfo/pod_affinity"
NAMESPACE="application"
TEST_DURATION="15m"
NUM_RUNS=3
AFFINITY_MANIFEST="$PROJECT_DIR/experiments/apps/bookinfo/bookinfo-pod-affinity.yaml"
# Static reserved GCP external IP — avoids LB teardown/recreate race condition
# Reserved via: gcloud compute addresses create bookinfo-lb-ip --region=us-central1
STATIC_LB_IP="34.132.119.96"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'
log() { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn(){ echo -e "${YELLOW}[!]${NC} $1"; }

run_affinity_test() {
    local USERS=$1 RATE=$2 SHAPE=$3 RUN=$4
    local OUT_DIR="$RESULTS_BASE/${USERS}_users/${SHAPE}/r${RUN}"
    mkdir -p "$OUT_DIR"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  BOOKINFO POD AFFINITY BASELINE"
    echo "  ${USERS} users / ${SHAPE} / r${RUN}"
    echo "  Output: ${OUT_DIR}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local LOCUST_FILE=""
    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$BASE_DIR/locust/bookinfo_locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/bookinfo_locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4))
    fi

    # Disable OCAS
    log "Disabling OCAS components..."
    kubectl delete mutatingwebhookconfiguration pod-logger-webhook --ignore-not-found 2>/dev/null || true
    kubectl scale deployment ocas-descheduler -n default --replicas=0 2>/dev/null || true

    # Clean namespace — only delete APP resources, NOT system objects
    # (deleting 'default' serviceaccount or kube-root-ca.crt breaks pod startup)
    log "Cleaning namespace $NAMESPACE (deployments, services, daemonsets only)..."
    kubectl delete deployments,daemonsets,statefulsets,replicasets --all -n $NAMESPACE --ignore-not-found --wait=true 2>/dev/null || true
    kubectl delete services --all -n $NAMESPACE --ignore-not-found 2>/dev/null || true
    kubectl delete peerauthentication,destinationrule --all -n $NAMESPACE --ignore-not-found 2>/dev/null || true
    log "Waiting 20s for pods to fully terminate..."
    sleep 20

    # Deploy Bookinfo with affinity
    log "Deploying Bookinfo with Pod Affinity rules..."
    kubectl apply -f "$AFFINITY_MANIFEST" -n $NAMESPACE

    # Create external LB using a STATIC reserved IP (avoids GCP LB teardown race condition)
    # The same forwarding rule is reused across runs — no churn, instant IP assignment.
    log "Creating productpage-external LoadBalancer (static IP: $STATIC_LB_IP)..."
    kubectl apply -n $NAMESPACE -f - <<LBEOF
apiVersion: v1
kind: Service
metadata:
  name: productpage-external
  namespace: ${NAMESPACE}
spec:
  type: LoadBalancer
  loadBalancerIP: "${STATIC_LB_IP}"
  selector:
    app: productpage
  ports:
  - port: 80
    targetPort: 9080
    protocol: TCP
LBEOF

    # First wait for the pod to be CREATED (deployment controller takes a few seconds)
    log "Waiting for productpage pod to be created..."
    for i in $(seq 1 30); do
        COUNT=$(kubectl get pods -n $NAMESPACE -l app=productpage --no-headers 2>/dev/null | wc -l)
        [ "$COUNT" -gt 0 ] && ok "productpage pod created." && break
        [ "$i" -eq 30 ] && warn "ABORT: productpage pod never created." && kubectl get pods -n $NAMESPACE && return 1
        sleep 3
    done

    # Now wait for it to be Ready (Istio sidecar init takes ~30-60s)
    log "Waiting for productpage pod to be Ready (up to 3 min)..."
    kubectl wait --for=condition=ready pod -l app=productpage -n $NAMESPACE --timeout=180s || {
        warn "ABORT: productpage pod never became Ready — dumping state:"
        kubectl get pods -n $NAMESPACE
        kubectl describe pod -l app=productpage -n $NAMESPACE 2>/dev/null | grep -A5 'Events:'
        return 1
    }
    kubectl wait --for=condition=ready pod -l app=reviews -n $NAMESPACE --timeout=120s 2>/dev/null || true
    kubectl wait --for=condition=ready pod -l app=ratings -n $NAMESPACE --timeout=120s 2>/dev/null || true
    kubectl wait --for=condition=ready pod -l app=details -n $NAMESPACE --timeout=120s 2>/dev/null || true
    sleep 10

    # Use the static reserved IP — no need to poll, it's always the same
    local FRONTEND_IP="$STATIC_LB_IP"
    local FRONTEND_URL="http://${FRONTEND_IP}:80"
    ok "Frontend URL: $FRONTEND_URL (static IP, no polling needed)"

    # Smoke test — retry for up to 5 min (GCP LB backend wiring after static IP reassignment)
    log "Smoke-testing productpage (retrying up to 5 min for LB backend to be ready)..."
    HTTP_CODE="000"
    for i in $(seq 1 20); do
        HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 10 --max-time 20 \
            "$FRONTEND_URL/productpage" 2>/dev/null)
        [ "$HTTP_CODE" == "200" ] && ok "Smoke test passed (HTTP 200, attempt $i)." && break
        log "  Attempt $i: HTTP $HTTP_CODE — waiting 15s for LB backend to be ready..."
        sleep 15
    done
    if [ "$HTTP_CODE" != "200" ]; then
        warn "ABORT: productpage never returned HTTP 200 after 5 min (last: $HTTP_CODE). Skipping run."
        kubectl get pods -n $NAMESPACE
        kubectl describe svc productpage-external -n $NAMESPACE 2>/dev/null | grep -A5 "Events:"
        return 1
    fi
    ok "Smoke test passed (HTTP $HTTP_CODE) — proceeding with load test."

    # Label for Chaos Mesh
    log "Labeling pods with sim-region..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    log "Waiting 90s for cluster stabilization..."
    sleep 90

    # Record placement
    kubectl get pods -n $NAMESPACE -o wide > "$OUT_DIR/pod_placement.txt"
    ok "Pod placement recorded."

    # Scheduling delay
    cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot
    ok "Scheduling delay recorded."

    # Cross-node traffic
    {
        echo "=== Pod-to-Node Distribution ==="
        kubectl get pods -n $NAMESPACE -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName --no-headers | while read pod node; do
            REGION=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.sim-region}' 2>/dev/null || echo "unknown")
            echo "$pod,$node,$REGION"
        done
        echo ""
        echo "=== Pods per Region ==="
        for region in aws-us-east gcp-eu-west; do
            NODES=$(kubectl get nodes -l sim-region=$region -o jsonpath='{.items[*].metadata.name}')
            COUNT=0
            for node in $NODES; do
                C=$(kubectl get pods -n $NAMESPACE --field-selector spec.nodeName=$node --no-headers 2>/dev/null | wc -l)
                COUNT=$((COUNT + C))
            done
            echo "  $region: $COUNT pods"
        done
    } > "$OUT_DIR/cross_node_traffic.txt"

    # Run Locust
    log "Starting Locust ($SHAPE, $USERS users) against $FRONTEND_URL/productpage..."
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u $USERS -r $RATE -t $TEST_DURATION \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete!"

    echo ""
    ok "DONE: Bookinfo PodAffinity ${USERS}u / ${SHAPE} / r${RUN}"
    echo ""
}

get_rate() {
    case $1 in
        20)  echo 5 ;;
        100) echo 10 ;;
        300) echo 30 ;;
        *)   echo $(($1 / 10)) ;;
    esac
}

if [ "$1" == "all" ]; then
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║  Bookinfo PodAffinity — Full Matrix (18 tests)     ║"
    echo "╚══════════════════════════════════════════════════════╝"
    for USERS in 20 100 300; do
        RATE=$(get_rate $USERS)
        for SHAPE in steady bursty; do
            for RUN in $(seq 1 $NUM_RUNS); do
                run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"
            done
        done
    done
    ok "ALL 18 TESTS COMPLETE! Results: $RESULTS_BASE"

elif [ "$#" -eq 2 ]; then
    USERS=$1; SHAPE=$2; RATE=$(get_rate $USERS)
    for RUN in $(seq 1 $NUM_RUNS); do run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"; done

elif [ "$#" -eq 3 ]; then
    USERS=$1; SHAPE=$2; RUN=$3; RATE=$(get_rate $USERS)
    run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"

else
    echo "Usage: $0 all | <USERS> <SHAPE> | <USERS> <SHAPE> <RUN>"
    echo "Examples: $0 20 steady 1 | $0 100 bursty | $0 all"
    exit 1
fi
