# OCAS + Kinitos — Sequential Testing Guide
## One Component at a Time

---

## 📋 Overview

Each phase below is independent. **Complete each phase fully before moving to the next.**
At the end of each phase there is a clear ✅ success checkpoint before proceeding.

| Phase | Component | Time Estimate |
|---|---|---|
| 0 | Cluster + Istio + Online Boutique | ~20 min |
| 1 | CRDs | ~2 min |
| 2 | Topology Updater | ~10 min |
| 3 | Analyzer (extended) | ~5 min |
| 4 | Webhook (extended) | ~5 min |
| 5 | Descheduler (dry-run) | ~5 min |
| 6 | Descheduler (live) | ~5 min |

---

## Phase 0: GKE Cluster + Istio + Online Boutique

### 0.1 — Create GKE Cluster

```bash
export PROJECT_ID=$(gcloud config get-value project)
export REGION="us-central1"
export CLUSTER_NAME="ocas-prototype"

gcloud services enable container.googleapis.com monitoring.googleapis.com

gcloud container clusters create $CLUSTER_NAME \
  --project=$PROJECT_ID \
  --region=$REGION \
  --machine-type=e2-standard-4 \
  --num-nodes=2 \
  --min-nodes=2 \
  --max-nodes=5 \
  --enable-autoscaling \
  --release-channel=regular \
  --workload-pool=${PROJECT_ID}.svc.id.goog

gcloud container clusters get-credentials $CLUSTER_NAME \
  --region=$REGION --project=$PROJECT_ID

kubectl create clusterrolebinding cluster-admin-binding \
  --clusterrole=cluster-admin \
  --user=$(gcloud config get-value core/account)
```

**✅ Checkpoint 0.1:**
```bash
kubectl get nodes -o wide
# Expected: 2+ nodes, STATUS=Ready
```

---

### 0.2 — Install Istio (with Prometheus)

```bash
curl -L https://istio.io/downloadIstio | sh -
cd istio-1.*
export PATH=$PWD/bin:$PATH

# demo profile includes Prometheus + Grafana + Jaeger
istioctl install --set profile=demo -y

kubectl wait --for=condition=available --timeout=300s \
  deployment/istiod -n istio-system

kubectl get pods -n istio-system
```

**✅ Checkpoint 0.2:**
```bash
kubectl get pods -n istio-system | grep Running
# Must see: istiod, prometheus, istio-ingressgateway all Running
```

---

### 0.3 — Create Application Namespace + Deploy Online Boutique

> **Important:** We deploy Online Boutique into the `application` namespace
> (matches `TARGET_NAMESPACE` used by all OCAS components).

```bash
# Create application namespace with Istio sidecar injection
kubectl create namespace application
kubectl label namespace application istio-injection=enabled

# Clone and deploy Online Boutique
cd ~
git clone https://github.com/GoogleCloudPlatform/microservices-demo.git
cd microservices-demo

# Deploy to the 'application' namespace
kubectl apply -f ./release/kubernetes-manifests.yaml -n application

# Wait for all pods to be ready (takes 3-5 minutes)
kubectl wait --for=condition=ready pod --all -n application --timeout=300s
```

**✅ Checkpoint 0.3:**
```bash
kubectl get pods -n application -o wide
# All pods: STATUS=Running, READY=2/2 (app + Istio sidecar)

# Confirm traffic is flowing — browse to the external IP
kubectl get service frontend-external -n application
```

---

### 0.4 — Verify Prometheus is Receiving Istio Metrics

Wait ~2 minutes after the pods are Running, then:

```bash
kubectl port-forward svc/prometheus -n istio-system 9090:9090 &

# Test 1: basic Istio metrics exist
curl -s "http://localhost:9090/api/v1/query?query=istio_requests_total" \
  | python3 -m json.tool | head -20

# Test 2: service-to-service traffic visible
curl -s "http://localhost:9090/api/v1/query?query=sum(rate(istio_requests_total[5m]))by(source_app,destination_app)" \
  | python3 -m json.tool
```

**✅ Checkpoint 0.4:**
```
result is non-empty and shows source_app / destination_app labels
```

Kill the port-forward: `kill %1`

---

## Phase 1: Apply CRDs

```bash
cd /home/saurabh/Desktop/mtp1

kubectl apply -f crds/ocas-crds.yaml
```

**✅ Checkpoint 1:**
```bash
kubectl get crd | grep ocas.io
# Expected:
# couplingmaps.ocas.io       ...
# networktopologies.ocas.io  ...

# Verify RBAC roles exist
kubectl get clusterrole | grep ocas
# Expected: ocas-crd-reader, ocas-crd-writer
```

No CRs exist yet — that's fine. CRDs just define the schema.

---

## Phase 2: Topology Updater

The topology updater runs periodic ping probes and writes the `NetworkTopology` CR.

### 2.1 — Build and Push Image

```bash
cd /home/saurabh/Desktop/mtp1/topology

docker build -t saurabhbalke/topology-updater:v1 .
docker push saurabhbalke/topology-updater:v1
```

### 2.2 — Update nodeSelector

Before deploying, update the `nodeSelector` in `topology-updater-deployment.yaml`
to match a node in YOUR new cluster:

```bash
# Get a node name to pin the updater on
kubectl get nodes -o custom-columns="NAME:.metadata.name" --no-headers | head -1
```

Then edit the `nodeSelector` field in `topology/topology-updater-deployment.yaml`.

### 2.3 — Deploy

```bash
kubectl apply -f topology/topology-updater-deployment.yaml

# Watch it start
kubectl logs -f deployment/topology-updater -n default
```

Expected log output after ~3 minutes:
```
[INFO] TOPOLOGY UPDATER — cycle start
[INFO] Worker node: gke-xxx (10.128.0.x)
[INFO] Worker node: gke-yyy (10.128.0.y)
[INFO] [1/2] Pinging gke-xxx → gke-yyy ...
[INFO]         RTT: 0.412 ms
[INFO] NetworkTopology CR updated. mean=0.412ms std=0.000ms
```

**✅ Checkpoint 2:**
```bash
kubectl get networktopology cluster-topology -o yaml
# spec.nodeLatencyMs should contain all node pairs
# spec.meanLatencyMs should be a small number (e.g., 0.4ms on same-zone GKE)
# spec.lastUpdated should be a recent timestamp
```

---

## Phase 3: Extended Analyzer (with CouplingMap write)

### 3.1 — Build and Push Image

```bash
cd /home/saurabh/Desktop/mtp1/analyzer
docker build -t saurabhbalke/coupling-analyzer:v5 .
docker push saurabhbalke/coupling-analyzer:v5
```

### 3.2 — Update Analyzer Deployment

Edit `analyzer/analyzer-deployment.yaml`:
- Update `image:` tag to `v5`
- Update `nodeSelector` to match your cluster node name

### 3.3 — Apply updated RBAC + Deployment

```bash
# Apply updated RBAC (adds CRD permissions)
kubectl apply -f analyzer/analyzer-rbac.yaml

# Deploy (or restart if already running)
kubectl apply -f analyzer/analyzer-deployment.yaml
# OR if already deployed:
kubectl set image deployment/coupling-analyzer \
  analyzer=saurabhbalke/coupling-analyzer:v5

kubectl rollout restart deployment/coupling-analyzer
```

**✅ Checkpoint 3:**
```bash
# Watch logs for threshold computation and CouplingMap write
kubectl logs -f deployment/coupling-analyzer

# Expected log lines:
# [THRESHOLD] Auto-computed: mean=0.412ms + std=0.000ms = 0.412ms
# [ANALYZE] Strongly coupled: frontend <-> cartservice (12.4 req/s)
# [COUPLINGMAP] Created: 3 pairs, threshold=0.412ms

# Verify the CouplingMap CR was auto-generated
kubectl get couplingmap live-coupling-map -o yaml
# Must show spec.pairs with serviceA, serviceB, maxLatencyMs populated
```

---

## Phase 4: Extended Webhook (topology-ranked affinity)

### 4.1 — Build and Push Image

```bash
cd /home/saurabh/Desktop/mtp1/webhook
npm install                     # picks up new @kubernetes/client-node dep
docker build -t saurabhbalke/pod-logger-node:v8 .
docker push saurabhbalke/pod-logger-node:v8
```

### 4.2 — Update Webhook Deployment

Edit `webhook/webhook_resources.yaml`:
- Update `image:` tag to `v8`
- Update `nodeSelector` hostname

### 4.3 — Add RBAC for Webhook CRD reads

The webhook now reads NetworkTopology + CouplingMap. Add a binding:

```bash
# Quick inline binding: bind ocas-crd-reader role to webhook's service account
# (check if a ServiceAccount exists for the webhook, else use default)
kubectl create clusterrolebinding webhook-crd-reader \
  --clusterrole=ocas-crd-reader \
  --serviceaccount=default:default
```

### 4.4 — Deploy

```bash
kubectl apply -f webhook/webhook_resources.yaml
kubectl rollout restart deployment/pod-logger-webhook
```

### 4.5 — Test: verify topology-ranked affinity is injected

```bash
# Trigger a new pod creation to exercise the webhook
kubectl rollout restart deployment/frontend -n application

# After pod is scheduled, check the injected affinity
kubectl get pod -n application -l app=frontend -o jsonpath='{.items[0].spec.affinity}' \
  | python3 -m json.tool
```

**✅ Checkpoint 4:**
```bash
# Webhook logs show which strategy was used
kubectl logs deployment/pod-logger-webhook | grep "Strategy"
# Expected (warm state):
#   [WEBHOOK] Strategy: TOPOLOGY+COUPLING for pod frontend-xxx (1 partners)
# Expected (cold start):
#   [WEBHOOK] Strategy: TOPOLOGY-ONLY (cold-start) for pod frontend-xxx

# Affinity should have MULTIPLE preferredDuringScheduling entries
# with DIFFERENT weights (100, 70, 40...) not just a single weight-100 entry
```

---

## Phase 5: Descheduler — Dry Run

In dry-run mode, the descheduler logs eviction decisions but does NOT delete pods.

### 5.1 — Build and Push Image

```bash
cd /home/saurabh/Desktop/mtp1/descheduler
npm install
docker build -t saurabhbalke/ocas-descheduler:v1 .
docker push saurabhbalke/ocas-descheduler:v1
```

### 5.2 — Deploy in Dry-Run Mode

Ensure `descheduler-deployment.yaml` has `DRYRUN: "true"`, then:

```bash
kubectl apply -f descheduler/descheduler-deployment.yaml
```

### 5.3 — Watch Decisions (without evictions)

```bash
kubectl logs -f deployment/ocas-descheduler
```

Expected output after first pass:
```
[DESCHEDULE] Topology nodes: 3  |  Coupling pairs: 3
[DESCHEDULE] Cluster latency: mean=0.412ms  threshold=0.412ms
[DESCHEDULE] KEEP  frontend-xxx: violated=0 satisfied=1
[DESCHEDULE] KEEP  cartservice-xxx: violated=0 satisfied=1
[DESCHEDULE] Pass complete. Evicted: 0  Kept: 11
```

> Since all nodes are in the same GKE zone (~0.4ms), all pods should be
> **KEEP** with `violated=0`. This is the correct behavior — no unnecessary evictions.

**✅ Checkpoint 5:**
```bash
# All pods should be KEEP at this latency level
kubectl logs deployment/ocas-descheduler | grep "EVICT\|KEEP\|Pass complete"

# Verify NO pods were actually deleted (dry-run check)
kubectl get pods -n application | wc -l
# count should remain the same as before
```

---

## Phase 6: Descheduler — Live Mode

Only proceed here after Phase 5 confirms dry-run behavior is correct.

### 6.1 — Switch to Live Mode

```bash
kubectl set env deployment/ocas-descheduler DRYRUN="false"
kubectl rollout restart deployment/ocas-descheduler
```

### 6.2 — Simulate a Bad Placement (Optional)

To observe an actual eviction, manually move a coupled pod to a "wrong" node:

```bash
# Patch the frontend pod to force it off its current node (triggers reschedule)
# then manually delete the pod to simulate the descheduler doing it:
kubectl delete pod -n application -l app=frontend

# Watch the webhook inject topology-ranked affinity on re-schedule
kubectl logs deployment/pod-logger-webhook | tail -20
```

**✅ Checkpoint 6 (Final):**
```bash
# Eviction events visible in cluster events
kubectl get events -n application --field-selector reason=Killing | head -10

# Descheduler logs show correct decisions
kubectl logs deployment/ocas-descheduler | grep "EVICT\|Pass complete"

# End-to-end: verify pod lands on a better node after re-schedule
kubectl get pods -n application -o wide
```

---

## Quick Reference: All Docker Image Tags

| Component | Image | Tag |
|---|---|---|
| Topology Updater | `saurabhbalke/topology-updater` | `v1` |
| Coupling Analyzer | `saurabhbalke/coupling-analyzer` | `v5` |
| Webhook | `saurabhbalke/pod-logger-node` | `v8` |
| Descheduler | `saurabhbalke/ocas-descheduler` | `v1` |

## Quick Reference: All Verification Commands

```bash
# CRDs exist
kubectl get crd | grep ocas.io

# NetworkTopology CR populated (topology updater working)
kubectl get networktopology cluster-topology -o yaml

# CouplingMap CR populated (analyzer working)
kubectl get couplingmap live-coupling-map -o yaml

# Webhook strategy logs
kubectl logs deployment/pod-logger-webhook | grep "Strategy"

# Descheduler pass summary
kubectl logs deployment/ocas-descheduler | grep "Pass complete"
```
