#!/bin/bash
# ============================================================
# OCAS Single Test Runner (with auto-incrementing run numbers)
#
# Usage:
#   ./run_single_test.sh <SCHEDULER> <SHAPE> <USERS> <RATE>
#
# Examples:
#   ./run_single_test.sh default steady 100 10
#   ./run_single_test.sh ocas    steady 100 10
#   ./run_single_test.sh default bursty 500 50
#   ./run_single_test.sh ocas    bursty 500 50
#
# Results saved to:
#   experiments/results/v2/<SHAPE>_<USERS>/<SCHEDULER>/run_<N>/
# ============================================================

set -e

if [ "$#" -ne 4 ]; then
    echo "Usage: $0 <SCHEDULER(default|ocas)> <SHAPE(steady|bursty)> <USERS> <RATE>"
    echo "Example: $0 default steady 100 10"
    exit 1
fi

SCHEDULER=$1
SHAPE=$2
USERS=$3
RATE=$4
NAMESPACE="application"
TEST_DURATION="15m"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_RESULTS="$SCRIPT_DIR/../results/v2/${SHAPE}_${USERS}/${SCHEDULER}"

# Auto-increment run number
RUN_NUM=1
while [ -d "$BASE_RESULTS/run_${RUN_NUM}" ]; do
    RUN_NUM=$((RUN_NUM + 1))
done
RESULTS_DIR="$BASE_RESULTS/run_${RUN_NUM}"
mkdir -p "$RESULTS_DIR"

# Pick correct locust file
if [ "$SHAPE" == "steady" ]; then
    LOCUST_FILE="$SCRIPT_DIR/../locust/locustfile_steady.py"
else
    LOCUST_FILE="$SCRIPT_DIR/../locust/locustfile_bursty.py"
    export BASE_USERS=$USERS
    export BURST_USERS=$((USERS * 4))
fi

# Colors
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'
log() { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()  { echo -e "${GREEN}[✓]${NC} $1"; }

echo "=============================================="
echo "  OCAS Single Test Runner"
echo "  Scheduler: $SCHEDULER | Shape: $SHAPE"
echo "  Users: $USERS | Rate: $RATE"
echo "  Run #: $RUN_NUM"
echo "  Output: $RESULTS_DIR"
echo "=============================================="

# Get frontend IP
FRONTEND_IP=$(kubectl get svc frontend-external -n $NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
if [ -z "$FRONTEND_IP" ]; then
    echo "ERROR: No frontend-external IP found"; exit 1
fi
FRONTEND_URL="http://${FRONTEND_IP}:80"
ok "Frontend: $FRONTEND_URL"

# Disable built-in loadgenerator
log "Scaling down built-in loadgenerator..."
kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=0 2>/dev/null || true
sleep 5

# Configure scheduler mode
if [ "$SCHEDULER" == "default" ]; then
    log "Configuring Default Kubernetes Scheduler..."
    kubectl delete -f "$SCRIPT_DIR/../../webhook/webhook_resources.yaml" --ignore-not-found 2>/dev/null || true
    kubectl scale deployment ocas-descheduler -n default --replicas=0 2>/dev/null || true
    sleep 10
else
    log "Configuring OCAS Hybrid Scheduler..."
    kubectl set env deployment/coupling-analyzer TARGET_NAMESPACE=$NAMESPACE -n default
    kubectl apply -f "$SCRIPT_DIR/../../webhook/webhook_resources.yaml" 2>/dev/null
    kubectl scale deployment ocas-descheduler -n default --replicas=1 2>/dev/null
    log "Waiting 60s for OCAS components to stabilize..."
    sleep 60
fi

# Restart pods to get fresh placements
log "Restarting application pods..."
kubectl rollout restart deployment -n $NAMESPACE
sleep 10
kubectl rollout status deployment/frontend -n $NAMESPACE --timeout=180s
ok "Pods restarted and ready"

# Re-label pods with sim-region (new pods from rollout restart lose labels)
log "Re-labeling pods with sim-region for Chaos Mesh..."
bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

# Wait for steady state
log "Waiting 90s for steady state..."
sleep 90

# Record placements
kubectl get pods -n $NAMESPACE -o wide > "$RESULTS_DIR/pod_placement.txt"
ok "Pod placement saved"

# Record scheduling delay
log "Measuring scheduling delay..."
cd "$RESULTS_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot || true
ok "Scheduling delay captured"

# Start overhead monitoring (OCAS only)
OVERHEAD_PID=""
if [ "$SCHEDULER" == "ocas" ]; then
    log "Starting overhead monitoring (background)..."
    cd "$RESULTS_DIR" && bash "$SCRIPT_DIR/measure_overhead.sh" 300 30 &
    OVERHEAD_PID=$!
fi

# Run the load test
log "Starting ${TEST_DURATION} Locust test ($SHAPE, $USERS users)..."
locust -f "$LOCUST_FILE" --headless \
    -H "$FRONTEND_URL" \
    -u $USERS -r $RATE -t $TEST_DURATION \
    --csv="$RESULTS_DIR/stats" || true
ok "Load test complete!"

# Wait for overhead
if [ -n "$OVERHEAD_PID" ]; then
    wait $OVERHEAD_PID 2>/dev/null || true
    ok "Overhead monitoring done"
fi

# Print quick summary
echo ""
echo "=============================================="
echo "  RUN #${RUN_NUM} COMPLETE"
echo "  Results: $RESULTS_DIR"
echo "=============================================="
echo ""
echo "--- Quick Stats (Aggregated) ---"
tail -1 "$RESULTS_DIR/stats_stats.csv" | awk -F',' '{
    printf "  Requests:  %s\n", $3
    printf "  Failures:  %s\n", $4
    printf "  Median:    %s ms\n", $5
    printf "  Average:   %.1f ms\n", $6
    printf "  P95:       %s ms\n", $17
    printf "  P99:       %s ms\n", $18
    printf "  Max:       %.1f ms\n", $8
}'

# Restore loadgenerator
kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=1 2>/dev/null || true
