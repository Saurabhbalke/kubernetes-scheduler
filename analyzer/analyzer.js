const k8s = require('@kubernetes/client-node');
const axios = require('axios');

// ── Configuration ─────────────────────────────────────────────────────────────
const PROMETHEUS_URL = process.env.PROMETHEUS_URL || 'http://prometheus.istio-system.svc.cluster.local:9090';
const TARGET_NAMESPACE = process.env.TARGET_NAMESPACE || 'application';
const ANALYSIS_INTERVAL_MS = parseInt(process.env.ANALYSIS_INTERVAL_MS || '60000', 10);
const THRESHOLD_MULTIPLIER = parseFloat(process.env.THRESHOLD_MULTIPLIER || '1.0');

const COUPLING_LABEL_PREFIX = 'custom-scheduler.io/couples-with-';
const OCAS_GROUP = 'ocas.io';
const OCAS_VERSION = 'v1alpha1';
const COUPLING_MAP_NAME = 'live-coupling-map';
const TOPOLOGY_CR_NAME = 'cluster-topology';

// ── Kubernetes Client Setup ───────────────────────────────────────────────────
const kc = new k8s.KubeConfig();
kc.loadFromCluster();
const k8sApi = kc.makeApiClient(k8s.CoreV1Api);
const customApi = kc.makeApiClient(k8s.CustomObjectsApi);

// ── Prometheus Query ──────────────────────────────────────────────────────────
// Uses destination_service_name (reliable — always set from K8s Service object)
// and source_workload (set from pod's workload name, not app label).
// SockShop pods use 'name' label not 'app', so source_app and destination_app
// are always "unknown". We use workload-based labels instead.
const promQuery = `sum(rate(istio_requests_total{
    destination_service_namespace="${TARGET_NAMESPACE}",
    source_workload!="unknown",
    source_workload!="istio-ingressgateway",
    source_workload!="prometheus",
    response_code!="404"
}[5m])) by (source_workload, destination_service_name)`;

// Fallback query: also include external (unknown source) inbound traffic
// to detect which destination services are active
const promQueryDestOnly = `sum(rate(istio_requests_total{
    destination_service_namespace="${TARGET_NAMESPACE}",
    response_code!="404"
}[5m])) by (destination_service_name)`;


// ── STEP 0: Read live NetworkTopology for auto-threshold ─────────────────────
/**
 * Fetch the auto-threshold from the NetworkTopology CRD.
 * threshold = mean + 1 * std_deviation of inter-node latencies.
 * Falls back to a sensible default if the topology isn't ready yet.
 */
async function getAutoThreshold() {
    try {
        const res = await customApi.getClusterCustomObject(
            OCAS_GROUP, OCAS_VERSION, 'networktopologies', TOPOLOGY_CR_NAME
        );
        const spec = res.body.spec;
        const mean = parseFloat(spec.meanLatencyMs || 0);
        const std = parseFloat(spec.stdLatencyMs || 0);
        const threshold = mean + THRESHOLD_MULTIPLIER * std;
        console.log(`[THRESHOLD] Auto-computed: mean=${mean.toFixed(3)}ms + ${THRESHOLD_MULTIPLIER}×std=${std.toFixed(3)}ms = ${threshold.toFixed(3)}ms (multiplier=${THRESHOLD_MULTIPLIER})`);
        return threshold;
    } catch (e) {
        const fallback = 20.0; // ms — sensible default before first topology scan
        console.warn(`[THRESHOLD] NetworkTopology not available yet, using fallback ${fallback}ms:`, e.message);
        return fallback;
    }
}


// ── STEP 1: SENSE — Prometheus coupling detection ────────────────────────────
/**
 * Algorithm 3 (Mean Threshold) + Algorithm 1 (Coupling Detection).
 * Updated to use source_workload + destination_service_name for SockShop
 * compatibility (SockShop uses 'name' label, not 'app' label, so Istio
 * source_app / destination_app are always "unknown").
 */
async function getCoupledServices() {
    console.log(`[SENSE] Querying Prometheus at ${PROMETHEUS_URL}`);

    let response;
    try {
        const queryUrl = `${PROMETHEUS_URL}/api/v1/query?query=${encodeURIComponent(promQuery)}`;
        response = await axios.get(queryUrl);
    } catch (err) {
        console.error(`[SENSE] Error querying Prometheus: ${err.message}`);
        return [];
    }

    const results = response.data?.data?.result;
    if (!results || results.length === 0) {
        console.log('[SENSE] No service-to-service traffic data found.');
        return [];
    }

    console.log(`[SENSE] Found ${results.length} intra-mesh traffic pairs.`);

    // Algorithm 3: Mean Threshold (traffic-based, not latency-based)
    const allValues = results.map(r => parseFloat(r.value[1]));
    const nonZeroValues = allValues.filter(v => v > 0);
    if (nonZeroValues.length === 0) {
        console.log('[SENSE] All traffic values are zero.');
        return [];
    }
    const trafficSum = nonZeroValues.reduce((a, b) => a + b, 0);
    const meanTraffic = trafficSum / nonZeroValues.length;
    console.log(`[ANALYZE] Traffic mean threshold (Algorithm 3): ${meanTraffic.toFixed(4)} req/s`);

    // Algorithm 1: Strongly Coupled Pairs (traffic > mean * 0.1)
    const stronglyCoupled = [];
    const thresholdTraffic = meanTraffic * 0.1;
    for (const res of results) {
        const value = parseFloat(res.value[1]);
        if (value > thresholdTraffic) {
            // Use source_workload → destination_service_name
            const sourceWorkload = res.metric.source_workload || res.metric.source_app || 'unknown';
            const destService = res.metric.destination_service_name || res.metric.destination_app || 'unknown';

            if (sourceWorkload === 'unknown' || destService === 'unknown') continue;

            const pairKey = [sourceWorkload, destService].sort().join('_');
            if (!stronglyCoupled.some(p => p.key === pairKey)) {
                stronglyCoupled.push({
                    key: pairKey,
                    apps: [sourceWorkload, destService],
                    trafficRate: value
                });
                console.log(`[ANALYZE] Strongly coupled: ${sourceWorkload} <-> ${destService} (${value.toFixed(4)} req/s)`);
            }
        }
    }

    // EXPLICIT FALLBACK: Inject cartservice <-> redis-cart for TCP visibility
    const isCartActive = stronglyCoupled.some(p => p.apps.includes('cartservice') || p.apps.includes('carts'));
    if (isCartActive) {
        const cartPairKey = ['carts', 'carts-db'].sort().join('_');
        if (!stronglyCoupled.some(p => p.key === cartPairKey)) {
            stronglyCoupled.push({
                key: cartPairKey,
                apps: ['carts', 'carts-db'],
                trafficRate: meanTraffic
            });
            console.log(`[ANALYZE] Strongly coupled (TCP Override): carts <-> carts-db`);
        }
    }

    return stronglyCoupled;
}


// ── STEP 2: ANALYZE — Build desired node labels ───────────────────────────────
/**
 * Original labeling logic: unchanged.
 * Node running ServiceA gets label "couples-with-ServiceB" and vice versa.
 */
async function buildDesiredNodeLabels(coupledServices) {
    const desiredNodeLabels = new Map();

    for (const pair of coupledServices) {
        const [app1, app2] = pair.apps;

        const pods1Res = await k8sApi.listNamespacedPod(TARGET_NAMESPACE, undefined, undefined, undefined, undefined, `app=${app1}`);
        const labelForApp1Nodes = `${COUPLING_LABEL_PREFIX}${app2}`;
        for (const pod of pods1Res.body.items) {
            if (pod.spec.nodeName) {
                desiredNodeLabels.set(pod.spec.nodeName, [
                    ...(desiredNodeLabels.get(pod.spec.nodeName) || []),
                    labelForApp1Nodes
                ]);
            }
        }

        const pods2Res = await k8sApi.listNamespacedPod(TARGET_NAMESPACE, undefined, undefined, undefined, undefined, `app=${app2}`);
        const labelForApp2Nodes = `${COUPLING_LABEL_PREFIX}${app1}`;
        for (const pod of pods2Res.body.items) {
            if (pod.spec.nodeName) {
                desiredNodeLabels.set(pod.spec.nodeName, [
                    ...(desiredNodeLabels.get(pod.spec.nodeName) || []),
                    labelForApp2Nodes
                ]);
            }
        }
    }

    desiredNodeLabels.forEach((labels, nodeName) => {
        desiredNodeLabels.set(nodeName, [...new Set(labels)]);
    });

    console.log('[ANALYZE] Desired node label state:');
    if (desiredNodeLabels.size === 0) {
        console.log('  - (No nodes to label)');
    } else {
        desiredNodeLabels.forEach((v, k) => console.log(`  - ${k}: ${v.join(', ')}`));
    }
    return desiredNodeLabels;
}


// ── STEP 3: PUBLISH node labels ───────────────────────────────────────────────
/**
 * Original label reconciliation: unchanged.
 */
async function reconcileNodeLabels(desiredNodeLabelsMap) {
    console.log('[PUBLISH] Reconciling node labels...');
    const nodesRes = await k8sApi.listNode();
    const patchOptions = { headers: { 'Content-Type': 'application/merge-patch+json' } };

    for (const node of nodesRes.body.items) {
        const nodeName = node.metadata.name;
        const currentLabels = node.metadata.labels || {};
        const desiredLabels = desiredNodeLabelsMap.get(nodeName) || [];
        const patchMetadata = { labels: {} };
        let patchNeeded = false;

        for (const key in currentLabels) {
            if (key.startsWith(COUPLING_LABEL_PREFIX) && !desiredLabels.includes(key)) {
                patchMetadata.labels[key] = null;
                console.log(`[PUBLISH] REMOVING ${key} from ${nodeName}`);
                patchNeeded = true;
            }
        }

        for (const key of desiredLabels) {
            if (currentLabels[key] !== 'true') {
                patchMetadata.labels[key] = 'true';
                console.log(`[PUBLISH] ADDING ${key} to ${nodeName}`);
                patchNeeded = true;
            }
        }

        if (patchNeeded) {
            await k8sApi.patchNode(
                nodeName, { metadata: patchMetadata },
                undefined, undefined, undefined, undefined, undefined, patchOptions
            );
        }
    }
    console.log('[PUBLISH] Node label reconciliation complete.');
}


// ── STEP 4 (NEW): Persist CouplingMap CRD ────────────────────────────────────
/**
 * Writes the strongly-coupled pairs + auto-computed latency threshold
 * into the CouplingMap CRD for the descheduler to consume.
 *
 * This REPLACES Kinitos' manual AppGroup CRD. No YAML hand-editing needed.
 */
async function upsertCouplingMap(coupledServices, autoThresholdMs) {
    const pairs = coupledServices.map(pair => ({
        serviceA: pair.apps[0],
        serviceB: pair.apps[1],
        trafficRate: parseFloat(pair.trafficRate.toFixed(4)),
        maxLatencyMs: parseFloat(autoThresholdMs.toFixed(3))
    }));

    const body = {
        apiVersion: `${OCAS_GROUP}/${OCAS_VERSION}`,
        kind: 'CouplingMap',
        metadata: { name: COUPLING_MAP_NAME },
        spec: {
            lastUpdated: new Date().toISOString(),
            pairs
        }
    };

    try {
        await customApi.getClusterCustomObject(OCAS_GROUP, OCAS_VERSION, 'couplingmaps', COUPLING_MAP_NAME);
        await customApi.patchClusterCustomObject(
            OCAS_GROUP, OCAS_VERSION, 'couplingmaps', COUPLING_MAP_NAME, body,
            undefined, undefined, undefined,
            { headers: { 'Content-Type': 'application/merge-patch+json' } }
        );
        console.log(`[COUPLINGMAP] Updated: ${pairs.length} pairs, threshold=${autoThresholdMs.toFixed(3)}ms`);
    } catch (e) {
        if (e.statusCode === 404 || e.response?.statusCode === 404) {
            await customApi.createClusterCustomObject(OCAS_GROUP, OCAS_VERSION, 'couplingmaps', body);
            console.log(`[COUPLINGMAP] Created: ${pairs.length} pairs, threshold=${autoThresholdMs.toFixed(3)}ms`);
        } else {
            console.error('[COUPLINGMAP] Error upserting:', e.message);
        }
    }
}


// ── Main Analysis Loop ────────────────────────────────────────────────────────
async function runAnalysis() {
    console.log('-'.repeat(60));
    console.log(`[${new Date().toISOString()}] Running Analyzer...`);

    try {
        // 0. Get auto-threshold from live topology
        const autoThresholdMs = await getAutoThreshold();

        // 1. Detect coupled services from Prometheus
        const coupledServices = await getCoupledServices();

        // 2. Label nodes (original behavior preserved)
        const desiredNodeLabelsMap = await buildDesiredNodeLabels(coupledServices);
        await reconcileNodeLabels(desiredNodeLabelsMap);

        // 3. NEW: Write CouplingMap CRD for descheduler
        await upsertCouplingMap(coupledServices, autoThresholdMs);

    } catch (err) {
        console.error('Error in analysis loop:', err.message);
    }
}

// ── Start ─────────────────────────────────────────────────────────────────────
console.log('Starting OCAS Coupling Analyzer (with CouplingMap CRD support).');
runAnalysis();
setInterval(runAnalysis, ANALYSIS_INTERVAL_MS);