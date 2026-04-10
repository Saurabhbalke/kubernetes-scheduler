#!/bin/bash

# ==============================================================================
# OCAS GKE Cleanup Script
# ==============================================================================

PROJECT_ID="k8s-scheduling"
REGION="us-central1"
CLUSTER_NAME="ocas-prototype"
WEBHOOK_DIR="/home/saurabh/Desktop/mtp1/webhook"

echo "🗑️ Deleting Cluster: $CLUSTER_NAME..."
gcloud container clusters delete $CLUSTER_NAME \
  --project=$PROJECT_ID \
  --region=$REGION \
  --quiet

echo "🧹 Cleaning up certificate files (not openssl.cnf)..."
cd $WEBHOOK_DIR
rm -f ca.key ca.crt ca.srl tls.key tls.csr tls.crt

echo "✅ Cleanup Complete!"
