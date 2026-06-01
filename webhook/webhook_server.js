const https = require('https');
const fs = require('fs');
const url = require('url');
const k8s = require('@kubernetes/client-node');

// ── Configuration ─────────────────────────────────────────────────────────────
const options = {
  key: fs.readFileSync('/etc/webhook/certs/tls.key'),
  cert: fs.readFileSync('/etc/webhook/certs/tls.crt')
};
const PORT = 8443;
const CUSTOM_SCHEDULER_NAME = 'my-custom-scheduler';
const TARGET_NAMESPACE = 'application';
const COUPLING_LABEL_PREFIX = 'custom-scheduler.io/couples-with-';
const OCAS_GROUP = 'ocas.io';
const OCAS_VERSION = 'v1alpha1';

// ── Kubernetes client (to read CRDs) ─────────────────────────────────────────
const kc = new k8s.KubeConfig();
kc.loadFromCluster();
const coreV1 = kc.makeApiClient(k8s.CoreV1Api);
const customApi = kc.makeApiClient(k8s.CustomObjectsApi);

// ── In-memory CRD cache (refreshed every 90s to avoid API latency in hot path) ──
let topologyCache = null;  // { nodeLatencyMs, meanLatencyMs, stdLatencyMs, nodes }
let couplingCache = null;  // [ { serviceA, serviceB, maxLatencyMs } ]
let cacheRefreshedAt = 0;
const CACHE_TTL_MS = 90_000; // 90 seconds

async function refreshCacheIfNeeded() {
  if (Date.now() - cacheRefreshedAt < CACHE_TTL_MS) return;
  for (let attempt = 1; attempt <= 3; attempt++) {
    try {
      const [topoRes, couplingRes] = await Promise.all([
        customApi.getClusterCustomObject(OCAS_GROUP, OCAS_VERSION, 'networktopologies', 'cluster-topology'),
        customApi.getClusterCustomObject(OCAS_GROUP, OCAS_VERSION, 'couplingmaps', 'live-coupling-map')
      ]);
      topologyCache = topoRes.body.spec;
      couplingCache = couplingRes.body.spec?.pairs || [];
      cacheRefreshedAt = Date.now();
      console.log(`[WEBHOOK] CRD cache refreshed (attempt ${attempt}/3). Topology nodes: ${topologyCache?.nodes?.length}, Coupling pairs: ${couplingCache.length}`);
      return; // success — exit retry loop
    } catch (e) {
      console.warn(`[WEBHOOK] CRD cache refresh attempt ${attempt}/3 failed: ${e.message}`);
      if (attempt < 3) {
        const backoffMs = 2000 * attempt;
        console.log(`[WEBHOOK] Retrying in ${backoffMs}ms...`);
        await new Promise(r => setTimeout(r, backoffMs));
      }
    }
  }
  // All 3 attempts failed — log clearly so we can diagnose from logs
  console.error('[WEBHOOK] All 3 CRD cache refresh attempts failed. Will use fallback strategy for this pod.');
}

// ── Startup CRD Warm-Up ──────────────────────────────────────────────────────
/**
 * Proactively polls CRDs on startup so the cache is warm BEFORE any pod
 * admission requests arrive. This fixes the cold-start problem where all pods
 * fell back to COUPLING-LABEL-ONLY because CRDs weren't populated yet.
 *
 * Polls every 10s for up to 5 minutes. Once both CRDs are available, the
 * cache is populated and subsequent refreshCacheIfNeeded() calls hit the TTL.
 */
async function warmupCache() {
  const MAX_WARMUP_MS = 5 * 60 * 1000; // 5 minutes
  const POLL_INTERVAL_MS = 10_000;      // 10 seconds
  const startTime = Date.now();

  console.log('[WEBHOOK] Starting CRD cache warm-up (polling every 10s, max 5min)...');

  while (Date.now() - startTime < MAX_WARMUP_MS) {
    try {
      const [topoRes, couplingRes] = await Promise.all([
        customApi.getClusterCustomObject(OCAS_GROUP, OCAS_VERSION, 'networktopologies', 'cluster-topology'),
        customApi.getClusterCustomObject(OCAS_GROUP, OCAS_VERSION, 'couplingmaps', 'live-coupling-map')
      ]);
      topologyCache = topoRes.body.spec;
      couplingCache = couplingRes.body.spec?.pairs || [];
      cacheRefreshedAt = Date.now();

      const elapsed = ((Date.now() - startTime) / 1000).toFixed(1);
      console.log(`[WEBHOOK] ✅ CRD cache warm-up complete in ${elapsed}s. ` +
        `Topology nodes: ${topologyCache?.nodes?.length}, Coupling pairs: ${couplingCache.length}`);
      return; // success
    } catch (e) {
      const elapsed = ((Date.now() - startTime) / 1000).toFixed(0);
      console.log(`[WEBHOOK] CRD warm-up poll (${elapsed}s): not ready yet — ${e.message}`);
    }
    await new Promise(r => setTimeout(r, POLL_INTERVAL_MS));
  }

  console.warn('[WEBHOOK] ⚠️ CRD warm-up timed out after 5min. Will use fallback strategies until CRDs appear.');
}


// ── Core Helpers ──────────────────────────────────────────────────────────────

/**
 * For a pod with `appLabel`, find which partner services it is coupled with,
 * and where ALL their replicas are currently running.
 * Returns: [ { partnerApp, partnerNode } ]  — one entry PER replica.
 *
 * With HPA, a partner service may have multiple replicas across different
 * nodes. We return ALL of them so buildTopologyRankedAffinity computes
 * the total latency cost to every replica, not just the first one found.
 */
async function getCoupledPartners(appLabel) {
  if (!couplingCache || couplingCache.length === 0) return [];
  const partners = [];

  for (const pair of couplingCache) {
    let partnerApp = null;
    if (pair.serviceA === appLabel) partnerApp = pair.serviceB;
    else if (pair.serviceB === appLabel) partnerApp = pair.serviceA;
    if (!partnerApp) continue;

    try {
      const res = await coreV1.listNamespacedPod(
        TARGET_NAMESPACE,
        undefined, undefined, undefined, undefined, `app=${partnerApp}`
      );
      // Collect ALL running replicas, not just the first one
      const runningPods = res.body.items.filter(
        p => p.status.phase === 'Running' && p.spec.nodeName
      );
      for (const pod of runningPods) {
        partners.push({ partnerApp, partnerNode: pod.spec.nodeName });
      }
      if (runningPods.length > 1) {
        console.log(`[WEBHOOK] Partner ${partnerApp}: ${runningPods.length} replicas across nodes`);
      }
    } catch (e) {
      console.warn(`[WEBHOOK] Could not get pods for partner ${partnerApp}:`, e.message);
    }
  }
  return partners;
}

/**
 * Build topology-ranked node affinity preferences.
 *
 * For each cluster node, computes total latency to all coupled partner nodes.
 * Assigns affinity weights inversely proportional to total latency:
 *   - lowest latency node → weight 100
 *   - highest latency node → weight 10
 *
 * This gives the scheduler a GRADED preference list instead of a binary
 * "has label / doesn't have label" split — directly solving cold-start.
 */
function buildTopologyRankedAffinity(coupledPartners) {
  if (!topologyCache || !topologyCache.nodeLatencyMs) return null;
  if (coupledPartners.length === 0) return null;

  const latencyMatrix = topologyCache.nodeLatencyMs;
  const allNodes = Object.keys(latencyMatrix);

  // Compute total cost (sum of latencies to all partner nodes) per candidate node
  const nodeCosts = allNodes.map(candidateNode => {
    let totalLatency = 0;
    for (const { partnerNode } of coupledPartners) {
      if (candidateNode === partnerNode) {
        totalLatency += 0; // co-location, best possible
      } else {
        totalLatency += latencyMatrix[candidateNode]?.[partnerNode] ?? 9999;
      }
    }
    return { node: candidateNode, cost: totalLatency };
  });

  // Sort ascending by cost (lowest = best)
  nodeCosts.sort((a, b) => a.cost - b.cost);

  const minCost = nodeCosts[0].cost;
  const maxCost = nodeCosts[nodeCosts.length - 1].cost;
  const costRange = maxCost - minCost || 1; // avoid division by zero

  // Map cost → weight (100 for best, 10 for worst)
  const preferences = nodeCosts.map(({ node, cost }) => {
    const weight = Math.round(100 - ((cost - minCost) / costRange) * 90); // 10..100
    return {
      weight,
      preference: {
        matchExpressions: [{
          key: 'kubernetes.io/hostname',
          operator: 'In',
          values: [node]
        }]
      }
    };
  });

  console.log('[WEBHOOK] Topology-ranked node preferences:');
  nodeCosts.forEach(({ node, cost }, i) => {
    console.log(`  [${preferences[i].weight}] ${node}: totalLatency=${cost.toFixed(3)}ms`);
  });

  return preferences;
}


// ── Patch Builder ─────────────────────────────────────────────────────────────

/**
 * Build the JSONPatch array for a pod.
 * Strategy (in order of preference):
 *
 *  1. TOPOLOGY + COUPLING (warm state): uses topology-ranked affinity
 *     weighted by actual latency to coupled partner nodes.
 *     Also keeps the coupling label preference for the scheduler score plugin.
 *
 *  2. COUPLING ONLY (labels ready, no topology yet): original behavior —
 *     prefer nodes with "couples-with-<app>" label.
 *
 *  3. TOPOLOGY ONLY (cold start, no coupling labels yet): uses topology
 *     ranking to place near other pods in the same namespace, acting as
 *     a "warm-up" placement strategy.
 *
 *  4. FALLBACK: just assign the custom scheduler (existing behavior).
 */
async function buildPatch(pod) {
  const podApp = pod.metadata?.labels?.app;
  const patchOps = [
    { op: 'add', path: '/spec/schedulerName', value: CUSTOM_SCHEDULER_NAME }
  ];

  await refreshCacheIfNeeded();

  // ── Strategy 1 & 3: Topology is available ────────────────────────────────
  if (topologyCache && topologyCache.nodeLatencyMs) {

    const coupledPartners = podApp ? await getCoupledPartners(podApp) : [];
    const topoPreferences = buildTopologyRankedAffinity(coupledPartners);

    if (topoPreferences) {
      // ── Strategy 1: Full topology + coupling ──────────────────────────────
      // Combine: topology-ranked preferences (primary) + coupling label (secondary)
      const nodeMatchKey = `${COUPLING_LABEL_PREFIX}${podApp}`;
      const allPreferences = [
        ...topoPreferences,
        // Coupling label preference is kept as extra signal (lower weight)
        {
          weight: 5,
          preference: {
            matchExpressions: [{
              key: nodeMatchKey,
              operator: 'Exists'
            }]
          }
        }
      ];

      patchOps.push({
        op: 'add', path: '/spec/affinity',
        value: {
          nodeAffinity: {
            preferredDuringSchedulingIgnoredDuringExecution: allPreferences
          }
        }
      });
      console.log(`[WEBHOOK] Strategy: TOPOLOGY+COUPLING for pod ${pod.metadata.name || pod.metadata.generateName || 'unknown'} (${coupledPartners.length} partners)`);

    } else {
      // ── Strategy 3: Cold-start topology-only ranking ──────────────────────
      // No coupling data yet. Rank nodes by their average latency to all other
      // nodes (prefer "central" / well-connected nodes).
      const latencyMatrix = topologyCache.nodeLatencyMs;
      const allNodes = Object.keys(latencyMatrix);

      const centralityScores = allNodes.map(node => {
        const rows = Object.values(latencyMatrix[node] || {}).filter(v => v < 9000);
        const avg = rows.length ? rows.reduce((a, b) => a + b, 0) / rows.length : 9999;
        return { node, avg };
      }).sort((a, b) => a.avg - b.avg);

      const minAvg = centralityScores[0]?.avg || 0;
      const maxAvg = centralityScores[centralityScores.length - 1]?.avg || 1;
      const range = maxAvg - minAvg || 1;

      const coldPreferences = centralityScores.map(({ node, avg }) => ({
        weight: Math.round(100 - ((avg - minAvg) / range) * 60), // 40..100
        preference: {
          matchExpressions: [{
            key: 'kubernetes.io/hostname',
            operator: 'In',
            values: [node]
          }]
        }
      }));

      patchOps.push({
        op: 'add', path: '/spec/affinity',
        value: {
          nodeAffinity: {
            preferredDuringSchedulingIgnoredDuringExecution: coldPreferences
          }
        }
      });
      console.log(`[WEBHOOK] Strategy: TOPOLOGY-ONLY (cold-start) for pod ${pod.metadata.name || pod.metadata.generateName || 'unknown'}`);
    }

  } else if (podApp) {
    // ── Strategy 2: Coupling label only (original behavior) ──────────────────
    const nodeMatchKey = `${COUPLING_LABEL_PREFIX}${podApp}`;
    patchOps.push({
      op: 'add', path: '/spec/affinity',
      value: {
        nodeAffinity: {
          preferredDuringSchedulingIgnoredDuringExecution: [{
            weight: 100,
            preference: {
              matchExpressions: [{
                key: nodeMatchKey,
                operator: 'Exists'
              }]
            }
          }]
        }
      }
    });
    console.log(`[WEBHOOK] Strategy: COUPLING-LABEL-ONLY for pod ${pod.metadata.name || pod.metadata.generateName || 'unknown'}`);

  } else {
    // ── Strategy 4: Fallback ──────────────────────────────────────────────────
    console.log(`[WEBHOOK] Strategy: SCHEDULER-ONLY (no app label) for pod ${pod.metadata.name || pod.metadata.generateName || 'unknown'}`);
  }

  return patchOps;
}


// ── HTTP Helpers ─────────────────────────────────────────────────────────────

function respondWithPatch(res, uid, patchBase64) {
  sendResponse(res, { uid, allowed: true, patch: patchBase64, patchType: 'JSONPatch' });
}

function allowRequest(res, uid) {
  sendResponse(res, { uid, allowed: true });
}

function sendResponse(res, admissionResponse) {
  const body = JSON.stringify({
    apiVersion: 'admission.k8s.io/v1',
    kind: 'AdmissionReview',
    response: admissionResponse
  });
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(body);
}


// ── Request Handler ───────────────────────────────────────────────────────────

async function handleMutate(req, res) {
  const chunks = [];
  req.on('data', c => chunks.push(c));
  req.on('end', async () => {
    try {
      const body = Buffer.concat(chunks).toString();
      if (!body) return res.writeHead(400) && res.end('Empty body');

      const admissionReview = JSON.parse(body);
      const request = admissionReview.request;
      const pod = request.object;
      const podName = pod.metadata.name || pod.metadata.generateName;

      console.log(`[WEBHOOK] /mutate — Pod: ${podName}, NS: ${pod.metadata.namespace}`);

      if (
        pod.metadata.namespace === TARGET_NAMESPACE &&
        pod.metadata.labels
      ) {
        const patchOps = await buildPatch(pod);
        const patchBase64 = Buffer.from(JSON.stringify(patchOps)).toString('base64');
        respondWithPatch(res, request.uid, patchBase64);
      } else {
        allowRequest(res, request.uid);
      }
    } catch (e) {
      console.error('[WEBHOOK] Error:', e.message);
      res.writeHead(500);
      res.end('Internal server error: ' + e.message);
    }
  });
}


// ── Server ────────────────────────────────────────────────────────────────────

const server = https.createServer(options, (req, res) => {
  const parsed = url.parse(req.url);
  if (req.method === 'POST' && parsed.pathname === '/mutate') {
    handleMutate(req, res);
  } else {
    res.writeHead(404);
    res.end('Not Found');
  }
});

server.listen(PORT, () => {
  console.log(`[WEBHOOK] Server listening on :${PORT}`);
  console.log(`[WEBHOOK] Target namespace: ${TARGET_NAMESPACE}`);
  console.log(`[WEBHOOK] CRD cache TTL: ${CACHE_TTL_MS}ms`);

  // Start background CRD warm-up immediately — fixes cold-start issue
  warmupCache().catch(err => console.error('[WEBHOOK] Warm-up error:', err));
});

server.on('error', err => console.error('[WEBHOOK] Server error:', err));