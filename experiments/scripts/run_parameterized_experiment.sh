#!/bin/bash
# ============================================================
# OCAS MTP-II Parameterized Experiment Orchestrator
# Usage: ./run_parameterized_experiment.sh <APP_NAMESPACE> <USERS> <RATE> <SHAPE(steady|bursty)> <SCHEDULER(default|ocas)>
# Example: ./run_parameterized_experiment.sh application 100 10 steady ocas
# ============================================================

set -e

if [ "$#" -ne 5 ]; then
    echo "Usage: $0 <APP_NAMESPACE> <USERS> <RATE> <SHAPE(steady|bursty)> <SCHEDULER(default|ocas)>"
    echo "Example: $0 application 100 10 steady ocas"
    exit 1
fi

NAMESPACE=$1
USERS=$2
RATE=$3
SHAPE=$4
SCHEDULER=$5
TEST_DURATION="15m"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."
RESULTS_DIR="$BASE_DIR/results/${NAMESPACE}_${USERS}_${SHAPE}_${SCHEDULER}"

# Setup Locust File based on app and shape
LOCUST_FILE=""
if [ "$NAMESPACE" == "application" ]; then
    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$BASE_DIR/locust/locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4)) # Burst is 4x base users
    fi
    # Get frontend IP
    FRONTEND_IP=$(kubectl get svc frontend-external -n $NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "localhost:8080")
    FRONTEND_URL="http://${FRONTEND_IP}:80"
elif [ "$NAMESPACE" == "bookinfo" ]; then
    if [ "$SHAPE" == "steady" ]; then
        LOCUST_FILE="$BASE_DIR/locust/bookinfo_locustfile_steady.py"
    else
        LOCUST_FILE="$BASE_DIR/locust/bookinfo_locustfile_bursty.py"
        export BASE_USERS=$USERS
        export BURST_USERS=$((USERS * 4))
    fi
    FRONTEND_IP=$(kubectl get svc istio-ingressgateway -n istio-system -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "localhost:80")
    FRONTEND_URL="http://${FRONTEND_IP}:80"
else
    echo "Unknown namespace: $NAMESPACE"
    exit 1
fi

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

log() { echo -e "${CYAN}[$(date +'%H:%M:%S')]${NC} $1"; }
ok()  { echo -e "${GREEN}[✓]${NC} $1"; }

echo "=============================================="
echo "  OCAS Parameterized Experiment Runner"
echo "  Target: $NAMESPACE"
echo "  Load: $USERS / $SHAPE"
echo "  Scheduler: $SCHEDULER"
echo "=============================================="

mkdir -p "$RESULTS_DIR"
ok "Results will be saved to: $RESULTS_DIR"

# Pre-flight
command -v locust >/dev/null 2>&1 || { echo "ERROR: locust not installed"; exit 1; }

# Disable interference
if [ "$NAMESPACE" == "application" ]; then
    kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=0 2>/dev/null || true
fi

# Configure Scheduler Mode
if [ "$SCHEDULER" == "default" ]; then
    log "Configuring for Default Kubernetes Scheduler baseline..."
    kubectl delete -f "$SCRIPT_DIR/../../webhook/webhook_resources.yaml" --ignore-not-found 2>/dev/null || true
    kubectl scale deployment ocas-descheduler -n default --replicas=0 2>/dev/null || true
else
    log "Configuring for OCAS Custom Scheduler..."
    # Tell Analyzer to target specific namespace
    log "Updating Analyzer to monitor namespace: $NAMESPACE"
    # We patch the env var
    kubectl set env deployment/coupling-analyzer TARGET_NAMESPACE=$NAMESPACE -n default
    
    kubectl apply -f "$SCRIPT_DIR/../../webhook/webhook_resources.yaml" 2>/dev/null
    kubectl scale deployment ocas-descheduler -n default --replicas=1 2>/dev/null
    
    log "Waiting for topology updates and pod-logger... (60s)"
    sleep 60
fi

# Restart Target Pods
log "Restarting $NAMESPACE application pods to flush placement state..."
if [ "$NAMESPACE" == "application" ]; then
    kubectl rollout restart deployment -n $NAMESPACE
    sleep 10
    kubectl rollout status deployment/frontend -n $NAMESPACE --timeout=180s
elif [ "$NAMESPACE" == "bookinfo" ]; then
    kubectl rollout restart deployment -n $NAMESPACE
    sleep 10
    kubectl rollout status deployment/productpage-v1 -n $NAMESPACE --timeout=180s
fi
ok "Pods successfully restarted and placed."

# Re-label pods with sim-region (new pods from rollout restart lose labels)
log "Re-labeling pods with sim-region for Chaos Mesh..."
bash "$SCRIPT_DIR/label_pods_region.sh" "$NAMESPACE"

log "Waiting 90s for steady state cluster stabilization..."
sleep 90

# Record Base Placements
kubectl get pods -n $NAMESPACE -o wide > "$RESULTS_DIR/pod_placement.txt"
ok "Pod placement recorded"

# Record Scheduling Delay
cd "$RESULTS_DIR" && bash "$SCRIPT_DIR/measure_scheduling_delay.sh" $NAMESPACE snapshot
ok "Scheduling delay evaluated"

# Overhead Measurement (Only if OCAS)
OVERHEAD_PID=""
if [ "$SCHEDULER" == "ocas" ]; then
    log "Starting background overhead monitoring..."
    cd "$RESULTS_DIR" && bash "$SCRIPT_DIR/measure_overhead.sh" 300 30 &
    OVERHEAD_PID=$!
fi

# Run Load Test
log "Initiating Locust load simulation ($SHAPE) against $FRONTEND_URL..."
locust -f "$LOCUST_FILE" --headless \
    -H "$FRONTEND_URL" \
    -u $USERS -r $RATE -t $TEST_DURATION \
    --csv="$RESULTS_DIR/stats" || true
ok "Load testing complete!"

# Resolve Background tasks
if [ -n "$OVERHEAD_PID" ]; then
    wait $OVERHEAD_PID 2>/dev/null || true
    ok "Overhead monitoring concluded."
fi

# Restore app state
if [ "$NAMESPACE" == "application" ]; then
    kubectl scale deployment loadgenerator -n $NAMESPACE --replicas=1 2>/dev/null || true
fi

echo "=============================================="
echo "  EXPERIMENT COMPLETE ($NAMESPACE / $SCHEDULER / $USERS / $SHAPE)"
echo "  Results: $RESULTS_DIR"
echo "=============================================="
