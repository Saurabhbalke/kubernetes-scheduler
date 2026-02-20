/**
 * OCAS Descheduler — Kinitos-style Eviction Controller
 * =====================================================
 * Runs on a configurable interval. For each pod in TARGET_NAMESPACE:
 *
 *  1. Looks up its coupled partners using the live CouplingMap CRD.
 *  2. Fetches the live node-to-node latency matrix from the NetworkTopology CRD.
 *  3. Applies the Kinitos majority-rule:
 *       evict  iff  violated > satisfied  AND  a feasible alternative node exists.
 *  4. Evicts the pod by deleting it (it re-enters the scheduling queue, where
 *     the extended webhook will use topology-ranked affinity to re-place it).
 *
 * Environment Variables:
 *   DESCHEDULE_INTERVAL_MS  How often to run (default: 120000 = 2 minutes)
 *   TARGET_NAMESPACE        Where application pods live (default: application)
 *   DRYRUN                  If "true" logs evictions but skips delete (default: false)
 */

const k8s = require('@kubernetes/client-node');

// ── Configuration ────────────────────────────────────────────────────────────
const INTERVAL_MS = parseInt(process.env.DESCHEDULE_INTERVAL_MS || '120000', 10);
const TARGET_NAMESPACE = process.env.TARGET_NAMESPACE || 'application';
const DRY_RUN = process.env.DRYRUN === 'true';
const OCAS_GROUP = 'ocas.io';
const OCAS_VERSION = 'v1alpha1';
const TOPOLOGY_NAME = 'cluster-topology';
const COUPLING_NAME = 'live-coupling-map';

// ── Kubernetes client setup ─────────────────────────────────────────────────
const kc = new k8s.KubeConfig();
kc.loadFromCluster();                    // in-cluster; falls back gracefully

const coreV1 = kc.makeApiClient(k8s.CoreV1Api);
const customApi = kc.makeApiClient(k8s.CustomObjectsApi);

// ── CRD Readers ───────────────────────────────────────────────────────────────

/**
 * Fetch the live NetworkTopology CR.
 * Returns { nodeLatencyMs, meanLatencyMs, stdLatencyMs } or null on error.
 */
async function getNetworkTopology() {
    try {
        const res = await customApi.getClusterCustomObject(
            OCAS_GROUP, OCAS_VERSION, 'networktopologies', TOPOLOGY_NAME
        );
        return res.body.spec;
    } catch (e) {
        console.error('[DESCHEDULE] Cannot read NetworkTopology CR:', e.message);
        return null;
    }
}

/**
 * Fetch the live CouplingMap CR.
 * Returns array of { serviceA, serviceB, maxLatencyMs } or [] on error.
 */
async function getCouplingMap() {
    try {
        const res = await customApi.getClusterCustomObject(
            OCAS_GROUP, OCAS_VERSION, 'couplingmaps', COUPLING_NAME
        );
        return res.body.spec?.pairs || [];
    } catch (e) {
        // CouplingMap not yet written by analyzer — skip this cycle.
        console.warn('[DESCHEDULE] CouplingMap CR not available yet:', e.message);
        return [];
    }
}

// ── Helper: find dependencies of a service ───────────────────────────────────

/**
 * Return all dependency entries for `appName`.
 * A coupling pair (A, B) means both A→B and B→A are dependencies.
 */
function getDependencies(appName, couplingPairs) {
    const deps = [];
    for (const pair of couplingPairs) {
        if (pair.serviceA === appName) {
            deps.push({ partner: pair.serviceB, maxLatencyMs: pair.maxLatencyMs });
        } else if (pair.serviceB === appName) {
            deps.push({ partner: pair.serviceA, maxLatencyMs: pair.maxLatencyMs });
        }
    }
    return deps;
}

/**
 * Return the node name of the first Running pod for a given app label.
 * Returns null if no running pod found.
 */
async function getNodeOfService(appName) {
    try {
        const res = await coreV1.listNamespacedPod(
            TARGET_NAMESPACE,
            undefined, undefined, undefined, undefined,
            `app=${appName}`
        );
        const runningPod = res.body.items.find(
            p => p.status.phase === 'Running' && p.spec.nodeName
        );
        return runningPod?.spec.nodeName || null;
    } catch (e) {
        return null;
    }
}

// ── Core eviction logic ───────────────────────────────────────────────────────

/**
 * Evaluate whether a pod should be evicted.
 *
 * Returns { shouldEvict: bool, reason: string }
 *
 * Uses the Kinitos strict-majority rule + feasibility check:
 *   - evict only if violated > satisfied
 *   - AND at least one node in the cluster satisfies ALL dependencies
 */
async function evaluatePod(pod, couplingPairs, topology) {
    const appName = pod.metadata?.labels?.app;
    if (!appName) {
        return { shouldEvict: false, reason: 'no app label' };
    }

    const deps = getDependencies(appName, couplingPairs);
    if (deps.length === 0) {
        return { shouldEvict: false, reason: 'not in any coupling pair' };
    }

    const myNode = pod.spec.nodeName;
    if (!myNode) {
        return { shouldEvict: false, reason: 'not yet scheduled' };
    }

    const latencyMatrix = topology.nodeLatencyMs;
    if (!latencyMatrix || !latencyMatrix[myNode]) {
        return { shouldEvict: false, reason: 'topology data missing for node' };
    }

    // ── Step 1: Count violated vs satisfied on current node ──────────────────
    let violated = 0;
    let satisfied = 0;
    const violationDetails = [];

    for (const dep of deps) {
        const partnerNode = await getNodeOfService(dep.partner);
        if (!partnerNode) {
            // Partner not running — treat as satisfied (can't compute latency)
            satisfied++;
            continue;
        }

        // Same node → latency is 0, always satisfied
        if (partnerNode === myNode) {
            satisfied++;
            continue;
        }

        const latency = latencyMatrix[myNode]?.[partnerNode] ?? 9999;
        if (latency > dep.maxLatencyMs) {
            violated++;
            violationDetails.push(
                `${dep.partner}@${partnerNode}: ${latency}ms > threshold ${dep.maxLatencyMs}ms`
            );
        } else {
            satisfied++;
        }
    }

    const reason = `violated=${violated} satisfied=${satisfied}` +
        (violationDetails.length ? ` [${violationDetails.join(', ')}]` : '');

    // Kinitos majority rule: only evict if violations outweigh satisfactions
    if (violated <= satisfied) {
        return { shouldEvict: false, reason };
    }

    // ── Step 2: Feasibility check — is there a node where all deps are met? ──
    const feasible = await hasFeasibleNode(appName, deps, latencyMatrix, topology.nodes);
    if (!feasible) {
        return { shouldEvict: false, reason: `${reason} | no feasible alternative node` };
    }

    return { shouldEvict: true, reason };
}

/**
 * Check if any node in the cluster can host `appName` with all deps satisfied.
 * A node is feasible if latency to ALL partner nodes <= maxLatencyMs.
 */
async function hasFeasibleNode(appName, deps, latencyMatrix, allNodes) {
    // Pre-fetch partner nodes once
    const partnerNodes = {};
    for (const dep of deps) {
        partnerNodes[dep.partner] = await getNodeOfService(dep.partner);
    }

    for (const candidateNode of (allNodes || [])) {
        let allSatisfied = true;

        for (const dep of deps) {
            const partnerNode = partnerNodes[dep.partner];
            if (!partnerNode || partnerNode === candidateNode) continue; // 0ms, ok

            const latency = latencyMatrix[candidateNode]?.[partnerNode] ?? 9999;
            if (latency > dep.maxLatencyMs) {
                allSatisfied = false;
                break;
            }
        }

        if (allSatisfied) return true;
    }
    return false;
}

// ── Eviction ─────────────────────────────────────────────────────────────────

/**
 * Evict a pod by deleting it. Kubernetes will recreate it via the Deployment,
 * and the extended webhook will re-inject topology-ranked affinity.
 */
async function evictPod(pod) {
    const name = pod.metadata.name;
    const namespace = pod.metadata.namespace;

    if (DRY_RUN) {
        console.log(`[DESCHEDULE] [DRY_RUN] Would evict: ${namespace}/${name}`);
        return;
    }

    try {
        await coreV1.deleteNamespacedPod(name, namespace);
        console.log(`[DESCHEDULE] Evicted: ${namespace}/${name}`);
    } catch (e) {
        console.error(`[DESCHEDULE] Error evicting ${namespace}/${name}:`, e.message);
    }
}

// ── Main descheduler loop ─────────────────────────────────────────────────────

async function runDeschedulePass() {
    console.log('-'.repeat(60));
    console.log(`[${new Date().toISOString()}] OCAS Descheduler — pass start`);

    // 1. Fetch latest CRD state
    const topology = await getNetworkTopology();
    const couplingPairs = await getCouplingMap();

    if (!topology) {
        console.warn('[DESCHEDULE] No topology available. Skipping pass.');
        return;
    }

    if (couplingPairs.length === 0) {
        console.log('[DESCHEDULE] No coupling pairs yet. Skipping pass.');
        return;
    }

    console.log(`[DESCHEDULE] Topology nodes: ${(topology.nodes || []).length}  |  Coupling pairs: ${couplingPairs.length}`);
    console.log(`[DESCHEDULE] Cluster latency: mean=${topology.meanLatencyMs}ms  threshold base=mean+std=${(topology.meanLatencyMs + topology.stdLatencyMs).toFixed(3)}ms`);

    // 2. Get all running pods in TARGET_NAMESPACE
    let pods;
    try {
        const res = await coreV1.listNamespacedPod(
            TARGET_NAMESPACE,
            undefined, undefined, undefined, 'status.phase=Running'
        );
        pods = res.body.items;
    } catch (e) {
        console.error('[DESCHEDULE] Error listing pods:', e.message);
        return;
    }

    console.log(`[DESCHEDULE] Evaluating ${pods.length} running pods in namespace '${TARGET_NAMESPACE}'...`);

    let evicted = 0;
    let skipped = 0;

    // 3. Evaluate each pod
    for (const pod of pods) {
        const { shouldEvict, reason } = await evaluatePod(pod, couplingPairs, topology);
        const podName = pod.metadata.name;

        if (shouldEvict) {
            console.log(`[DESCHEDULE] EVICT ${podName}: ${reason}`);
            await evictPod(pod);
            evicted++;
            // Small delay between evictions to avoid thundering herd
            await new Promise(r => setTimeout(r, 2000));
        } else {
            console.log(`[DESCHEDULE] KEEP  ${podName}: ${reason}`);
            skipped++;
        }
    }

    console.log(`[DESCHEDULE] Pass complete. Evicted: ${evicted}  Kept: ${skipped}`);
}

// ── Entry point ───────────────────────────────────────────────────────────────

console.log('OCAS Descheduler starting.');
console.log(`  Mode:      ${DRY_RUN ? 'DRY RUN' : 'LIVE'}`);
console.log(`  Namespace: ${TARGET_NAMESPACE}`);
console.log(`  Interval:  ${INTERVAL_MS}ms`);

// Run immediately, then on interval
runDeschedulePass().catch(console.error);
setInterval(() => runDeschedulePass().catch(console.error), INTERVAL_MS);
