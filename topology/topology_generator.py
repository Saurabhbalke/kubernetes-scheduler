#!/usr/bin/env python3
"""
OCAS Topology Generator
-----------------------
Discovers node-to-node latency by running ping probes between all node pairs,
clusters nodes into zones, and outputs a NetworkTopology YAML.

Usage:
    pip3 install pyyaml
    python3 topology_generator.py

Prerequisites:
    - kubectl configured and pointing to your GKE cluster
    - Online Boutique deployed
    - Istio installed
"""

import subprocess
import json
import re
import time
import yaml
from itertools import combinations

# ─── CONFIG ──────────────────────────────────────────────────────────────────
PING_COUNT       = 20          # pings per node pair (more = more accurate)
ZONE_THRESHOLD   = .5           # ms - nodes within this latency = same zone
PROBE_NAMESPACE  = "default"   # namespace to run probe pods
OUTPUT_FILE      = "network_topology.yaml"
RAW_FILE         = "node_latency_raw.yaml"
# ─────────────────────────────────────────────────────────────────────────────


def run(cmd):
    """Run a shell command and return stdout"""
    result = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if result.returncode != 0 and result.stderr:
        print(f"  [WARN] {result.stderr.strip()[:100]}")
    return result.stdout.strip()


def get_nodes():
    """Get all worker nodes with their internal IPs"""
    output = run("kubectl get nodes -o json")
    try:
        data = json.loads(output)
    except json.JSONDecodeError:
        print("ERROR: Could not parse kubectl output. Is kubectl configured?")
        return []

    nodes = []
    for item in data["items"]:
        name = item["metadata"]["name"]
        labels = item["metadata"].get("labels", {})

        # Skip control-plane nodes
        if "node-role.kubernetes.io/control-plane" in labels:
            continue
        if "node-role.kubernetes.io/master" in labels:
            continue

        # Skip nodes that are not Ready
        for cond in item["status"].get("conditions", []):
            if cond["type"] == "Ready" and cond["status"] != "True":
                print(f"  Skipping {name} - not Ready")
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
    """Deploy a lightweight busybox DaemonSet to every node"""
    probe_yaml = """apiVersion: apps/v1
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
    with open("/tmp/ocas-probe.yaml", "w") as f:
        f.write(probe_yaml)

    print("  Applying probe DaemonSet...")
    run("kubectl apply -f /tmp/ocas-probe.yaml")

    print("  Waiting for probe pods to be ready (up to 60s)...")
    time.sleep(5)

    # Poll until all probes are ready
    for _ in range(12):
        desired = run(
            "kubectl get daemonset ocas-topology-probe "
            "-o jsonpath='{.status.desiredNumberScheduled}'"
        )
        ready = run(
            "kubectl get daemonset ocas-topology-probe "
            "-o jsonpath='{.status.numberReady}'"
        )
        if desired and ready and desired == ready:
            print(f"  All {ready}/{desired} probe pods ready")
            return
        print(f"  Waiting... ({ready}/{desired} ready)")
        time.sleep(5)

    print("  [WARN] Probe pods may not all be ready - continuing anyway")


def get_probe_pod_on_node(node_name):
    """Find the probe pod running on a specific node"""
    output = run(
        f"kubectl get pods -n {PROBE_NAMESPACE} "
        f"-l app=ocas-probe "
        f"--field-selector spec.nodeName={node_name} "
        f"-o jsonpath='{{.items[0].metadata.name}}'"
    )
    return output.strip().strip("'")

def get_probe_pod_ip_on_node(node_name):
    """Find the pod IP of the probe pod running on a specific node"""
    output = run(
        f"kubectl get pods -n {PROBE_NAMESPACE} "
        f"-l app=ocas-probe "
        f"--field-selector spec.nodeName={node_name} "
        f"-o jsonpath='{{.items[0].status.podIP}}'"
    )
    return output.strip().strip("'")


def measure_latency(source_node, target_ip):
    """Ping from probe pod on source_node to target_ip, return avg RTT in ms"""
    probe_pod = get_probe_pod_on_node(source_node)

    if not probe_pod:
        print(f"    [WARN] No probe pod on {source_node}, using fallback 999ms")
        return 999.0

    cmd = (
        f"kubectl exec {probe_pod} -n {PROBE_NAMESPACE} -- "
        f"ping -c {PING_COUNT} -W 2 {target_ip} 2>/dev/null"
    )

    output = run(cmd)

    # Try to parse RTT from output
    # Format 1: "round-trip min/avg/max = x/y/z ms"
    match = re.search(r'min/avg/max\s*=\s*[\d.]+/([\d.]+)/[\d.]+', output)
    if match:
        return round(float(match.group(1)), 2)

    # Format 2: "x packets transmitted, x received"  + "rtt min/avg/max/mdev"
    match = re.search(r'rtt\s+min/avg/max/mdev\s*=\s*[\d.]+/([\d.]+)/', output)
    if match:
        return round(float(match.group(1)), 2)

    # Format 3: just three numbers "x/y/z"
    match = re.search(r'([\d.]+)/([\d.]+)/([\d.]+)\s*ms', output)
    if match:
        return round(float(match.group(2)), 2)  # avg is middle

    print(f"    [WARN] Could not parse ping output, using 999ms")
    print(f"    Raw output: {output[:100]}")
    return 999.0


def build_latency_matrix(nodes):
    """Measure RTT between all node pairs (both directions)"""
    matrix = {n["name"]: {} for n in nodes}

    total_pairs = len(nodes) * (len(nodes) - 1)
    pair_num = 0

    for node_a in nodes:
        for node_b in nodes:
            if node_a["name"] == node_b["name"]:
                matrix[node_a["name"]][node_b["name"]] = 0.0
                continue

            pair_num += 1
            print(f"  [{pair_num}/{total_pairs}] {node_a['name']} → {node_b['name']} ... ", end="", flush=True)
            target_pod_ip = get_probe_pod_ip_on_node(node_b["name"])
            latency = measure_latency(node_a["name"], target_pod_ip if target_pod_ip else node_b["ip"])
            matrix[node_a["name"]][node_b["name"]] = latency
            print(f"{latency}ms")

    return matrix


def cluster_nodes_into_zones(nodes, latency_matrix, threshold):
    """
    Group nodes into zones where intra-zone latency <= threshold ms.
    Uses a simple greedy algorithm suitable for small clusters.
    """
    node_names = [n["name"] for n in nodes]
    zones = {}
    assigned = set()
    zone_id = ord('a')

    for node in node_names:
        if node in assigned:
            continue

        zone_name = f"zone-{chr(zone_id)}"
        zones[zone_name] = [node]
        assigned.add(node)
        zone_id += 1

        # Check all unassigned nodes for proximity
        for other in node_names:
            if other in assigned:
                continue
            # Check if close to ALL current zone members
            close_to_all = all(
                latency_matrix[zone_member][other] <= threshold
                for zone_member in zones[zone_name]
            )
            if close_to_all:
                zones[zone_name].append(other)
                assigned.add(other)

    return zones


def build_zone_latency_matrix(zones, node_latency_matrix):
    """Compute average inter-zone latency from node measurements"""
    zone_matrix = {}
    zone_names = list(zones.keys())

    for zone_a in zone_names:
        zone_matrix[zone_a] = {}
        for zone_b in zone_names:
            if zone_a == zone_b:
                zone_matrix[zone_a][zone_b] = 1.0
            else:
                latencies = []
                for node_a in zones[zone_a]:
                    for node_b in zones[zone_b]:
                        val = node_latency_matrix[node_a][node_b]
                        if val < 999:  # Exclude unreachable nodes
                            latencies.append(val)

                if latencies:
                    zone_matrix[zone_a][zone_b] = round(sum(latencies) / len(latencies), 2)
                else:
                    zone_matrix[zone_a][zone_b] = 999.0

    return zone_matrix


def print_summary(nodes, node_latency_matrix, zones, zone_latency_matrix):
    """Print a human-readable topology summary"""
    print("\n" + "=" * 60)
    print("  NODE TOPOLOGY SUMMARY")
    print("=" * 60)
    print(f"\n  Nodes: {len(nodes)}  |  Zones: {len(zones)}  |  Threshold: {ZONE_THRESHOLD}ms\n")

    print("  ZONES:")
    for zone, zone_nodes in zones.items():
        print(f"    {zone}: {', '.join(zone_nodes)}")

    if len(zones) > 1:
        print("\n  INTER-ZONE LATENCY (ms):")
        zone_names = list(zones.keys())
        header = "            " + "  ".join(f"{z:>10}" for z in zone_names)
        print(header)
        for za in zone_names:
            row = f"    {za:>8}  "
            row += "  ".join(f"{zone_latency_matrix[za][zb]:>10.1f}" for zb in zone_names)
            print(row)

    print("\n  NODE-TO-NODE LATENCY (ms):")
    node_names = [n["name"] for n in nodes]
    abbrev = {n: f"node-{i+1}" for i, n in enumerate(node_names)}
    header = "              " + "  ".join(f"{abbrev[n]:>8}" for n in node_names)
    print(header)
    for na in node_names:
        row = f"    {abbrev[na]:>8}    "
        row += "  ".join(f"{node_latency_matrix[na][nb]:>8.1f}" for nb in node_names)
        print(row)

    print("=" * 60)


def save_files(nodes, node_latency_matrix, zones, zone_latency_matrix):
    """Save topology to YAML files"""

    # NetworkTopology CRD (used by OCAS webhook)
    topology_crd = {
        "apiVersion": "ocas.io/v1alpha1",
        "kind": "NetworkTopology",
        "metadata": {"name": "cluster-topology"},
        "spec": {
            "nodeGroups": zones,
            "latencyMatrix": zone_latency_matrix,
            "zoneThresholdMs": ZONE_THRESHOLD
        }
    }
    with open(OUTPUT_FILE, "w") as f:
        yaml.dump(topology_crd, f, default_flow_style=False, sort_keys=False)
    print(f"\n  Saved: {OUTPUT_FILE}")

    # Raw node-level matrix (for debugging/analysis)
    raw = {
        "nodes": [n["name"] for n in nodes],
        "nodeIPs": {n["name"]: n["ip"] for n in nodes},
        "latencyMatrix": node_latency_matrix
    }
    with open(RAW_FILE, "w") as f:
        yaml.dump(raw, f, default_flow_style=False, sort_keys=False)
    print(f"  Saved: {RAW_FILE}")


def cleanup_probes():
    """Remove probe DaemonSet"""
    run("kubectl delete daemonset ocas-topology-probe -n default --ignore-not-found=true 2>/dev/null")
    print("  Removed probe DaemonSet")


def main():
    print("\n" + "=" * 60)
    print("  OCAS TOPOLOGY GENERATOR")
    print("=" * 60)

    # ── Step 1: Discover nodes ───────────────────────────────────────────────
    print("\n[1/5] Discovering worker nodes...")
    nodes = get_nodes()

    if len(nodes) < 2:
        print("\nERROR: Need at least 2 worker nodes to measure topology.")
        print("  Add nodes with:")
        print("  gcloud container clusters resize ocas-prototype --num-nodes=3 --region=us-central1")
        return

    print(f"  Total: {len(nodes)} worker nodes")

    # ── Step 2: Deploy probes ────────────────────────────────────────────────
    print("\n[2/5] Deploying probe DaemonSet to all nodes...")
    deploy_probe_daemonset()

    # ── Step 3: Measure latencies ────────────────────────────────────────────
    n_pairs = len(nodes) * (len(nodes) - 1)
    est_seconds = n_pairs * PING_COUNT * 0.2
    print(f"\n[3/5] Measuring latencies ({PING_COUNT} pings × {n_pairs} pairs, ~{est_seconds:.0f}s)...")
    node_latency_matrix = build_latency_matrix(nodes)

    # ── Step 4: Cluster into zones ───────────────────────────────────────────
    print(f"\n[4/5] Clustering nodes into zones (threshold = {ZONE_THRESHOLD}ms)...")
    zones = cluster_nodes_into_zones(nodes, node_latency_matrix, ZONE_THRESHOLD)
    zone_latency_matrix = build_zone_latency_matrix(zones, node_latency_matrix)

    # ── Step 5: Save and display ─────────────────────────────────────────────
    print("\n[5/5] Saving topology files...")
    save_files(nodes, node_latency_matrix, zones, zone_latency_matrix)
    print_summary(nodes, node_latency_matrix, zones, zone_latency_matrix)

    # ── Cleanup ──────────────────────────────────────────────────────────────
    print("\nCleaning up...")
    cleanup_probes()

    print("\n✓ DONE! Next steps:")
    print(f"  1. Review: cat {OUTPUT_FILE}")
    print(f"  2. If zones look wrong, adjust ZONE_THRESHOLD (currently {ZONE_THRESHOLD}ms)")
    print(f"  3. Apply topology CRD when ready")
    print()


if __name__ == "__main__":
    main()
