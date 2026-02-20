# OCAS Prototype: GKE + Istio + Online Boutique + Topology Generator
## Complete Step-by-Step Guide

---

## Prerequisites

Make sure you have these installed locally (or use **GCP Cloud Shell** - zero setup needed):
```bash
# Check if installed
gcloud version
kubectl version --client
```

> **Tip:** Just use GCP Cloud Shell (click the terminal icon in GCP Console). Everything is pre-installed.

---

## STEP 1: Create GKE Cluster

```bash
# --- Set your variables ---
export PROJECT_ID=$(gcloud config get-value project)
export REGION="us-central1"
export CLUSTER_NAME="ocas-prototype"

# --- Enable required APIs ---
gcloud services enable container.googleapis.com
gcloud services enable monitoring.googleapis.com

# --- Create cluster (Standard, NOT Autopilot - Autopilot doesn't support Istio sidecar injection) ---
gcloud container clusters create $CLUSTER_NAME \
  --project=$PROJECT_ID \
  --region=$REGION \
  --machine-type=e2-standard-4 \
  --num-nodes=2 \
  --min-nodes=1 \
  --max-nodes=5 \
  --enable-autoscaling \
  --release-channel=regular \
  --workload-pool=${PROJECT_ID}.svc.id.goog

# --- Get credentials ---
gcloud container clusters get-credentials $CLUSTER_NAME \
  --region=$REGION \
  --project=$PROJECT_ID

# --- Grant yourself cluster-admin ---
kubectl create clusterrolebinding cluster-admin-binding \
  --clusterrole=cluster-admin \
  --user=$(gcloud config get-value core/account)

# --- Verify cluster is up ---
kubectl get nodes -o wide
```

**Expected output:**
```
NAME                                STATUS   ROLES    AGE   VERSION    INTERNAL-IP
gke-ocas-prototype-default-...      Ready    <none>   2m    v1.28.x    10.128.0.x
gke-ocas-prototype-default-...      Ready    <none>   2m    v1.28.x    10.128.0.y
```

---

## STEP 2: Install Istio

```bash
# --- Download latest Istio ---
curl -L https://istio.io/downloadIstio | sh -

# --- Move into Istio directory (version may differ) ---
cd istio-1.*

# --- Add istioctl to PATH ---
export PATH=$PWD/bin:$PATH

# --- Verify istioctl ---
istioctl version

# --- Install Istio with demo profile (includes Prometheus + Grafana) ---
istioctl install --set profile=demo -y

# --- Wait for Istio to be ready ---
kubectl wait --for=condition=available --timeout=300s \
  deployment/istiod -n istio-system

# --- Verify all Istio pods are running ---
kubectl get pods -n istio-system
```

**Expected output:**
```
NAME                                   READY   STATUS    RESTARTS   AGE
grafana-xxx                            1/1     Running   0          2m
istio-egressgateway-xxx                1/1     Running   0          2m
istio-ingressgateway-xxx               1/1     Running   0          2m
istiod-xxx                             1/1     Running   0          2m
prometheus-xxx                         2/2     Running   0          2m
```

```bash
# --- Enable sidecar auto-injection for default namespace ---
kubectl label namespace default istio-injection=enabled

# --- Verify label is set ---
kubectl get namespace default --show-labels
```

---

## STEP 3: Deploy Online Boutique

```bash
# --- Go back to home directory ---
cd ~

# --- Clone the Online Boutique repo ---
git clone https://github.com/GoogleCloudPlatform/microservices-demo.git
cd microservices-demo

# --- Deploy to cluster (default namespace, Istio will inject sidecars) ---
kubectl apply -f ./release/kubernetes-manifests.yaml

# --- Wait for all pods to be running (takes 3-5 minutes) ---
kubectl wait --for=condition=ready pod --all --timeout=300s

# --- Check all pods are Running ---
kubectl get pods -o wide
```

**Expected output (all pods Running with 2/2 containers - app + Istio sidecar):**
```
NAME                                     READY   STATUS    NODE
adservice-xxx                            2/2     Running   node-1
cartservice-xxx                          2/2     Running   node-2
checkoutservice-xxx                      2/2     Running   node-1
currencyservice-xxx                      2/2     Running   node-2
emailservice-xxx                         2/2     Running   node-1
frontend-xxx                             2/2     Running   node-2
loadgenerator-xxx                        2/2     Running   node-1
paymentservice-xxx                       2/2     Running   node-2
productcatalogservice-xxx                2/2     Running   node-1
recommendationservice-xxx                2/2     Running   node-2
shippingservice-xxx                      2/2     Running   node-1
redis-cart-xxx                           2/2     Running   node-2
```

```bash
# --- Get the external IP to access the app ---
kubectl get service frontend-external
```

Open the EXTERNAL-IP in your browser to confirm Online Boutique is running.

---

## STEP 4: Verify Istio Metrics are Flowing

Wait ~2 minutes after pods are running, then verify:

```bash
# --- Port-forward Prometheus to check metrics ---
kubectl port-forward svc/prometheus -n istio-system 9090:9090 &

# --- In a new terminal, test Prometheus is receiving Istio metrics ---
curl -s "http://localhost:9090/api/v1/query?query=istio_requests_total" | python3 -m json.tool | head -30
```

**Expected:** You should see JSON with `result` containing service metrics.

```bash
# --- Check traffic between services (very important!) ---
curl -s "http://localhost:9090/api/v1/query?query=sum(rate(istio_requests_total[5m]))by(source_app,destination_app)" | python3 -m json.tool
```

---

## STEP 5: Generate Node Topology

Save this as `topology_generator.py` and run it locally or in Cloud Shell:

```python
#!/usr/bin/env python3
"""
OCAS Topology Generator
Discovers node-to-node latency and groups nodes into zones.
Run this AFTER cluster and Online Boutique are deployed.
"""

import subprocess
import json
import re
import time
import yaml
from itertools import combinations

# ─── CONFIG ──────────────────────────────────────────────────────────────────
PING_COUNT       = 20          # pings per node pair (more = more accurate)
ZONE_THRESHOLD   = 5           # ms - nodes within this latency = same zone
PROBE_NAMESPACE  = "default"   # namespace to run probe pods
# ─────────────────────────────────────────────────────────────────────────────


def run(cmd):
    """Run a shell command and return stdout"""
    result = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if result.returncode != 0:
        print(f"  [WARN] Command failed: {cmd}")
        print(f"  stderr: {result.stderr.strip()}")
    return result.stdout.strip()


def get_nodes():
    """Get all worker nodes with their internal IPs"""
    output = run("kubectl get nodes -o json")
    data = json.loads(output)
    
    nodes = []
    for item in data["items"]:
        name = item["metadata"]["name"]
        labels = item["metadata"].get("labels", {})
        
        # Skip control-plane nodes
        if "node-role.kubernetes.io/control-plane" in labels:
            continue
        
        # Get internal IP
        ip = None
        for addr in item["status"]["addresses"]:
            if addr["type"] == "InternalIP":
                ip = addr["address"]
                break
        
        if ip:
            nodes.append({"name": name, "ip": ip})
            print(f"  Found node: {name} ({ip})")
    
    return nodes


def deploy_probe_daemonset():
    """Deploy a lightweight probe pod to every node"""
    probe_yaml = """
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: ocas-topology-probe
  namespace: default
  labels:
    app: ocas-probe
spec:
  selector:
    matchLabels:
      app: ocas-probe
  template:
    metadata:
      labels:
        app: ocas-probe
    spec:
      tolerations:
      - operator: Exists
        effect: NoSchedule
      hostNetwork: false
      containers:
      - name: probe
        image: busybox:latest
        command: ["sleep", "3600"]
        resources:
          requests:
            cpu: 10m
            memory: 16Mi
          limits:
            cpu: 50m
            memory: 32Mi
"""
    # Write YAML and apply
    with open("/tmp/ocas-probe.yaml", "w") as f:
        f.write(probe_yaml)
    
    run("kubectl apply -f /tmp/ocas-probe.yaml")
    print("  Waiting for probe pods to start...")
    run("kubectl rollout status daemonset/ocas-topology-probe --timeout=60s")
    time.sleep(5)  # Extra buffer


def get_probe_pod_on_node(node_name):
    """Find the probe pod running on a specific node"""
    output = run(
        f"kubectl get pods -n {PROBE_NAMESPACE} "
        f"-l app=ocas-probe "
        f"--field-selector spec.nodeName={node_name} "
        f"-o jsonpath='{{.items[0].metadata.name}}'"
    )
    return output.strip()


def measure_latency(source_node, target_ip):
    """Ping from probe pod on source_node to target_ip, return avg RTT in ms"""
    probe_pod = get_probe_pod_on_node(source_node)
    
    if not probe_pod:
        print(f"  [WARN] No probe pod on {source_node}")
        return 999.0
    
    cmd = (
        f"kubectl exec {probe_pod} -n {PROBE_NAMESPACE} -- "
        f"ping -c {PING_COUNT} -W 2 {target_ip}"
    )
    
    output = run(cmd)
    
    # Parse: round-trip min/avg/max = X/Y/Z ms
    match = re.search(r'min/avg/max\s*=\s*[\d.]+/([\d.]+)/[\d.]+', output)
    if match:
        return round(float(match.group(1)), 2)
    
    # busybox format: round-trip min/avg/max = x/y/z ms
    match = re.search(r'([\d.]+)/([\d.]+)/([\d.]+)\s*ms', output)
    if match:
        return round(float(match.group(2)), 2)  # avg is middle value
    
    print(f"  [WARN] Could not parse ping output from {source_node} to {target_ip}")
    return 999.0


def build_latency_matrix(nodes):
    """Measure latency between all node pairs"""
    matrix = {}
    
    for node in nodes:
        matrix[node["name"]] = {}
    
    for node_a in nodes:
        for node_b in nodes:
            if node_a["name"] == node_b["name"]:
                matrix[node_a["name"]][node_b["name"]] = 0.0
            else:
                print(f"  Pinging: {node_a['name']} → {node_b['name']} ({node_b['ip']})")
                latency = measure_latency(node_a["name"], node_b["ip"])
                matrix[node_a["name"]][node_b["name"]] = latency
                print(f"    RTT: {latency}ms")
    
    return matrix


def cluster_nodes_into_zones(nodes, latency_matrix, threshold):
    """
    Group nodes into zones where intra-zone latency <= threshold ms.
    Simple greedy approach: good enough for research prototype.
    """
    node_names = [n["name"] for n in nodes]
    zones = {}
    assigned = set()
    zone_id = ord('a')  # Start from 'a'
    
    for node in node_names:
        if node in assigned:
            continue
        
        zone_name = f"zone-{chr(zone_id)}"
        zones[zone_name] = [node]
        assigned.add(node)
        zone_id += 1
        
        # Find other nodes close enough to join this zone
        for other in node_names:
            if other in assigned:
                continue
            if latency_matrix[node][other] <= threshold:
                zones[zone_name].append(other)
                assigned.add(other)
    
    return zones


def build_zone_latency_matrix(zones, node_latency_matrix):
    """Compute average latency between every pair of zones"""
    zone_matrix = {}
    zone_names = list(zones.keys())
    
    for zone_a in zone_names:
        zone_matrix[zone_a] = {}
        for zone_b in zone_names:
            if zone_a == zone_b:
                zone_matrix[zone_a][zone_b] = 1.0
            else:
                # Average all node-to-node latencies between the two zones
                latencies = []
                for node_a in zones[zone_a]:
                    for node_b in zones[zone_b]:
                        latencies.append(node_latency_matrix[node_a][node_b])
                
                avg = sum(latencies) / len(latencies)
                zone_matrix[zone_a][zone_b] = round(avg, 2)
    
    return zone_matrix


def save_topology(nodes, node_latency_matrix, zones, zone_latency_matrix):
    """Save topology as YAML files"""
    
    # 1. Raw node-to-node latency matrix (for debugging)
    raw = {
        "nodes": [n["name"] for n in nodes],
        "latencyMatrix": node_latency_matrix
    }
    with open("node_latency_raw.yaml", "w") as f:
        yaml.dump(raw, f, default_flow_style=False)
    print("\n  Saved: node_latency_raw.yaml")
    
    # 2. NetworkTopology CRD (what your system will use)
    topology_crd = {
        "apiVersion": "ocas.io/v1alpha1",
        "kind": "NetworkTopology",
        "metadata": {
            "name": "cluster-topology"
        },
        "spec": {
            "nodeGroups": zones,
            "latencyMatrix": zone_latency_matrix
        }
    }
    with open("network_topology.yaml", "w") as f:
        yaml.dump(topology_crd, f, default_flow_style=False)
    print("  Saved: network_topology.yaml")
    
    # 3. Human-readable summary
    print("\n" + "="*60)
    print("NODE TOPOLOGY SUMMARY")
    print("="*60)
    print(f"\nTotal nodes: {len(nodes)}")
    print(f"Total zones: {len(zones)}")
    print(f"Zone threshold: {ZONE_THRESHOLD}ms\n")
    
    print("ZONES:")
    for zone, zone_nodes in zones.items():
        print(f"  {zone}: {', '.join(zone_nodes)}")
    
    print("\nINTER-ZONE LATENCY MATRIX (ms):")
    zone_names = list(zones.keys())
    header = "         " + "  ".join(f"{z:>10}" for z in zone_names)
    print(header)
    for zone_a in zone_names:
        row = f"  {zone_a:>6}  "
        row += "  ".join(f"{zone_latency_matrix[zone_a][z]:>10.1f}" for z in zone_names)
        print(row)
    
    print("\nNODE-TO-NODE LATENCY MATRIX (ms):")
    node_names = [n["name"] for n in nodes]
    # Abbreviate node names for display
    abbrev = {n: f"node-{i+1}" for i, n in enumerate(node_names)}
    header = "          " + "  ".join(f"{abbrev[n]:>8}" for n in node_names)
    print(header)
    for node_a in node_names:
        row = f"  {abbrev[node_a]:>8}  "
        row += "  ".join(f"{node_latency_matrix[node_a][n]:>8.1f}" for n in node_names)
        print(row)
    print("="*60)


def cleanup_probes():
    """Remove probe DaemonSet after measurement"""
    run("kubectl delete daemonset ocas-topology-probe -n default --ignore-not-found")
    print("  Cleaned up probe DaemonSet")


def main():
    print("\n" + "="*60)
    print("OCAS TOPOLOGY GENERATOR")
    print("="*60)
    
    # Step 1: Get nodes
    print("\n[1/5] Discovering nodes...")
    nodes = get_nodes()
    
    if len(nodes) < 2:
        print("ERROR: Need at least 2 worker nodes!")
        print("  Add more nodes: gcloud container clusters resize ocas-prototype --num-nodes=3")
        return
    
    print(f"  Found {len(nodes)} worker nodes")
    
    # Step 2: Deploy probes
    print("\n[2/5] Deploying probe DaemonSet...")
    deploy_probe_daemonset()
    print("  Probes are ready")
    
    # Step 3: Measure latencies
    print(f"\n[3/5] Measuring node-to-node latencies ({PING_COUNT} pings each)...")
    print(f"  This will take ~{len(nodes) * (len(nodes)-1) * PING_COUNT * 0.1:.0f} seconds...")
    node_latency_matrix = build_latency_matrix(nodes)
    
    # Step 4: Cluster into zones
    print(f"\n[4/5] Clustering nodes into zones (threshold: {ZONE_THRESHOLD}ms)...")
    zones = cluster_nodes_into_zones(nodes, node_latency_matrix, ZONE_THRESHOLD)
    zone_latency_matrix = build_zone_latency_matrix(zones, node_latency_matrix)
    
    # Step 5: Save results
    print("\n[5/5] Saving topology...")
    save_topology(nodes, node_latency_matrix, zones, zone_latency_matrix)
    
    # Cleanup
    print("\nCleaning up probe pods...")
    cleanup_probes()
    
    print("\nDONE! Next steps:")
    print("  1. Review network_topology.yaml")
    print("  2. Apply: kubectl apply -f network_topology.yaml")
    print("  3. Use topology in your webhook for multi-level affinity")


if __name__ == "__main__":
    main()
```

---

## STEP 6: Run the Topology Generator

```bash
# --- Install dependencies ---
pip3 install pyyaml

# --- Save and run ---
python3 topology_generator.py
```

**Expected output:**
```
============================================================
OCAS TOPOLOGY GENERATOR
============================================================

[1/5] Discovering nodes...
  Found node: gke-ocas-prototype-default-pool-abc (10.128.0.4)
  Found node: gke-ocas-prototype-default-pool-def (10.128.0.5)
  Found node: gke-ocas-prototype-default-pool-ghi (10.128.0.6)
  Found 3 worker nodes

[2/5] Deploying probe DaemonSet...
  Waiting for probe pods to start...
  Probes are ready

[3/5] Measuring node-to-node latencies (20 pings each)...
  Pinging: node-abc → node-def (10.128.0.5)
    RTT: 0.42ms
  Pinging: node-abc → node-ghi (10.128.0.6)
    RTT: 0.39ms
  ...

[4/5] Clustering nodes into zones (threshold: 5ms)...

[5/5] Saving topology...

============================================================
NODE TOPOLOGY SUMMARY
============================================================

Total nodes: 3
Total zones: 1     ← GKE nodes in same zone are very close!
Zone threshold: 5ms

ZONES:
  zone-a: node-abc, node-def, node-ghi    ← All in same zone

INTER-ZONE LATENCY MATRIX (ms):
              zone-a
  zone-a         1.0

NODE-TO-NODE LATENCY MATRIX (ms):
             node-1    node-2    node-3
  node-1        0.0       0.4       0.4
  node-2        0.4       0.0       0.3
  node-3        0.4       0.3       0.0
============================================================
```

> **Note on GKE:** GKE nodes in the same zone will have very low latency (~0.3-1ms) because they're in the same data center. If you want multiple zones to test multi-level affinity, create a **regional cluster** with nodes in different zones.

---

## STEP 7: Create Multi-Zone Cluster (Optional but Recommended for Testing)

To actually see multi-level affinity work, you need nodes in different zones:

```bash
# --- Delete current cluster ---
gcloud container clusters delete $CLUSTER_NAME --region=$REGION --quiet

# --- Create multi-zone cluster ---
gcloud container clusters create $CLUSTER_NAME \
  --project=$PROJECT_ID \
  --region=$REGION \
  --machine-type=e2-standard-4 \
  --num-nodes=1 \
  --node-locations=us-central1-a,us-central1-b,us-central1-c \
  --release-channel=regular

# This creates 1 node per zone = 3 nodes total
# Nodes in same zone: ~0.5ms
# Nodes in different zones: ~2-5ms
```

Then re-run the topology generator to see multiple zones.

---

## STEP 8: Verify Everything is Working

```bash
# 1. Check nodes
kubectl get nodes -o wide

# 2. Check Online Boutique pods
kubectl get pods -o wide

# 3. Check Istio sidecars injected (should show 2/2 READY)
kubectl get pods | grep "2/2"

# 4. Check Prometheus has service mesh metrics
kubectl port-forward svc/prometheus -n istio-system 9090:9090 &
sleep 2
curl -s "http://localhost:9090/api/v1/query?query=istio_requests_total" \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print('Metrics found:', len(d['data']['result']))"

# 5. Check topology files were created
ls -la network_topology.yaml node_latency_raw.yaml

# 6. See the topology
cat network_topology.yaml
```

---

## Troubleshooting

### Pods showing 1/2 (sidecar not injected)
```bash
# Check namespace label
kubectl get namespace default --show-labels

# If istio-injection=enabled is missing:
kubectl label namespace default istio-injection=enabled

# Restart pods to inject sidecar
kubectl rollout restart deployment --all
```

### Probe pods not starting
```bash
kubectl get pods -l app=ocas-probe -o wide
kubectl describe pod -l app=ocas-probe | tail -20
```

### Ping fails inside probe pods
```bash
# Test manually
PROBE=$(kubectl get pod -l app=ocas-probe -o jsonpath='{.items[0].metadata.name}')
TARGET_IP=$(kubectl get nodes -o jsonpath='{.items[1].status.addresses[0].address}')
kubectl exec $PROBE -- ping -c 3 $TARGET_IP
```

### No Istio metrics in Prometheus
```bash
# Wait 2 minutes after pod startup, then generate some traffic:
FRONTEND_IP=$(kubectl get svc frontend-external -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
for i in $(seq 1 20); do curl -s http://$FRONTEND_IP > /dev/null; done

# Check again
curl -s "http://localhost:9090/api/v1/query?query=istio_requests_total" | python3 -m json.tool | head -20
```

---

## Quick Reference: All Commands in Order

```bash
# ── CLUSTER ──────────────────────────────────────────────────────────────────
export PROJECT_ID=$(gcloud config get-value project)
export REGION="us-central1"
export CLUSTER_NAME="ocas-prototype"

gcloud services enable container.googleapis.com
gcloud container clusters create $CLUSTER_NAME \
  --project=$PROJECT_ID --region=$REGION \
  --machine-type=e2-standard-4 --num-nodes=2 \
  --release-channel=regular

gcloud container clusters get-credentials $CLUSTER_NAME --region=$REGION
kubectl create clusterrolebinding cluster-admin-binding \
  --clusterrole=cluster-admin --user=$(gcloud config get-value core/account)

# ── ISTIO ────────────────────────────────────────────────────────────────────
curl -L https://istio.io/downloadIstio | sh -
cd istio-1.* && export PATH=$PWD/bin:$PATH && cd ~
istioctl install --set profile=demo -y
kubectl label namespace default istio-injection=enabled

# ── ONLINE BOUTIQUE ──────────────────────────────────────────────────────────
git clone https://github.com/GoogleCloudPlatform/microservices-demo.git
kubectl apply -f microservices-demo/release/kubernetes-manifests.yaml
kubectl wait --for=condition=ready pod --all --timeout=300s

# ── TOPOLOGY ─────────────────────────────────────────────────────────────────
pip3 install pyyaml
python3 topology_generator.py
cat network_topology.yaml
```

---

## What's Next After This

Once you have the topology file, the next steps are:

1. **Apply the topology CRD** (need to create the CRD definition first)
2. **Modify your webhook** to read the topology and inject multi-level affinity
3. **Test**: Saturate a node and verify pods land in the same zone instead of randomly
4. **Add descheduler**: Monitor and fix misplaced pods

Let me know when you have the topology output and we'll move to the next step!
