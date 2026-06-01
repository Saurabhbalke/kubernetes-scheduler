#!/bin/bash
# ============================================================
# SockShop Pod Affinity Baseline Test Runner
#
# Usage:
#   ./run_sockshop_affinity.sh 100 steady 1   # Single run
#   ./run_sockshop_affinity.sh 100 steady     # 3 runs
#   ./run_sockshop_affinity.sh all            # Full 18-test matrix
# ============================================================
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
PROJECT_DIR="$SCRIPT_DIR/../.."
RESULTS_BASE="$BASE_DIR/results/v4/sockshop/pod_affinity"
NAMESPACE="application"
TEST_DURATION="15m"
NUM_RUNS=3
AFFINITY_MANIFEST="$PROJECT_DIR/experiments/apps/sockshop/sockshop-pod-affinity.yaml"
ISTIO_MANIFEST="$PROJECT_DIR/experiments/apps/sockshop/sockshop-istio-permissive.yaml"
DEPLOY_SCRIPT="$PROJECT_DIR/experiments/apps/sockshop/deploy.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'
log() { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn(){ echo -e "${YELLOW}[!]${NC} $1"; }

run_affinity_test() {
    local USERS=$1 RATE=$2 SHAPE=$3 RUN=$4
    local OUT_DIR="$RESULTS_BASE/${USERS}_users/${SHAPE}/r${RUN}"
    mkdir -p "$OUT_DIR"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  SOCKSHOP POD AFFINITY BASELINE"
    echo "  ${USERS} users / ${SHAPE} / r${RUN}"
    echo "  Output: ${OUT_DIR}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local LOCUST_FILE=""
    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$BASE_DIR/locust/sockshop_locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/sockshop_locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4))
    fi

    # Disable OCAS
    log "Disabling OCAS components..."
    kubectl delete mutatingwebhookconfiguration pod-logger-webhook --ignore-not-found 2>/dev/null || true
    kubectl scale deployment ocas-descheduler -n default --replicas=0 2>/dev/null || true

    # Teardown Boutique/Bookinfo if present, deploy SockShop with affinity
    log "Deploying SockShop with Pod Affinity rules..."
    # Teardown anything running first
    kubectl delete -f "$PROJECT_DIR/test-v1/microservices-demo/release/kubernetes-manifests.yaml" -n $NAMESPACE --ignore-not-found 2>/dev/null || true
    kubectl delete -f https://raw.githubusercontent.com/istio/istio/master/samples/bookinfo/platform/kube/bookinfo.yaml -n $NAMESPACE --ignore-not-found 2>/dev/null || true
    kubectl delete deployments --all -n $NAMESPACE --ignore-not-found 2>/dev/null || true
    sleep 10

    # Apply PERMISSIVE mTLS first (required for SockShop DB plain TCP)
    kubectl apply -f "$ISTIO_MANIFEST" 2>/dev/null || true
    sleep 3

    # Apply affinity manifest
    kubectl apply -f "$AFFINITY_MANIFEST" -n $NAMESPACE

    # Create frontend-external LB if needed
    kubectl apply -n $NAMESPACE -f - <<EOF 2>/dev/null || true
apiVersion: v1
kind: Service
metadata:
  name: frontend-external
  namespace: ${NAMESPACE}
  labels:
    app: front-end
spec:
  type: LoadBalancer
  ports:
  - port: 80
    targetPort: 8079
    protocol: TCP
    name: http
  selector:
    name: front-end
EOF

    log "Waiting for front-end to be ready..."
    kubectl wait --for=condition=ready pod -l name=front-end -n $NAMESPACE --timeout=240s 2>/dev/null || warn "front-end not ready yet"
    sleep 15

    # Label for Chaos Mesh
    log "Labeling pods with sim-region..."
    bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

    log "Waiting 90s for stabilization..."
    sleep 90

    # Get frontend URL
    local FRONTEND_IP
    FRONTEND_IP=$(kubectl get svc frontend-external -n $NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "localhost")
    local FRONTEND_URL="http://${FRONTEND_IP}:80"

    # Record placement
    kubectl get pods -n $NAMESPACE -o wide > "$OUT_DIR/pod_placement.txt"
    ok "Pod placement recorded."

    # Scheduling delay
    cd "$OUT_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot
    ok "Scheduling delay recorded."

    # Cross-node traffic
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

    # Run Locust
    log "Starting Locust ($SHAPE, $USERS users) against $FRONTEND_URL..."
    locust -f "$LOCUST_FILE" --headless \
        -H "$FRONTEND_URL" \
        -u $USERS -r $RATE -t $TEST_DURATION \
        --csv="$OUT_DIR/stats" \
        --logfile="$OUT_DIR/locust.log" || true
    ok "Load test complete!"

    echo ""
    ok "DONE: SockShop PodAffinity ${USERS}u / ${SHAPE} / r${RUN}"
    echo ""
}

get_rate() {
    case $1 in
        20)  echo 5 ;;
        100) echo 10 ;;
        300) echo 30 ;;
        *)   echo $(($1 / 10)) ;;
    esac
}

if [ "$1" == "all" ]; then
    echo "╔══════════════════════════════════════════════════════╗"
    echo "║  SockShop PodAffinity — Full Matrix (18 tests)     ║"
    echo "╚══════════════════════════════════════════════════════╝"
    for USERS in 20 100 300; do
        RATE=$(get_rate $USERS)
        for SHAPE in steady bursty; do
            for RUN in $(seq 1 $NUM_RUNS); do
                run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"
            done
        done
    done
    ok "ALL 18 TESTS COMPLETE! Results: $RESULTS_BASE"

elif [ "$#" -eq 2 ]; then
    USERS=$1; SHAPE=$2; RATE=$(get_rate $USERS)
    for RUN in $(seq 1 $NUM_RUNS); do run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"; done

elif [ "$#" -eq 3 ]; then
    USERS=$1; SHAPE=$2; RUN=$3; RATE=$(get_rate $USERS)
    run_affinity_test "$USERS" "$RATE" "$SHAPE" "$RUN"

else
    echo "Usage: $0 all | <USERS> <SHAPE> | <USERS> <SHAPE> <RUN>"
    echo "Examples: $0 20 steady 1 | $0 100 bursty | $0 all"
    exit 1
fi
