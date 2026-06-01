#!/bin/bash
# ============================================================
# Bookinfo Default Scheduler — r3 Only
#
# Runs the missing r3 for all 6 configs:
#   20_users/{steady,bursty}
#   100_users/{steady,bursty}
#   300_users/{steady,bursty}
#
# Bookinfo is assumed to already be deployed in 'application'.
# Reuses the static LB IP 34.132.119.96 (bookinfo-lb-ip).
#
# Usage:
#   ./run_bookinfo_default_r3.sh              # All 6 runs
#   ./run_bookinfo_default_r3.sh 20 steady    # Single run
# ============================================================
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."
RESULTS_BASE="$BASE_DIR/results/v4/bookinfo"
NAMESPACE="application"
TEST_DURATION="15m"
RUN=3   # We are filling in r3 specifically
STATIC_LB_IP="34.132.119.96"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()   { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; }

# ── get spawn rate from user count ─────────────────────────
get_rate() {
    local u=$1
    echo $(( u < 10 ? 1 : u / 10 ))
}

# ── run one default test ────────────────────────────────────
run_default_test() {
    local USERS=$1
    local SHAPE=$2
    local OUT_DIR="$RESULTS_BASE/${USERS}_users/${SHAPE}/r${RUN}/default"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  BOOKINFO DEFAULT — r${RUN}"
    echo "  ${USERS} users / ${SHAPE}"
    echo "  Output: ${OUT_DIR}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Skip if already completed
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        warn "Already exists, skipping: $OUT_DIR"
        return 0
    fi
    mkdir -p "$OUT_DIR"

    # ── 1. Disable OCAS ──────────────────────────────────
    log "Disabling OCAS components..."
    kubectl delete mutatingwebhookconfiguration pod-logger-webhook --ignore-not-found 2>/dev/null || true
    kubectl scale deployment ocas-descheduler -n default --replicas=0 2>/dev/null || true
    sleep 3

    # ── 2. Verify Bookinfo is deployed ────────────────────
    log "Verifying Bookinfo pods..."
    PP_COUNT=$(kubectl get pods -n $NAMESPACE -l app=productpage --no-headers 2>/dev/null | wc -l)
    if [ "$PP_COUNT" -eq 0 ]; then
        err "No productpage pod found! Deploy Bookinfo first:"
        err "  kubectl apply -f experiments/apps/bookinfo/bookinfo-pod-affinity.yaml -n $NAMESPACE"
        return 1
    fi

    # ── 3. Restart pods for a clean default-scheduler run ─
    log "Restarting Bookinfo pods (flush OCAS placement)..."
    kubectl rollout restart deployment -n $NAMESPACE 2>/dev/null || true
    sleep 10
    kubectl rollout status deployment/productpage-v1 -n $NAMESPACE --timeout=180s || {
        err "productpage-v1 rollout failed"; kubectl get pods -n $NAMESPACE; return 1
    }
    kubectl rollout status deployment/details-v1    -n $NAMESPACE --timeout=120s 2>/dev/null || true
    kubectl rollout status deployment/reviews-v1    -n $NAMESPACE --timeout=120s 2>/dev/null || true
    kubectl rollout status deployment/ratings-v1    -n $NAMESPACE --timeout=120s 2>/dev/null || true
    ok "All pods restarted."

    # ── 4. Ensure LB service with static IP ───────────────
    log "Ensuring productpage-external LB (static IP: $STATIC_LB_IP)..."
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

    # ── 5. Label pods for Chaos Mesh ──────────────────────
    log "Labeling pods with sim-region..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    # ── 6. Stabilize ──────────────────────────────────────
    log "Waiting 60s for cluster stabilization..."
    sleep 60

    # ── 7. Smoke test (up to 5 min) ───────────────────────
    local FRONTEND_URL="http://${STATIC_LB_IP}:80"
    ok "Frontend URL: $FRONTEND_URL"
    log "Smoke-testing productpage (up to 5 min)..."
    HTTP_CODE="000"
    for i in $(seq 1 20); do
        HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
            --connect-timeout 10 --max-time 20 \
            "$FRONTEND_URL/productpage" 2>/dev/null)
        [ "$HTTP_CODE" == "200" ] && ok "Smoke test passed (HTTP 200, attempt $i)." && break
        log "  Attempt $i: HTTP $HTTP_CODE — waiting 15s..."
        sleep 15
    done
    if [ "$HTTP_CODE" != "200" ]; then
        err "ABORT: productpage never returned HTTP 200 after 5 min (last: $HTTP_CODE)."
        kubectl get pods -n $NAMESPACE
        kubectl describe svc productpage-external -n $NAMESPACE 2>/dev/null | grep -A5 "Events:"
        return 1
    fi

    # ── 8. Record pre-test state ──────────────────────────
    kubectl get pods -n $NAMESPACE -o wide > "$OUT_DIR/pod_placement.txt"
    ok "Pod placement recorded."

    cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot 2>/dev/null || true
    ok "Scheduling delay recorded."

    {
        echo "=== Pod-to-Node Distribution ==="
        kubectl get pods -n $NAMESPACE \
            -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName \
            --no-headers | while read pod node; do
            REGION=$(kubectl get node "$node" \
                -o jsonpath='{.metadata.labels.sim-region}' 2>/dev/null || echo "unknown")
            echo "$pod,$node,$REGION"
        done
        echo ""
        echo "=== Pods per Region ==="
        for region in aws-us-east gcp-eu-west; do
            NODES=$(kubectl get nodes -l sim-region=$region \
                -o jsonpath='{.items[*].metadata.name}')
            COUNT=0
            for node in $NODES; do
                C=$(kubectl get pods -n $NAMESPACE \
                    --field-selector spec.nodeName=$node \
                    --no-headers 2>/dev/null | wc -l)
                COUNT=$((COUNT + C))
            done
            echo "  $region: $COUNT pods"
        done
    } > "$OUT_DIR/cross_node_traffic.txt"

    # ── 9. Locust load test ───────────────────────────────
    local LOCUST_FILE=""
    local RATE=$(get_rate $USERS)
    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$BASE_DIR/locust/bookinfo_locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/bookinfo_locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4))
    fi

    log "Starting Locust ($SHAPE, $USERS users, rate=$RATE) → $FRONTEND_URL..."
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u $USERS -r $RATE -t $TEST_DURATION \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete!"

    # ── 10. Quick summary ─────────────────────────────────
    echo ""
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        python3 -c "
import csv
with open('$OUT_DIR/stats_stats.csv') as f:
    for row in csv.DictReader(f):
        if row.get('Name','').strip() == 'Aggregated':
            p99 = int(float(row.get('99%',0)))
            rps = float(row.get('Requests/s',0))
            fails = int(row.get('Failure Count',0))
            reqs = int(row.get('Request Count',0))
            pct = fails/reqs*100 if reqs>0 else 0
            print(f'  P99={p99}ms  RPS={rps:.1f}  Failures={pct:.1f}%  ({reqs} reqs)')
" 2>/dev/null || true
    fi

    ok "DONE: Default ${USERS}u / ${SHAPE} / r${RUN}"
    echo ""
}

# ── Main ─────────────────────────────────────────────────────

if [ "$#" -eq 2 ]; then
    # Single run: ./script.sh 20 steady
    USERS=$1; SHAPE=$2
    run_default_test "$USERS" "$SHAPE"
else
    # All 6 missing r3 runs
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║  Bookinfo Default r3 — 6 Missing Runs               ║"
    echo "║  Loads: 20 / 100 / 300  ×  steady / bursty          ║"
    echo "╚══════════════════════════════════════════════════════╝"
    for USERS in 20 100 300; do
        for SHAPE in steady bursty; do
            run_default_test "$USERS" "$SHAPE"
        done
    done
    echo ""
    ok "ALL 6 DEFAULT r3 RUNS COMPLETE!"
    echo "Results: $RESULTS_BASE/<load>/r3/default/"
fi
