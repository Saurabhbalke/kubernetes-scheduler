#!/bin/bash
# ============================================================
# OCAS MTP-II Test Matrix Runner (v3)
#
# Directory Structure:
#   v3/<USERS>_users/<SHAPE>/r<N>/default/  — Default scheduler results
#   v3/<USERS>_users/<SHAPE>/r<N>/ocas/     — OCAS scheduler results
#   v3/<USERS>_users/<SHAPE>/r<N>/result.txt — Side-by-side comparison
#
# Usage:
#   Single run pair:
#     ./run_test_matrix.sh 100 steady
#   Full matrix (3 runs × all loads × all shapes):
#     ./run_test_matrix.sh all
#   Specific run number:
#     ./run_test_matrix.sh 100 steady 2       (run r2)
#   Single scheduler only:
#     ./run_test_matrix.sh 100 steady 1 ocas  (run r1 ocas only)
#   Regenerate report:
#     ./run_test_matrix.sh report 100 steady 1
# ============================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."
RESULTS_BASE="$BASE_DIR/results/v3"
NAMESPACE="application"
TEST_DURATION="15m"
NUM_RUNS=3

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn(){ echo -e "${YELLOW}[!]${NC} $1"; }

# ============================================================
# run_single_test <USERS> <RATE> <SHAPE> <SCHEDULER> <RUN_NUM>
# ============================================================
run_single_test() {
    local USERS=$1
    local RATE=$2
    local SHAPE=$3
    local SCHEDULER=$4
    local RUN=$5
    local OUT_DIR="$RESULTS_BASE/${USERS}_users/${SHAPE}/r${RUN}/${SCHEDULER}"

    mkdir -p "$OUT_DIR"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Running: ${USERS} users / ${SHAPE} / ${SCHEDULER} / r${RUN}"
    echo "  Output:  ${OUT_DIR}"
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

    # --- Disable built-in loadgenerator ---
    kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=0 2>/dev/null || true

    # --- Configure Scheduler Mode ---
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

    # --- Restart Application Pods ---
    log "Restarting application pods to flush placement state..."
    kubectl rollout restart deployment -n $NAMESPACE
    sleep 10
    kubectl rollout status deployment/frontend -n $NAMESPACE --timeout=180s
    ok "All pods restarted."

    # Re-label pods with sim-region (new pods from rollout restart lose labels)
    log "Re-labeling pods with sim-region for Chaos Mesh..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    log "Waiting 90s for cluster stabilization..."
    sleep 90

    # --- Record Pod Placement ---
    kubectl get pods -n $NAMESPACE -o wide > "$OUT_DIR/pod_placement.txt"
    ok "Pod placement recorded → pod_placement.txt"

    # --- Record Scheduling Delay ---
    log "Measuring scheduling delay..."
    cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot
    ok "Scheduling delay recorded → scheduling_delay.csv"

    # --- Record Cross-Node Traffic (Pod distribution per node) ---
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
    ok "Cross-node distribution recorded → cross_node_traffic.txt"

    # --- Overhead Measurement (OCAS only) ---
    local OVERHEAD_PID=""
    if [ "$SCHEDULER" == "ocas" ]; then
        log "Starting background overhead monitoring..."
        cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_overhead.sh" 900 30 &
        OVERHEAD_PID=$!
    fi

    # --- Run Load Test ---
    log "Starting Locust load test ($SHAPE, $USERS users) against $FRONTEND_URL..."
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u $USERS -r $RATE -t $TEST_DURATION \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete!"

    # --- Wait for overhead monitoring ---
    if [ -n "$OVERHEAD_PID" ]; then
        wait $OVERHEAD_PID 2>/dev/null || true
        ok "Overhead monitoring complete."
    fi

    # --- Capture OCAS component logs ---
    log "Saving OCAS component logs..."
    kubectl logs deployment/topology-updater -n default --tail=200 > "$OUT_DIR/topology_updater.log" 2>/dev/null || true
    kubectl logs deployment/coupling-analyzer -n default --tail=200 > "$OUT_DIR/analyzer.log" 2>/dev/null || true
    kubectl logs deployment/pod-logger-webhook -n default --tail=200 > "$OUT_DIR/webhook.log" 2>/dev/null || true
    kubectl logs deployment/ocas-descheduler -n default --tail=200 > "$OUT_DIR/descheduler.log" 2>/dev/null || true
    ok "Component logs saved."

    # --- Save NetworkTopology and CouplingMap CRD snapshots ---
    kubectl get networktopology cluster-topology -o yaml > "$OUT_DIR/network_topology.yaml" 2>/dev/null || true
    kubectl get couplingmap live-coupling-map -o yaml > "$OUT_DIR/coupling_map.yaml" 2>/dev/null || true
    ok "CRD snapshots saved."

    # --- Restore loadgenerator ---
    kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=1 2>/dev/null || true

    echo ""
    ok "TEST COMPLETE: ${USERS} users / ${SHAPE} / ${SCHEDULER} / r${RUN}"
    echo ""
}

# ============================================================
# generate_result_txt <USERS> <SHAPE> <RUN_NUM>
# Reads r<N>/default/ and r<N>/ocas/ stats, creates result.txt
# ============================================================
generate_result_txt() {
    local USERS=$1
    local SHAPE=$2
    local RUN=$3
    local DIR="$RESULTS_BASE/${USERS}_users/${SHAPE}/r${RUN}"
    local DEFAULT_CSV="$DIR/default/stats_stats.csv"
    local OCAS_CSV="$DIR/ocas/stats_stats.csv"
    local DEFAULT_DELAY="$DIR/default/scheduling_delay_summary.csv"
    local OCAS_DELAY="$DIR/ocas/scheduling_delay_summary.csv"
    local RESULT="$DIR/result.txt"

    echo ""
    log "Generating comparison report: $RESULT"

    {
        echo "╔══════════════════════════════════════════════════════════════════════════════╗"
        echo "║              OCAS vs Default Scheduler — Experiment Results                 ║"
        echo "╠══════════════════════════════════════════════════════════════════════════════╣"
        echo "║  Load:      ${USERS} users                                                 "
        echo "║  Shape:     ${SHAPE}                                                       "
        echo "║  Run:       r${RUN}                                                        "
        echo "║  Duration:  15 minutes                                                     "
        echo "║  Date:      $(date +'%Y-%m-%d %H:%M:%S')                                   "
        echo "╚══════════════════════════════════════════════════════════════════════════════╝"
        echo ""

        # --- Extract Aggregated metrics from CSVs ---
        if [ ! -f "$DEFAULT_CSV" ] || [ ! -f "$OCAS_CSV" ]; then
            echo "ERROR: Missing CSV files. Ensure both default and ocas tests have completed."
            echo "  Expected: $DEFAULT_CSV"
            echo "  Expected: $OCAS_CSV"
            return
        fi

        # Parse aggregated row
        D_AGG=$(grep "Aggregated" "$DEFAULT_CSV" | tr -d '\r')
        O_AGG=$(grep "Aggregated" "$OCAS_CSV" | tr -d '\r')

        D_REQ=$(echo "$D_AGG" | cut -d',' -f3)
        O_REQ=$(echo "$O_AGG" | cut -d',' -f3)
        D_FAIL=$(echo "$D_AGG" | cut -d',' -f4)
        O_FAIL=$(echo "$O_AGG" | cut -d',' -f4)
        D_AVG=$(echo "$D_AGG" | cut -d',' -f6)
        O_AVG=$(echo "$O_AGG" | cut -d',' -f6)
        D_MAX=$(echo "$D_AGG" | cut -d',' -f8)
        O_MAX=$(echo "$O_AGG" | cut -d',' -f8)
        D_RPS=$(echo "$D_AGG" | cut -d',' -f10)
        O_RPS=$(echo "$O_AGG" | cut -d',' -f10)
        D_P50=$(echo "$D_AGG" | cut -d',' -f12)
        O_P50=$(echo "$O_AGG" | cut -d',' -f12)
        D_P95=$(echo "$D_AGG" | cut -d',' -f17)
        O_P95=$(echo "$O_AGG" | cut -d',' -f17)
        D_P99=$(echo "$D_AGG" | cut -d',' -f19)
        O_P99=$(echo "$O_AGG" | cut -d',' -f19)

        calc_improvement() {
            local default_val=$1
            local ocas_val=$2
            if [ -z "$default_val" ] || [ -z "$ocas_val" ]; then
                echo "N/A"
                return
            fi
            python3 -c "
d = float('$default_val')
o = float('$ocas_val')
if d == 0:
    print('N/A')
else:
    imp = ((d - o) / d) * 100
    if imp > 0:
        print(f'+{imp:.1f}% faster')
    elif imp < 0:
        print(f'{imp:.1f}% slower')
    else:
        print('Parity')
" 2>/dev/null || echo "N/A"
        }

        P95_IMP=$(calc_improvement "$D_P95" "$O_P95")
        P99_IMP=$(calc_improvement "$D_P99" "$O_P99")
        AVG_IMP=$(calc_improvement "$D_AVG" "$O_AVG")
        MAX_IMP=$(calc_improvement "$D_MAX" "$O_MAX")

        echo "┌─────────────────────────────────────────────────────────────────────────────┐"
        echo "│                        LATENCY COMPARISON                                  │"
        echo "├──────────────────────┬──────────────────┬──────────────────┬────────────────┤"
        printf "│ %-20s │ %16s │ %16s │ %14s │\n" "Metric" "Default" "OCAS" "Improvement"
        echo "├──────────────────────┼──────────────────┼──────────────────┼────────────────┤"
        printf "│ %-20s │ %13s ms │ %13s ms │ %14s │\n" "P50 (Median)" "$D_P50" "$O_P50" "$(calc_improvement $D_P50 $O_P50)"
        printf "│ %-20s │ %13s ms │ %13s ms │ %14s │\n" "P95" "$D_P95" "$O_P95" "$P95_IMP"
        printf "│ %-20s │ %13s ms │ %13s ms │ %14s │\n" "P99" "$D_P99" "$O_P99" "$P99_IMP"
        printf "│ %-20s │ %12.2f ms │ %12.2f ms │ %14s │\n" "Average" "$D_AVG" "$O_AVG" "$AVG_IMP"
        printf "│ %-20s │ %12.2f ms │ %12.2f ms │ %14s │\n" "Max" "$D_MAX" "$O_MAX" "$MAX_IMP"
        echo "└──────────────────────┴──────────────────┴──────────────────┴────────────────┘"
        echo ""

        echo "┌─────────────────────────────────────────────────────────────────────────────┐"
        echo "│                        THROUGHPUT COMPARISON                                │"
        echo "├──────────────────────┬──────────────────┬──────────────────┬────────────────┤"
        printf "│ %-20s │ %16s │ %16s │ %14s │\n" "Metric" "Default" "OCAS" "Difference"
        echo "├──────────────────────┼──────────────────┼──────────────────┼────────────────┤"
        printf "│ %-20s │ %16s │ %16s │ %14s │\n" "Total Requests" "$D_REQ" "$O_REQ" ""
        printf "│ %-20s │ %16s │ %16s │ %14s │\n" "Failed Requests" "$D_FAIL" "$O_FAIL" ""
        printf "│ %-20s │ %12.2f rps │ %12.2f rps │ %14s │\n" "Throughput (RPS)" "$D_RPS" "$O_RPS" ""
        echo "└──────────────────────┴──────────────────┴──────────────────┴────────────────┘"
        echo ""

        # --- Scheduling Delay ---
        echo "┌─────────────────────────────────────────────────────────────────────────────┐"
        echo "│                        SCHEDULING DELAY                                    │"
        echo "├──────────────────────┬──────────────────┬──────────────────┬────────────────┤"
        printf "│ %-20s │ %16s │ %16s │ %14s │\n" "Metric" "Default" "OCAS" "Difference"
        echo "├──────────────────────┼──────────────────┼──────────────────┼────────────────┤"

        get_delay_val() {
            local file=$1
            local metric=$2
            if [ -f "$file" ]; then
                grep "$metric" "$file" | cut -d',' -f2 | tr -d '\r'
            else
                echo "N/A"
            fi
        }

        D_AVG_DELAY=$(get_delay_val "$DEFAULT_DELAY" "AvgDelayMs")
        O_AVG_DELAY=$(get_delay_val "$OCAS_DELAY" "AvgDelayMs")
        D_P50_DELAY=$(get_delay_val "$DEFAULT_DELAY" "P50DelayMs")
        O_P50_DELAY=$(get_delay_val "$OCAS_DELAY" "P50DelayMs")
        D_P99_DELAY=$(get_delay_val "$DEFAULT_DELAY" "P99DelayMs")
        O_P99_DELAY=$(get_delay_val "$OCAS_DELAY" "P99DelayMs")
        D_MIN_DELAY=$(get_delay_val "$DEFAULT_DELAY" "MinDelayMs")
        O_MIN_DELAY=$(get_delay_val "$OCAS_DELAY" "MinDelayMs")
        D_MAX_DELAY=$(get_delay_val "$DEFAULT_DELAY" "MaxDelayMs")
        O_MAX_DELAY=$(get_delay_val "$OCAS_DELAY" "MaxDelayMs")

        printf "│ %-20s │ %13s ms │ %13s ms │ %14s │\n" "Average Delay" "$D_AVG_DELAY" "$O_AVG_DELAY" ""
        printf "│ %-20s │ %13s ms │ %13s ms │ %14s │\n" "P50 Delay" "$D_P50_DELAY" "$O_P50_DELAY" ""
        printf "│ %-20s │ %13s ms │ %13s ms │ %14s │\n" "P99 Delay" "$D_P99_DELAY" "$O_P99_DELAY" ""
        printf "│ %-20s │ %13s ms │ %13s ms │ %14s │\n" "Min Delay" "$D_MIN_DELAY" "$O_MIN_DELAY" ""
        printf "│ %-20s │ %13s ms │ %13s ms │ %14s │\n" "Max Delay" "$D_MAX_DELAY" "$O_MAX_DELAY" ""
        echo "└──────────────────────┴──────────────────┴──────────────────┴────────────────┘"
        echo ""

        # --- Cross-Node Traffic ---
        echo "┌─────────────────────────────────────────────────────────────────────────────┐"
        echo "│                    CROSS-NODE POD DISTRIBUTION                             │"
        echo "├──────────────────────┬──────────────────┬──────────────────────────────────┤"
        printf "│ %-20s │ %16s │ %32s │\n" "Region" "Default" "OCAS"
        echo "├──────────────────────┼──────────────────┼──────────────────────────────────┤"

        for region in aws-us-east gcp-eu-west; do
            D_COUNT="N/A"
            O_COUNT="N/A"
            if [ -f "$DIR/default/cross_node_traffic.txt" ]; then
                D_COUNT=$(grep "$region:" "$DIR/default/cross_node_traffic.txt" | awk '{print $2}' | head -1)
            fi
            if [ -f "$DIR/ocas/cross_node_traffic.txt" ]; then
                O_COUNT=$(grep "$region:" "$DIR/ocas/cross_node_traffic.txt" | awk '{print $2}' | head -1)
            fi
            printf "│ %-20s │ %13s pods│ %29s pods│\n" "$region" "${D_COUNT:-N/A}" "${O_COUNT:-N/A}"
        done
        echo "└──────────────────────┴──────────────────┴──────────────────────────────────┘"
        echo ""

        # --- OCAS Overhead ---
        if [ -f "$DIR/ocas/overhead_summary.csv" ]; then
            echo "┌─────────────────────────────────────────────────────────────────────────────┐"
            echo "│                    OCAS COMPONENT OVERHEAD                                 │"
            echo "├──────────────────────┬──────────┬──────────┬──────────┬────────────────────┤"
            printf "│ %-20s │ %8s │ %8s │ %8s │ %18s │\n" "Component" "Avg CPU" "Avg MEM" "Max CPU" "Max MEM"
            echo "├──────────────────────┼──────────┼──────────┼──────────┼────────────────────┤"
            tail -n +2 "$DIR/ocas/overhead_summary.csv" | while IFS=',' read -r name avg_cpu avg_mem max_cpu max_mem; do
                printf "│ %-20s │ %5s mC │ %5s Mi │ %5s mC │ %15s Mi │\n" "$name" "$avg_cpu" "$avg_mem" "$max_cpu" "$max_mem"
            done
            echo "└──────────────────────┴──────────┴──────────┴──────────┴────────────────────┘"
            echo ""
        fi

        echo "═══════════════════════════════════════════════════════════════════════════════"
        echo "  Run:     r${RUN}"
        echo "  Files:"
        echo "    Default: $DIR/default/"
        echo "    OCAS:    $DIR/ocas/"
        echo "═══════════════════════════════════════════════════════════════════════════════"

    } > "$RESULT"

    ok "Comparison report saved: $RESULT"
    echo ""
    cat "$RESULT"
}

# ============================================================
# run_pair <USERS> <RATE> <SHAPE> <RUN_NUM>
# Runs both Default and OCAS for a single run, then result.txt
# ============================================================
run_pair() {
    local USERS=$1
    local RATE=$2
    local SHAPE=$3
    local RUN=$4

    log "═══ Starting test pair: ${USERS} users / ${SHAPE} / r${RUN} ═══"

    run_single_test "$USERS" "$RATE" "$SHAPE" "default" "$RUN"
    run_single_test "$USERS" "$RATE" "$SHAPE" "ocas" "$RUN"
    generate_result_txt "$USERS" "$SHAPE" "$RUN"

    ok "═══ Test pair complete: ${USERS} users / ${SHAPE} / r${RUN} ═══"
}

# ============================================================
# run_all_runs <USERS> <RATE> <SHAPE>
# Runs r1, r2, r3 for a given load+shape combination
# ============================================================
run_all_runs() {
    local USERS=$1
    local RATE=$2
    local SHAPE=$3

    for RUN in $(seq 1 $NUM_RUNS); do
        run_pair "$USERS" "$RATE" "$SHAPE" "$RUN"
    done
}

# ============================================================
# Main
# ============================================================

get_rate() {
    case $1 in
        50)  echo 5 ;;
        100) echo 10 ;;
        200) echo 20 ;;
        500) echo 50 ;;
        *)   echo $(($1 / 10)) ;;
    esac
}

if [ "$1" == "all" ]; then
    echo "╔══════════════════════════════════════════════════════════════════════╗"
    echo "║     OCAS Full Test Matrix (v3)                                     ║"
    echo "║     3 loads × 2 shapes × 3 runs × 2 schedulers = 36 tests         ║"
    echo "║     Estimated time: ~9 hours                                       ║"
    echo "╚══════════════════════════════════════════════════════════════════════╝"

    run_all_runs 50  5   steady
    run_all_runs 50  5   bursty
    run_all_runs 100 10  steady
    run_all_runs 100 10  bursty
    run_all_runs 200 20  steady
    run_all_runs 200 20  bursty

    echo ""
    echo "╔══════════════════════════════════════════════════════════════════════╗"
    echo "║     ALL 36 TESTS COMPLETE!                                         ║"
    echo "║     Results: experiments/results/v3/                                ║"
    echo "╚══════════════════════════════════════════════════════════════════════╝"

elif [ "$1" == "report" ]; then
    # Regenerate result.txt: report <USERS> <SHAPE> <RUN>
    if [ "$#" -ne 4 ]; then
        echo "Usage: $0 report <USERS> <SHAPE> <RUN>"
        echo "Example: $0 report 100 steady 1"
        exit 1
    fi
    generate_result_txt "$2" "$3" "$4"

elif [ "$#" -eq 2 ]; then
    # <USERS> <SHAPE> → run all 3 runs (r1, r2, r3)
    USERS=$1
    SHAPE=$2
    RATE=$(get_rate $USERS)

    run_all_runs "$USERS" "$RATE" "$SHAPE"

elif [ "$#" -eq 3 ]; then
    # <USERS> <SHAPE> <RUN> → run a single pair (default + ocas)
    USERS=$1
    SHAPE=$2
    RUN=$3
    RATE=$(get_rate $USERS)

    run_pair "$USERS" "$RATE" "$SHAPE" "$RUN"

elif [ "$#" -eq 4 ]; then
    # <USERS> <SHAPE> <RUN> <SCHEDULER> → run a single test
    USERS=$1
    SHAPE=$2
    RUN=$3
    SCHEDULER=$4
    RATE=$(get_rate $USERS)

    run_single_test "$USERS" "$RATE" "$SHAPE" "$SCHEDULER" "$RUN"
    echo ""
    warn "Only ran $SCHEDULER for r${RUN}. To generate result.txt, run the other scheduler too, then:"
    echo "  $0 report $USERS $SHAPE $RUN"

else
    echo "OCAS Test Matrix Runner (v3)"
    echo ""
    echo "Usage:"
    echo "  $0 all                                — Run full 36-test matrix (3 runs each)"
    echo "  $0 <USERS> <SHAPE>                    — Run 3 runs of default+ocas pairs"
    echo "  $0 <USERS> <SHAPE> <RUN>              — Run 1 pair (default+ocas) for run N"
    echo "  $0 <USERS> <SHAPE> <RUN> <SCHEDULER>  — Run single test only"
    echo "  $0 report <USERS> <SHAPE> <RUN>       — Regenerate result.txt from existing data"
    echo ""
    echo "Examples:"
    echo "  $0 100 steady              — Run r1, r2, r3 for 100-user steady"
    echo "  $0 100 steady 2            — Run only r2 pair (default + ocas)"
    echo "  $0 200 bursty 1 ocas       — Run only OCAS for r1 bursty 200-user"
    echo "  $0 report 100 steady 1     — Regenerate r1 report from existing CSVs"
    echo "  $0 all                     — Run everything (≈9 hours)"
    echo ""
    echo "Directory structure:"
    echo "  v3/50_users/steady/r1/default/  ← CSVs, logs, pod_placement"
    echo "  v3/50_users/steady/r1/ocas/     ← CSVs, logs, overhead"
    echo "  v3/50_users/steady/r1/result.txt"
    echo "  v3/50_users/steady/r2/..."
    echo "  v3/50_users/steady/r3/..."
    exit 1
fi
