#!/bin/bash
# Generates sockshop-pod-affinity.yaml from sockshop.yaml
# by injecting podAffinity rules based on the SockShop call graph.

SRC="/home/saurabh/Desktop/mtp1/experiments/apps/sockshop/sockshop.yaml"
DST="/home/saurabh/Desktop/mtp1/experiments/apps/sockshop/sockshop-pod-affinity.yaml"

python3 - "$SRC" "$DST" << 'PYEOF'
import sys, yaml

src, dst = sys.argv[1], sys.argv[2]

# SockShop dependency graph — label key is 'name' (not 'app') for SockShop
# front-end calls: catalogue, carts, orders, user, payment
# orders calls: carts, payment, shipping, rabbitmq
# carts calls: carts-db
# catalogue calls: catalogue-db
# orders calls: orders-db
# user calls: user-db, session-db
# shipping calls: rabbitmq
AFFINITY_MAP = {
    "front-end":    ["catalogue", "carts", "orders", "user"],
    "orders":       ["carts", "payment", "shipping", "rabbitmq"],
    "carts":        ["carts-db", "front-end"],
    "carts-db":     ["carts"],
    "catalogue":    ["catalogue-db", "front-end"],
    "catalogue-db": ["catalogue"],
    "payment":      ["orders"],
    "shipping":     ["rabbitmq", "orders"],
    "user":         ["user-db", "session-db"],
    "user-db":      ["user"],
    "session-db":   ["user"],
    "queue-master": ["rabbitmq"],
    "rabbitmq":     ["shipping", "queue-master"],
}

with open(src) as f:
    docs = list(yaml.safe_load_all(f))

patched = 0
for doc in docs:
    if not doc or doc.get("kind") != "Deployment":
        continue
    # SockShop uses 'name' label, not 'app'
    svc_name = doc["metadata"].get("name")
    partners = AFFINITY_MAP.get(svc_name)
    if not partners:
        continue

    prefs = []
    for partner in partners:
        prefs.append({
            "weight": 100,
            "podAffinityTerm": {
                "labelSelector": {
                    "matchExpressions": [{
                        "key": "name",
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
    patched += 1

with open(dst, "w") as f:
    yaml.dump_all(docs, f, default_flow_style=False, sort_keys=False)

print(f"Generated {dst} with podAffinity for {patched} deployments")
PYEOF
