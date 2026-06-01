#!/bin/bash
# ============================================================
# OCAS Full Experiment Matrix Runner (v4)
#
# Runs the complete thesis experiment matrix for Google Online
# Boutique with configurable user counts.
#
# Per invocation (one user count):
#   - Steady traffic:  2 default + 3 OCAS = 5 runs
#   - Bursty traffic:  2 default + 3 OCAS = 5 runs
#   - Total: 10 runs × 15min = ~2.5 hours
#
# Directory Structure:
#   experiments/results/v4/boutique/
#     <USERS>_users/
#       steady/
#         r1/default/   r2/default/
#         r1/ocas/      r2/ocas/      r3/ocas/
#       bursty/
#         r1/default/   r2/default/
#         r1/ocas/      r2/ocas/      r3/ocas/
#     matrix_summary.md
#
# Usage:
#   ./run_full_matrix.sh <USERS>               # Run one load level
#   ./run_full_matrix.sh <USERS> steady         # Steady traffic only
#   ./run_full_matrix.sh <USERS> bursty         # Bursty traffic only
#   ./run_full_matrix.sh report                 # Regenerate report
#
# Examples:
#   ./run_full_matrix.sh 20                    # Light load
#   ./run_full_matrix.sh 100                   # Medium load
#   ./run_full_matrix.sh 500                   # Heavy load
#   ./run_full_matrix.sh 100 steady            # Only steady shape
#   ./run_full_matrix.sh report                # Summary report
#
# Config:
#   THRESHOLD_MULTIPLIER = 0.25 (optimal from sweep)
#   Default runs: 2 per shape
#   OCAS runs:    3 per shape
# ============================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."
APP_NAME="boutique"
RESULTS_BASE="$BASE_DIR/results/v4/$APP_NAME"
NAMESPACE="application"
TEST_DURATION="15m"
OPTIMAL_MULTIPLIER="0.25"

DEFAULT_RUNS=2
OCAS_RUNS=3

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
# Setup test parameters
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
# Run a single test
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
        log "Configuring for OCAS Custom Scheduler (k=$OPTIMAL_MULTIPLIER)..."
        kubectl set env deployment/coupling-analyzer TARGET_NAMESPACE=$NAMESPACE -n default
        kubectl set env deployment/coupling-analyzer THRESHOLD_MULTIPLIER="$OPTIMAL_MULTIPLIER" -n default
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

    # Wait for stabilization (descheduler needs ~4 passes for OCAS)
    if [ "$SCHEDULER" == "ocas" ]; then
        log "Waiting 120s for OCAS descheduler convergence..."
        sleep 120
    else
        log "Waiting 60s for cluster stabilization..."
        sleep 60
    fi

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
    setup_test_params "$USERS" "$SHAPE"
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
    log "Saving component logs..."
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

    # Count webhook strategies
    if [ -f "$OUT_DIR/webhook.log" ]; then
        STRAT_TC=$(grep -c "TOPOLOGY+COUPLING" "$OUT_DIR/webhook.log" 2>/dev/null || echo "0")
        STRAT_TO=$(grep -c "TOPOLOGY-ONLY" "$OUT_DIR/webhook.log" 2>/dev/null || echo "0")
        STRAT_CL=$(grep -c "COUPLING-LABEL-ONLY" "$OUT_DIR/webhook.log" 2>/dev/null || echo "0")
        echo "strategy_topology_coupling,$STRAT_TC" >> "$OUT_DIR/eviction_summary.csv"
        echo "strategy_topology_only,$STRAT_TO" >> "$OUT_DIR/eviction_summary.csv"
        echo "strategy_coupling_label_only,$STRAT_CL" >> "$OUT_DIR/eviction_summary.csv"
        log "Webhook strategies: TOPO+COUPLING=$STRAT_TC, TOPO-ONLY=$STRAT_TO, LABEL-ONLY=$STRAT_CL"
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

    # Print quick summary
    echo ""
    log "--- Quick Stats (Aggregated) ---"
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        tail -1 "$OUT_DIR/stats_stats.csv" | awk -F',' '{
            printf "  Requests:  %s\n", $3
            printf "  Failures:  %s\n", $4
            printf "  Median:    %s ms\n", $5
            printf "  Average:   %.1f ms\n", $6
            printf "  P95:       %s ms\n", $17
            printf "  P99:       %s ms\n", $19
            printf "  RPS:       %.1f\n", $10
        }'
    fi

    ok "Test complete: $SCHEDULER / $SHAPE / ${USERS}u / $(basename $(dirname $OUT_DIR))"
}

# ============================================================
# Run all tests for a specific shape (steady or bursty)
# ============================================================
run_shape() {
    local USERS=$1
    local SHAPE=$2
    local SHAPE_DIR="$RESULTS_BASE/${USERS}_users/$SHAPE"

    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║  Shape: $SHAPE | Users: $USERS                              "
    echo "║  Default runs: $DEFAULT_RUNS | OCAS runs: $OCAS_RUNS         "
    echo "╚══════════════════════════════════════════════════════════════╝"

    # --- Default Scheduler Runs ---
    for run in $(seq 1 $DEFAULT_RUNS); do
        local OUT_DIR="$SHAPE_DIR/r${run}/default"
        if [ -f "$OUT_DIR/stats_stats.csv" ]; then
            warn "Already exists, skipping: $OUT_DIR"
            continue
        fi
        log "DEFAULT run r${run}/${DEFAULT_RUNS} ($SHAPE, ${USERS}u)"
        run_test "$USERS" "$SHAPE" "default" "$OUT_DIR"
    done

    # --- OCAS Scheduler Runs ---
    for run in $(seq 1 $OCAS_RUNS); do
        local OUT_DIR="$SHAPE_DIR/r${run}/ocas"
        if [ -f "$OUT_DIR/stats_stats.csv" ]; then
            warn "Already exists, skipping: $OUT_DIR"
            continue
        fi
        log "OCAS run r${run}/${OCAS_RUNS} ($SHAPE, ${USERS}u, k=$OPTIMAL_MULTIPLIER)"
        run_test "$USERS" "$SHAPE" "ocas" "$OUT_DIR"
    done
}

# ============================================================
# Generate comparison report
# ============================================================
generate_report() {
    local REPORT="$RESULTS_BASE/matrix_summary.md"
    log "Generating matrix summary report..."

    {
        echo "# OCAS Full Experiment Matrix — Online Boutique"
        echo ""
        echo "**Threshold**: k=$OPTIMAL_MULTIPLIER (T = mean + ${OPTIMAL_MULTIPLIER} × std ≈ 146ms)"
        echo ""
        echo "**Generated**: $(date +'%Y-%m-%d %H:%M:%S')"
        echo ""

        for USERS in 20 100 500; do
            USER_DIR="$RESULTS_BASE/${USERS}_users"
            if [ ! -d "$USER_DIR" ]; then continue; fi

            echo "## ${USERS} Users"
            echo ""

            for SHAPE in steady bursty; do
                SHAPE_DIR="$USER_DIR/$SHAPE"
                if [ ! -d "$SHAPE_DIR" ]; then continue; fi

                echo "### ${SHAPE^} Traffic"
                echo ""
                printf "| %-10s | %-4s | %-8s | %-8s | %-8s | %-8s | %-8s | %-8s | %-8s |\n" \
                    "Scheduler" "Run" "P50" "P95" "P99" "Avg" "RPS" "Evicts" "Co-loc%"
                printf "|%s|%s|%s|%s|%s|%s|%s|%s|%s|\n" \
                    "------------" "------" "----------" "----------" "----------" "----------" "----------" "----------" "----------"

                # Default runs
                for run_dir in "$SHAPE_DIR"/r*/default; do
                    if [ ! -f "$run_dir/stats_stats.csv" ]; then continue; fi
                    RN=$(basename $(dirname "$run_dir"))
                    AGG=$(grep "Aggregated" "$run_dir/stats_stats.csv" | tr -d '\r')
                    P50=$(echo "$AGG" | cut -d',' -f12)
                    P95=$(echo "$AGG" | cut -d',' -f17)
                    P99=$(echo "$AGG" | cut -d',' -f19)
                    AVG=$(echo "$AGG" | cut -d',' -f6)
                    RPS=$(echo "$AGG" | cut -d',' -f10)
                    printf "| %-10s | %-4s | %-8s | %-8s | %-8s | %-8.1f | %-8.1f | %-8s | %-8s |\n" \
                        "Default" "$RN" "$P50" "$P95" "$P99" "$AVG" "$RPS" "N/A" "N/A"
                done

                # OCAS runs
                for run_dir in "$SHAPE_DIR"/r*/ocas; do
                    if [ ! -f "$run_dir/stats_stats.csv" ]; then continue; fi
                    RN=$(basename $(dirname "$run_dir"))
                    AGG=$(grep "Aggregated" "$run_dir/stats_stats.csv" | tr -d '\r')
                    P50=$(echo "$AGG" | cut -d',' -f12)
                    P95=$(echo "$AGG" | cut -d',' -f17)
                    P99=$(echo "$AGG" | cut -d',' -f19)
                    AVG=$(echo "$AGG" | cut -d',' -f6)
                    RPS=$(echo "$AGG" | cut -d',' -f10)
                    EV=$(grep "eviction_count" "$run_dir/eviction_summary.csv" 2>/dev/null | cut -d',' -f2 || echo "?")
                    CL=$(grep "colocation_pct" "$run_dir/eviction_summary.csv" 2>/dev/null | cut -d',' -f2 || echo "?")
                    printf "| %-10s | %-4s | %-8s | %-8s | %-8s | %-8.1f | %-8.1f | %-8s | %-8s |\n" \
                        "OCAS" "$RN" "$P50" "$P95" "$P99" "$AVG" "$RPS" "${EV:-0}" "${CL:-?}%"
                done

                echo ""

                # Averaged comparison
                echo "**Averaged Comparison:**"
                echo ""

                # Default average
                D_TOTAL_P50=0; D_TOTAL_P95=0; D_TOTAL_P99=0; D_TOTAL_AVG=0; D_TOTAL_RPS=0; D_COUNT=0
                for run_dir in "$SHAPE_DIR"/r*/default; do
                    CSV="$run_dir/stats_stats.csv"
                    if [ ! -f "$CSV" ]; then continue; fi
                    D_COUNT=$((D_COUNT + 1))
                    AGG=$(grep "Aggregated" "$CSV" | tr -d '\r')
                    D_TOTAL_P50=$(python3 -c "print($D_TOTAL_P50 + $(echo $AGG | cut -d',' -f12))" 2>/dev/null || echo "$D_TOTAL_P50")
                    D_TOTAL_P95=$(python3 -c "print($D_TOTAL_P95 + $(echo $AGG | cut -d',' -f17))" 2>/dev/null || echo "$D_TOTAL_P95")
                    D_TOTAL_P99=$(python3 -c "print($D_TOTAL_P99 + $(echo $AGG | cut -d',' -f19))" 2>/dev/null || echo "$D_TOTAL_P99")
                    D_TOTAL_AVG=$(python3 -c "print($D_TOTAL_AVG + $(echo $AGG | cut -d',' -f6))" 2>/dev/null || echo "$D_TOTAL_AVG")
                    D_TOTAL_RPS=$(python3 -c "print($D_TOTAL_RPS + $(echo $AGG | cut -d',' -f10))" 2>/dev/null || echo "$D_TOTAL_RPS")
                done

                # OCAS average
                O_TOTAL_P50=0; O_TOTAL_P95=0; O_TOTAL_P99=0; O_TOTAL_AVG=0; O_TOTAL_RPS=0; O_COUNT=0
                for run_dir in "$SHAPE_DIR"/r*/ocas; do
                    CSV="$run_dir/stats_stats.csv"
                    if [ ! -f "$CSV" ]; then continue; fi
                    O_COUNT=$((O_COUNT + 1))
                    AGG=$(grep "Aggregated" "$CSV" | tr -d '\r')
                    O_TOTAL_P50=$(python3 -c "print($O_TOTAL_P50 + $(echo $AGG | cut -d',' -f12))" 2>/dev/null || echo "$O_TOTAL_P50")
                    O_TOTAL_P95=$(python3 -c "print($O_TOTAL_P95 + $(echo $AGG | cut -d',' -f17))" 2>/dev/null || echo "$O_TOTAL_P95")
                    O_TOTAL_P99=$(python3 -c "print($O_TOTAL_P99 + $(echo $AGG | cut -d',' -f19))" 2>/dev/null || echo "$O_TOTAL_P99")
                    O_TOTAL_AVG=$(python3 -c "print($O_TOTAL_AVG + $(echo $AGG | cut -d',' -f6))" 2>/dev/null || echo "$O_TOTAL_AVG")
                    O_TOTAL_RPS=$(python3 -c "print($O_TOTAL_RPS + $(echo $AGG | cut -d',' -f10))" 2>/dev/null || echo "$O_TOTAL_RPS")
                done

                if [ $D_COUNT -gt 0 ] && [ $O_COUNT -gt 0 ]; then
                    D_P99=$(python3 -c "print(f'{$D_TOTAL_P99 / $D_COUNT:.0f}')" 2>/dev/null || echo "?")
                    O_P99=$(python3 -c "print(f'{$O_TOTAL_P99 / $O_COUNT:.0f}')" 2>/dev/null || echo "?")
                    D_RPS=$(python3 -c "print(f'{$D_TOTAL_RPS / $D_COUNT:.1f}')" 2>/dev/null || echo "?")
                    O_RPS=$(python3 -c "print(f'{$O_TOTAL_RPS / $O_COUNT:.1f}')" 2>/dev/null || echo "?")

                    P99_IMP=$(python3 -c "
d=$D_P99; o=$O_P99
if d == 0: print('N/A')
else:
    imp = ((d - o) / d) * 100
    print(f'+{imp:.1f}%' if imp > 0 else f'{imp:.1f}%')
" 2>/dev/null || echo "N/A")

                    RPS_IMP=$(python3 -c "
d=$D_RPS; o=$O_RPS
if d == 0: print('N/A')
else:
    imp = ((o - d) / d) * 100
    print(f'+{imp:.1f}%' if imp > 0 else f'{imp:.1f}%')
" 2>/dev/null || echo "N/A")

                    printf "| %-12s | %-12s | %-12s | %-12s | %-12s |\n" \
                        "Metric" "Default (avg)" "OCAS (avg)" "Improvement" "Runs"
                    printf "|%s|%s|%s|%s|%s|\n" \
                        "--------------" "--------------" "--------------" "--------------" "--------------"
                    printf "| %-12s | %-12s | %-12s | %-12s | %-12s |\n" \
                        "P99 (ms)" "${D_P99}ms" "${O_P99}ms" "$P99_IMP" "${D_COUNT}d/${O_COUNT}o"
                    printf "| %-12s | %-12s | %-12s | %-12s | %-12s |\n" \
                        "RPS" "$D_RPS" "$O_RPS" "$RPS_IMP" ""
                    echo ""
                fi
            done
            echo "---"
            echo ""
        done

    } > "$REPORT"

    ok "Report saved: $REPORT"
    echo ""
    cat "$REPORT"
}

# ============================================================
# Main
# ============================================================

if [ "$1" == "report" ]; then
    generate_report
    exit 0
fi

if [ "$#" -lt 1 ]; then
    echo "OCAS Full Experiment Matrix Runner"
    echo ""
    echo "Usage:"
    echo "  $0 <USERS>                — Both steady + bursty"
    echo "  $0 <USERS> steady         — Steady traffic only"
    echo "  $0 <USERS> bursty         — Bursty traffic only"
    echo "  $0 report                 — Regenerate summary report"
    echo ""
    echo "Examples:"
    echo "  $0 20                     — Light load (both shapes)"
    echo "  $0 100                    — Medium load (both shapes)"
    echo "  $0 500                    — Heavy load (both shapes)"
    echo "  $0 100 steady             — Only steady @ 100 users"
    echo ""
    echo "Config:"
    echo "  App:              Google Online Boutique"
    echo "  Threshold:        k=$OPTIMAL_MULTIPLIER (optimal from sweep)"
    echo "  Default runs:     $DEFAULT_RUNS per shape"
    echo "  OCAS runs:        $OCAS_RUNS per shape"
    echo "  Test duration:    $TEST_DURATION"
    echo "  Total per load:   $((DEFAULT_RUNS + OCAS_RUNS)) runs × 2 shapes = $((2 * (DEFAULT_RUNS + OCAS_RUNS))) tests (~$(( (DEFAULT_RUNS + OCAS_RUNS) * 2 * 15 / 60 )) hours)"
    exit 1
fi

USERS=$1
SHAPE_FILTER=${2:-}

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║     OCAS Full Experiment Matrix (v4)                       ║"
echo "║     App: Online Boutique                                   ║"
echo "║     Users: ${USERS} | Threshold: k=${OPTIMAL_MULTIPLIER}                    ║"
if [ -n "$SHAPE_FILTER" ]; then
echo "║     Shape: ${SHAPE_FILTER} only                                      ║"
echo "║     Tests: $((DEFAULT_RUNS + OCAS_RUNS)) (${DEFAULT_RUNS} default + ${OCAS_RUNS} OCAS)                      ║"
else
echo "║     Shapes: steady + bursty                                ║"
echo "║     Tests: $((2 * (DEFAULT_RUNS + OCAS_RUNS))) (2 × (${DEFAULT_RUNS} default + ${OCAS_RUNS} OCAS))                ║"
fi
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

START_TIME=$(date +%s)

# Run shapes
if [ -z "$SHAPE_FILTER" ] || [ "$SHAPE_FILTER" == "steady" ]; then
    run_shape "$USERS" "steady"
fi

if [ -z "$SHAPE_FILTER" ] || [ "$SHAPE_FILTER" == "bursty" ]; then
    run_shape "$USERS" "bursty"
fi

# Generate comparison report
generate_report

END_TIME=$(date +%s)
ELAPSED_MIN=$(( (END_TIME - START_TIME) / 60 ))

echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║     EXPERIMENT COMPLETE!                                   ║"
echo "║     Duration: ${ELAPSED_MIN} minutes                                 ║"
echo "║     Results:  $RESULTS_BASE/${USERS}_users/                ║"
echo "║     Report:   $RESULTS_BASE/matrix_summary.md              ║"
echo "╚══════════════════════════════════════════════════════════════╝"
