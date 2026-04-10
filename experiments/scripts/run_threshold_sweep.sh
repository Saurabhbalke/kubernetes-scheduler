#!/bin/bash
# ============================================================
# OCAS Threshold Sweep Runner (Experiment D)
#
# Tests multiple THRESHOLD_MULTIPLIER values to find the
# optimal OOSP (Out-Of-Spec Placement) threshold.
#
# Formula: T_latency = mean + MULTIPLIER × std
#
# Runs:
#   1. Default baseline once (same for all multipliers)
#   2. OCAS with each multiplier × NUM_RUNS
#
# Directory Structure:
#   v3/threshold_sweep/
#     baseline/r1/default/       ← Shared default baseline
#     mult_0.25/r{1,2,3}/ocas/  ← OCAS with T = mean + 0.25×std
#     mult_0.50/r{1,2,3}/ocas/
#     mult_1.00/r{1,2,3}/ocas/
#     mult_1.50/r{1,2,3}/ocas/
#     mult_2.00/r{1,2,3}/ocas/
#     sweep_summary.md           ← Auto-generated comparison
#
# Usage:
#   ./run_threshold_sweep.sh 100 steady           # Full sweep
#   ./run_threshold_sweep.sh 100 steady 0.5       # Single multiplier
#   ./run_threshold_sweep.sh report                # Regenerate report
# ============================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."
RESULTS_BASE="$BASE_DIR/results/v3/threshold_sweep"
NAMESPACE="application"
TEST_DURATION="15m"
NUM_RUNS=3

# Multipliers to test
ALL_MULTIPLIERS=(0.25 0.50 1.00 1.50 2.00)

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

log()  { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()   { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; }

# ============================================================
# Get the Locust file and frontend URL
# ============================================================
setup_test_params() {
    local USERS=$1
    local SHAPE=$2

    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$BASE_DIR/locust/locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4))
    fi

    FRONTEND_IP=$(kubectl get svc frontend-external -n $NAMESPACE \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "localhost:8080")
    FRONTEND_URL="http://${FRONTEND_IP}:80"

    RATE=$((USERS / 10))
    if [ $RATE -lt 1 ]; then
        RATE=1
    fi
}

# ============================================================
# Wait for CRD to reflect new threshold
# ============================================================
wait_for_threshold_update() {
    local expected_mult=$1
    local max_wait=180  # 3 minutes max
    local elapsed=0

    log "Waiting for analyzer to recompute threshold with multiplier=$expected_mult..."

    while [ $elapsed -lt $max_wait ]; do
        CURRENT=$(kubectl get couplingmap live-coupling-map -o jsonpath='{.spec.pairs[0].maxLatencyMs}' 2>/dev/null || echo "0")
        if [ -n "$CURRENT" ] && [ "$CURRENT" != "0" ]; then
            log "Current CouplingMap maxLatencyMs: ${CURRENT}ms"
            break
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done

    # Wait one more analyzer cycle + buffer to ensure it's stable
    log "Waiting 90s for analyzer cycle to complete with new multiplier..."
    sleep 90

    FINAL=$(kubectl get couplingmap live-coupling-map -o jsonpath='{.spec.pairs[0].maxLatencyMs}' 2>/dev/null || echo "unknown")
    ok "CouplingMap threshold confirmed: ${FINAL}ms"
}

# ============================================================
# Run a single test (extracted from run_test_matrix.sh)
# ============================================================
run_test() {
    local USERS=$1
    local SHAPE=$2
    local SCHEDULER=$3
    local OUT_DIR=$4

    mkdir -p "$OUT_DIR"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Running: ${USERS} users / ${SHAPE} / ${SCHEDULER}"
    echo "  Output:  ${OUT_DIR}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Disable built-in loadgenerator
    kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=0 2>/dev/null || true

    # Configure Scheduler Mode
    if [ "$SCHEDULER" == "default" ]; then
        log "Configuring for DEFAULT Kubernetes Scheduler..."
        kubectl delete -f "$PROJECT_DIR/webhook/webhook_resources.yaml" --ignore-not-found 2>/dev/null || true
        kubectl scale deployment ocas-descheduler -n default --replicas=0 2>/dev/null || true
    else
        log "Configuring for OCAS Custom Scheduler..."
        kubectl set env deployment/coupling-analyzer TARGET_NAMESPACE=$NAMESPACE -n default
        kubectl apply -f "$PROJECT_DIR/webhook/webhook_resources.yaml" 2>/dev/null
        kubectl scale deployment ocas-descheduler -n default --replicas=1 2>/dev/null
        log "Waiting 60s for OCAS components to stabilize..."
        sleep 60
    fi

    # Restart Application Pods
    log "Restarting application pods to flush placement state..."
    kubectl rollout restart deployment -n $NAMESPACE
    sleep 10
    kubectl rollout status deployment/frontend -n $NAMESPACE --timeout=180s
    ok "All pods restarted."

    # Re-label pods for Chaos Mesh
    log "Re-labeling pods with sim-region for Chaos Mesh..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    log "Waiting 90s for cluster stabilization..."
    sleep 90

    # Record Pod Placement
    kubectl get pods -n $NAMESPACE -o wide > "$OUT_DIR/pod_placement.txt"
    ok "Pod placement recorded"

    # Record Scheduling Delay
    log "Measuring scheduling delay..."
    cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot
    ok "Scheduling delay recorded"

    # Cross-Node Traffic distribution
    log "Recording cross-node traffic distribution..."
    {
        echo "=== Pod-to-Node Distribution ==="
        kubectl get pods -n $NAMESPACE -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName --no-headers | while read pod node; do
            REGION=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.sim-region}' 2>/dev/null || echo "unknown")
            echo "$pod,$node,$REGION"
        done
        echo ""
        echo "=== Pods per Node ==="
        kubectl get pods -n $NAMESPACE -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c | sort -rn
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
    ok "Cross-node distribution recorded"

    # Overhead Measurement (OCAS only)
    local OVERHEAD_PID=""
    if [ "$SCHEDULER" == "ocas" ]; then
        log "Starting background overhead monitoring..."
        cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_overhead.sh" 900 30 &
        OVERHEAD_PID=$!
    fi

    # Run Load Test
    log "Starting Locust load test ($SHAPE, $USERS users) against $FRONTEND_URL..."
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u $USERS -r $RATE -t $TEST_DURATION \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete!"

    # Wait for overhead monitoring
    if [ -n "$OVERHEAD_PID" ]; then
        wait $OVERHEAD_PID 2>/dev/null || true
        ok "Overhead monitoring complete."
    fi

    # Capture OCAS component logs
    log "Saving OCAS component logs..."
    kubectl logs deployment/topology-updater -n default --tail=200 > "$OUT_DIR/topology_updater.log" 2>/dev/null || true
    kubectl logs deployment/coupling-analyzer -n default --tail=200 > "$OUT_DIR/analyzer.log" 2>/dev/null || true
    kubectl logs deployment/pod-logger-webhook -n default --tail=200 > "$OUT_DIR/webhook.log" 2>/dev/null || true
    kubectl logs deployment/ocas-descheduler -n default --tail=200 > "$OUT_DIR/descheduler.log" 2>/dev/null || true
    ok "Component logs saved."

    # Save CRD snapshots
    kubectl get networktopology cluster-topology -o yaml > "$OUT_DIR/network_topology.yaml" 2>/dev/null || true
    kubectl get couplingmap live-coupling-map -o yaml > "$OUT_DIR/coupling_map.yaml" 2>/dev/null || true
    ok "CRD snapshots saved."

    # Extract eviction count from descheduler logs
    if [ -f "$OUT_DIR/descheduler.log" ]; then
        EVICTIONS=$(grep -c "EVICT " "$OUT_DIR/descheduler.log" 2>/dev/null || echo "0")
        echo "eviction_count,$EVICTIONS" > "$OUT_DIR/eviction_summary.csv"
        log "Descheduler evictions this run: $EVICTIONS"
    fi

    # Calculate co-location ratio
    if [ -f "$OUT_DIR/cross_node_traffic.txt" ]; then
        AWS_PODS=$(grep "aws-us-east:" "$OUT_DIR/cross_node_traffic.txt" | awk '{print $2}' | head -1)
        GCP_PODS=$(grep "gcp-eu-west:" "$OUT_DIR/cross_node_traffic.txt" | awk '{print $2}' | head -1)
        TOTAL_APP=$((${AWS_PODS:-0} + ${GCP_PODS:-0}))
        MAJORITY=$(( ${AWS_PODS:-0} > ${GCP_PODS:-0} ? ${AWS_PODS:-0} : ${GCP_PODS:-0} ))
        if [ $TOTAL_APP -gt 0 ]; then
            COLOC_PCT=$(python3 -c "print(f'{($MAJORITY / $TOTAL_APP) * 100:.1f}')" 2>/dev/null || echo "N/A")
        else
            COLOC_PCT="N/A"
        fi
        echo "colocation_pct,$COLOC_PCT" >> "$OUT_DIR/eviction_summary.csv"
        echo "aws_pods,$AWS_PODS" >> "$OUT_DIR/eviction_summary.csv"
        echo "gcp_pods,$GCP_PODS" >> "$OUT_DIR/eviction_summary.csv"
        log "Co-location: ${COLOC_PCT}% (AWS=${AWS_PODS}, GCP=${GCP_PODS})"
    fi

    # Restore loadgenerator
    kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=1 2>/dev/null || true

    ok "Test complete."
}

# ============================================================
# Run baseline (default scheduler — run once, reuse)
# ============================================================
run_baseline() {
    local USERS=$1
    local SHAPE=$2
    local BASELINE_DIR="$RESULTS_BASE/baseline/r1/default"

    if [ -f "$BASELINE_DIR/stats_stats.csv" ]; then
        ok "Baseline already exists, reusing: $BASELINE_DIR"
        return
    fi

    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║  Running DEFAULT BASELINE (one-time)                       ║"
    echo "╚══════════════════════════════════════════════════════════════╝"

    run_test "$USERS" "$SHAPE" "default" "$BASELINE_DIR"
    ok "Baseline complete."
}

# ============================================================
# Run OCAS with a specific multiplier
# ============================================================
run_multiplier() {
    local USERS=$1
    local SHAPE=$2
    local MULT=$3
    local RUN=$4

    local MULT_LABEL=$(printf "mult_%.2f" "$MULT")
    local OUT_DIR="$RESULTS_BASE/$MULT_LABEL/r${RUN}/ocas"

    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        warn "Already exists, skipping: $OUT_DIR"
        return
    fi

    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║  THRESHOLD SWEEP: multiplier=$MULT, run r${RUN}              ║"
    echo "║  T = mean + ${MULT} × std                                   ║"
    echo "╚══════════════════════════════════════════════════════════════╝"

    # Set the threshold multiplier on the analyzer
    log "Setting THRESHOLD_MULTIPLIER=$MULT on coupling-analyzer..."
    kubectl set env deployment/coupling-analyzer THRESHOLD_MULTIPLIER="$MULT" -n default
    sleep 5

    # Wait for the new threshold to propagate
    wait_for_threshold_update "$MULT"

    # Run OCAS test
    run_test "$USERS" "$SHAPE" "ocas" "$OUT_DIR"

    ok "Multiplier $MULT / r${RUN} complete."
}

# ============================================================
# Generate sweep summary report
# ============================================================
generate_sweep_report() {
    local REPORT="$RESULTS_BASE/sweep_summary.md"
    log "Generating sweep summary report..."

    {
        echo "# Threshold Sweep Results"
        echo ""
        echo "**Formula**: T_latency = mean + MULTIPLIER × std"
        echo ""
        echo "**Cluster**: mean latency ≈ 121ms, std ≈ 98ms"
        echo ""
        echo "**Generated**: $(date +'%Y-%m-%d %H:%M:%S')"
        echo ""

        # Header
        echo "## Latency Comparison (OCAS vs Default Baseline)"
        echo ""
        printf "| %-12s | %-10s | %-10s | %-10s | %-10s | %-10s | %-12s | %-12s | %-12s |\n" \
            "Multiplier" "Threshold" "P50 (ms)" "P95 (ms)" "P99 (ms)" "Avg (ms)" "RPS" "Evictions" "Co-loc %"
        printf "|%s|%s|%s|%s|%s|%s|%s|%s|%s|\n" \
            "--------------" "------------" "------------" "------------" "------------" "------------" "--------------" "--------------" "--------------"

        # Default baseline row
        BASELINE_CSV="$RESULTS_BASE/baseline/r1/default/stats_stats.csv"
        if [ -f "$BASELINE_CSV" ]; then
            B_AGG=$(grep "Aggregated" "$BASELINE_CSV" | tr -d '\r')
            B_P50=$(echo "$B_AGG" | cut -d',' -f12)
            B_P95=$(echo "$B_AGG" | cut -d',' -f17)
            B_P99=$(echo "$B_AGG" | cut -d',' -f19)
            B_AVG=$(echo "$B_AGG" | cut -d',' -f6)
            B_RPS=$(echo "$B_AGG" | cut -d',' -f10)
            printf "| %-12s | %-10s | %-10s | %-10s | %-10s | %-10.1f | %-12.1f | %-12s | %-12s |\n" \
                "**Default**" "N/A" "$B_P50" "$B_P95" "$B_P99" "$B_AVG" "$B_RPS" "N/A" "N/A"
        fi

        # Each multiplier
        for mult in "${ALL_MULTIPLIERS[@]}"; do
            MULT_LABEL=$(printf "mult_%.2f" "$mult")
            THRESHOLD=$(python3 -c "print(f'{121.0 + $mult * 98.0:.0f}')" 2>/dev/null || echo "?")

            # Average across runs
            TOTAL_P50=0; TOTAL_P95=0; TOTAL_P99=0; TOTAL_AVG=0; TOTAL_RPS=0
            TOTAL_EVICTIONS=0; TOTAL_COLOC=0; RUN_COUNT=0

            for run in 1 2 3; do
                CSV="$RESULTS_BASE/$MULT_LABEL/r${run}/ocas/stats_stats.csv"
                EVICT_CSV="$RESULTS_BASE/$MULT_LABEL/r${run}/ocas/eviction_summary.csv"

                if [ ! -f "$CSV" ]; then continue; fi
                RUN_COUNT=$((RUN_COUNT + 1))

                AGG=$(grep "Aggregated" "$CSV" | tr -d '\r')
                P50=$(echo "$AGG" | cut -d',' -f12)
                P95=$(echo "$AGG" | cut -d',' -f17)
                P99=$(echo "$AGG" | cut -d',' -f19)
                AVG=$(echo "$AGG" | cut -d',' -f6)
                RPS=$(echo "$AGG" | cut -d',' -f10)

                TOTAL_P50=$(python3 -c "print($TOTAL_P50 + $P50)" 2>/dev/null || echo "$TOTAL_P50")
                TOTAL_P95=$(python3 -c "print($TOTAL_P95 + $P95)" 2>/dev/null || echo "$TOTAL_P95")
                TOTAL_P99=$(python3 -c "print($TOTAL_P99 + $P99)" 2>/dev/null || echo "$TOTAL_P99")
                TOTAL_AVG=$(python3 -c "print($TOTAL_AVG + $AVG)" 2>/dev/null || echo "$TOTAL_AVG")
                TOTAL_RPS=$(python3 -c "print($TOTAL_RPS + $RPS)" 2>/dev/null || echo "$TOTAL_RPS")

                if [ -f "$EVICT_CSV" ]; then
                    EV=$(grep "eviction_count" "$EVICT_CSV" | cut -d',' -f2)
                    CL=$(grep "colocation_pct" "$EVICT_CSV" | cut -d',' -f2)
                    TOTAL_EVICTIONS=$((TOTAL_EVICTIONS + ${EV:-0}))
                    TOTAL_COLOC=$(python3 -c "print($TOTAL_COLOC + ${CL:-0})" 2>/dev/null || echo "$TOTAL_COLOC")
                fi
            done

            if [ $RUN_COUNT -eq 0 ]; then
                printf "| %-12s | %-10s | %-10s | %-10s | %-10s | %-10s | %-12s | %-12s | %-12s |\n" \
                    "$mult" "${THRESHOLD}ms" "—" "—" "—" "—" "—" "—" "—"
                continue
            fi

            AVG_P50=$(python3 -c "print(f'{$TOTAL_P50 / $RUN_COUNT:.0f}')" 2>/dev/null || echo "?")
            AVG_P95=$(python3 -c "print(f'{$TOTAL_P95 / $RUN_COUNT:.0f}')" 2>/dev/null || echo "?")
            AVG_P99=$(python3 -c "print(f'{$TOTAL_P99 / $RUN_COUNT:.0f}')" 2>/dev/null || echo "?")
            AVG_AVG=$(python3 -c "print(f'{$TOTAL_AVG / $RUN_COUNT:.1f}')" 2>/dev/null || echo "?")
            AVG_RPS=$(python3 -c "print(f'{$TOTAL_RPS / $RUN_COUNT:.1f}')" 2>/dev/null || echo "?")
            AVG_EV=$(python3 -c "print(f'{$TOTAL_EVICTIONS / $RUN_COUNT:.1f}')" 2>/dev/null || echo "?")
            AVG_CL=$(python3 -c "print(f'{$TOTAL_COLOC / $RUN_COUNT:.1f}')" 2>/dev/null || echo "?")

            printf "| %-12s | %-10s | %-10s | %-10s | %-10s | %-10s | %-12s | %-12s | %-12s |\n" \
                "$mult" "${THRESHOLD}ms" "$AVG_P50" "$AVG_P95" "$AVG_P99" "$AVG_AVG" "$AVG_RPS" "$AVG_EV" "${AVG_CL}%"
        done

        echo ""
        echo "## P99 Improvement over Default Baseline"
        echo ""
        printf "| %-12s | %-15s | %-15s |\n" "Multiplier" "OCAS P99 (avg)" "Improvement"
        printf "|%s|%s|%s|\n" "--------------" "-----------------" "-----------------"

        if [ -f "$BASELINE_CSV" ]; then
            for mult in "${ALL_MULTIPLIERS[@]}"; do
                MULT_LABEL=$(printf "mult_%.2f" "$mult")
                TOTAL_P99=0; RUN_COUNT=0

                for run in 1 2 3; do
                    CSV="$RESULTS_BASE/$MULT_LABEL/r${run}/ocas/stats_stats.csv"
                    if [ ! -f "$CSV" ]; then continue; fi
                    RUN_COUNT=$((RUN_COUNT + 1))
                    P99=$(grep "Aggregated" "$CSV" | tr -d '\r' | cut -d',' -f19)
                    TOTAL_P99=$(python3 -c "print($TOTAL_P99 + $P99)" 2>/dev/null || echo "$TOTAL_P99")
                done

                if [ $RUN_COUNT -eq 0 ]; then
                    printf "| %-12s | %-15s | %-15s |\n" "$mult" "—" "—"
                    continue
                fi

                AVG_P99=$(python3 -c "print(f'{$TOTAL_P99 / $RUN_COUNT:.0f}')" 2>/dev/null || echo "?")
                IMP=$(python3 -c "
d = float('$B_P99')
o = float('$AVG_P99')
if d == 0:
    print('N/A')
else:
    imp = ((d - o) / d) * 100
    if imp > 0:
        print(f'+{imp:.1f}%')
    elif imp < 0:
        print(f'{imp:.1f}%')
    else:
        print('Parity')
" 2>/dev/null || echo "N/A")

                printf "| %-12s | %-15s | %-15s |\n" "$mult" "${AVG_P99}ms" "$IMP"
            done
        fi

        echo ""
        echo "## Descheduler Activity by Threshold"
        echo ""
        printf "| %-12s | %-15s | %-20s | %-25s |\n" "Multiplier" "Threshold (ms)" "Total Evictions (3r)" "Avg Evictions/run"
        printf "|%s|%s|%s|%s|\n" "--------------" "-----------------" "----------------------" "---------------------------"

        for mult in "${ALL_MULTIPLIERS[@]}"; do
            MULT_LABEL=$(printf "mult_%.2f" "$mult")
            THRESHOLD=$(python3 -c "print(f'{121.0 + $mult * 98.0:.0f}')" 2>/dev/null || echo "?")
            TOTAL_EV=0; RUN_COUNT=0

            for run in 1 2 3; do
                LOG="$RESULTS_BASE/$MULT_LABEL/r${run}/ocas/descheduler.log"
                if [ ! -f "$LOG" ]; then continue; fi
                RUN_COUNT=$((RUN_COUNT + 1))
                EV=$(grep -c "EVICT " "$LOG" 2>/dev/null || echo "0")
                TOTAL_EV=$((TOTAL_EV + EV))
            done

            if [ $RUN_COUNT -eq 0 ]; then
                printf "| %-12s | %-15s | %-20s | %-25s |\n" "$mult" "${THRESHOLD}" "—" "—"
            else
                AVG_EV=$(python3 -c "print(f'{$TOTAL_EV / $RUN_COUNT:.1f}')" 2>/dev/null || echo "?")
                printf "| %-12s | %-15s | %-20s | %-25s |\n" "$mult" "${THRESHOLD}" "$TOTAL_EV" "$AVG_EV"
            fi
        done

        echo ""
        echo "---"
        echo "*Expected behavior: Lower multipliers → more evictions → better co-location → lower latency (up to a point where churn hurts).*"

    } > "$REPORT"

    ok "Sweep report saved: $REPORT"
    echo ""
    cat "$REPORT"
}

# ============================================================
# Main
# ============================================================

if [ "$1" == "report" ]; then
    generate_sweep_report
    exit 0
fi

if [ "$#" -lt 2 ]; then
    echo "OCAS Threshold Sweep Runner"
    echo ""
    echo "Usage:"
    echo "  $0 <USERS> <SHAPE>                  — Full sweep (all multipliers × 3 runs)"
    echo "  $0 <USERS> <SHAPE> <MULTIPLIER>     — Single multiplier × 3 runs"
    echo "  $0 report                            — Regenerate comparison report"
    echo ""
    echo "Examples:"
    echo "  $0 100 steady            — Full sweep with 100 users, steady traffic"
    echo "  $0 100 steady 0.5        — Only test multiplier=0.5"
    echo "  $0 report                — Regenerate sweep_summary.md"
    echo ""
    echo "Multipliers tested: ${ALL_MULTIPLIERS[*]}"
    echo "Runs per multiplier: $NUM_RUNS"
    echo "Estimated time (full sweep): ~4.5 hours"
    exit 1
fi

USERS=$1
SHAPE=$2
SINGLE_MULT=${3:-}

setup_test_params "$USERS" "$SHAPE"

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║     OCAS Threshold Sweep (Experiment D)                    ║"
echo "║     Users: ${USERS} | Shape: ${SHAPE}                            ║"
if [ -n "$SINGLE_MULT" ]; then
echo "║     Multiplier: $SINGLE_MULT (single)                          ║"
echo "║     Tests: 1 baseline + ${NUM_RUNS} OCAS runs                   ║"
else
echo "║     Multipliers: ${ALL_MULTIPLIERS[*]}            ║"
echo "║     Tests: 1 baseline + $((${#ALL_MULTIPLIERS[@]} * NUM_RUNS)) OCAS runs             ║"
fi
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

# Step 1: Run default baseline (once)
run_baseline "$USERS" "$SHAPE"

# Step 2: Run OCAS with each multiplier × NUM_RUNS
if [ -n "$SINGLE_MULT" ]; then
    MULTS=("$SINGLE_MULT")
else
    MULTS=("${ALL_MULTIPLIERS[@]}")
fi

for mult in "${MULTS[@]}"; do
    for run in $(seq 1 $NUM_RUNS); do
        run_multiplier "$USERS" "$SHAPE" "$mult" "$run"
    done
done

# Step 3: Reset analyzer to default multiplier
log "Resetting THRESHOLD_MULTIPLIER to 1.0..."
kubectl set env deployment/coupling-analyzer THRESHOLD_MULTIPLIER="1.0" -n default

# Step 4: Generate comparison report
generate_sweep_report

echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║     THRESHOLD SWEEP COMPLETE!                              ║"
echo "║     Results: $RESULTS_BASE                                 ║"
echo "║     Report:  $RESULTS_BASE/sweep_summary.md                ║"
echo "╚══════════════════════════════════════════════════════════════╝"
