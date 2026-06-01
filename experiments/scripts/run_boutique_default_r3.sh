#!/bin/bash
# ============================================================
# Boutique Default r3 Runner
#
# Adds the missing 3rd default run for Online Boutique at
# 20, 100, and 300 users × steady and bursty traffic.
#
# Output locations (parallel to existing r3/ocas):
#   experiments/results/v4/boutique/20_users/steady/r3/default/
#   experiments/results/v4/boutique/20_users/bursty/r3/default/
#   experiments/results/v4/boutique/100_users/steady/r3/default/
#   experiments/results/v4/boutique/100_users/bursty/r3/default/
#   experiments/results/v4/boutique/300_users/steady/r3/default/
#   experiments/results/v4/boutique/300_users/bursty/r3/default/
#
# After EACH test: full application re-deploy (delete + apply)
#
# Usage:
#   ./run_boutique_default_r3.sh
#   ./run_boutique_default_r3.sh --dry-run   # Print plan only
# ============================================================

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."

RESULTS_BASE="$BASE_DIR/results/v4/boutique"
NAMESPACE="application"
TEST_DURATION="15m"
BOUTIQUE_MANIFEST="$PROJECT_DIR/test-v1/microservices-demo/release/kubernetes-manifests.yaml"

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
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }
sep()  { echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"; }

# Dry run flag
DRY_RUN=false
[ "$1" == "--dry-run" ] && DRY_RUN=true

# ============================================================
# Full re-deploy of Online Boutique
# ============================================================
redeploy_boutique() {
    log "Re-deploying Online Boutique (full delete + apply)..."

    # Ensure default scheduler — no OCAS
    log "Disabling OCAS components..."
    kubectl delete -f "$PROJECT_DIR/webhook/webhook_resources.yaml" \
        --ignore-not-found 2>/dev/null || true
    kubectl scale deployment ocas-descheduler -n default \
        --replicas=0 2>/dev/null || true

    # Delete all existing application pods/deployments
    log "Deleting existing Boutique deployments..."
    kubectl delete -f "$BOUTIQUE_MANIFEST" -n "$NAMESPACE" \
        --ignore-not-found 2>/dev/null || true

    # Wait for pods to fully terminate
    log "Waiting for pods to terminate..."
    local timeout=120
    local elapsed=0
    while kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | grep -q .; do
        sleep 5
        elapsed=$((elapsed + 5))
        if [ $elapsed -ge $timeout ]; then
            warn "Pods still terminating after ${timeout}s — continuing..."
            break
        fi
    done
    ok "All pods terminated."

    # Re-apply Boutique manifests
    log "Applying Boutique manifests..."
    kubectl apply -f "$BOUTIQUE_MANIFEST" -n "$NAMESPACE"

    # Wait for frontend (entry point) to be ready
    log "Waiting for frontend to be ready (up to 3 min)..."
    kubectl wait --for=condition=ready pod \
        -l app=frontend -n "$NAMESPACE" --timeout=180s || true
    sleep 15

    # Disable built-in load generator
    kubectl scale deployment loadgenerator -n "$NAMESPACE" \
        --replicas=0 2>/dev/null || true

    # Re-label pods with sim-region for Chaos Mesh
    log "Labeling pods with sim-region for Chaos Mesh..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    # Verify chaos mesh rules are active
    kubectl get networkchaos -n "$NAMESPACE" --no-headers 2>/dev/null || \
        warn "No NetworkChaos rules found — latency injection may be inactive"

    ok "Boutique re-deployed and ready."
}

# ============================================================
# Run a single default test
# ============================================================
run_default_test() {
    local USERS=$1
    local SHAPE=$2
    local OUT_DIR="$RESULTS_BASE/${USERS}_users/$SHAPE/r3/default"

    sep
    echo -e "  ${BOLD}Test: ${USERS} users / ${SHAPE} / default / r3${NC}"
    echo "  Output: ${OUT_DIR}"
    sep

    # Skip if already completed
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        warn "Already exists, skipping: $OUT_DIR"
        return 0
    fi

    [ "$DRY_RUN" == "true" ] && { echo "  [DRY RUN] Would run this test"; return 0; }

    mkdir -p "$OUT_DIR"

    # --- Wait for cluster stabilization (default, no OCAS) ---
    log "Waiting 60s for cluster to stabilize under default scheduler..."
    sleep 60

    # Record pod placement
    kubectl get pods -n "$NAMESPACE" -o wide > "$OUT_DIR/pod_placement.txt"
    ok "Pod placement recorded."

    # Measure scheduling delay
    log "Measuring scheduling delay..."
    cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" "$NAMESPACE" snapshot
    ok "Scheduling delay recorded."

    # Cross-node traffic distribution
    log "Recording cross-node traffic distribution..."
    {
        echo "=== Pod-to-Node Distribution ==="
        kubectl get pods -n "$NAMESPACE" \
            -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName \
            --no-headers | while read pod node; do
            REGION=$(kubectl get node "$node" \
                -o jsonpath='{.metadata.labels.sim-region}' 2>/dev/null || echo "unknown")
            echo "$pod,$node,$REGION"
        done
        echo ""
        echo "=== Pods per Node ==="
        kubectl get pods -n "$NAMESPACE" \
            -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
            | sort | uniq -c | sort -rn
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

    # Setup Locust params
    local LOCUST_FILE FRONTEND_URL RATE
    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$BASE_DIR/locust/locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4))
    fi

    FRONTEND_IP=$(kubectl get svc frontend-external -n "$NAMESPACE" \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
    if [ -z "$FRONTEND_IP" ]; then
        err "No frontend-external IP found! Is Boutique deployed?"
    fi
    FRONTEND_URL="http://${FRONTEND_IP}:80"

    RATE=$((USERS / 10))
    [ $RATE -lt 1 ] && RATE=1

    # Run load test
    log "Starting Locust ($SHAPE, $USERS users) → $FRONTEND_URL"
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u "$USERS" -r "$RATE" -t "$TEST_DURATION" \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete."

    # Save eviction summary (N/A for default — just stubs for consistency)
    {
        echo "eviction_count,0"
        echo "strategy_topology_coupling,0"
        echo "strategy_topology_only,0"
        echo "strategy_coupling_label_only,0"
    } > "$OUT_DIR/eviction_summary.csv"

    # Calculate co-location ratio
    if [ -f "$OUT_DIR/cross_node_traffic.txt" ]; then
        AWS=$(grep "aws-us-east:" "$OUT_DIR/cross_node_traffic.txt" | awk '{print $2}' | head -1)
        GCP=$(grep "gcp-eu-west:" "$OUT_DIR/cross_node_traffic.txt" | awk '{print $2}' | head -1)
        TOTAL=$(( ${AWS:-0} + ${GCP:-0} ))
        MAJORITY=$(( ${AWS:-0} > ${GCP:-0} ? ${AWS:-0} : ${GCP:-0} ))
        if [ $TOTAL -gt 0 ]; then
            COLOC=$(python3 -c "print(f'{($MAJORITY / $TOTAL)*100:.1f}')" 2>/dev/null || echo "N/A")
        else
            COLOC="N/A"
        fi
        echo "colocation_pct,$COLOC" >> "$OUT_DIR/eviction_summary.csv"
        echo "aws_pods,$AWS" >> "$OUT_DIR/eviction_summary.csv"
        echo "gcp_pods,$GCP" >> "$OUT_DIR/eviction_summary.csv"
        log "Co-location: ${COLOC}% (AWS=${AWS}, GCP=${GCP})"
    fi

    # Quick summary
    echo ""
    log "--- Quick Stats ---"
    if [ -f "$OUT_DIR/stats_stats.csv" ]; then
        grep "Aggregated" "$OUT_DIR/stats_stats.csv" | awk -F',' '{
            printf "  Requests:  %s\n",  $3
            printf "  Failures:  %s\n",  $4
            printf "  P50:       %s ms\n",$12
            printf "  P95:       %s ms\n",$17
            printf "  P99:       %s ms\n",$19
            printf "  RPS:       %s\n",  $10
        }'
    fi
    ok "Done: default / $SHAPE / ${USERS}u / r3  →  $OUT_DIR"
}

# ============================================================
# Main
# ============================================================

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║   Boutique — Default r3 Runner                             ║${NC}"
echo -e "${BOLD}║   Loads: 20 / 100 / 300 users                              ║${NC}"
echo -e "${BOLD}║   Shapes: steady + bursty  (6 tests total)                 ║${NC}"
echo -e "${BOLD}║   Re-deploy between EVERY test                             ║${NC}"
echo -e "${BOLD}║   Est. time: 6 × 15min test + 6 × ~5min redeploy = ~2.5h  ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""

[ "$DRY_RUN" == "true" ] && warn "DRY RUN MODE — no tests will actually run"
echo ""

# Validate manifest exists
[ ! -f "$BOUTIQUE_MANIFEST" ] && err "Manifest not found: $BOUTIQUE_MANIFEST"

START=$(date +%s)
TEST_NUM=0
TOTAL=6

# Matrix: load × shape — redeploy before EVERY test
for USERS in 20 100 300; do
    for SHAPE in steady bursty; do
        TEST_NUM=$((TEST_NUM + 1))
        echo ""
        echo -e "${BOLD}════════ TEST $TEST_NUM / $TOTAL ════════${NC}"
        echo ""

        # Always redeploy fresh before each test
        if [ "$DRY_RUN" != "true" ]; then
            redeploy_boutique
        else
            echo "  [DRY RUN] Would redeploy Boutique"
        fi

        # Run the test
        run_default_test "$USERS" "$SHAPE"

        echo ""
        ELAPSED=$(( ($(date +%s) - START) / 60 ))
        log "Progress: $TEST_NUM/$TOTAL done | Elapsed: ${ELAPSED}min"
    done
done

END=$(date +%s)
ELAPSED_MIN=$(( (END - START) / 60 ))

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║   ALL DEFAULT r3 TESTS COMPLETE!                           ║${NC}"
echo -e "${BOLD}║   Duration: ${ELAPSED_MIN} minutes                                    ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""
echo "Results saved to:"
for USERS in 20 100 300; do
    for SHAPE in steady bursty; do
        echo "  $RESULTS_BASE/${USERS}_users/$SHAPE/r3/default/"
    done
done
