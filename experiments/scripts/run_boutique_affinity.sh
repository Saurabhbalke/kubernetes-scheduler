#!/bin/bash
# ============================================================
# Pod Affinity Baseline Test Runner — Google Online Boutique
#
# Runs load tests using the default K8s scheduler with manually
# configured podAffinity rules (no OCAS components).
#
# Usage:
#   ./run_boutique_affinity.sh 100 steady 1       # Single run
#   ./run_boutique_affinity.sh 100 steady          # All 3 runs
#   ./run_boutique_affinity.sh all                 # Full 18-test matrix
# ============================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."
RESULTS_BASE="$BASE_DIR/results/v4/boutique/pod_affinity"
NAMESPACE="application"
TEST_DURATION="15m"
NUM_RUNS=3
AFFINITY_MANIFEST="$BASE_DIR/apps/boutique/boutique-pod-affinity.yaml"
ORIGINAL_MANIFEST="$PROJECT_DIR/test-v1/microservices-demo/release/kubernetes-manifests.yaml"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'
log() { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn(){ echo -e "${YELLOW}[!]${NC} $1"; }

# ============================================================
# run_affinity_test <USERS> <RATE> <SHAPE> <RUN_NUM>
# ============================================================
run_affinity_test() {
    local USERS=$1 RATE=$2 SHAPE=$3 RUN=$4
    local OUT_DIR="$RESULTS_BASE/${USERS}_users/${SHAPE}/r${RUN}"
    mkdir -p "$OUT_DIR"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  POD AFFINITY BASELINE"
    echo "  ${USERS} users / ${SHAPE} / r${RUN}"
    echo "  Output: ${OUT_DIR}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # --- Select Locust File ---
    local LOCUST_FILE=""
    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$BASE_DIR/locust/locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4))
    fi

    # --- Get Frontend URL ---
    local FRONTEND_IP
    FRONTEND_IP=$(kubectl get svc frontend-external -n $NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "localhost:8080")
    local FRONTEND_URL="http://${FRONTEND_IP}:80"

    # --- Disable OCAS components ---
    log "Disabling OCAS components..."
    kubectl delete mutatingwebhookconfiguration pod-logger-webhook --ignore-not-found 2>/dev/null || true
    kubectl scale deployment ocas-descheduler -n default --replicas=0 2>/dev/null || true

    # --- Disable built-in loadgenerator ---
    kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=0 2>/dev/null || true

    # --- Deploy with Pod Affinity manifest ---
    log "Deploying Boutique with Pod Affinity rules..."
    kubectl apply -f "$AFFINITY_MANIFEST" -n $NAMESPACE
    sleep 5

    # --- Restart pods to apply new affinity rules ---
    log "Restarting application pods to apply affinity placement..."
    kubectl rollout restart deployment -n $NAMESPACE
    sleep 10
    kubectl rollout status deployment/frontend -n $NAMESPACE --timeout=180s
    ok "All pods restarted with podAffinity."

    # --- Re-label pods for Chaos Mesh ---
    log "Re-labeling pods with sim-region for Chaos Mesh..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    log "Waiting 90s for cluster stabilization..."
    sleep 90

    # --- Verify no OCAS scheduler ---
    log "Verifying pods use default-scheduler..."
    kubectl get pods -n $NAMESPACE -o jsonpath='{range .items[*]}{.metadata.labels.app}: {.spec.schedulerName}{"\n"}{end}' | head -15 | tee "$OUT_DIR/scheduler_check.txt"

    # --- Record Pod Placement ---
    kubectl get pods -n $NAMESPACE -o wide > "$OUT_DIR/pod_placement.txt"
    ok "Pod placement recorded."

    # --- Record Scheduling Delay ---
    log "Measuring scheduling delay..."
    cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot
    ok "Scheduling delay recorded."

    # --- Record Cross-Node Traffic ---
    log "Recording cross-node traffic distribution..."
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
    ok "Cross-node distribution recorded."

    # --- Run Load Test ---
    log "Starting Locust ($SHAPE, $USERS users) against $FRONTEND_URL..."
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u $USERS -r $RATE -t $TEST_DURATION \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete!"

    echo ""
    ok "TEST COMPLETE: ${USERS} users / ${SHAPE} / pod_affinity / r${RUN}"
    echo ""
}

# ============================================================
get_rate() {
    case $1 in
        20)  echo 5 ;;
        100) echo 10 ;;
        300) echo 30 ;;
        500) echo 50 ;;
        *)   echo $(($1 / 10)) ;;
    esac
}

# ============================================================
# Main
# ============================================================
if [ "$1" == "all" ]; then
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║   Pod Affinity Baseline — Full Matrix                      ║"
    echo "║   3 loads × 2 shapes × 3 runs = 18 tests                  ║"
    echo "║   Estimated time: ~4.5 hours                               ║"
    echo "╚══════════════════════════════════════════════════════════════╝"

    for USERS in 20 100 300; do
        RATE=$(get_rate $USERS)
        for SHAPE in steady bursty; do
            for RUN in $(seq 1 $NUM_RUNS); do
                run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"
            done
        done
    done

    echo ""
    ok "ALL 18 TESTS COMPLETE! Results: $RESULTS_BASE"

elif [ "$#" -eq 2 ]; then
    USERS=$1; SHAPE=$2; RATE=$(get_rate $USERS)
    for RUN in $(seq 1 $NUM_RUNS); do
        run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"
    done

elif [ "$#" -eq 3 ]; then
    USERS=$1; SHAPE=$2; RUN=$3; RATE=$(get_rate $USERS)
    run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"

else
    echo "Pod Affinity Baseline Runner"
    echo ""
    echo "Usage:"
    echo "  $0 all                    — Full 18-test matrix"
    echo "  $0 <USERS> <SHAPE>        — 3 runs for given load+shape"
    echo "  $0 <USERS> <SHAPE> <RUN>  — Single run"
    echo ""
    echo "Examples:"
    echo "  $0 20 steady 1"
    echo "  $0 100 bursty"
    echo "  $0 all"
    exit 1
fi
