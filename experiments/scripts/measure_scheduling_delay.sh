#!/bin/bash
# ============================================================
# Phase C: Scheduling Delay Measurement
# Measures the time between pod creation and scheduling for
# all pods in the application namespace.
#
# Two methods:
#   1. Events-based: Parses Kubernetes events for Scheduled events
#   2. Restart-based: Restarts all deployments, then measures the
#      scheduling delay for the newly created pods
# ============================================================

NAMESPACE=${1:-"application"}
OUTPUT_FILE="scheduling_delay.csv"
MODE=${2:-"snapshot"}   # "snapshot" or "restart"

echo "=============================================="
echo "  OCAS Scheduling Delay Measurement"
echo "  Namespace: $NAMESPACE | Mode: $MODE"
echo "=============================================="

echo "PodName,Node,CreationTimestamp,ScheduledTimestamp,DelayMs" > $OUTPUT_FILE

if [ "$MODE" == "restart" ]; then
    echo "[*] Restarting all deployments to capture fresh scheduling events..."
    kubectl rollout restart deployment -n $NAMESPACE
    echo "[*] Waiting 60s for pods to reschedule..."
    sleep 60
    kubectl rollout status deployment/frontend -n $NAMESPACE --timeout=120s 2>/dev/null
    echo "[*] All pods re-created. Capturing scheduling events..."
fi

# Get all pods in the namespace
PODS=$(kubectl get pods -n $NAMESPACE -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.nodeName}|{.metadata.creationTimestamp}{"\n"}{end}')

TOTAL=0
DELAY_SUM=0
DELAY_MAX=0
DELAY_MIN=999999
DELAYS=()

while IFS='|' read -r POD_NAME NODE CREATED_TS; do
    [ -z "$POD_NAME" ] && continue

    # Get the "Scheduled" event for this pod
    SCHED_EVENT=$(kubectl get events -n $NAMESPACE \
        --field-selector "involvedObject.name=$POD_NAME,reason=Scheduled" \
        -o jsonpath='{.items[0].firstTimestamp}' 2>/dev/null)

    if [ -z "$SCHED_EVENT" ] || [ "$SCHED_EVENT" == "null" ]; then
        # Try eventTime (newer API)
        SCHED_EVENT=$(kubectl get events -n $NAMESPACE \
            --field-selector "involvedObject.name=$POD_NAME,reason=Scheduled" \
            -o jsonpath='{.items[0].eventTime}' 2>/dev/null)
    fi

    if [ -z "$SCHED_EVENT" ] || [ "$SCHED_EVENT" == "null" ]; then
        echo "  -> $POD_NAME: No Scheduled event found (may have expired)"
        continue
    fi

    # Convert timestamps to epoch seconds
    CREATED_EPOCH=$(date -d "$CREATED_TS" +%s%3N 2>/dev/null)
    SCHED_EPOCH=$(date -d "$SCHED_EVENT" +%s%3N 2>/dev/null)

    if [ -z "$CREATED_EPOCH" ] || [ -z "$SCHED_EPOCH" ]; then
        echo "  -> $POD_NAME: Could not parse timestamps"
        continue
    fi

    DELAY_MS=$((SCHED_EPOCH - CREATED_EPOCH))
    # Handle negative delays (clock skew)
    if [ $DELAY_MS -lt 0 ]; then DELAY_MS=0; fi

    echo "  -> $POD_NAME @ $NODE: ${DELAY_MS}ms"
    echo "$POD_NAME,$NODE,$CREATED_TS,$SCHED_EVENT,$DELAY_MS" >> $OUTPUT_FILE

    TOTAL=$((TOTAL + 1))
    DELAY_SUM=$((DELAY_SUM + DELAY_MS))
    DELAYS+=($DELAY_MS)
    if [ $DELAY_MS -gt $DELAY_MAX ]; then DELAY_MAX=$DELAY_MS; fi
    if [ $DELAY_MS -lt $DELAY_MIN ]; then DELAY_MIN=$DELAY_MS; fi

done <<< "$PODS"

echo ""
echo "=============================================="
echo "  Scheduling Delay Summary"
echo "=============================================="

if [ $TOTAL -gt 0 ]; then
    AVG=$((DELAY_SUM / TOTAL))
    
    # Sort delays for percentiles
    SORTED=($(printf '%s\n' "${DELAYS[@]}" | sort -n))
    P50_IDX=$((TOTAL * 50 / 100))
    P99_IDX=$((TOTAL * 99 / 100))
    if [ $P99_IDX -ge $TOTAL ]; then P99_IDX=$((TOTAL - 1)); fi
    
    P50=${SORTED[$P50_IDX]}
    P99=${SORTED[$P99_IDX]}

    echo "  Pods measured:  $TOTAL"
    echo "  Average delay:  ${AVG}ms"
    echo "  P50 delay:      ${P50}ms"
    echo "  P99 delay:      ${P99}ms"
    echo "  Min delay:      ${DELAY_MIN}ms"
    echo "  Max delay:      ${DELAY_MAX}ms"
    
    # Save summary
    echo "Metric,Value" > scheduling_delay_summary.csv
    echo "TotalPods,$TOTAL" >> scheduling_delay_summary.csv
    echo "AvgDelayMs,$AVG" >> scheduling_delay_summary.csv
    echo "P50DelayMs,$P50" >> scheduling_delay_summary.csv
    echo "P99DelayMs,$P99" >> scheduling_delay_summary.csv
    echo "MinDelayMs,$DELAY_MIN" >> scheduling_delay_summary.csv
    echo "MaxDelayMs,$DELAY_MAX" >> scheduling_delay_summary.csv
else
    echo "  No scheduling events found."
    echo "  Events may have expired. Try MODE=restart to generate fresh events."
fi

echo ""
echo "  Output: $OUTPUT_FILE"
echo "=============================================="
