#!/usr/bin/env python3
"""
OCAS Topology Updater — In-Cluster Controller
----------------------------------------------
Runs as a persistent deployment inside the cluster.
Every TOPOLOGY_INTERVAL_MS milliseconds it:
  1. Deploys/ensures the busybox probe DaemonSet is running
  2. Pings all node pairs to measure live latency
  3. Patches (or creates) the NetworkTopology CRD with the fresh matrix
  4. Computes cluster-wide mean + std latency (used as descheduler threshold base)

Environment Variables:
  TOPOLOGY_INTERVAL_MS   How often to refresh (default: 120000 = 2 minutes)
  PROBE_NAMESPACE        Namespace for probe DaemonSet (default: default)
  PING_COUNT             Pings per pair (default: 10)

Deploy:
  kubectl apply -f crds/ocas-crds.yaml
  kubectl apply -f topology/topology-updater-rbac.yaml
  kubectl apply -f topology/topology-updater-deployment.yaml
"""

import os
import subprocess
import json
import re
import time
import math
import logging
from datetime import datetime, timezone

# ── Kubernetes client ────────────────────────────────────────────────────────
from kubernetes import client, config

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    datefmt="%Y-%m-%dT%H:%M:%S"
)
log = logging.getLogger(__name__)

# ── Configuration ────────────────────────────────────────────────────────────
INTERVAL_MS       = int(os.getenv("TOPOLOGY_INTERVAL_MS", "120000"))
PROBE_NAMESPACE   = os.getenv("PROBE_NAMESPACE", "default")
PING_COUNT        = int(os.getenv("PING_COUNT", "10"))
TOPOLOGY_CR_NAME  = "cluster-topology"
OCAS_GROUP        = "ocas.io"
OCAS_VERSION      = "v1alpha1"
TOPOLOGY_PLURAL   = "networktopologies"

# ── Probe DaemonSet manifest (embedded) ─────────────────────────────────────
PROBE_DAEMONSET_MANIFEST = {
    "apiVersion": "apps/v1",
    "kind": "DaemonSet",
    "metadata": {
        "name": "ocas-topology-probe",
        "namespace": PROBE_NAMESPACE,
        "labels": {"app": "ocas-probe", "managed-by": "ocas-topology-updater", "chaos": "enabled"}
    },
    "spec": {
        "selector": {"matchLabels": {"app": "ocas-probe"}},
        "template": {
            "metadata": {
                "labels": {"app": "ocas-probe", "chaos": "enabled"},
                "annotations": {"sidecar.istio.io/inject": "false"}  # no Istio sidecar needed
            },
            "spec": {
                "nodeSelector": {"role": "worker"},
                "tolerations": [{"operator": "Exists"}],  # schedule on ALL worker nodes including tainted
                "hostNetwork": False,
                "containers": [{
                    "name": "probe",
                    "image": "busybox:latest",
                    "command": ["sleep", "86400"],
                    "resources": {
                        "requests": {"cpu": "10m", "memory": "16Mi"},
                        "limits":   {"cpu": "50m", "memory": "32Mi"}
                    }
                }]
            }
        }
    }
}


def run(cmd: str) -> str:
    """Run a shell command, return stdout. Logs stderr as warning."""
    result = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if result.returncode != 0 and result.stderr:
        log.warning("CMD stderr: %s", result.stderr.strip()[:200])
    return result.stdout.strip()


# ── Kubernetes helpers ────────────────────────────────────────────────────────

def load_k8s_config():
    """Load in-cluster config, fall back to kubeconfig for local testing."""
    try:
        config.load_incluster_config()
        log.info("Running in-cluster mode")
    except config.ConfigException:
        config.load_kube_config()
        log.info("Running with local kubeconfig")


def get_worker_nodes(core_v1: client.CoreV1Api) -> list:
    """Return list of {name, ip} dicts for all Ready worker nodes."""
    nodes_resp = core_v1.list_node()
    workers = []
    for node in nodes_resp.items:
        labels = node.metadata.labels or {}
        # Skip control-plane
        if "node-role.kubernetes.io/control-plane" in labels:
            continue
        if "node-role.kubernetes.io/master" in labels:
            continue
        # Skip infra nodes (these run OCAS components, not workloads)
        if labels.get("role") == "infra":
            log.info("  Skipping infra node: %s", node.metadata.name)
            continue
        # Must be Ready
        ready = any(
            c.type == "Ready" and c.status == "True"
            for c in (node.status.conditions or [])
        )
        if not ready:
            log.warning("Skipping node %s — not Ready", node.metadata.name)
            continue
        # Get InternalIP
        ip = next(
            (a.address for a in (node.status.addresses or []) if a.type == "InternalIP"),
            None
        )
        if ip:
            workers.append({"name": node.metadata.name, "ip": ip})
            log.info("  Worker node: %s (%s)", node.metadata.name, ip)
    return workers


def ensure_probe_daemonset(apps_v1: client.AppsV1Api):
    """Create or update the probe DaemonSet."""
    name = "ocas-topology-probe"
    try:
        apps_v1.read_namespaced_daemon_set(name, PROBE_NAMESPACE)
        log.debug("Probe DaemonSet already exists.")
    except client.exceptions.ApiException as e:
        if e.status == 404:
            apps_v1.create_namespaced_daemon_set(
                PROBE_NAMESPACE,
                client.V1DaemonSet(**{  # type: ignore[arg-type]
                    "api_version": PROBE_DAEMONSET_MANIFEST["apiVersion"],
                    "kind": PROBE_DAEMONSET_MANIFEST["kind"],
                    "metadata": PROBE_DAEMONSET_MANIFEST["metadata"],
                    "spec": PROBE_DAEMONSET_MANIFEST["spec"],
                })
            )
            log.info("Probe DaemonSet created. Waiting 20s for pods to start...")
            time.sleep(20)
        else:
            raise


def wait_for_probes_ready(core_v1: client.CoreV1Api, expected_count: int, timeout=90):
    """Wait until all probe pods are Running."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        pods = core_v1.list_namespaced_pod(
            PROBE_NAMESPACE,
            label_selector="app=ocas-probe",
            field_selector="status.phase=Running"
        )
        running = len(pods.items)
        if running >= expected_count:
            log.info("All %d probe pods Running.", running)
            return
        log.info("Probes: %d/%d Running, waiting...", running, expected_count)
        time.sleep(5)
    log.warning("Timeout waiting for probe pods (%ds). Continuing anyway.", timeout)


def get_probe_pod_on_node(core_v1: client.CoreV1Api, node_name: str) -> str | None:
    """Find the probe pod pod name running on a specific node."""
    pods = core_v1.list_namespaced_pod(
        PROBE_NAMESPACE,
        label_selector="app=ocas-probe",
        field_selector=f"spec.nodeName={node_name},status.phase=Running"
    )
    if pods.items:
        return pods.items[0].metadata.name
    return None


def get_probe_pod_ip_on_node(core_v1: client.CoreV1Api, node_name: str) -> str | None:
    """Find the Pod IP of the probe pod running on a specific node.
    Using Pod IP instead of Node IP ensures that Chaos Mesh NetworkChaos
    rules (which operate at the CNI/pod-network level) are properly captured."""
    pods = core_v1.list_namespaced_pod(
        PROBE_NAMESPACE,
        label_selector="app=ocas-probe",
        field_selector=f"spec.nodeName={node_name},status.phase=Running"
    )
    if pods.items and pods.items[0].status.pod_ip:
        return pods.items[0].status.pod_ip
    return None


# ── Latency measurement ───────────────────────────────────────────────────────

def measure_latency_ms(core_v1: client.CoreV1Api, source_node: str, target_ip: str) -> float:
    """
    Executes `ping` from the probe pod on source_node to target_ip.
    Returns average RTT in milliseconds. Returns 9999.0 on failure.
    """
    probe_pod = get_probe_pod_on_node(core_v1, source_node)
    if not probe_pod:
        log.warning("No probe pod on %s, returning 9999ms", source_node)
        return 9999.0

    cmd = (
        f"kubectl exec {probe_pod} -n {PROBE_NAMESPACE} -- "
        f"ping -c {PING_COUNT} -W 2 {target_ip} 2>/dev/null"
    )
    output = run(cmd)

    # Format 1 (standard): rtt min/avg/max/mdev = x/y/z/w ms
    m = re.search(r'rtt\s+min/avg/max/mdev\s*=\s*[\d.]+/([\d.]+)/', output)
    if m:
        return round(float(m.group(1)), 3)

    # Format 2 (busybox): round-trip min/avg/max = x/y/z ms
    m = re.search(r'min/avg/max\s*=\s*[\d.]+/([\d.]+)/[\d.]+', output)
    if m:
        return round(float(m.group(1)), 3)

    # Format 3: three numbers x/y/z ms
    m = re.search(r'([\d.]+)/([\d.]+)/([\d.]+)\s*ms', output)
    if m:
        return round(float(m.group(2)), 3)

    log.warning("Could not parse ping output from %s → %s. Raw: %s",
                source_node, target_ip, output[:120])
    return 9999.0


def build_latency_matrix(core_v1: client.CoreV1Api, nodes: list) -> dict:
    """
    Measures RTT between ALL ordered node pairs.
    Returns: {nodeA: {nodeB: ms, nodeC: ms, ...}, ...}
    """
    matrix = {n["name"]: {} for n in nodes}
    total = len(nodes) * (len(nodes) - 1)
    done = 0

    for src in nodes:
        for dst in nodes:
            if src["name"] == dst["name"]:
                matrix[src["name"]][dst["name"]] = 0.0
                continue
            done += 1
            # Use Pod IP instead of Node IP to capture CNI-level latency
            # injections (e.g. Chaos Mesh NetworkChaos)
            target_ip = get_probe_pod_ip_on_node(core_v1, dst["name"]) or dst["ip"]
            log.info("[%d/%d] Pinging %s → %s (pod IP: %s) ...",
                     done, total, src["name"], dst["name"], target_ip)
            latency = measure_latency_ms(core_v1, src["name"], target_ip)
            matrix[src["name"]][dst["name"]] = latency
            log.info("        RTT: %.3f ms", latency)

    return matrix


def compute_stats(matrix: dict, nodes: list) -> tuple[float, float]:
    """
    Compute mean and std deviation of all finite inter-node latencies.
    Returns (mean_ms, std_ms). Excludes self-loops (0.0) and failures (9999).
    """
    values = []
    for src in nodes:
        for dst in nodes:
            if src["name"] == dst["name"]:
                continue
            v = matrix[src["name"]][dst["name"]]
            if v < 9000:  # exclude unreachable
                values.append(v)

    if not values:
        return 0.0, 0.0

    mean = sum(values) / len(values)
    variance = sum((v - mean) ** 2 for v in values) / len(values)
    return round(mean, 3), round(math.sqrt(variance), 3)


# ── CRD upsert ───────────────────────────────────────────────────────────────

def upsert_network_topology(custom_api: client.CustomObjectsApi,
                             nodes: list,
                             matrix: dict,
                             mean_ms: float,
                             std_ms: float):
    """Create or patch the NetworkTopology CR with the fresh latency data."""
    now = datetime.now(timezone.utc).isoformat()
    body = {
        "apiVersion": f"{OCAS_GROUP}/{OCAS_VERSION}",
        "kind": "NetworkTopology",
        "metadata": {"name": TOPOLOGY_CR_NAME},
        "spec": {
            "lastUpdated": now,
            "nodes": [n["name"] for n in nodes],
            "nodeLatencyMs": matrix,
            "meanLatencyMs": mean_ms,
            "stdLatencyMs": std_ms,
        }
    }

    try:
        custom_api.get_cluster_custom_object(OCAS_GROUP, OCAS_VERSION, TOPOLOGY_PLURAL, TOPOLOGY_CR_NAME)
        custom_api.patch_cluster_custom_object(
            OCAS_GROUP, OCAS_VERSION, TOPOLOGY_PLURAL, TOPOLOGY_CR_NAME, body
        )
        log.info("NetworkTopology CR updated. mean=%.3fms std=%.3fms", mean_ms, std_ms)
    except client.exceptions.ApiException as e:
        if e.status == 404:
            custom_api.create_cluster_custom_object(OCAS_GROUP, OCAS_VERSION, TOPOLOGY_PLURAL, body)
            log.info("NetworkTopology CR created. mean=%.3fms std=%.3fms", mean_ms, std_ms)
        else:
            log.error("Error upserting NetworkTopology CR: %s", e)
            raise


# ── Main loop ────────────────────────────────────────────────────────────────

def run_cycle(core_v1, apps_v1, custom_api):
    """One full topology measurement and CRD update cycle."""
    log.info("=" * 60)
    log.info("TOPOLOGY UPDATER — cycle start")

    # 1. Discover worker nodes
    nodes = get_worker_nodes(core_v1)
    if len(nodes) < 2:
        log.warning("Less than 2 worker nodes found. Skipping cycle.")
        return

    # 2. Ensure probe DaemonSet exists
    ensure_probe_daemonset(apps_v1)
    wait_for_probes_ready(core_v1, len(nodes))

    # 3. Measure latency matrix
    log.info("Measuring latencies (%d pings × %d pairs)...",
             PING_COUNT, len(nodes) * (len(nodes) - 1))
    matrix = build_latency_matrix(core_v1, nodes)

    # 4. Compute cluster-wide stats
    mean_ms, std_ms = compute_stats(matrix, nodes)
    log.info("Cluster latency: mean=%.3fms std=%.3fms  →  threshold=%.3fms",
             mean_ms, std_ms, mean_ms + std_ms)

    # 5. Upsert NetworkTopology CRD
    upsert_network_topology(custom_api, nodes, matrix, mean_ms, std_ms)
    log.info("Cycle complete.")


def main():
    load_k8s_config()

    core_v1   = client.CoreV1Api()
    apps_v1   = client.AppsV1Api()
    custom_api = client.CustomObjectsApi()

    interval_s = INTERVAL_MS / 1000.0
    log.info("OCAS Topology Updater starting. Interval: %.0fs", interval_s)

    while True:
        try:
            run_cycle(core_v1, apps_v1, custom_api)
        except Exception as exc:
            log.error("Cycle failed: %s", exc, exc_info=True)

        log.info("Sleeping for %.0f seconds...", interval_s)
        time.sleep(interval_s)


if __name__ == "__main__":
    main()
