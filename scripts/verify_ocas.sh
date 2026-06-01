#!/bin/bash
# ==============================================================================
# OCAS System Verification Script
# Run after setup_cluster.sh to validate ALL components are correctly working.
#
# Usage:
#   bash /home/saurabh/Desktop/mtp1/scripts/verify_ocas.sh
#   bash /home/saurabh/Desktop/mtp1/scripts/verify_ocas.sh --quick   # Skip latency test
# ==============================================================================

set -o pipefail

# --- Config ---
PROJECT_ID="k8s-scheduling"
REGION="us-central1"
CLUSTER_NAME="ocas-prototype"
TARGET_NAMESPACE="application"
QUICK_MODE=false
[[ "$1" == "--quick" ]] && QUICK_MODE=true

# --- Colors & Helpers ---
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
PASS=0; FAIL=0; WARN=0

pass() { echo -e "${GREEN}  [PASS]${NC} $1"; ((PASS++)); }
fail() { echo -e "${RED}  [FAIL]${NC} $1"; ((FAIL++)); }
warn() { echo -e "${YELLOW}  [WARN]${NC} $1"; ((WARN++)); }
info() { echo -e "${CYAN}  [INFO]${NC} $1"; }
header() { echo -e "\n${BOLD}${CYAN}══════════════════════════════════════════════${NC}"; echo -e "${BOLD}${CYAN}  $1${NC}"; echo -e "${BOLD}${CYAN}══════════════════════════════════════════════${NC}"; }

# ==============================================================================
# 1. CLUSTER CONNECTIVITY
# ==============================================================================
header "1. Cluster Connectivity"

if kubectl cluster-info > /dev/null 2>&1; then
  pass "kubectl can reach cluster"
  KUBE_SERVER=$(kubectl cluster-info 2>/dev/null | head -1 | grep -oP 'https://[^ ]+')
  info "API server: $KUBE_SERVER"
else
  fail "Cannot reach cluster — run: gcloud container clusters get-credentials $CLUSTER_NAME --region=$REGION --project=$PROJECT_ID"
  echo -e "\n${RED}CRITICAL: Cannot reach cluster. Aborting further checks.${NC}"
  exit 1
fi

# ==============================================================================
# 2. NODE TOPOLOGY
# ==============================================================================
header "2. Node Topology Verification"

NODE_COUNT=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
if [ "$NODE_COUNT" -eq 6 ]; then
  pass "Node count: $NODE_COUNT (expected 6)"
else
  fail "Node count: $NODE_COUNT (expected 6 — 1 infra + 2 aws + 3 gcp)"
fi

# Check infra node
INFRA_NODE=$(kubectl get nodes -l role=infra -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -n "$INFRA_NODE" ]; then
  pass "Infra node labeled: $INFRA_NODE"
  # Check taint
  TAINT=$(kubectl get node "$INFRA_NODE" -o jsonpath='{.spec.taints[?(@.key=="role")].effect}' 2>/dev/null)
  if [ "$TAINT" == "NoSchedule" ]; then
    pass "Infra node tainted: role=infra:NoSchedule"
  else
    fail "Infra node taint missing (role=infra:NoSchedule) — workloads may land on infra node"
  fi
else
  fail "No node with label role=infra found"
fi

# Check region labels
AWS_NODES=$(kubectl get nodes -l sim-region=aws-us-east --no-headers 2>/dev/null | wc -l)
GCP_NODES=$(kubectl get nodes -l sim-region=gcp-eu-west --no-headers 2>/dev/null | wc -l)
if [ "$AWS_NODES" -eq 2 ]; then
  pass "AWS worker nodes: $AWS_NODES (expected 2)"
else
  fail "AWS worker nodes: $AWS_NODES (expected 2)"
fi
if [ "$GCP_NODES" -eq 3 ]; then
  pass "GCP worker nodes: $GCP_NODES (expected 3)"
else
  fail "GCP worker nodes: $GCP_NODES (expected 3)"
fi

# ==============================================================================
# 3. ISTIO
# ==============================================================================
header "3. Istio Service Mesh"

ISTIOD_READY=$(kubectl get deployment istiod -n istio-system -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
if [ "${ISTIOD_READY:-0}" -ge 1 ]; then
  pass "istiod ready ($ISTIOD_READY replica)"
else
  fail "istiod not ready (readyReplicas: ${ISTIOD_READY:-0})"
fi

INGRESS_READY=$(kubectl get deployment istio-ingressgateway -n istio-system -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
if [ "${INGRESS_READY:-0}" -ge 1 ]; then
  pass "istio-ingressgateway ready"
else
  fail "istio-ingressgateway not ready"
fi

# Prometheus
PROM_READY=$(kubectl get deployment prometheus -n istio-system -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
if [ "${PROM_READY:-0}" -ge 1 ]; then
  pass "Prometheus ready"
else
  fail "Prometheus not ready — OCAS Analyzer won't have metrics"
fi

# Check namespace injection label
NS_INJECT=$(kubectl get namespace $TARGET_NAMESPACE -o jsonpath='{.metadata.labels.istio-injection}' 2>/dev/null)
if [ "$NS_INJECT" == "enabled" ]; then
  pass "Namespace '$TARGET_NAMESPACE' has istio-injection=enabled"
else
  warn "Namespace '$TARGET_NAMESPACE' missing istio-injection=enabled label (needed for Boutique sidecar injection)"
fi

# Verify Istio components are on infra node
ISTIOD_NODE=$(kubectl get pod -n istio-system -l app=istiod -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null)
ISTIOD_NODE_ROLE=$(kubectl get node "$ISTIOD_NODE" -o jsonpath='{.metadata.labels.role}' 2>/dev/null)
if [ "$ISTIOD_NODE_ROLE" == "infra" ]; then
  pass "istiod is pinned to infra node"
else
  warn "istiod is on node '$ISTIOD_NODE' (role=$ISTIOD_NODE_ROLE) — expected infra node"
fi

# ==============================================================================
# 4. CHAOS MESH
# ==============================================================================
header "4. Chaos Mesh Latency Injection"

# Check controller
CM_CTRL=$(kubectl get deployment chaos-controller-manager -n chaos-mesh -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
if [ "${CM_CTRL:-0}" -ge 1 ]; then
  pass "Chaos Mesh controller ready"
else
  fail "Chaos Mesh controller not ready"
fi

# Check daemon sets
CM_DAEMON=$(kubectl get ds chaos-daemon -n chaos-mesh -o jsonpath='{.status.numberReady}' 2>/dev/null)
info "Chaos Mesh daemonset pods ready: ${CM_DAEMON:-0}"
if [ "${CM_DAEMON:-0}" -ge 4 ]; then
  pass "Chaos Mesh daemonset running on worker nodes"
else
  warn "Chaos Mesh daemonset: only ${CM_DAEMON:-0} pods ready (expected ≥4 for 5 worker nodes)"
fi

# Check NetworkChaos rules
AWS2GCP=$(kubectl get networkchaos aws-to-gcp -n $TARGET_NAMESPACE -o jsonpath='{.status.conditions[?(@.type=="Selected")].status}' 2>/dev/null)
GCP2AWS=$(kubectl get networkchaos gcp-to-aws -n $TARGET_NAMESPACE -o jsonpath='{.status.conditions[?(@.type=="Selected")].status}' 2>/dev/null)

if [ "$AWS2GCP" == "True" ]; then
  pass "NetworkChaos 'aws-to-gcp' is active and selecting pods"
else
  fail "NetworkChaos 'aws-to-gcp' is NOT active (Selected=$AWS2GCP) — Chaos Mesh not injecting latency"
fi

if [ "$GCP2AWS" == "True" ]; then
  pass "NetworkChaos 'gcp-to-aws' is active and selecting pods"
else
  fail "NetworkChaos 'gcp-to-aws' is NOT active (Selected=$GCP2AWS) — Chaos Mesh not injecting latency"
fi

# ==============================================================================
# 5. OCAS COMPONENTS
# ==============================================================================
header "5. OCAS Control Plane Components"

check_deployment() {
  local name="$1" ns="${2:-default}"
  local ready=$(kubectl get deployment "$name" -n "$ns" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  if [ "${ready:-0}" -ge 1 ]; then
    pass "Deployment '$name' (ns=$ns): ready ($ready replica)"
  else
    fail "Deployment '$name' (ns=$ns): NOT ready (readyReplicas=${ready:-0})"
    # Print last 5 lines of pod logs for debugging
    POD=$(kubectl get pod -n "$ns" -l "app=$name" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    if [ -n "$POD" ]; then
      info "  Last events for $POD:"
      kubectl describe pod "$POD" -n "$ns" 2>/dev/null | grep -A3 "Events:" | tail -5 | sed 's/^/    /'
    fi
  fi
}

check_deployment "pod-logger-webhook"    "default"
check_deployment "coupling-analyzer"     "default"
check_deployment "ocas-descheduler"      "default"
check_deployment "ocas-custom-scheduler" "default" 2>/dev/null || \
  check_deployment "custom-scheduler"    "default"

# Topology updater (DaemonSet)
TOPO_DS=$(kubectl get daemonset ocas-topology-updater -n default -o jsonpath='{.status.numberReady}' 2>/dev/null)
if [ "${TOPO_DS:-0}" -ge 1 ]; then
  pass "Topology updater DaemonSet: ${TOPO_DS} pods ready"
else
  fail "Topology updater DaemonSet not ready (pods: ${TOPO_DS:-0})"
fi

# Check CRDs exist
CRD_TOPO=$(kubectl get crd topologystates.custom-scheduler.io 2>/dev/null | grep -c "topologystates" || echo 0)
CRD_COUP=$(kubectl get crd couplingmaps.custom-scheduler.io   2>/dev/null | grep -c "couplingmaps"   || echo 0)
if [ "$CRD_TOPO" -ge 1 ]; then
  pass "CRD 'topologystates.custom-scheduler.io' registered"
else
  fail "CRD 'topologystates.custom-scheduler.io' NOT found"
fi
if [ "$CRD_COUP" -ge 1 ]; then
  pass "CRD 'couplingmaps.custom-scheduler.io' registered"
else
  fail "CRD 'couplingmaps.custom-scheduler.io' NOT found"
fi

# ==============================================================================
# 6. WEBHOOK MUTATION
# ==============================================================================
header "6. Webhook Mutation Test"

# Delete any existing test pod
kubectl delete pod ocas-verify-test -n $TARGET_NAMESPACE --ignore-not-found --grace-period=0 > /dev/null 2>&1
sleep 2

# Create a fresh test pod
kubectl run ocas-verify-test --image=nginx:alpine -n $TARGET_NAMESPACE > /dev/null 2>&1
sleep 6

# Check assigned scheduler
SCHEDULER=$(kubectl get pod ocas-verify-test -n $TARGET_NAMESPACE -o jsonpath='{.spec.schedulerName}' 2>/dev/null)
if [ "$SCHEDULER" == "my-custom-scheduler" ]; then
  pass "Webhook mutated test pod scheduler: 'my-custom-scheduler' ✓"
else
  fail "Webhook DID NOT mutate test pod (schedulerName='${SCHEDULER:-default}', expected 'my-custom-scheduler')"
  warn "  Check: kubectl logs -l app=pod-logger-webhook -n default"
fi

# Check the webhook certificate is not expired
TLS_EXPIRY=$(kubectl get secret pod-logger-webhook-tls -n default -o jsonpath='{.data.tls\.crt}' 2>/dev/null \
  | base64 -d 2>/dev/null \
  | openssl x509 -noout -enddate 2>/dev/null \
  | cut -d= -f2)
if [ -n "$TLS_EXPIRY" ]; then
  EXPIRY_EPOCH=$(date -d "$TLS_EXPIRY" +%s 2>/dev/null || date -j -f "%b %e %T %Y %Z" "$TLS_EXPIRY" +%s 2>/dev/null)
  NOW_EPOCH=$(date +%s)
  DAYS_LEFT=$(( (EXPIRY_EPOCH - NOW_EPOCH) / 86400 ))
  if [ "$DAYS_LEFT" -gt 30 ]; then
    pass "Webhook TLS cert valid — expires in $DAYS_LEFT days ($TLS_EXPIRY)"
  elif [ "$DAYS_LEFT" -gt 0 ]; then
    warn "Webhook TLS cert expires soon: $DAYS_LEFT days ($TLS_EXPIRY)"
  else
    fail "Webhook TLS cert is EXPIRED ($TLS_EXPIRY) — regenerate with setup_cluster.sh"
  fi
else
  warn "Could not parse TLS cert expiry from secret"
fi

# Cleanup
kubectl delete pod ocas-verify-test -n $TARGET_NAMESPACE --ignore-not-found --grace-period=0 > /dev/null 2>&1

# ==============================================================================
# 7. APPLICATION PODS (Google Online Boutique)
# ==============================================================================
header "7. Application — Google Online Boutique"

APP_TOTAL=$(kubectl get pods -n $TARGET_NAMESPACE --no-headers 2>/dev/null | wc -l)
APP_RUNNING=$(kubectl get pods -n $TARGET_NAMESPACE --no-headers 2>/dev/null | grep -c "Running" || echo 0)
APP_CRASH=$(kubectl get pods -n $TARGET_NAMESPACE --no-headers 2>/dev/null | grep -c "CrashLoopBackOff\|Error\|OOMKilled" || echo 0)

info "Total pods in '$TARGET_NAMESPACE': $APP_TOTAL"
if [ "$APP_RUNNING" -ge 10 ]; then
  pass "Running pods: $APP_RUNNING (expected ≥10 for Boutique)"
else
  fail "Running pods: $APP_RUNNING (expected ≥10)"
fi
if [ "$APP_CRASH" -eq 0 ]; then
  pass "No CrashLoopBackOff or Error pods"
else
  fail "$APP_CRASH pod(s) in CrashLoopBackOff/Error state"
  kubectl get pods -n $TARGET_NAMESPACE --no-headers 2>/dev/null | grep "CrashLoopBackOff\|Error\|OOMKilled" | awk '{print "    "$1}' 
fi

# Verify Istio sidecars (2/2 containers)
SIDECAR_OK=$(kubectl get pods -n $TARGET_NAMESPACE --no-headers 2>/dev/null | grep "2/2" | wc -l)
NO_SIDECAR=$(kubectl get pods -n $TARGET_NAMESPACE --no-headers 2>/dev/null | grep -v "2/2" | grep "Running" | wc -l)
if [ "$SIDECAR_OK" -ge 5 ]; then
  pass "Pods with Istio sidecar (2/2): $SIDECAR_OK"
else
  warn "Only $SIDECAR_OK pods have Istio sidecar — metrics may be missing"
fi
if [ "$NO_SIDECAR" -gt 0 ]; then
  warn "$NO_SIDECAR pod(s) running without sidecar (1/1 containers) — expected for probe pods"
fi

# Verify sim-region labels on pods
LABELED=$(kubectl get pods -n $TARGET_NAMESPACE -o jsonpath='{range .items[*]}{.metadata.labels.sim-region}{"\n"}{end}' 2>/dev/null | grep -c "aws\|gcp" || echo 0)
if [ "$LABELED" -ge 5 ]; then
  pass "Pod sim-region labels: $LABELED pods labeled (needed for Chaos Mesh)"
else
  fail "Only $LABELED pods have sim-region labels — Chaos Mesh won't work correctly"
fi

# ==============================================================================
# 8. OCAS DATA FLOW (CRD values populated)
# ==============================================================================
header "8. OCAS Data Flow — CRDs & Topology"

TOPO_COUNT=$(kubectl get topologystates -n default --no-headers 2>/dev/null | wc -l)
if [ "$TOPO_COUNT" -ge 5 ]; then
  pass "TopologyState CRD: $TOPO_COUNT node entries (expected 5)"
else
  warn "TopologyState CRD: only $TOPO_COUNT entries (expected 5 — topology updater may still be initializing)"
fi

COUP_COUNT=$(kubectl get couplingmaps -n default --no-headers 2>/dev/null | wc -l)
if [ "$COUP_COUNT" -ge 1 ]; then
  pass "CouplingMap CRD: $COUP_COUNT map(s) found (Analyzer is active)"
else
  warn "CouplingMap CRD: 0 entries — Analyzer needs Prometheus metrics (app needs to receive traffic first)"
fi

# Node coupling labels
COUPLED_NODES=$(kubectl get nodes -o json 2>/dev/null | python3 -c "
import sys, json
nodes = json.load(sys.stdin)['items']
count = sum(1 for n in nodes if any(k.startswith('custom-scheduler.io/couples-with') for k in n['metadata'].get('labels', {})))
print(count)
" 2>/dev/null || echo "0")
if [ "${COUPLED_NODES:-0}" -ge 1 ]; then
  pass "Node coupling labels: $COUPLED_NODES node(s) have coupling labels"
else
  warn "No coupling labels on nodes yet — Analyzer needs 1-2 minutes + app traffic to generate"
fi

# ==============================================================================
# 9. LATENCY VERIFICATION (unless --quick)
# ==============================================================================
if [ "$QUICK_MODE" = false ]; then
  header "9. End-to-End Latency Probe"

  # Find frontend external IP
  FRONTEND_IP=$(kubectl get svc frontend-external -n $TARGET_NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  if [ -z "$FRONTEND_IP" ]; then
    warn "frontend-external LoadBalancer IP not found — skipping HTTP latency test"
  else
    info "Frontend IP: $FRONTEND_IP"
    # Quick curl timing
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "http://$FRONTEND_IP/" 2>/dev/null)
    LATENCY=$(curl -s -o /dev/null -w "%{time_total}" --max-time 10 "http://$FRONTEND_IP/" 2>/dev/null)
    if [ "$HTTP_CODE" == "200" ]; then
      pass "HTTP 200 from frontend (latency: ${LATENCY}s)"
    else
      fail "Frontend returned HTTP $HTTP_CODE (expected 200)"
    fi
  fi

  # Probe cross-region RTT using topology data
  info "Checking cross-region RTT from TopologyState..."
  RTT=$(kubectl get topologystates -n default -o json 2>/dev/null | python3 -c "
import sys, json
data = json.load(sys.stdin)
latencies = []
for item in data.get('items', []):
  for link in item.get('status', {}).get('links', []):
    if link.get('latencyMs'):
      latencies.append(float(link['latencyMs']))
if latencies:
  cross = [l for l in latencies if l > 50]
  print(f'cross-region links: min={min(cross, default=0):.0f}ms max={max(cross, default=0):.0f}ms mean={sum(cross)/len(cross):.0f}ms' if cross else 'no cross-region links found')
else:
  print('no topology latency data yet')
" 2>/dev/null || echo "topology not yet populated")
  info "Topology RTT: $RTT"

  # Check that cross-region RTT is ~200ms (80ms–250ms acceptable range)
  MEAN_RTT=$(echo "$RTT" | grep -oP 'mean=\K[0-9]+' || echo 0)
  if [ "$MEAN_RTT" -ge 80 ] && [ "$MEAN_RTT" -le 250 ]; then
    pass "Cross-region RTT ~${MEAN_RTT}ms — Chaos Mesh latency injection confirmed ✓"
  elif [ "$MEAN_RTT" -gt 0 ]; then
    warn "Cross-region RTT ${MEAN_RTT}ms — expected 180–220ms. Chaos Mesh rules may be misconfigured"
  else
    warn "No RTT data yet — topology updater still initializing"
  fi
else
  header "9. Latency Probe — SKIPPED (--quick mode)"
  warn "Pass --quick to skip latency probe. Run without flag for full check."
fi

# ==============================================================================
# SUMMARY
# ==============================================================================
TOTAL=$((PASS + FAIL + WARN))
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║           OCAS VERIFICATION SUMMARY         ║${NC}"
echo -e "${BOLD}╠══════════════════════════════════════════════╣${NC}"
echo -e "${BOLD}║${NC}  ${GREEN}PASS${NC}: $PASS   ${RED}FAIL${NC}: $FAIL   ${YELLOW}WARN${NC}: $WARN   (Total: $TOTAL)"
echo -e "${BOLD}╠══════════════════════════════════════════════╣${NC}"

if [ "$FAIL" -eq 0 ] && [ "$WARN" -le 2 ]; then
  echo -e "${BOLD}║  ${GREEN}✅ System is HEALTHY — ready for experiments!${NC}${BOLD}║${NC}"
elif [ "$FAIL" -eq 0 ]; then
  echo -e "${BOLD}║  ${YELLOW}⚠️  System mostly OK — review warnings above. ${NC}${BOLD}║${NC}"
else
  echo -e "${BOLD}║  ${RED}❌ $FAIL critical failure(s) — do NOT run tests!  ${NC}${BOLD}║${NC}"
fi
echo -e "${BOLD}╚══════════════════════════════════════════════╝${NC}"
echo ""

if [ "$FAIL" -gt 0 ]; then
  echo -e "${RED}Troubleshooting tips:${NC}"
  echo "  - OCAS components not ready:  kubectl get pods -n default"
  echo "  - Webhook mutation fails:      kubectl logs -l app=pod-logger-webhook -n default --tail=30"
  echo "  - Chaos Mesh not selecting:    Re-run label_pods_region.sh, then re-apply chaos-mesh-latency.yaml"
  echo "  - Topology CRDs empty:         kubectl logs -l app=topology-updater -n default --tail=20"
  echo "  - TLS cert expired:            Re-run: bash scripts/setup_cluster.sh (cert regen section only)"
  exit 1
fi

exit 0
