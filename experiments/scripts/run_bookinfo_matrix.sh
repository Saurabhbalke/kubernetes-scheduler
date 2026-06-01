#!/bin/bash
# ============================================================
# OCAS Full Experiment Matrix Runner — Bookinfo (v4)
#
# Runs the complete thesis experiment matrix for Istio Bookinfo.
#
# Prerequisites:
#   1. Online Boutique must be removed first
#   2. Bookinfo must be deployed:
#        ./experiments/apps/bookinfo/deploy.sh
#
# Per invocation (one user count):
#   - Steady traffic:  2 default + 3 OCAS = 5 runs
#   - Bursty traffic:  2 default + 3 OCAS = 5 runs
#   - Total: 10 runs × 15min = ~2.5 hours
#
# Usage:
#   ./run_bookinfo_matrix.sh deploy              # Deploy Bookinfo
#   ./run_bookinfo_matrix.sh teardown-boutique    # Remove Boutique first
#   ./run_bookinfo_matrix.sh <USERS>              # Run one load level
#   ./run_bookinfo_matrix.sh <USERS> steady       # Steady traffic only
#   ./run_bookinfo_matrix.sh <USERS> bursty       # Bursty traffic only
#   ./run_bookinfo_matrix.sh report               # Regenerate report
#
# Examples:
#   ./run_bookinfo_matrix.sh teardown-boutique
#   ./run_bookinfo_matrix.sh deploy
#   ./run_bookinfo_matrix.sh 20
#   ./run_bookinfo_matrix.sh 100
#   ./run_bookinfo_matrix.sh 300
# ============================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."
APP_NAME="bookinfo"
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
        LOCUST_FILE="$BASE_DIR/locust/bookinfo_locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/bookinfo_locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4))
    fi

    # Bookinfo uses productpage-external service
    FRONTEND_IP=$(kubectl get svc productpage-external -n $NAMESPACE \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
    
    if [ -z "$FRONTEND_IP" ]; then
        err "No productpage-external LoadBalancer IP found!"
        err "Deploy Bookinfo first: $0 deploy"
        exit 1
    fi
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
    echo "  App:       Bookinfo"
    echo "  Running:   ${USERS} users / ${SHAPE} / ${SCHEDULER}"
    echo "  Output:    ${OUT_DIR}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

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
    log "Restarting Bookinfo pods to flush placement state..."
    kubectl rollout restart deployment -n $NAMESPACE
    sleep 10
    # Wait for productpage (main entry point)
    kubectl rollout status deployment/productpage-v1 -n $NAMESPACE --timeout=180s
    # Wait for others
    kubectl rollout status deployment/details-v1 -n $NAMESPACE --timeout=120s || true
    kubectl rollout status deployment/reviews-v1 -n $NAMESPACE --timeout=120s || true
    kubectl rollout status deployment/ratings-v1 -n $NAMESPACE --timeout=120s || true
    ok "All Bookinfo pods restarted."

    # Re-label pods for Chaos Mesh
    log "Re-labeling pods with sim-region for Chaos Mesh..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    # Wait for stabilization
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
    echo "║  App: Bookinfo | Shape: $SHAPE | Users: $USERS              "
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
    log "Generating Bookinfo matrix summary report..."

    {
        echo "# OCAS Full Experiment Matrix — Istio Bookinfo"
        echo ""
        echo "**Threshold**: k=$OPTIMAL_MULTIPLIER (T = mean + ${OPTIMAL_MULTIPLIER} × std)"
        echo ""
        echo "**Generated**: $(date +'%Y-%m-%d %H:%M:%S')"
        echo ""

        for USERS in 20 100 300 500; do
            USER_DIR="$RESULTS_BASE/${USERS}_users"
            if [ ! -d "$USER_DIR" ]; then continue; fi

            echo "## ${USERS} Users"
            echo ""

            for SHAPE in steady bursty; do
                SHAPE_DIR="$USER_DIR/$SHAPE"
                if [ ! -d "$SHAPE_DIR" ]; then continue; fi

                echo "### ${SHAPE^} Traffic"
                echo ""
                printf "| %-10s | %-4s | %-8s | %-8s | %-8s | %-8s | %-8s | %-8s | %-8s | %-8s |\n" \
                    "Scheduler" "Run" "Reqs" "Fails" "P50" "P95" "P99" "Avg" "RPS" "Evicts"
                printf "|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|\n" \
                    "------------" "------" "----------" "----------" "----------" "----------" "----------" "----------" "----------" "----------"

                # Default runs
                for run_dir in "$SHAPE_DIR"/r*/default; do
                    if [ ! -f "$run_dir/stats_stats.csv" ]; then continue; fi
                    RN=$(basename $(dirname "$run_dir"))
                    AGG=$(grep "Aggregated" "$run_dir/stats_stats.csv" | tr -d '\r')
                    REQS=$(echo "$AGG" | cut -d',' -f3)
                    FAILS=$(echo "$AGG" | cut -d',' -f4)
                    P50=$(echo "$AGG" | cut -d',' -f12)
                    P95=$(echo "$AGG" | cut -d',' -f17)
                    P99=$(echo "$AGG" | cut -d',' -f19)
                    AVG=$(echo "$AGG" | cut -d',' -f6)
                    RPS=$(echo "$AGG" | cut -d',' -f10)
                    printf "| %-10s | %-4s | %-8s | %-8s | %-8s | %-8s | %-8s | %-8.1f | %-8.1f | %-8s |\n" \
                        "Default" "$RN" "$REQS" "$FAILS" "$P50" "$P95" "$P99" "$AVG" "$RPS" "N/A"
                done

                # OCAS runs
                for run_dir in "$SHAPE_DIR"/r*/ocas; do
                    if [ ! -f "$run_dir/stats_stats.csv" ]; then continue; fi
                    RN=$(basename $(dirname "$run_dir"))
                    AGG=$(grep "Aggregated" "$run_dir/stats_stats.csv" | tr -d '\r')
                    REQS=$(echo "$AGG" | cut -d',' -f3)
                    FAILS=$(echo "$AGG" | cut -d',' -f4)
                    P50=$(echo "$AGG" | cut -d',' -f12)
                    P95=$(echo "$AGG" | cut -d',' -f17)
                    P99=$(echo "$AGG" | cut -d',' -f19)
                    AVG=$(echo "$AGG" | cut -d',' -f6)
                    RPS=$(echo "$AGG" | cut -d',' -f10)
                    EV=$(grep "eviction_count" "$run_dir/eviction_summary.csv" 2>/dev/null | cut -d',' -f2 || echo "?")
                    printf "| %-10s | %-4s | %-8s | %-8s | %-8s | %-8s | %-8s | %-8.1f | %-8.1f | %-8s |\n" \
                        "OCAS" "$RN" "$REQS" "$FAILS" "$P50" "$P95" "$P99" "$AVG" "$RPS" "${EV:-0}"
                done

                echo ""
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

case "$1" in
    report)
        generate_report
        exit 0
        ;;
    deploy)
        log "Deploying Bookinfo..."
        bash "$BASE_DIR/apps/bookinfo/deploy.sh"
        exit 0
        ;;
    teardown-boutique)
        log "Tearing down Online Boutique from namespace '$NAMESPACE'..."
        kubectl delete -f "$PROJECT_DIR/test-v1/microservices-demo/release/kubernetes-manifests.yaml" \
            -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
        log "Waiting 15s for pods to terminate..."
        sleep 15
        ok "Boutique removed. Now run: $0 deploy"
        exit 0
        ;;
    teardown)
        bash "$BASE_DIR/apps/bookinfo/deploy.sh" teardown
        exit 0
        ;;
esac

if [ "$#" -lt 1 ]; then
    echo "OCAS Bookinfo Experiment Matrix Runner"
    echo ""
    echo "Usage:"
    echo "  $0 deploy                 — Deploy Bookinfo to '$NAMESPACE'"
    echo "  $0 teardown-boutique      — Remove Online Boutique first"
    echo "  $0 <USERS>                — Both steady + bursty"
    echo "  $0 <USERS> steady         — Steady traffic only"
    echo "  $0 <USERS> bursty         — Bursty traffic only"
    echo "  $0 report                 — Regenerate summary report"
    echo "  $0 teardown               — Remove Bookinfo"
    echo ""
    echo "Workflow:"
    echo "  1. $0 teardown-boutique"
    echo "  2. $0 deploy"
    echo "  3. $0 20              # Light load"
    echo "  4. $0 100             # Medium load"
    echo "  5. $0 300             # Heavy load"
    echo "  6. $0 report          # Generate report"
    echo ""
    echo "Config:"
    echo "  App:              Istio Bookinfo (productpage → reviews → ratings + details)"
    echo "  Threshold:        k=$OPTIMAL_MULTIPLIER (optimal from sweep)"
    echo "  Default runs:     $DEFAULT_RUNS per shape"
    echo "  OCAS runs:        $OCAS_RUNS per shape"
    echo "  Test duration:    $TEST_DURATION"
    echo "  Total per load:   $((DEFAULT_RUNS + OCAS_RUNS)) runs × 2 shapes = $((2 * (DEFAULT_RUNS + OCAS_RUNS))) tests"
    exit 1
fi

USERS=$1
SHAPE_FILTER=${2:-}

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║     OCAS Experiment Matrix (v4) — Bookinfo                 ║"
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

# Generate report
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
