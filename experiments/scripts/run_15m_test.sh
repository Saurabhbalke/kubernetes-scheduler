#!/bin/bash
FRONTEND_IP="http://34.57.99.212"

mkdir -p results

echo "Starting 15m test on CURRENT SCHEDULER (OCAS)..."
locust -f locust/locustfile.py --headless -u 100 -r 10 -H $FRONTEND_IP -t 15m --csv=results/15m_ocas

echo "Switching to Default Scheduler (Disabling webhook)..."
kubectl delete -f ../webhook/webhook_resources.yaml --ignore-not-found
kubectl rollout restart deployment -n application
kubectl rollout status deployment frontend -n application --timeout=300s

echo "Starting 15m test on DEFAULT SCHEDULER..."
locust -f locust/locustfile.py --headless -u 100 -r 10 -H $FRONTEND_IP -t 15m --csv=results/15m_default

echo "Restoring OCAS Webhook..."
kubectl apply -f ../webhook/webhook_resources.yaml

echo "All 15m tests completed successfully!"
