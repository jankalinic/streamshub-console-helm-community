#!/usr/bin/env bash
#
# Smoke test for the console-operator chart.
#
# Deploys the whole stack from scratch on a throwaway kind cluster and
# checks the Console UI with a headless browser:
#
#   kind -> ingress-nginx -> Strimzi (helm, oci) -> single-node Kafka (KRaft)
#       -> console-operator chart (this repo) -> Console CR -> UI check
#
# The UI check opens the topics page and asserts the smoke topic is listed,
# which proves the full chain: browser -> ingress -> console UI -> console
# API -> Kafka (tls listener, scram credentials).
#
# Inspired by the streamshub/systemtests cluster-setup scripts, stripped
# down to the minimum needed to gate a chart release.
#
# Usage (from the repo root or from smoketest/):
#   ./smoketest/smoketest.sh
#
# Environment knobs (all optional):
#   CLUSTER_NAME       kind cluster name             (default: console-smoke)
#   HTTP_PORT          host port mapping for 80      (default: 80)
#   HTTPS_PORT         host port mapping for 443     (default: 443)
#   STRIMZI_VERSION    Strimzi helm chart version    (default: 1.3.1)
#   KAFKA_VERSION      Kafka version in the fixture  (default: 4.2.0)
#   OPERATOR_IMAGE_TAG operator image tag override   (default: chart appVersion)
#   KEEP_CLUSTER       set to 1 to skip kind delete  (default: 0)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

CLUSTER_NAME="${CLUSTER_NAME:-console-smoke}"
HTTP_PORT="${HTTP_PORT:-80}"
HTTPS_PORT="${HTTPS_PORT:-443}"
STRIMZI_VERSION="${STRIMZI_VERSION:-1.3.1}"
KAFKA_VERSION="${KAFKA_VERSION:-4.2.0}"
OPERATOR_IMAGE_TAG="${OPERATOR_IMAGE_TAG:-}"
KEEP_CLUSTER="${KEEP_CLUSTER:-0}"
NAMESPACE="smoke"
KAFKA_NAME="smoke-kafka"
KAFKA_USER="smoke-kafka-user"
TOPIC_NAME="smoke-topic"
CONSOLE_NAME="smoke-console"
CONSOLE_HOST="${CONSOLE_NAME}.127.0.0.1.nip.io"
STRIMZI_CHART="oci://quay.io/strimzi-helm/strimzi-kafka-operator"
INGRESS_NGINX_MANIFEST="https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.12.1/deploy/static/provider/kind/deploy.yaml"

# Dedicated kubeconfig: nothing in this script ever touches ~/.kube/config.
KUBECONFIG="$(mktemp)"
export KUBECONFIG

# Port goes into the UI URL only when it is not the default.
url_port=""
[ "$HTTP_PORT" != "80" ] && url_port=":${HTTP_PORT}"
CONSOLE_URL="http://${CONSOLE_HOST}${url_port}"

ARTIFACTS_DIR="$(pwd)/smoketest/artifacts"
mkdir -p "${ARTIFACTS_DIR}"
rm -rf "${ARTIFACTS_DIR:?}/"*

log() { printf '\n\033[1;34m== %s ==\033[0m\n' "$*"; }

require_tools() {
  local missing=()
  for t in kind kubectl helm node npm; do
    command -v "$t" >/dev/null || missing+=("$t")
  done
  if [ ${#missing[@]} -gt 0 ]; then
    echo "Missing required tools: ${missing[*]}" >&2
    exit 1
  fi
}

dump_on_failure() {
  local rc=$?
  if [ "$rc" -eq 0 ]; then return 0; fi
  log "SMOKE TEST FAILURE - collecting cluster state"
  {
    echo "# kubectl get all -n ${NAMESPACE}"
    kubectl get all -n "${NAMESPACE}" 2>&1
    echo; echo "# Console CR"
    kubectl get consoles.console.streamshub.github.com "${CONSOLE_NAME}" -n "${NAMESPACE}" -o yaml 2>&1
    echo; echo "# Describe console"
    kubectl describe consoles.console.streamshub.github.com "${CONSOLE_NAME}" -n "${NAMESPACE}" 2>&1
    echo; echo "# Ingress"
    kubectl get ingress -n "${NAMESPACE}" -o yaml 2>&1
    echo; echo "# Operator logs"
    kubectl logs deployment/streamshub-console-operator -n "${NAMESPACE}" --tail=200 2>&1
    echo; echo "# Console api/ui logs"
    for d in $(kubectl get deployments -n "${NAMESPACE}" -o name | grep smoke-console || true); do
      kubectl logs "${d}" -n "${NAMESPACE}" --all-containers --tail=100 2>&1
    done
    echo; echo "# Events"
    kubectl get events -n "${NAMESPACE}" --sort-by=.lastTimestamp 2>&1
    echo; echo "# Kafka CR"
    kubectl describe kafka "${KAFKA_NAME}" -n "${NAMESPACE}" 2>&1
  } > "${ARTIFACTS_DIR}/cluster-state.txt" 2>&1 || true
}
trap dump_on_failure ERR

cleanup() {
  if [ "${KEEP_CLUSTER}" = "1" ]; then
    log "KEEP_CLUSTER=1 - keeping cluster '${CLUSTER_NAME}'"
  else
    log "Deleting kind cluster '${CLUSTER_NAME}'"
    kind delete cluster --name "${CLUSTER_NAME}" >/dev/null 2>&1 || true
  fi
  rm -f "${KUBECONFIG}"
}
trap cleanup EXIT

# --- 0. Preflight -----------------------------------------------------------
log "Preflight"
require_tools

# --- 1. kind cluster --------------------------------------------------------
log "Creating kind cluster '${CLUSTER_NAME}' (ports ${HTTP_PORT}/${HTTPS_PORT})"
KIND_CONFIG="$(mktemp)"
cat > "${KIND_CONFIG}" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: ${CLUSTER_NAME}
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
    extraPortMappings:
      - containerPort: 80
        hostPort: ${HTTP_PORT}
        protocol: TCP
      - containerPort: 443
        hostPort: ${HTTPS_PORT}
        protocol: TCP
EOF
kind delete cluster --name "${CLUSTER_NAME}" >/dev/null 2>&1 || true
kind create cluster --config "${KIND_CONFIG}"
rm -f "${KIND_CONFIG}"
kubectl config use-context "kind-${CLUSTER_NAME}"
kubectl wait --for=condition=Ready node --all --timeout=120s

# --- 2. ingress-nginx -------------------------------------------------------
log "Installing ingress-nginx"
kubectl apply -f "${INGRESS_NGINX_MANIFEST}"
# Wait on the Deployment, never on its pods: `kubectl wait pod -l ...` fails
# instantly with "no matching resources found" when pods don't exist yet at
# list time (a few seconds after apply). The Deployment object exists from
# the moment the apply returns, so waiting on it is race-free.
kubectl -n ingress-nginx wait deployment/ingress-nginx-controller \
  --for=condition=Available --timeout=600s

# --- 3. Strimzi -------------------------------------------------------------
log "Installing Strimzi ${STRIMZI_VERSION} (helm)"
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install strimzi "${STRIMZI_CHART}" \
  --version "${STRIMZI_VERSION}" \
  --namespace "${NAMESPACE}" \
  --set watchAnyNamespace=true \
  --wait --timeout 10m
kubectl -n "${NAMESPACE}" wait deployment/strimzi-cluster-operator \
  --for=condition=Available --timeout=600s

# --- 4. Kafka ---------------------------------------------------------------
log "Deploying single-node Kafka '${KAFKA_NAME}' (Kafka ${KAFKA_VERSION})"
sed "s/version: 4.2.0/version: ${KAFKA_VERSION}/" smoketest/fixtures/kafka.yaml \
  | kubectl apply -n "${NAMESPACE}" -f -
kubectl -n "${NAMESPACE}" wait "kafka/${KAFKA_NAME}" --for=condition=Ready --timeout=900s
log "Waiting for KafkaUser secret and KafkaTopic"
for i in $(seq 1 60); do
  kubectl -n "${NAMESPACE}" get secret "${KAFKA_USER}" >/dev/null 2>&1 && break
  sleep 5
done
if ! kubectl -n "${NAMESPACE}" get secret "${KAFKA_USER}" >/dev/null 2>&1; then
  echo "KafkaUser secret ${KAFKA_USER} never appeared (userOperator not running?)" >&2
  exit 1
fi
kubectl -n "${NAMESPACE}" wait "kafkatopic/${TOPIC_NAME}" --for=condition=Ready --timeout=600s
KAFKA_USER_PASSWORD="$(kubectl -n "${NAMESPACE}" get secret "${KAFKA_USER}" -o jsonpath='{.data.password}' | base64 -d)"

# --- 5. console-operator chart ----------------------------------------------
log "Installing console-operator chart from this repo"
HELM_ARGS=(upgrade --install console-operator ./charts/console-operator --namespace "${NAMESPACE}")
if [ -n "${OPERATOR_IMAGE_TAG}" ]; then
  HELM_ARGS+=(--set "image.tag=${OPERATOR_IMAGE_TAG}")
fi
helm "${HELM_ARGS[@]}"
kubectl -n "${NAMESPACE}" wait deployment/streamshub-console-operator \
  --for=condition=Available --timeout=600s

# --- 6. Console CR ----------------------------------------------------------
log "Deploying Console CR '${CONSOLE_NAME}'"
kubectl apply -f smoketest/fixtures/console.yaml
kubectl -n "${NAMESPACE}" wait "consoles.console.streamshub.github.com/${CONSOLE_NAME}" --for=condition=Ready --timeout=600s

# --- 7. UI check ------------------------------------------------------------
log "Checking Console UI at ${CONSOLE_URL}"
(cd smoketest && node ui-check.mjs \
  --url "${CONSOLE_URL}" \
  --kafka "${KAFKA_NAME}" \
  --topic "${TOPIC_NAME}" \
  --username "${KAFKA_USER}" \
  --password "${KAFKA_USER_PASSWORD}" \
  --out "${ARTIFACTS_DIR}")

log "SMOKE TEST PASSED — chart deploys and the Console UI serves live Kafka data"
