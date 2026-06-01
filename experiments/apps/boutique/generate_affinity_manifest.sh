#!/bin/bash
# Generates boutique-pod-affinity.yaml from the original manifest
# by injecting podAffinity rules based on the known call graph.

SRC="/home/saurabh/Desktop/mtp1/test-v1/microservices-demo/release/kubernetes-manifests.yaml"
DST="/home/saurabh/Desktop/mtp1/experiments/apps/boutique/boutique-pod-affinity.yaml"

python3 - "$SRC" "$DST" << 'PYEOF'
import sys, yaml

src, dst = sys.argv[1], sys.argv[2]

# Boutique dependency graph — top 2-3 highest-traffic partners per service
AFFINITY_MAP = {
    "frontend":              ["productcatalogservice", "currencyservice", "cartservice"],
    "checkoutservice":       ["cartservice", "productcatalogservice", "paymentservice"],
    "cartservice":           ["redis-cart", "frontend"],
    "redis-cart":            ["cartservice"],
    "productcatalogservice": ["frontend", "checkoutservice"],
    "currencyservice":       ["frontend", "checkoutservice"],
    "shippingservice":       ["frontend", "checkoutservice"],
    "paymentservice":        ["checkoutservice"],
    "emailservice":          ["checkoutservice"],
    "recommendationservice": ["productcatalogservice"],
    "adservice":             ["frontend"],
}

with open(src) as f:
    docs = list(yaml.safe_load_all(f))

for doc in docs:
    if not doc or doc.get("kind") != "Deployment":
        continue
    app = doc["metadata"]["name"]
    partners = AFFINITY_MAP.get(app)
    if not partners:
        continue

    prefs = []
    for partner in partners:
        prefs.append({
            "weight": 100,
            "podAffinityTerm": {
                "labelSelector": {
                    "matchExpressions": [{
                        "key": "app",
                        "operator": "In",
                        "values": [partner]
                    }]
                },
                "topologyKey": "kubernetes.io/hostname"
            }
        })

    spec = doc["spec"]["template"]["spec"]
    spec["affinity"] = {
        "podAffinity": {
            "preferredDuringSchedulingIgnoredDuringExecution": prefs
        }
    }

with open(dst, "w") as f:
    yaml.dump_all(docs, f, default_flow_style=False, sort_keys=False)

print(f"Generated {dst} with podAffinity for {len(AFFINITY_MAP)} deployments")
PYEOF
