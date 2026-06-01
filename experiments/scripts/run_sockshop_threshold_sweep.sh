#!/bin/bash
# ============================================================
# SockShop Threshold Sweep Runner
#
# Tests k = 0.25, 0.50, 1.00, 1.50 at 100 users / steady load.
# For each k: 1 default baseline + 3 OCAS runs.
#
# Formula: T = mean + k × std
#
# Output structure:
#   results/v4/sockshop/threshold_sweep/
#     baseline/r1/default/          ← single default run (shared)
#     mult_0.25/r{1,2,3}/ocas/
#     mult_0.50/r{1,2,3}/ocas/
#     mult_1.00/r{1,2,3}/ocas/
#     mult_1.50/r{1,2,3}/ocas/
#     sweep_summary.md              ← auto-generated report
#
# Usage:
#   ./run_sockshop_threshold_sweep.sh            # Full sweep
#   ./run_sockshop_threshold_sweep.sh 0.25       # Single multiplier
#   ./run_sockshop_threshold_sweep.sh report     # Regenerate report only
# ============================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."

RESULTS_BASE="$BASE_DIR/results/v4/sockshop/threshold_sweep"
NAMESPACE="application"
TEST_DURATION="15m"
USERS=100
SHAPE="steady"
NUM_RUNS=3

# Threshold multipliers to sweep
ALL_MULTIPLIERS=(0.25 0.50 1.00 1.50)

# Locust files
LOCUST_FILE="$BASE_DIR/locust/sockshop_locustfile_steady.py"

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'
YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'
log()  { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()   { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }
sep()  { echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"; }

# ──────────────────────────────────────────────────────────────
# Get frontend URL and spawn rate
# ──────────────────────────────────────────────────────────────
get_frontend_url() {
    local IP
    IP=$(kubectl get svc frontend-external -n "$NAMESPACE" \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
    [ -z "$IP" ] && err "frontend-external IP not found. Deploy SockShop first:
  bash $PROJECT_DIR/experiments/apps/sockshop/deploy.sh deploy"
    echo "http://${IP}:80"
}

# ──────────────────────────────────────────────────────────────
# Wait for analyzer to propagate new threshold
# ──────────────────────────────────────────────────────────────
wait_for_threshold() {
    local mult=$1
    log "Waiting for coupling-analyzer to propagate multiplier=$mult..."
    sleep 30
    # Verify CouplingMap updated
    local current
    current=$(kubectl get couplingmap live-coupling-map \
        -o jsonpath='{.spec.pairs[0].maxLatencyMs}' 2>/dev/null || echo "?")
    log "CouplingMap maxLatencyMs: ${current}ms"
    log "Waiting 90s for stable cycle..."
    sleep 90
    ok "Threshold propagated."
}

# ──────────────────────────────────────────────────────────────
# Prometheus warmup: send initial traffic so Istio can collect
# istio_requests_total metrics used by the OCAS Analyzer.
#
# Without this, the Analyzer always sees "No service-to-service
# traffic data found" and the CouplingMap stays empty (pairs:[]).
# SockShop requires Istio sidecars to produce these metrics.
# ──────────────────────────────────────────────────────────────
warmup_prometheus() {
    local FRONTEND_URL=$1
    log "Prometheus warmup: sending 120s of initial traffic via Locust..."
    log "This allows Istio to collect istio_requests_total metrics."

    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u 5 -r 1 -t 120s \
        --logfile="/tmp/sockshop_warmup.log" \
        --csv="/tmp/sockshop_warmup_stats" 2>/dev/null || true

    log "Warmup done. Waiting 90s for Prometheus scrape + Analyzer cycle..."
    sleep 90  # Prometheus scrapes every 30s; analyzer runs every 60s — 90s covers 1 full cycle

    # Check if Analyzer detected any coupling pairs
    local pairs
    pairs=$(kubectl get couplingmap live-coupling-map \
        -o jsonpath='{.spec.pairs}' 2>/dev/null || echo "[]")
    if [ "$pairs" == "[]" ] || [ "$pairs" == "" ]; then
        warn "CouplingMap still empty after warmup. Sending 60s more traffic..."
        locust -f "$LOCUST_FILE" --headless \
            -H "$FRONTEND_URL" \
            -u 10 -r 2 -t 60s \
            --logfile="/tmp/sockshop_warmup2.log" \
            --csv="/tmp/sockshop_warmup2_stats" 2>/dev/null || true
        sleep 75
        pairs=$(kubectl get couplingmap live-coupling-map \
            -o jsonpath='{.spec.pairs}' 2>/dev/null || echo "[]")
    fi

    if [ "$pairs" == "[]" ] || [ "$pairs" == "" ]; then
        warn "CouplingMap is STILL empty — Istio telemetry may not be working."
        warn "Check: kubectl get pods -n ${NAMESPACE} | grep '1/1' (should be only DBs/rabbitmq)"
        warn "Continuing with test — but OCAS may not optimize placement."
    else
        pair_count=$(echo "$pairs" | python3 -c "import json,sys; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "?")
        ok "CouplingMap populated: $pair_count service pairs detected!"
        ok "OCAS Analyzer has coupling data — descheduler will actively optimize placement."
    fi
}

# ──────────────────────────────────────────────────────────────
# Core test runner
# ──────────────────────────────────────────────────────────────
run_test() {
    local SCHEDULER=$1
    local OUT_DIR=$2

    mkdir -p "$OUT_DIR"

    # Skip if already done
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        warn "Already exists, skipping: $OUT_DIR"
        return 0
    fi

    sep
    log "Test: ${USERS}u / ${SHAPE} / ${SCHEDULER}"
    log "Output: ${OUT_DIR}"
    sep

    # Disable built-in load test
    kubectl scale deployment load-test -n "$NAMESPACE" --replicas=0 2>/dev/null || true

    # Configure scheduler mode
    if [ "$SCHEDULER" == "default" ]; then
        log "Configuring for DEFAULT scheduler..."
        kubectl delete -f "$PROJECT_DIR/webhook/webhook_resources.yaml" \
            --ignore-not-found 2>/dev/null || true
        kubectl scale deployment ocas-descheduler -n default \
            --replicas=0 2>/dev/null || true
    else
        log "Configuring for OCAS scheduler..."
        kubectl set env deployment/coupling-analyzer \
            TARGET_NAMESPACE="$NAMESPACE" -n default
        kubectl apply -f "$PROJECT_DIR/webhook/webhook_resources.yaml" \
            2>/dev/null || true
        kubectl scale deployment ocas-descheduler -n default \
            --replicas=1 2>/dev/null || true
        log "Waiting 60s for OCAS components..."
        sleep 60
    fi

    # Restart pods for fresh placement
    log "Restarting SockShop pods..."
    kubectl rollout restart deployment -n "$NAMESPACE"
    sleep 10
    kubectl wait --for=condition=ready pod -l name=front-end \
        -n "$NAMESPACE" --timeout=180s 2>/dev/null || true
    ok "Pods restarted."

    # Re-label for Chaos Mesh
    log "Re-labeling pods with sim-region..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    # ── PROMETHEUS WARMUP (OCAS only) ────────────────────────────────────
    # For OCAS: send initial traffic so Istio sidecars generate
    # istio_requests_total metrics, which the Analyzer needs to detect
    # service coupling pairs and populate the CouplingMap.
    # Without this, pairs=[] and the descheduler never fires.
    if [ "$SCHEDULER" == "ocas" ]; then
        FRONTEND_URL_WARM=$(get_frontend_url)
        warmup_prometheus "$FRONTEND_URL_WARM"
    else
        log "Waiting 90s for cluster stabilization..."
        sleep 90
    fi

    # Snapshots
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
            NODES=$(kubectl get nodes -l sim-region=$region \
                -o jsonpath='{.items[*].metadata.name}')
            COUNT=0
            for node in $NODES; do
                C=$(kubectl get pods -n "$NAMESPACE" \
                    --field-selector spec.nodeName=$node \
                    --no-headers 2>/dev/null | wc -l)
                COUNT=$((COUNT + C))
            done
            echo "  $region: $COUNT pods"
        done
    } > "$OUT_DIR/cross_node_traffic.txt"
    ok "Cross-node distribution recorded."

    # Overhead (OCAS only)
    local OVERHEAD_PID=""
    if [ "$SCHEDULER" == "ocas" ]; then
        log "Starting overhead monitor..."
        ( cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_overhead.sh" 900 30 ) &
        OVERHEAD_PID=$!
    fi

    # Run Locust
    FRONTEND_URL=$(get_frontend_url)
    RATE=$((USERS / 10)); [ $RATE -lt 1 ] && RATE=1

    log "Starting Locust: $USERS users / $SHAPE → $FRONTEND_URL"
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u "$USERS" -r "$RATE" -t "$TEST_DURATION" \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete."

    [ -n "$OVERHEAD_PID" ] && { wait $OVERHEAD_PID 2>/dev/null || true; }

    # Save logs & CRD snapshots
    kubectl logs deployment/coupling-analyzer -n default \
        --tail=200 > "$OUT_DIR/analyzer.log" 2>/dev/null || true
    kubectl logs deployment/ocas-descheduler -n default \
        --tail=200 > "$OUT_DIR/descheduler.log" 2>/dev/null || true
    kubectl logs deployment/pod-logger-webhook -n default \
        --tail=200 > "$OUT_DIR/webhook.log" 2>/dev/null || true
    kubectl get couplingmap live-coupling-map -o yaml \
        > "$OUT_DIR/coupling_map.yaml" 2>/dev/null || true

    # Eviction count
    EVICTIONS=$(grep -c "EVICT " "$OUT_DIR/descheduler.log" 2>/dev/null || echo "0")
    echo "eviction_count,$EVICTIONS" > "$OUT_DIR/eviction_summary.csv"

    # Co-location ratio
    AWS=$(grep "aws-us-east:" "$OUT_DIR/cross_node_traffic.txt" | awk '{print $2}' | head -1)
    GCP=$(grep "gcp-eu-west:" "$OUT_DIR/cross_node_traffic.txt" | awk '{print $2}' | head -1)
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
    log "Co-location: ${COLOC}% (AWS=${AWS:-0}, GCP=${GCP:-0})"

    # Quick stats
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        grep -i "Aggregated" "$OUT_DIR/stats_stats.csv" | awk -F',' '{
            printf "  Requests:  %s | Failures: %s | P50: %s | P95: %s | P99: %s | RPS: %s\n",
                $3,$4,$12,$17,$19,$10}'
    fi
    ok "Done → $OUT_DIR"
}

# ──────────────────────────────────────────────────────────────
# Generate sweep summary report
# ──────────────────────────────────────────────────────────────
generate_report() {
    local REPORT="$RESULTS_BASE/sweep_summary.md"
    log "Generating sweep summary..."

    {
        echo "# SockShop Threshold Sweep Results"
        echo ""
        echo "**Load**: $USERS users / $SHAPE | **Duration**: $TEST_DURATION"
        echo "**Formula**: T = mean + k × std | **Generated**: $(date)"
        echo ""
        echo "## Comparison Table (Averaged OCAS vs Default Baseline)"
        echo ""
        echo "| k | Threshold | P50 (ms) | P95 (ms) | P99 (ms) | Avg (ms) | RPS | Evictions | Co-loc% |"
        echo "|---|-----------|----------|----------|----------|----------|-----|-----------|---------|"

        # Default baseline row
        BCSVF="$RESULTS_BASE/baseline/r1/default/stats_stats.csv"
        if [ -f "$BCSVF" ]; then
            B=$(grep -i "Aggregated" "$BCSVF" | tr -d '\r')
            BP50=$(echo "$B" | cut -d',' -f12)
            BP95=$(echo "$B" | cut -d',' -f17)
            BP99=$(echo "$B" | cut -d',' -f19)
            BAVG=$(echo "$B" | cut -d',' -f6)
            BRPS=$(echo "$B" | cut -d',' -f10)
            printf "| **Default** | N/A | %s | %s | %s | %.0f | %.1f | N/A | N/A |\n" \
                "$BP50" "$BP95" "$BP99" "$BAVG" "$BRPS"
        fi

        for mult in "${ALL_MULTIPLIERS[@]}"; do
            MLABEL=$(printf "mult_%.2f" "$mult")
            THRESH=$(python3 -c "print(f'{121.0 + $mult * 98.0:.0f}ms')" 2>/dev/null || echo "?")
            TP50=0; TP95=0; TP99=0; TAVG=0; TRPS=0; TEV=0; TCL=0; RC=0

            for run in 1 2 3; do
                CSV="$RESULTS_BASE/$MLABEL/r${run}/ocas/stats_stats.csv"
                ECSV="$RESULTS_BASE/$MLABEL/r${run}/ocas/eviction_summary.csv"
                [ ! -f "$CSV" ] && continue
                RC=$((RC+1))
                AGG=$(grep -i "Aggregated" "$CSV" | tr -d '\r')
                P50=$(echo "$AGG" | cut -d',' -f12)
                P95=$(echo "$AGG" | cut -d',' -f17)
                P99=$(echo "$AGG" | cut -d',' -f19)
                AVG=$(echo "$AGG" | cut -d',' -f6)
                RPS=$(echo "$AGG" | cut -d',' -f10)
                TP50=$(python3 -c "print($TP50+$P50)" 2>/dev/null || echo $TP50)
                TP95=$(python3 -c "print($TP95+$P95)" 2>/dev/null || echo $TP95)
                TP99=$(python3 -c "print($TP99+$P99)" 2>/dev/null || echo $TP99)
                TAVG=$(python3 -c "print($TAVG+$AVG)" 2>/dev/null || echo $TAVG)
                TRPS=$(python3 -c "print($TRPS+$RPS)" 2>/dev/null || echo $TRPS)
                if [ -f "$ECSV" ]; then
                    EV=$(grep "eviction_count" "$ECSV" | cut -d',' -f2)
                    CL=$(grep "colocation_pct" "$ECSV" | cut -d',' -f2)
                    TEV=$((TEV + ${EV:-0}))
                    TCL=$(python3 -c "print($TCL+${CL:-0})" 2>/dev/null || echo $TCL)
                fi
            done

            if [ $RC -eq 0 ]; then
                printf "| %s | %s | — | — | — | — | — | — | — |\n" "$mult" "$THRESH"
                continue
            fi
            AP50=$(python3 -c "print(f'{$TP50/$RC:.0f}')" 2>/dev/null || echo "?")
            AP95=$(python3 -c "print(f'{$TP95/$RC:.0f}')" 2>/dev/null || echo "?")
            AP99=$(python3 -c "print(f'{$TP99/$RC:.0f}')" 2>/dev/null || echo "?")
            AAVG=$(python3 -c "print(f'{$TAVG/$RC:.0f}')" 2>/dev/null || echo "?")
            ARPS=$(python3 -c "print(f'{$TRPS/$RC:.1f}')" 2>/dev/null || echo "?")
            AEV=$(python3 -c "print(f'{$TEV/$RC:.1f}')" 2>/dev/null || echo "?")
            ACL=$(python3 -c "print(f'{$TCL/$RC:.1f}')" 2>/dev/null || echo "?")

            printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s%% |\n" \
                "$mult" "$THRESH" "$AP50" "$AP95" "$AP99" "$AAVG" "$ARPS" "$AEV" "$ACL"
        done

        echo ""
        echo "## P99 Improvement over Default"
        echo ""
        echo "| k | OCAS P99 (avg) | vs Default P99 | Improvement |"
        echo "|---|----------------|----------------|-------------|"

        if [ -f "$BCSVF" ]; then
            for mult in "${ALL_MULTIPLIERS[@]}"; do
                MLABEL=$(printf "mult_%.2f" "$mult")
                TP99=0; RC=0
                for run in 1 2 3; do
                    CSV="$RESULTS_BASE/$MLABEL/r${run}/ocas/stats_stats.csv"
                    [ ! -f "$CSV" ] && continue
                    RC=$((RC+1))
                    P99=$(grep -i "Aggregated" "$CSV" | tr -d '\r' | cut -d',' -f19)
                    TP99=$(python3 -c "print($TP99+$P99)" 2>/dev/null || echo $TP99)
                done
                [ $RC -eq 0 ] && continue
                AP99=$(python3 -c "print(f'{$TP99/$RC:.0f}')" 2>/dev/null || echo "?")
                IMP=$(python3 -c "
d=$BP99; o=$AP99
imp=((d-o)/d)*100 if d else 0
sign='+' if imp>0 else ''
print(f'{sign}{imp:.1f}%')
" 2>/dev/null || echo "N/A")
                printf "| %s | %sms | %sms | %s |\n" "$mult" "$AP99" "$BP99" "$IMP"
            done
        fi
    } > "$REPORT"

    ok "Sweep report: $REPORT"
    cat "$REPORT"
}

# ──────────────────────────────────────────────────────────────
# Main
# ──────────────────────────────────────────────────────────────

case "${1:-}" in
    report) generate_report; exit 0 ;;
esac

SINGLE_MULT="${1:-}"

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║  SockShop Threshold Sweep                                  ║${NC}"
echo -e "${BOLD}║  Users: $USERS | Shape: $SHAPE | Duration: $TEST_DURATION               ║${NC}"
echo -e "${BOLD}║  k values: ${ALL_MULTIPLIERS[*]}                           ║${NC}"
echo -e "${BOLD}║  Est. time: ~4h  (1 default + 4k × 3runs)                 ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""

# Step 1: Default baseline (run once)
BASELINE_DIR="$RESULTS_BASE/baseline/r1/default"
if [ -f "$BASELINE_DIR/stats_stats.csv" ]; then
    ok "Baseline exists, reusing: $BASELINE_DIR"
else
    echo ""
    echo -e "${BOLD}═══ DEFAULT BASELINE ═══${NC}"
    run_test "default" "$BASELINE_DIR"
fi

# Step 2: OCAS per multiplier × 3 runs
if [ -n "$SINGLE_MULT" ] && [[ "$SINGLE_MULT" =~ ^[0-9] ]]; then
    MULTS=("$SINGLE_MULT")
else
    MULTS=("${ALL_MULTIPLIERS[@]}")
fi

for mult in "${MULTS[@]}"; do
    MLABEL=$(printf "mult_%.2f" "$mult")

    # Set multiplier on analyzer
    log "Setting THRESHOLD_MULTIPLIER=$mult ..."
    kubectl set env deployment/coupling-analyzer \
        THRESHOLD_MULTIPLIER="$mult" -n default
    wait_for_threshold "$mult"

    for run in $(seq 1 $NUM_RUNS); do
        echo ""
        echo -e "${BOLD}═══ k=$mult / run r${run} ═══${NC}"
        run_test "ocas" "$RESULTS_BASE/$MLABEL/r${run}/ocas"
    done
done

# Step 3: Reset multiplier to 0.25 (our chosen best)
log "Resetting THRESHOLD_MULTIPLIER to 0.25..."
kubectl set env deployment/coupling-analyzer \
    THRESHOLD_MULTIPLIER="0.25" -n default

# Step 4: Report
generate_report

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║  SWEEP COMPLETE → results/v4/sockshop/threshold_sweep/     ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
