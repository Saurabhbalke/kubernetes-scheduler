#!/bin/bash
# MTP II Automated Experiment Runner
# This script automates the application of different baselines and loads, 
# extracting metrics to CSV files.

# Ensure we have required tools
command -v locust >/dev/null 2>&1 || { echo >&2 "Locust not installed. Aborting."; exit 1; }

TARGET_NAMESPACE="application"
LOCUST_FILE="../locust/locustfile.py"
OUT_DIR="./results"

mkdir -p $OUT_DIR

echo "==============================================="
echo "   OCAS MTP-II Evaluation Runner               "
echo "==============================================="

# Configuration array: [Test Name] = "Manifest to apply"
declare -A BASELINES=(
    ["Default-Scheduler"]="none" # Assuming default scheduler is active if webhook is disabled
    ["Anti-Affinity-Random"]="../baseline-configs/anti-affinity-patch.yaml"
    ["OCAS-Coupling-Aware"]="../../webhook/webhook_resources.yaml"
)

# Load profiles: [Name] = "Locust Shape Class"
declare -A LOADS=(
    ["Steady"]="SteadyTrafficShape"
    ["Bursty"]="BurstyTrafficShape"
)

# Helpers
extract_metrics() {
    local test_name=$1
    local load=$2
    local filename="${OUT_DIR}/metrics_${test_name}_${load}.csv"
    
    echo "    -> Extracting metrics to $filename"
    # Basic curl to Prometheus (customize query as needed)
    # Example fetching P99 latency of frontend
    PROM_URL="http://localhost:9090/api/v1/query?query="
    QUERY="histogram_quantile(0.99, sum(rate(istio_request_duration_milliseconds_bucket{destination_app='frontend'}[5m])) by (le))"
    
    P99=$(curl -s -G --data-urlencode "query=${QUERY}" "http://localhost:9090/api/v1/query" | grep -o '"value":\[[^,]*,"[^"]*"' | cut -d'"' -f4)
    
    echo "Test,Load,P99_Latency" > $filename
    echo "${test_name},${load},${P99}" >> $filename
}

# Main loop
for baseline in "${!BASELINES[@]}"; do
    echo "[!] Starting Baseline: $baseline"
    
    # 1. Apply config
    manifest=${BASELINES[$baseline]}
    if [ "$manifest" != "none" ]; then
        kubectl apply -f $manifest
    else
        # Disable webhook if running default
        kubectl delete -f ../../webhook/webhook_resources.yaml --ignore-not-found
    fi
    
    # Wait for rollout
    kubectl rollout restart deployment -n $TARGET_NAMESPACE
    kubectl rollout status deployment/frontend -n $TARGET_NAMESPACE --timeout=120s
    
    # 2. Iterate Loads
    for load in "${!LOADS[@]}"; do
        shape=${LOADS[$load]}
        echo "  [-] Applying Load: $load ($shape)"
        
        # Determine Frontend IP
        FRONTEND_IP=$(kubectl get svc frontend-external -n $TARGET_NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
        if [ -z "$FRONTEND_IP" ]; then
            FRONTEND_IP="http://localhost:8080" # Fallback to port-forward
        else
            FRONTEND_IP="http://${FRONTEND_IP}:80"
        fi
        
        # 3. Run Locust headlessly for 5 minutes
        locust -f $LOCUST_FILE --headless -H $FRONTEND_IP --class-picker $shape -t 5m --csv=${OUT_DIR}/${baseline}_${load}_locust
        
        # 4. Extract cluster metrics
        extract_metrics $baseline $load
        
        # Small cooldown
        sleep 30
    done
done

echo "==============================================="
echo "   All Experiments Finished!                   "
echo "   Results saved to $OUT_DIR                   "
echo "==============================================="
