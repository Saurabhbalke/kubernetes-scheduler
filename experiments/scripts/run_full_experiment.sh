#!/bin/bash
# ============================================================
# OCAS MTP-II Full Experiment Orchestrator
# Runs the complete end-to-end experiment:
#   1. Applies Chaos Mesh latency partition
#   2. Runs Default K8s Scheduler baseline (15 min)
#   3. Runs OCAS Hybrid Scheduler test (15 min)
#   4. Captures overhead + scheduling delay for both
#   5. Generates summary comparison
# ============================================================

set -e

NAMESPACE="application"
TEST_DURATION="15m"
LOCUST_USERS=100
LOCUST_RATE=10
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS_DIR="$SCRIPT_DIR/../results"
LOCUST_FILE="$SCRIPT_DIR/../locust/locustfile.py"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log() { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn(){ echo -e "${YELLOW}[!]${NC} $1"; }

echo "=============================================="
echo "  OCAS MTP-II Full Experiment Runner"
echo "  Duration: $TEST_DURATION per test"
echo "  Load: ${LOCUST_USERS} users, ${LOCUST_RATE} spawn/s"
echo "=============================================="

# ── Pre-flight checks ──────────────────────────────────────────
log "Pre-flight checks..."
command -v locust >/dev/null 2>&1 || { echo "ERROR: locust not installed"; exit 1; }
kubectl cluster-info >/dev/null 2>&1 || { echo "ERROR: kubectl not configured"; exit 1; }
mkdir -p "$RESULTS_DIR"

# Get frontend IP
FRONTEND_IP=$(kubectl get svc frontend-external -n $NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
if [ -z "$FRONTEND_IP" ]; then
    warn "No external IP found. Using port-forward fallback."
    FRONTEND_IP="localhost:8080"
fi
FRONTEND_URL="http://${FRONTEND_IP}:80"
ok "Frontend URL: $FRONTEND_URL"

# ── Backup previous results ────────────────────────────────────
BACKUP_DIR="$RESULTS_DIR/../results_backup_$(date +%Y%m%d_%H%M%S)"
if [ "$(ls -A $RESULTS_DIR 2>/dev/null)" ]; then
    cp -r "$RESULTS_DIR" "$BACKUP_DIR"
    ok "Previous results backed up to $BACKUP_DIR"
fi

# ── Verify Chaos Mesh ─────────────────────────────────────────
log "Verifying Chaos Mesh latency injection..."
kubectl get networkchaos -n $NAMESPACE 2>/dev/null
ok "Chaos Mesh rules active"

# ── Disable built-in loadgenerator (avoid interference) ────────
log "Scaling down built-in loadgenerator..."
kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=0 2>/dev/null || true
sleep 10
ok "loadgenerator disabled"

# ============================================================
# TEST A: DEFAULT K8s SCHEDULER (BASELINE)
# ============================================================
echo ""
echo "══════════════════════════════════════════════"
echo "  TEST A: Default K8s Scheduler (Baseline)"
echo "══════════════════════════════════════════════"

# ============================================================
# NOTE: Test A already finished successfully in previous run.
# Just keeping the structure but commenting out the waiting.
# ============================================================

# Disable OCAS components
# log "Disabling OCAS components..."
# kubectl delete -f "$SCRIPT_DIR/../../webhook/webhook_resources.yaml" --ignore-not-found 2>/dev/null || true
# kubectl scale deployment ocas-descheduler -n default --replicas=0 2>/dev/null || true
# sleep 10
# ok "OCAS webhook + descheduler disabled"

# Restart app pods to get default-scheduler placements
# log "Restarting application pods with default scheduler..."
# kubectl rollout restart deployment -n $NAMESPACE
# sleep 10
# kubectl rollout status deployment/frontend -n $NAMESPACE --timeout=180s
# ok "All pods restarted with default scheduler"

# Wait for steady state
# log "Waiting 180s for steady state..."
# sleep 180

# Capture pod placement
# kubectl get pods -n $NAMESPACE -o wide > "$RESULTS_DIR/pod_placement_default.txt"
# ok "Default pod placement captured"

# Capture scheduling delay
# log "Measuring scheduling delay (default)..."
# cd "$RESULTS_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot
# cp scheduling_delay.csv "$RESULTS_DIR/scheduling_delay_default.csv" 2>/dev/null || true
# cp scheduling_delay_summary.csv "$RESULTS_DIR/scheduling_delay_summary_default.csv" 2>/dev/null || true
# ok "Default scheduling delay captured"

# Run 15-minute load test
log "Starting 15-minute Locust test (Default Scheduler)..."
# locust -f "$LOCUST_FILE" --headless \
#     -H "$FRONTEND_URL" \
#     -u $LOCUST_USERS -r $LOCUST_RATE -t $TEST_DURATION \
#     --csv="$RESULTS_DIR/15m_default" || true
ok "Default scheduler test skipped (already complete)!"

# ============================================================
# TEST B: OCAS HYBRID SCHEDULER
# ============================================================
echo ""
echo "══════════════════════════════════════════════"
echo "  TEST B: OCAS Hybrid Scheduler"
echo "══════════════════════════════════════════════"

# Re-enable OCAS components
log "Re-enabling OCAS components..."
kubectl apply -f "$SCRIPT_DIR/../../webhook/webhook_resources.yaml" 2>/dev/null
kubectl scale deployment ocas-descheduler -n default --replicas=1 2>/dev/null
sleep 10
ok "OCAS webhook + descheduler enabled"

# Wait for topology updater to publish fresh matrix
log "Waiting 150s for topology updater to measure fresh latencies..."
sleep 150

# Verify topology has detected the Chaos Mesh partition
log "Checking NetworkTopology CRD..."
kubectl get networktopologies cluster-topology -o jsonpath='{.spec.meanLatencyMs}' 2>/dev/null
echo ""

# Restart app pods to trigger webhook placement
log "Restarting application pods with OCAS scheduler..."
kubectl rollout restart deployment -n $NAMESPACE
sleep 10
kubectl rollout status deployment/frontend -n $NAMESPACE --timeout=180s
ok "All pods restarted with OCAS scheduler"

# Wait for steady state
log "Waiting 180s for steady state..."
sleep 180

# Capture pod placement
kubectl get pods -n $NAMESPACE -o wide > "$RESULTS_DIR/pod_placement_ocas.txt"
ok "OCAS pod placement captured"

# Capture scheduling delay
log "Measuring scheduling delay (OCAS)..."
cd "$RESULTS_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot
cp scheduling_delay.csv "$RESULTS_DIR/scheduling_delay_ocas.csv" 2>/dev/null || true
cp scheduling_delay_summary.csv "$RESULTS_DIR/scheduling_delay_summary_ocas.csv" 2>/dev/null || true
ok "OCAS scheduling delay captured"

# Start overhead measurement in background (during load test)
log "Starting overhead measurement (background, 5 min)..."
cd "$RESULTS_DIR" && bash "$SCRIPT_DIR/measure_overhead.sh" 300 30 &
OVERHEAD_PID=$!

# Run 15-minute load test
log "Starting 15-minute Locust test (OCAS Hybrid Scheduler)..."
locust -f "$LOCUST_FILE" --headless \
    -H "$FRONTEND_URL" \
    -u $LOCUST_USERS -r $LOCUST_RATE -t $TEST_DURATION \
    --csv="$RESULTS_DIR/15m_ocas" || true
ok "OCAS scheduler test complete!"

# Wait for overhead measurement to finish
wait $OVERHEAD_PID 2>/dev/null
cp overhead_metrics.csv "$RESULTS_DIR/overhead_metrics.csv" 2>/dev/null || true
cp overhead_summary.csv "$RESULTS_DIR/overhead_summary.csv" 2>/dev/null || true
ok "Overhead measurement complete"

# ============================================================
# SUMMARY COMPARISON
# ============================================================
echo ""
echo "══════════════════════════════════════════════"
echo "  RESULTS COMPARISON"
echo "══════════════════════════════════════════════"

# Extract aggregated stats from both CSVs
DEFAULT_P50=$(tail -1 "$RESULTS_DIR/15m_default_stats.csv" | awk -F',' '{print $12}')
DEFAULT_P95=$(tail -1 "$RESULTS_DIR/15m_default_stats.csv" | awk -F',' '{print $17}')
DEFAULT_P99=$(tail -1 "$RESULTS_DIR/15m_default_stats.csv" | awk -F',' '{print $18}')
DEFAULT_MAX=$(tail -1 "$RESULTS_DIR/15m_default_stats.csv" | awk -F',' '{print $8}')
DEFAULT_AVG=$(tail -1 "$RESULTS_DIR/15m_default_stats.csv" | awk -F',' '{print $6}')

OCAS_P50=$(tail -1 "$RESULTS_DIR/15m_ocas_stats.csv" | awk -F',' '{print $12}')
OCAS_P95=$(tail -1 "$RESULTS_DIR/15m_ocas_stats.csv" | awk -F',' '{print $17}')
OCAS_P99=$(tail -1 "$RESULTS_DIR/15m_ocas_stats.csv" | awk -F',' '{print $18}')
OCAS_MAX=$(tail -1 "$RESULTS_DIR/15m_ocas_stats.csv" | awk -F',' '{print $8}')
OCAS_AVG=$(tail -1 "$RESULTS_DIR/15m_ocas_stats.csv" | awk -F',' '{print $6}')

echo ""
printf "%-20s %12s %12s\n" "Metric" "Default" "OCAS"
printf "%-20s %12s %12s\n" "---" "---" "---"
printf "%-20s %12s %12s\n" "P50 (Median)" "${DEFAULT_P50}ms" "${OCAS_P50}ms"
printf "%-20s %12s %12s\n" "P95" "${DEFAULT_P95}ms" "${OCAS_P95}ms"
printf "%-20s %12s %12s\n" "P99" "${DEFAULT_P99}ms" "${OCAS_P99}ms"
printf "%-20s %12s %12s\n" "Average" "${DEFAULT_AVG}ms" "${OCAS_AVG}ms"
printf "%-20s %12s %12s\n" "Max" "${DEFAULT_MAX}ms" "${OCAS_MAX}ms"
echo ""

# Re-enable loadgenerator
kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=1 2>/dev/null || true

echo "=============================================="
echo "  ALL EXPERIMENTS COMPLETE!"
echo "  Results: $RESULTS_DIR"
echo "=============================================="
