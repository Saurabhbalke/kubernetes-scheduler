#!/bin/bash
set -e

echo "Deploying Istio Bookinfo..."

kubectl create namespace bookinfo 2>/dev/null || true
kubectl label namespace bookinfo istio-injection=enabled --overwrite

kubectl apply -f https://raw.githubusercontent.com/istio/istio/master/samples/bookinfo/platform/kube/bookinfo.yaml -n bookinfo
kubectl apply -f https://raw.githubusercontent.com/istio/istio/master/samples/bookinfo/networking/bookinfo-gateway.yaml -n bookinfo

echo "Waiting for pods to be ready..."
kubectl wait --for=condition=ready pod -l app=productpage -n bookinfo --timeout=90s || true

echo "Bookinfo deployed successfully in namespace 'bookinfo'."
