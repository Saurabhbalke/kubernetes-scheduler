#!/bin/bash
# OCAS Benchmark Script — Collects metrics from Prometheus & cluster state
# Usage: ./benchmark.sh <scenario_name>
#   e.g.: ./benchmark.sh scenario_a_default
#         ./benchmark.sh scenario_b_ocas

set -euo pipefail

SCENARIO=${1:?"Usage: $0 <scenario_name>"}
PROM_URL="http://localhost:9090"
RESULTS_DIR="/home/saurabh/Desktop/mtp1/test-configs/results"
OUTPUT="$RESULTS_DIR/${SCENARIO}.txt"
NAMESPACE="application"

mkdir -p "$RESULTS_DIR"

echo "=============================================" > "$OUTPUT"
echo "OCAS Benchmark — $SCENARIO" >> "$OUTPUT"
echo "Timestamp: $(date -Iseconds)" >> "$OUTPUT"
echo "=============================================" >> "$OUTPUT"

# ── Helper: Query Prometheus ──────────────────────────────────────────────────
prom_query() {
  local query="$1"
  curl -s --fail "${PROM_URL}/api/v1/query" --data-urlencode "query=${query}" \
    | python3 -c "import sys,json; r=json.load(sys.stdin); print(r['data']['result'][0]['value'][1] if r['data']['result'] else 'N/A')" 2>/dev/null || echo "N/A"
}

# ── 1. Inter-service latency (P50 & P99) ─────────────────────────────────────
echo "" >> "$OUTPUT"
echo "=== INTER-SERVICE LATENCY (from Istio) ===" >> "$OUTPUT"

PAIRS=("frontend:productcatalogservice" "frontend:currencyservice" "frontend:cartservice" "loadgenerator:frontend")

for pair in "${PAIRS[@]}"; do
  src="${pair%%:*}"
  dst="${pair##*:}"

  p50=$(prom_query "histogram_quantile(0.50, sum(rate(istio_request_duration_milliseconds_bucket{source_app=\"${src}\", destination_app=\"${dst}\", reporter=\"source\"}[5m])) by (le))")
  p99=$(prom_query "histogram_quantile(0.99, sum(rate(istio_request_duration_milliseconds_bucket{source_app=\"${src}\", destination_app=\"${dst}\", reporter=\"source\"}[5m])) by (le))")
  
  printf "%-45s P50: %8s ms   P99: %8s ms\n" "${src} → ${dst}" "$p50" "$p99" >> "$OUTPUT"
done

# ── 2. Pod-to-node distribution ───────────────────────────────────────────────
echo "" >> "$OUTPUT"
echo "=== POD-TO-NODE DISTRIBUTION ===" >> "$OUTPUT"
kubectl get pods -n "$NAMESPACE" -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName' --sort-by=.spec.nodeName --no-headers >> "$OUTPUT"

# ── 3. Coupled pod co-location analysis ───────────────────────────────────────
echo "" >> "$OUTPUT"
echo "=== COUPLED POD CO-LOCATION ===" >> "$OUTPUT"

# Get nodes for each coupled service
for svc in frontend productcatalogservice currencyservice cartservice; do
  nodes=$(kubectl get pods -n "$NAMESPACE" -l "app=${svc}" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' 2>/dev/null | sort -u)
  count=$(echo "$nodes" | wc -l)
  echo "${svc}: ${count} unique node(s) — ${nodes}" | tr '\n' ' ' >> "$OUTPUT"
  echo "" >> "$OUTPUT"
done

# ── 4. HPA status ─────────────────────────────────────────────────────────────
echo "" >> "$OUTPUT"
echo "=== HPA STATUS ===" >> "$OUTPUT"
kubectl get hpa -n "$NAMESPACE" --no-headers >> "$OUTPUT" 2>/dev/null || echo "No HPA configured" >> "$OUTPUT"

# ── 5. Total pod count ────────────────────────────────────────────────────────
echo "" >> "$OUTPUT"
echo "=== TOTAL PODS ===" >> "$OUTPUT"
total=$(kubectl get pods -n "$NAMESPACE" --no-headers | grep Running | wc -l)
echo "Running pods: $total" >> "$OUTPUT"

# ── 6. Node resource usage ────────────────────────────────────────────────────
echo "" >> "$OUTPUT"
echo "=== NODE RESOURCES ===" >> "$OUTPUT"
kubectl top nodes --no-headers >> "$OUTPUT" 2>/dev/null || echo "metrics-server not available" >> "$OUTPUT"

echo "" >> "$OUTPUT"
echo "=============================================" >> "$OUTPUT"
echo "Benchmark complete: ${OUTPUT}"
cat "$OUTPUT"
