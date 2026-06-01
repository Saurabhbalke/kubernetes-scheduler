#!/bin/bash

# ==============================================================================
# OCAS GKE Setup Script
# Project: k8s-scheduling
# ==============================================================================

set -e

# --- Configuration ---
PROJECT_ID="k8s-scheduling"
REGION="us-central1"
CLUSTER_NAME="ocas-prototype"
MACHINE_TYPE="e2-standard-4"
# For regional clusters, GKE spins up (NUM_NODES * 3 zones).
# NUM_NODES=2 → 2×3 = 6 total nodes (1 infra + 2 aws + 3 gcp).
NUM_NODES=2
TARGET_NAMESPACE="application"
WEBHOOK_DIR="/home/saurabh/Desktop/mtp1/webhook"
SCRIPTS_DIR="/home/saurabh/Desktop/mtp1/scripts"
ISTIO_VERSION="1.29.0"
ISTIO_BIN="/home/saurabh/istio-${ISTIO_VERSION}/bin"

# Add Istio to PATH for this script session
export PATH="$ISTIO_BIN:$PATH"

echo "🚀 Starting OCAS Environment Setup for Project: $PROJECT_ID"

# 1. Create GKE Cluster
echo "📦 Creating GKE Cluster ($NUM_NODES nodes, $MACHINE_TYPE)..."
# Modified Section in setup_cluster.sh
gcloud container clusters create $CLUSTER_NAME \
  --project=$PROJECT_ID \
  --region=$REGION \
  --machine-type=$MACHINE_TYPE \
  --num-nodes=$NUM_NODES \
  --disk-type=pd-standard \
  --disk-size=30 \
  --release-channel=regular


gcloud container clusters get-credentials $CLUSTER_NAME --region=$REGION --project=$PROJECT_ID

# Fixed Section in setup_cluster.sh
echo "🔑 Granting cluster-admin permissions..."
kubectl create clusterrolebinding cluster-admin-binding \
  --clusterrole=cluster-admin \
  --user=$(gcloud config get-value core/account) \
  --dry-run=client -o yaml | kubectl apply -f -

# 3. Setup Namespaces
echo "📁 Creating application namespace..."
kubectl create namespace $TARGET_NAMESPACE --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace $TARGET_NAMESPACE istio-injection=enabled --overwrite

# 4. Isolate Infrastructure Node
echo "🏗️ Setting up Infrastructure Isolation..."
# Get the first node name
INFRA_NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
kubectl label node $INFRA_NODE role=infra --overwrite
kubectl taint nodes $INFRA_NODE role=infra:NoSchedule --overwrite

echo "✅ Node $INFRA_NODE is now the dedicated Infra node."

# 5. Setup Worker Regions (Simulated 2 vs 3 Split)
echo "🌍 Labeling Worker regions (2 AWS nodes vs 3 GCP nodes)..."
ALL_NODES=($(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'))
NODE_COUNT=${#ALL_NODES[@]}
if [ "$NODE_COUNT" -lt 6 ]; then
  echo "❌ ERROR: Expected 6 nodes (1 infra + 2 aws + 3 gcp) but found $NODE_COUNT."
  echo "   GKE regional cluster with NUM_NODES=2 should produce 6. Check cluster creation."
  exit 1
fi
# node[0] = infra (labeled above)
kubectl label node ${ALL_NODES[1]} sim-region=aws-us-east role=worker --overwrite
kubectl label node ${ALL_NODES[2]} sim-region=aws-us-east role=worker --overwrite
kubectl label node ${ALL_NODES[3]} sim-region=gcp-eu-west role=worker --overwrite
kubectl label node ${ALL_NODES[4]} sim-region=gcp-eu-west role=worker --overwrite
kubectl label node ${ALL_NODES[5]} sim-region=gcp-eu-west role=worker --overwrite

echo "✅ Node labeling complete ($NODE_COUNT total: 1 Infra, 2 AWS Workers, 3 GCP Workers)."

# 6. Install Istio (Demo Profile)
echo "🌊 Installing Istio (Demo Profile)..."
istioctl install --set profile=demo -y

# 6.1 Install Monitoring Addons (Prometheus, Grafana, Kiali)
echo "📈 Deploying Monitoring Addons..."
ISTIO_SAMPLES="/home/saurabh/istio-${ISTIO_VERSION}/samples/addons"
kubectl apply -f "$ISTIO_SAMPLES/prometheus.yaml"
kubectl apply -f "$ISTIO_SAMPLES/grafana.yaml"
kubectl apply -f "$ISTIO_SAMPLES/kiali.yaml"

# 6.2 Pin ALL System Components (Istio + Monitoring) to Infra Node
echo "📊 Pinning System Components to Infra Node..."
PATCH_JSON='{"spec":{"template":{"spec":{"nodeSelector":{"role":"infra"},"tolerations":[{"key":"role","operator":"Equal","value":"infra","effect":"NoSchedule"}]}}}}'

# Wait for deployments to exist before patching
echo "⏳ Waiting 20s for deployments to appear..."
sleep 20
for deploy in istiod istio-ingressgateway prometheus grafana kiali; do
  if kubectl get deployment $deploy -n istio-system >/dev/null 2>&1; then
    echo "  Patching $deploy..."
    kubectl patch deployment $deploy -n istio-system --patch "$PATCH_JSON"
  else
    echo "  ⚠️  Deployment $deploy not found in istio-system, skipping patch."
  fi
done


# 6.3 Install Chaos Mesh.
# Note: charts.chaos-mesh.org is blocked on some networks, downloading directly from GitHub source.
# Always download to SCRIPTS_DIR so CWD changes don't break relative paths.
echo "⬇️ Downloading Chaos Mesh helm chart from GitHub..."
curl -sL https://github.com/chaos-mesh/chaos-mesh/archive/refs/tags/v2.6.2.zip -o "$SCRIPTS_DIR/chaos-mesh-2.6.2.zip"
unzip -q -o "$SCRIPTS_DIR/chaos-mesh-2.6.2.zip" -d "$SCRIPTS_DIR"

# Install Chaos Mesh into its own namespace via local chart (absolute path)
helm install chaos-mesh "$SCRIPTS_DIR/chaos-mesh-2.6.2/helm/chaos-mesh" -n chaos-mesh --create-namespace \
  --set chaosDaemon.runtime=containerd \
  --set chaosDaemon.socketPath=/run/containerd/containerd.sock \
  --set chaosDaemon.privileged=true

# Wait for Chaos Mesh pods to be ready (latency rules applied AFTER app deployment)
echo "⏳ Waiting for Chaos Mesh pods to be ready..."
kubectl wait --for=condition=ready pod -l app.kubernetes.io/instance=chaos-mesh -n chaos-mesh --timeout=120s
echo "✅ Chaos Mesh installed. Latency rules will be applied after app pods are labeled."


# 7. Generate Webhook Certificates
echo "🔐 Generating Webhook Certificates..."
cd $WEBHOOK_DIR

# Step 2: Generate CA
openssl genrsa -out ca.key 2048
openssl req -new -x509 -key ca.key -out ca.crt -days 365 -subj "/CN=My Webhook CA"

# Step 3: Generate Server Key & Cert
openssl genrsa -out tls.key 2048
openssl req -new -key tls.key -out tls.csr -config openssl.cnf
openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out tls.crt -days 365 -extensions v3_req -extfile openssl.cnf

# Step 4: Create Secret
kubectl delete secret pod-logger-webhook-tls --ignore-not-found
kubectl create secret tls pod-logger-webhook-tls --cert=tls.crt --key=tls.key

# Step 7 & 8: Prepare webhook_resources.yaml
echo "📝 Patching webhook_resources.yaml with new caBundle..."
CA_BUNDLE=$(cat ca.crt | base64 -w 0)

# Use sed to replace the caBundle line. 
# We look for the 'caBundle:' line and replace the whole line.
sed -i "s/caBundle: \".*\"/caBundle: \"$CA_BUNDLE\"/" webhook_resources.yaml

# 8. Deploy OCAS Components
echo "🚀 Deploying OCAS Components..."
cd /home/saurabh/Desktop/mtp1

# CRDs
kubectl apply -f crds/ocas-crds.yaml

# Topology Updater Script ConfigMap
echo "📜 Creating Topology Updater script ConfigMap..."
kubectl create configmap topology-updater-script --from-file=topology/topology_updater.py -n default --dry-run=client -o yaml | kubectl apply -f -

# Webhook
kubectl apply -f webhook/webhook_resources.yaml

# Analyzer
kubectl apply -f analyzer/analyzer-rbac.yaml
kubectl apply -f analyzer/analyzer-deployment.yaml

# Scheduler
kubectl apply -f scheduler/1-scheduler-rbac.yaml
kubectl apply -f scheduler/2-scheduler-config.yaml
kubectl apply -f scheduler/3-scheduler-deployment.yaml

# Descheduler
kubectl apply -f descheduler/descheduler-deployment.yaml

# Topology Updater (RBAC included in deployment file)
kubectl apply -f topology/topology-updater-deployment.yaml

# 9. Deploy Google Online Boutique
echo "🛒 Deploying Google Online Boutique (Namespace: $TARGET_NAMESPACE)..."
kubectl apply -f test-v1/microservices-demo/release/kubernetes-manifests.yaml -n $TARGET_NAMESPACE

# 9.1 Wait for all application pods to be Running
echo "⏳ Waiting for all application pods to be Running..."
kubectl wait --for=condition=ready pod --all -n $TARGET_NAMESPACE --timeout=300s 2>/dev/null || true
sleep 10  # Extra settle time for late-starting pods

# 9.2 Label every pod in 'application' namespace with its node's sim-region
# This is CRITICAL: Chaos Mesh v2.6.2's nodeSelectors doesn't work for pod
# selection. We must use labelSelectors instead, so each pod needs the
# sim-region label matching its hosting node.
echo "🏷️  Labeling application pods with sim-region from their nodes..."
label_pods_with_region() {
  local ns="$1"
  # Get all pod names and their node names
  kubectl get pods -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.nodeName}{"\n"}{end}' | while IFS=$'\t' read -r pod node; do
    if [ -z "$pod" ] || [ -z "$node" ]; then continue; fi
    # Get the sim-region label from the node
    region=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.sim-region}' 2>/dev/null)
    if [ -n "$region" ]; then
      kubectl label pod "$pod" -n "$ns" sim-region="$region" --overwrite 2>/dev/null
      echo "  ✅ Pod $pod → sim-region=$region (node: $node)"
    else
      echo "  ⚠️  Pod $pod on node $node has no sim-region label, skipping."
    fi
  done
}
label_pods_with_region "$TARGET_NAMESPACE"
echo "✅ Pod labeling complete."

# 9.3 Apply Chaos Mesh latency injection rules (AFTER pods are labeled)
echo "🔥 Applying Chaos Mesh latency injection rules..."
kubectl apply -f /home/saurabh/Desktop/mtp1/experiments/chaos-mesh-latency.yaml

# 9.4 Verify Chaos Mesh selected targets
echo "⏳ Waiting 15s for Chaos Mesh to process rules..."
sleep 15
AWS_SELECTED=$(kubectl get networkchaos aws-to-gcp -n $TARGET_NAMESPACE -o jsonpath='{.status.conditions[?(@.type=="Selected")].status}' 2>/dev/null)
GCP_SELECTED=$(kubectl get networkchaos gcp-to-aws -n $TARGET_NAMESPACE -o jsonpath='{.status.conditions[?(@.type=="Selected")].status}' 2>/dev/null)
if [ "$AWS_SELECTED" == "True" ] && [ "$GCP_SELECTED" == "True" ]; then
  echo "🎉 Chaos Mesh latency injection is ACTIVE (100ms each direction = 200ms RTT)"
else
  echo "⚠️  WARNING: Chaos Mesh pod selection may have failed."
  echo "   aws-to-gcp Selected: $AWS_SELECTED"
  echo "   gcp-to-aws Selected: $GCP_SELECTED"
  echo "   Retrying pod labeling..."
  sleep 10
  label_pods_with_region "$TARGET_NAMESPACE"
  kubectl delete networkchaos aws-to-gcp gcp-to-aws -n $TARGET_NAMESPACE --ignore-not-found
  sleep 5
  kubectl apply -f /home/saurabh/Desktop/mtp1/experiments/chaos-mesh-latency.yaml
  sleep 15
  echo "   Retry complete. Check 'kubectl get networkchaos -n application' to verify."
fi

# 10. Verification Loop
echo "⏳ Waiting for OCAS components to be ready..."
kubectl wait --for=condition=available --timeout=300s deployment/pod-logger-webhook
kubectl wait --for=condition=available --timeout=300s deployment/coupling-analyzer
kubectl wait --for=condition=available --timeout=300s deployment/ocas-descheduler

echo "🧪 Running Final Mutation Test..."
kubectl delete pod test-pod -n $TARGET_NAMESPACE --now --ignore-not-found
kubectl run test-pod --image=nginx -n $TARGET_NAMESPACE

echo "🔭 Verifying scheduler assignment..."
sleep 5
SCHEDULER=$(kubectl get pod test-pod -n $TARGET_NAMESPACE -o jsonpath='{.spec.schedulerName}')

if [ "$SCHEDULER" == "my-custom-scheduler" ]; then
    echo "🎉 SUCCESS: Webhook mutated test-pod correctly!"
else
    echo "❌ FAILURE: test-pod scheduler is '$SCHEDULER', expected 'my-custom-scheduler'"
    exit 1
fi

echo ""
echo "✅ OCAS Setup Complete!"
echo "   Cluster:      $CLUSTER_NAME ($REGION)"
echo "   Total nodes:  6 (1 Infra + 2 aws-us-east + 3 gcp-eu-west)"
echo "   Istio:        ${ISTIO_VERSION}"
echo "   App:          Google Online Boutique → namespace '$TARGET_NAMESPACE'"
echo "   Chaos Mesh:   200ms cross-region RTT (100ms each direction)"
echo ""
echo "   ⚠️  NOTE: Webhook caBundle in webhook_resources.yaml has been updated with fresh certs."
echo "   To run tests: cd /home/saurabh/Desktop/mtp1/experiments/scripts"
echo "   Health check:  bash /home/saurabh/Desktop/mtp1/scripts/verify_ocas.sh"

