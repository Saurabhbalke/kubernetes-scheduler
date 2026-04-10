#!/bin/bash
# ============================================================
# Phase C: OCAS Component Overhead Measurement
# Continuously samples CPU/Memory for all OCAS control-plane
# components over a configurable duration.
# ============================================================

DURATION_SECONDS=${1:-300}      # default 5 minutes
SAMPLE_INTERVAL=${2:-30}        # default every 30 seconds
OUTPUT_FILE="overhead_metrics.csv"

echo "=============================================="
echo "  OCAS Overhead Measurement"
echo "  Duration: ${DURATION_SECONDS}s | Interval: ${SAMPLE_INTERVAL}s"
echo "=============================================="

# CSV header
echo "Timestamp,Component,Namespace,PodName,CPU_mCores,Memory_MiB" > $OUTPUT_FILE

# Component definitions: "label_selector|namespace|component_name"
COMPONENTS=(
    "app=topology-updater|default|TopologyUpdater"
    "app=coupling-analyzer|default|Analyzer"
    "app=pod-logger-webhook|default|Webhook"
    "app=ocas-descheduler|default|Descheduler"
    "component=my-custom-scheduler|kube-system|CustomScheduler"
)

END_TIME=$(($(date +%s) + DURATION_SECONDS))
SAMPLE_NUM=0

while [ $(date +%s) -lt $END_TIME ]; do
    SAMPLE_NUM=$((SAMPLE_NUM + 1))
    TS=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    echo "[Sample $SAMPLE_NUM] $TS"

    for comp in "${COMPONENTS[@]}"; do
        IFS='|' read -r label ns name <<< "$comp"

        # Get pod name
        POD_NAME=$(kubectl get pods -n "$ns" -l "$label" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

        if [ -z "$POD_NAME" ]; then
            echo "  -> $name: NOT FOUND"
            echo "$TS,$name,$ns,N/A,0,0" >> $OUTPUT_FILE
            continue
        fi

        # Get metrics from kubectl top
        METRICS=$(kubectl top pod "$POD_NAME" -n "$ns" --no-headers 2>/dev/null)

        if [ -z "$METRICS" ]; then
            echo "  -> $name ($POD_NAME): metrics unavailable"
            echo "$TS,$name,$ns,$POD_NAME,0,0" >> $OUTPUT_FILE
            continue
        fi

        CPU=$(echo "$METRICS" | awk '{print $2}' | sed 's/m//')
        MEM=$(echo "$METRICS" | awk '{print $3}' | sed 's/Mi//')
        echo "  -> $name: ${CPU}m CPU, ${MEM}Mi MEM"
        echo "$TS,$name,$ns,$POD_NAME,$CPU,$MEM" >> $OUTPUT_FILE
    done

    # Sleep for interval (unless we've exceeded duration)
    REMAINING=$((END_TIME - $(date +%s)))
    if [ $REMAINING -gt $SAMPLE_INTERVAL ]; then
        sleep $SAMPLE_INTERVAL
    elif [ $REMAINING -gt 0 ]; then
        sleep $REMAINING
    fi
done

echo ""
echo "=============================================="
echo "  Overhead Measurement Complete"
echo "  Total samples: $SAMPLE_NUM"
echo "  Output: $OUTPUT_FILE"
echo "=============================================="

# Summary statistics
echo ""
echo "=== AVERAGE OVERHEAD PER COMPONENT ==="
echo "Component,Avg_CPU_mCores,Avg_Memory_MiB,Max_CPU_mCores,Max_Memory_MiB" > overhead_summary.csv

for comp in "${COMPONENTS[@]}"; do
    IFS='|' read -r label ns name <<< "$comp"
    AVG_CPU=$(awk -F',' -v n="$name" '$2==n && $5>0 {sum+=$5; cnt++} END {if(cnt>0) printf "%.1f", sum/cnt; else print "0"}' $OUTPUT_FILE)
    AVG_MEM=$(awk -F',' -v n="$name" '$2==n && $6>0 {sum+=$6; cnt++} END {if(cnt>0) printf "%.1f", sum/cnt; else print "0"}' $OUTPUT_FILE)
    MAX_CPU=$(awk -F',' -v n="$name" '$2==n && $5>0 {if($5>max) max=$5} END {if(max>0) printf "%.0f", max; else print "0"}' $OUTPUT_FILE)
    MAX_MEM=$(awk -F',' -v n="$name" '$2==n && $6>0 {if($6>max) max=$6} END {if(max>0) printf "%.0f", max; else print "0"}' $OUTPUT_FILE)
    echo "  $name: avg=${AVG_CPU}m/${AVG_MEM}Mi, max=${MAX_CPU}m/${MAX_MEM}Mi"
    echo "$name,$AVG_CPU,$AVG_MEM,$MAX_CPU,$MAX_MEM" >> overhead_summary.csv
done
echo ""
