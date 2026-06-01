#!/bin/bash
# ============================================================
# SockShop Full Experiment Matrix Runner
#
# Runs 3 default + 3 OCAS runs for each combination of:
#   - Load: 20 / 100 / 300 users
#   - Shape: steady / bursty
#
# OCAS threshold: k=0.25 (update after running threshold sweep
# if a different value is found to be optimal)
#
# Output structure:
#   results/v4/sockshop/
#     20_users/steady/r{1,2,3}/{default,ocas}/
#     20_users/bursty/r{1,2,3}/{default,ocas}/
#     100_users/steady/r{1,2,3}/{default,ocas}/
#     100_users/bursty/r{1,2,3}/{default,ocas}/
#     300_users/steady/r{1,2,3}/{default,ocas}/
#     300_users/bursty/r{1,2,3}/{default,ocas}/
#     matrix_summary.md
#
# Usage:
#   ./run_sockshop_matrix.sh              — Full matrix (all loads)
#   ./run_sockshop_matrix.sh 20           — Only 20 users (both shapes)
#   ./run_sockshop_matrix.sh 100 steady   — Only 100 users, steady
#   ./run_sockshop_matrix.sh report       — Regenerate summary
#   ./run_sockshop_matrix.sh deploy       — Deploy SockShop and exit
#   ./run_sockshop_matrix.sh teardown     — Remove SockShop and exit
# ============================================================

# NOTE: set -e intentionally NOT set — we want tests to continue even if
# a single kubectl describe or log-fetch fails mid-run.
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."

RESULTS_BASE="$BASE_DIR/results/v4/sockshop"
NAMESPACE="application"
TEST_DURATION="15m"
NUM_RUNS=3
THRESHOLD_MULTIPLIER="0.25"  # Optimal from threshold sweep (lowest P99 improvement)

ALL_LOADS=(20 100 300)
ALL_SHAPES=(steady bursty)

LOCUST_STEADY="$BASE_DIR/locust/sockshop_locustfile_steady.py"
LOCUST_BURSTY="$BASE_DIR/locust/sockshop_locustfile_bursty.py"
DEPLOY_SCRIPT="$PROJECT_DIR/experiments/apps/sockshop/deploy.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'
YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'
log()  { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()   { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }
sep()  { echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"; }

# ──────────────────────────────────────────────────────────────
# Helpers
# ──────────────────────────────────────────────────────────────
get_frontend_url() {
    IP=$(kubectl get svc frontend-external -n "$NAMESPACE" \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
    [ -z "$IP" ] && err "frontend-external IP not found. Run: $0 deploy"
    echo "http://${IP}:80"
}

enable_default_scheduler() {
    log "Configuring DEFAULT scheduler..."
    kubectl delete -f "$PROJECT_DIR/webhook/webhook_resources.yaml" \
        --ignore-not-found 2>/dev/null || true
    kubectl scale deployment ocas-descheduler -n default \
        --replicas=0 2>/dev/null || true
}

enable_ocas_scheduler() {
    log "Configuring OCAS scheduler (k=$THRESHOLD_MULTIPLIER)..."
    kubectl set env deployment/coupling-analyzer \
        TARGET_NAMESPACE="$NAMESPACE" \
        THRESHOLD_MULTIPLIER="$THRESHOLD_MULTIPLIER" -n default 2>/dev/null || warn "Could not set env on coupling-analyzer"
    kubectl apply -f "$PROJECT_DIR/webhook/webhook_resources.yaml" \
        2>/dev/null || warn "webhook_resources.yaml apply had warnings (may already exist)"
    kubectl scale deployment ocas-descheduler -n default \
        --replicas=1 2>/dev/null || true
    log "Waiting 90s for OCAS components to warm up..."
    sleep 90
}

restart_pods() {
    log "Restarting SockShop pods (flush placement state)..."
    # Scale down any load test if running
    kubectl scale deployment load-test -n "$NAMESPACE" --replicas=0 2>/dev/null || true

    # Restart ALL SockShop deployments (not DaemonSets — topology probes stay)
    for dep in front-end catalogue carts carts-db catalogue-db orders orders-db \
               payment queue-master rabbitmq session-db shipping user user-db; do
        kubectl rollout restart deployment/$dep -n "$NAMESPACE" 2>/dev/null || true
    done

    log "Waiting for pods to terminate..."
    sleep 20

    log "Waiting for front-end to be ready (up to 3 min)..."
    kubectl wait --for=condition=ready pod -l "name=front-end" \
        -n "$NAMESPACE" --timeout=180s 2>/dev/null || \
        warn "front-end slow — continuing anyway"

    log "Waiting for catalogue + carts to be ready..."
    kubectl wait --for=condition=ready pod -l "name=catalogue" \
        -n "$NAMESPACE" --timeout=120s 2>/dev/null || true
    kubectl wait --for=condition=ready pod -l "name=carts" \
        -n "$NAMESPACE" --timeout=120s 2>/dev/null || true

    sleep 10
    ok "Pods restarted and ready."

    log "Re-labeling pods with sim-region for Chaos Mesh..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE" || warn "label_pods_region.sh had issues"
    ok "sim-region labels applied."
}

# ──────────────────────────────────────────────────────────────
# Prometheus warmup: generate initial traffic so Istio sidecars
# produce istio_requests_total metrics for the OCAS Analyzer.
# Without this SockShop's CouplingMap stays empty (pairs:[]).
# ──────────────────────────────────────────────────────────────
warmup_prometheus() {
    local LOCUST_FILE_WARM="$LOCUST_STEADY"
    local FRONTEND_URL_WARM
    FRONTEND_URL_WARM=$(get_frontend_url)

    log "Prometheus warmup: 120s of initial Locust traffic to prime Istio metrics..."
    locust -f "$LOCUST_FILE_WARM" --headless \
        -H "$FRONTEND_URL_WARM" \
        -u 5 -r 1 -t 120s \
        --logfile="/tmp/sockshop_warmup.log" \
        --csv="/tmp/sockshop_warmup" 2>/dev/null || true

    log "Waiting 90s for Prometheus scrape + Analyzer cycle..."
    sleep 90

    # Check coupling detection
    local pairs
    pairs=$(kubectl get couplingmap live-coupling-map \
        -o jsonpath='{.spec.pairs}' 2>/dev/null || echo "[]")
    if [ "$pairs" == "[]" ] || [ "$pairs" == "" ]; then
        warn "CouplingMap empty after warmup — sending 60s more traffic..."
        locust -f "$LOCUST_FILE_WARM" --headless \
            -H "$FRONTEND_URL_WARM" \
            -u 10 -r 2 -t 60s \
            --logfile="/tmp/sockshop_warmup2.log" \
            --csv="/tmp/sockshop_warmup2" 2>/dev/null || true
        sleep 75
        pairs=$(kubectl get couplingmap live-coupling-map \
            -o jsonpath='{.spec.pairs}' 2>/dev/null || echo "[]")
    fi

    if [ "$pairs" != "[]" ] && [ -n "$pairs" ]; then
        pc=$(echo "$pairs" | python3 -c "import json,sys; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "?")
        ok "CouplingMap has $pc coupling pairs — descheduler will start optimizing!"
    else
        warn "CouplingMap still empty — check Istio sidecar injection:"
        warn "  kubectl get pods -n $NAMESPACE (HTTP services should show 2/2)"
    fi
}

# ──────────────────────────────────────────────────────────────
# Core test runner
# ──────────────────────────────────────────────────────────────
run_test() {
    local USERS=$1
    local SHAPE=$2
    local SCHEDULER=$3
    local RUN=$4
    local OUT_DIR="$RESULTS_BASE/${USERS}_users/$SHAPE/r${RUN}/$SCHEDULER"

    # Skip if already done
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        warn "Already exists, skipping: $OUT_DIR"
        return 0
    fi

    mkdir -p "$OUT_DIR"

    sep
    echo -e "  ${BOLD}${USERS}u / ${SHAPE} / ${SCHEDULER} / r${RUN}${NC}"
    echo "  → $OUT_DIR"
    sep

    # Set locust file and bursty env
    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$LOCUST_STEADY"
    else
        LOCUST_FILE="$LOCUST_BURSTY"
        export BASE_USERS=$USERS
        # Cap burst at 600 users to prevent cluster saturation at 300u (300*4=1200 is too extreme)
        RAW_BURST=$((USERS * 3))
        export BURST_USERS=$(( RAW_BURST > 600 ? 600 : RAW_BURST ))
        log "Bursty shape: base=${BASE_USERS}u → burst=${BURST_USERS}u"
    fi

    # Stabilization wait between consecutive runs
    # First run of each scheduler block: already waited in run_load_level
    # Subsequent runs: wait 45s to let cluster settle between runs
    if [ "$RUN" -gt 1 ]; then
        log "Waiting 45s for cluster stabilization between runs..."
        sleep 45
    fi

    # Pod placement snapshot
    kubectl get pods -n "$NAMESPACE" -o wide > "$OUT_DIR/pod_placement.txt"
    ok "Pod placement recorded."

    # Scheduling delay
    log "Measuring scheduling delay..."
    ( cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" \
        "$NAMESPACE" snapshot )
    ok "Scheduling delay recorded."

    # Cross-node distribution
    {
        echo "=== Pod-to-Node Distribution ==="
        kubectl get pods -n "$NAMESPACE" \
            -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName \
            --no-headers | while read pod node; do
            REGION=$(kubectl get node "$node" \
                -o jsonpath='{.metadata.labels.sim-region}' 2>/dev/null \
                || echo "unknown")
            echo "$pod,$node,$REGION"
        done
        echo ""
        echo "=== Pods per Region ==="
        for region in aws-us-east gcp-eu-west; do
            NODES=$(kubectl get nodes -l "sim-region=$region" \
                -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
            COUNT=0
            for node in $NODES; do
                C=$(kubectl get pods -n "$NAMESPACE" \
                    --field-selector "spec.nodeName=$node" \
                    --no-headers 2>/dev/null | wc -l)
                COUNT=$((COUNT + C))
            done
            echo "  $region: $COUNT pods"
        done
    } > "$OUT_DIR/cross_node_traffic.txt"
    ok "Cross-node distribution recorded."

    # Overhead monitoring (OCAS only)
    local OVERHEAD_PID=""
    if [ "$SCHEDULER" == "ocas" ]; then
        ( cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_overhead.sh" 900 30 ) &
        OVERHEAD_PID=$!
    fi

    # Run load test
    FRONTEND_URL=$(get_frontend_url)
    RATE=$((USERS / 10)); [ $RATE -lt 1 ] && RATE=1

    log "Locust: $USERS users / $SHAPE → $FRONTEND_URL"
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u "$USERS" -r "$RATE" -t "$TEST_DURATION" \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete."

    [ -n "$OVERHEAD_PID" ] && { wait $OVERHEAD_PID 2>/dev/null || true; }

    # Logs & CRD snapshots
    kubectl logs deployment/coupling-analyzer -n default \
        --tail=200 > "$OUT_DIR/analyzer.log" 2>/dev/null || true
    kubectl logs deployment/ocas-descheduler -n default \
        --tail=200 > "$OUT_DIR/descheduler.log" 2>/dev/null || true
    kubectl logs deployment/pod-logger-webhook -n default \
        --tail=200 > "$OUT_DIR/webhook.log" 2>/dev/null || true
    kubectl get couplingmap live-coupling-map -o yaml \
        > "$OUT_DIR/coupling_map.yaml" 2>/dev/null || true

    # Evictions
    EV=$(grep -c "EVICT " "$OUT_DIR/descheduler.log" 2>/dev/null || echo "0")
    echo "eviction_count,$EV" > "$OUT_DIR/eviction_summary.csv"

    # Co-location
    AWS=$(grep "aws-us-east:" "$OUT_DIR/cross_node_traffic.txt" \
        | awk '{print $2}' | head -1)
    GCP=$(grep "gcp-eu-west:" "$OUT_DIR/cross_node_traffic.txt" \
        | awk '{print $2}' | head -1)
    TOTAL=$(( ${AWS:-0} + ${GCP:-0} ))
    MAJORITY=$(( ${AWS:-0} > ${GCP:-0} ? ${AWS:-0} : ${GCP:-0} ))
    if [ "$TOTAL" -gt 0 ]; then
        COLOC=$(python3 -c "print(f'{($MAJORITY/$TOTAL)*100:.1f}')" 2>/dev/null || echo "N/A")
    else
        COLOC="N/A"
    fi
    echo "colocation_pct,$COLOC"  >> "$OUT_DIR/eviction_summary.csv"
    echo "aws_pods,${AWS:-0}"     >> "$OUT_DIR/eviction_summary.csv"
    echo "gcp_pods,${GCP:-0}"     >> "$OUT_DIR/eviction_summary.csv"
    log "Co-location: ${COLOC}% | Evictions: $EV"

    # Quick summary
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        grep -i "Aggregated" "$OUT_DIR/stats_stats.csv" | awk -F',' \
            '{printf "  Req:%s Fail:%s P50:%s P95:%s P99:%s RPS:%.1f\n",$3,$4,$12,$17,$19,$10}'
    fi
    ok "Test complete: $SCHEDULER / ${USERS}u / $SHAPE / r${RUN}"
}

# ──────────────────────────────────────────────────────────────
# Run a load level (both schedulers, both shapes, all runs)
# ──────────────────────────────────────────────────────────────
run_load_level() {
    local USERS=$1
    local SHAPE_FILTER="${2:-all}"  # "all", "steady", or "bursty"

    local SHAPES=()
    if [ "$SHAPE_FILTER" == "all" ]; then
        SHAPES=("${ALL_SHAPES[@]}")
    else
        SHAPES=("$SHAPE_FILTER")
    fi

    for SHAPE in "${SHAPES[@]}"; do
        echo ""
        echo -e "${BOLD}════════ ${USERS} USERS / ${SHAPE^^} ════════${NC}"
        echo ""

        # ─── DEFAULT RUNS ────────────────────────────────────────────
        enable_default_scheduler
        restart_pods
        log "Waiting 90s for cluster to fully stabilize..."
        sleep 90
        for run in $(seq 1 $NUM_RUNS); do
            run_test "$USERS" "$SHAPE" "default" "$run"
            # Between default runs: restart pods for clean slate
            if [ "$run" -lt "$NUM_RUNS" ]; then
                restart_pods
                sleep 30
            fi
        done

        # ─── OCAS RUNS ───────────────────────────────────────────────
        enable_ocas_scheduler
        restart_pods

        # Warmup Prometheus: send initial traffic so Istio metrics populate
        # the CouplingMap before OCAS runs start.
        # This is critical — without this the CouplingMap will be empty.
        warmup_prometheus

        for run in $(seq 1 $NUM_RUNS); do
            run_test "$USERS" "$SHAPE" "ocas" "$run"
            # Between OCAS runs: restart pods so each run gets fresh placement
            if [ "$run" -lt "$NUM_RUNS" ]; then
                restart_pods
                log "Waiting 60s after pod restart for descheduler to re-optimize..."
                sleep 60
                # Re-label pods since restart clears sim-region labels
                bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE" || true
            fi
        done
    done
}

# ──────────────────────────────────────────────────────────────
# Summary report
# ──────────────────────────────────────────────────────────────
generate_report() {
    local REPORT="$RESULTS_BASE/matrix_summary.md"
    log "Generating matrix summary..."

    {
        echo "# SockShop Experiment Matrix Summary"
        echo ""
        echo "**OCAS Threshold**: k=$THRESHOLD_MULTIPLIER (T = mean + k × std)"
        echo "**Test Duration**: $TEST_DURATION per run | **Runs**: $NUM_RUNS default + $NUM_RUNS OCAS"
        echo ""
        echo "## Application Latency Summary"
        echo ""
        echo "| Load | Shape | Scheduler | P50 (ms) | P95 (ms) | P99 (ms) | Avg (ms) | RPS | Fail% | Co-loc% |"
        echo "|------|-------|-----------|----------|----------|----------|----------|-----|-------|---------|"

        for load in "${ALL_LOADS[@]}"; do
            for shape in "${ALL_SHAPES[@]}"; do
                for sched in default ocas; do
                    TP50=0; TP95=0; TP99=0; TAVG=0; TRPS=0
                    TREQ=0; TFAIL=0; TCL=0; RC=0

                    for run in $(seq 1 $NUM_RUNS); do
                        CSV="$RESULTS_BASE/${load}_users/$shape/r${run}/$sched/stats_stats.csv"
                        ECSV="$RESULTS_BASE/${load}_users/$shape/r${run}/$sched/eviction_summary.csv"
                        [ ! -f "$CSV" ] && continue
                        RC=$((RC+1))
                        AGG=$(grep -i "Aggregated" "$CSV" | tr -d '\r')
                        P50=$(echo "$AGG" | cut -d',' -f12)
                        P95=$(echo "$AGG" | cut -d',' -f17)
                        P99=$(echo "$AGG" | cut -d',' -f19)
                        AVG=$(echo "$AGG" | cut -d',' -f6)
                        RPS=$(echo "$AGG" | cut -d',' -f10)
                        REQ=$(echo "$AGG" | cut -d',' -f3)
                        FAIL=$(echo "$AGG" | cut -d',' -f4)
                        TP50=$(python3 -c "print($TP50+$P50)"   2>/dev/null || echo $TP50)
                        TP95=$(python3 -c "print($TP95+$P95)"   2>/dev/null || echo $TP95)
                        TP99=$(python3 -c "print($TP99+$P99)"   2>/dev/null || echo $TP99)
                        TAVG=$(python3 -c "print($TAVG+$AVG)"   2>/dev/null || echo $TAVG)
                        TRPS=$(python3 -c "print($TRPS+$RPS)"   2>/dev/null || echo $TRPS)
                        TREQ=$(python3 -c "print($TREQ+$REQ)"   2>/dev/null || echo $TREQ)
                        TFAIL=$(python3 -c "print($TFAIL+$FAIL)"2>/dev/null || echo $TFAIL)
                        if [ -f "$ECSV" ]; then
                            CL=$(grep "colocation_pct" "$ECSV" | cut -d',' -f2)
                            TCL=$(python3 -c "print($TCL+${CL:-0})" 2>/dev/null || echo $TCL)
                        fi
                    done

                    [ $RC -eq 0 ] && continue

                    AP50=$(python3 -c "print(f'{$TP50/$RC:.0f}')"   2>/dev/null || echo "?")
                    AP95=$(python3 -c "print(f'{$TP95/$RC:.0f}')"   2>/dev/null || echo "?")
                    AP99=$(python3 -c "print(f'{$TP99/$RC:.0f}')"   2>/dev/null || echo "?")
                    AAVG=$(python3 -c "print(f'{$TAVG/$RC:.0f}')"   2>/dev/null || echo "?")
                    ARPS=$(python3 -c "print(f'{$TRPS/$RC:.1f}')"   2>/dev/null || echo "?")
                    ACL=$(python3 -c "print(f'{$TCL/$RC:.1f}')"     2>/dev/null || echo "?")
                    FPCT=$(python3 -c "r=$TREQ; f=$TFAIL; print(f'{(f/r)*100:.2f}' if r>0 else '0.00')" 2>/dev/null || echo "?")

                    printf "| %su | %s | **%s** | %s | %s | %s | %s | %s | %s%% | %s%% |\n" \
                        "$load" "$shape" "$sched" \
                        "$AP50" "$AP95" "$AP99" "$AAVG" "$ARPS" "$FPCT" "$ACL"
                done
            done
        done
    } > "$REPORT"

    ok "Report saved: $REPORT"
    cat "$REPORT"
}

# ──────────────────────────────────────────────────────────────
# Main
# ──────────────────────────────────────────────────────────────
case "${1:-all}" in
    deploy)   bash "$DEPLOY_SCRIPT" deploy; exit 0 ;;
    teardown) bash "$DEPLOY_SCRIPT" teardown; exit 0 ;;
    report)   generate_report; exit 0 ;;
esac

# Validate SockShop is deployed
kubectl get svc frontend-external -n "$NAMESPACE" &>/dev/null || \
    err "SockShop not deployed. Run: $0 deploy"

START=$(date +%s)

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║   SockShop Full Experiment Matrix (v4)                     ║${NC}"
echo -e "${BOLD}║   Loads: 20 / 100 / 300 users                              ║${NC}"
echo -e "${BOLD}║   Shapes: steady + bursty  |  Duration: 15 min each        ║${NC}"
echo -e "${BOLD}║   Schedulers: Default (3 runs) + OCAS k=0.25 (3 runs)      ║${NC}"
echo -e "${BOLD}║   Total tests: 36  |  Est. time: ~9–10 hours               ║${NC}"
echo -e "${BOLD}║   Results: $RESULTS_BASE  ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""
log "Verifying SockShop is healthy before starting..."
FE_IP=$(kubectl get svc frontend-external -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
if [ -n "$FE_IP" ]; then
    ok "frontend-external IP: $FE_IP"
else
    warn "frontend-external IP not ready — load balancer may still be provisioning"
fi
echo ""

if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
    # Single load level specified
    LOAD=$1
    SHAPE_FILTER="${2:-all}"
    run_load_level "$LOAD" "$SHAPE_FILTER"
else
    # Full matrix
    for load in "${ALL_LOADS[@]}"; do
        run_load_level "$load" "all"
    done
fi

ELAPSED=$(( ($(date +%s) - START) / 60 ))
generate_report

echo ""
echo -e "${BOLD}╔════════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║   MATRIX COMPLETE! Duration: ${ELAPSED}min                  ║${NC}"
echo -e "${BOLD}║   Results: $RESULTS_BASE                                  ║${NC}"
echo -e "${BOLD}╚════════════════════════════════════════════════════════════╝${NC}"
