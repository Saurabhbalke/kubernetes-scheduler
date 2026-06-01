#!/bin/bash
# Generates bookinfo-pod-affinity.yaml by injecting podAffinity rules
# based on the Bookinfo call graph.
# Downloads the base manifest from Istio (same source as deploy.sh).

DST="/home/saurabh/Desktop/mtp1/experiments/apps/bookinfo/bookinfo-pod-affinity.yaml"
BOOKINFO_URL="https://raw.githubusercontent.com/istio/istio/master/samples/bookinfo/platform/kube/bookinfo.yaml"

echo "Downloading Bookinfo base manifest..."
curl -sL "$BOOKINFO_URL" -o /tmp/bookinfo-base.yaml

python3 - /tmp/bookinfo-base.yaml "$DST" << 'PYEOF'
import sys, yaml

src, dst = sys.argv[1], sys.argv[2]

# Bookinfo dependency graph:
# productpage -> details, reviews
# reviews -> ratings
AFFINITY_MAP = {
    "productpage-v1": ["details-v1", "reviews-v1", "reviews-v2", "reviews-v3"],
    "details-v1":     ["productpage-v1"],
    "reviews-v1":     ["productpage-v1"],
    "reviews-v2":     ["ratings-v1", "productpage-v1"],
    "reviews-v3":     ["ratings-v1", "productpage-v1"],
    "ratings-v1":     ["reviews-v2", "reviews-v3"],
}

# Bookinfo also uses 'app' + 'version' labels; pod names match deployment names
APP_MAP = {
    "productpage-v1": ("productpage", None),
    "details-v1":     ("details",     None),
    "reviews-v1":     ("reviews",     "v1"),
    "reviews-v2":     ("reviews",     "v2"),
    "reviews-v3":     ("reviews",     "v3"),
    "ratings-v1":     ("ratings",     None),
}

with open(src) as f:
    docs = list(yaml.safe_load_all(f))

patched = 0
for doc in docs:
    if not doc or doc.get("kind") != "Deployment":
        continue
    dep_name = doc["metadata"].get("name", "")
    partners = AFFINITY_MAP.get(dep_name)
    if not partners:
        continue

    prefs = []
    for partner in partners:
        app_label, version = APP_MAP.get(partner, (partner, None))
        match_expr = [{"key": "app", "operator": "In", "values": [app_label]}]
        if version:
            match_expr.append({"key": "version", "operator": "In", "values": [version]})
        prefs.append({
            "weight": 100,
            "podAffinityTerm": {
                "labelSelector": {"matchExpressions": match_expr},
                "topologyKey": "kubernetes.io/hostname"
            }
        })

    spec = doc["spec"]["template"]["spec"]
    spec["affinity"] = {
        "podAffinity": {
            "preferredDuringSchedulingIgnoredDuringExecution": prefs
        }
    }
    patched += 1

with open(dst, "w") as f:
    yaml.dump_all(docs, f, default_flow_style=False, sort_keys=False)

print(f"Generated {dst} with podAffinity for {patched} deployments")
PYEOF
