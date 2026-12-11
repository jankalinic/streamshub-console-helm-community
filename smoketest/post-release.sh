#!/usr/bin/env bash
#
# Post-release smoke test.
#
# Same deployment + UI verification as smoketest/smoketest.sh, but installs
# the console operator from the PUBLISHED Helm repository (GitHub Pages)
# instead of the chart directory — verifying the artifact users actually
# get, including that the published index serves it correctly.
#
# Two cluster modes:
#   CLUSTER_MODE=kind      (default, CI) — throwaway kind cluster with
#                           ingress-nginx, console exposed over http/Ingress
#   CLUSTER_MODE=existing  run against the current kubecontext, intended for
#                           OpenShift where the console is exposed over
#                           https/Route. WARNING: creates and later deletes
#                           the namespace below; operator watch is scoped to
#                           it so existing Console CRs elsewhere are never
#                           adopted.
#
# Usage:
#   ./smoketest/post-release.sh
#
# Environment knobs (all optional):
#   CLUSTER_MODE      kind | existing              (default: kind)
#   CHART_VERSION     released chart version to test, e.g. 0.15.0
#                     (default: empty = latest from the repo)
#   HELM_REPO_URL     published helm repository    (default: the GitHub Pages repo)
#   NAMESPACE         test namespace               (default: smoke)
#   STRIMZI_VERSION   Strimzi chart version        (default: 1.3.1)
#   KAFKA_VERSION     Kafka version in fixtures    (default: 4.2.0)
#   HTTP_PORT         kind: host port for 80       (default: 80)
#   HTTPS_PORT        kind: host port for 443      (default: 443)
#   KEEP_CLUSTER      kind: keep kind cluster      (default: 0)
#   KEEP_NAMESPACE    existing: keep namespace+chart after success
#                                             (default: 0)
# errtrace (-E): the ERR trap must fire inside helper functions too,
# otherwise a failure hidden behind `run ...` disappears without the
# cluster-state dump.
set -euEo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

CLUSTER_MODE="${CLUSTER_MODE:-kind}"
CHART_VERSION="${CHART_VERSION:-}"
HELM_REPO_URL="${HELM_REPO_URL:-https://jankalinic.github.io/streamshub-console-helm-community/}"
HELM_REPO_NAME="streamshub-console-community"
NAMESPACE="${NAMESPACE:-smoke}"
STRIMZI_VERSION="${STRIMZI_VERSION:-1.3.1}"
KAFKA_VERSION="${KAFKA_VERSION:-4.2.0}"
HTTP_PORT="${HTTP_PORT:-80}"
HTTPS_PORT="${HTTPS_PORT:-443}"
KEEP_CLUSTER="${KEEP_CLUSTER:-0}"
KEEP_NAMESPACE="${KEEP_NAMESPACE:-0}"

KAFKA_NAME="smoke-kafka"
KAFKA_USER="smoke-kafka-user"
TOPIC_NAME="smoke-topic"
CONSOLE_NAME="smoke-console"
KIND_CLUSTER_NAME="console-smoke-post"
STRIMZI_CHART="oci://quay.io/strimzi-helm/strimzi-kafka-operator"
INGRESS_NGINX_MANIFEST="https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.12.1/deploy/static/provider/kind/deploy.yaml"

# The Console CR fixture pins this hostname; scripts re-write it per mode.
FIXTURE_HOST="${CONSOLE_NAME}.127.0.0.1.nip.io"

# Populated per mode: CONSOLE_URL plus optional chart overrides.
CONSOLE_URL=""
CHART_SET_ARGS=()

ARTIFACTS_DIR="$(pwd)/smoketest/artifacts"
mkdir -p "${ARTIFACTS_DIR}"
POST_LOG="${ARTIFACTS_DIR}/post-release-log.txt"
rm -f "${POST_LOG}"

log() { printf '\n\033[1;34m== %s ==\033[0m\n' "$*" | tee -a "${POST_LOG}"; }
run() { "$@" 2>&1 | tee -a "${POST_LOG}"; }

require_tools() {
  local missing=()
  for t in kubectl helm node; do
    command -v "$t" >/dev/null || missing+=("$t")
  done
  if [ "${CLUSTER_MODE}" = "kind" ] && ! command -v kind >/dev/null; then
    missing+=(kind)
  fi
  if [ ${#missing[@]} -gt 0 ]; then
    echo "Missing required tools: ${missing[*]}" >&2
    exit 1
  fi
}

# In kind mode the entire cluster goes away, so the dump only matters until
# cleanup; in existing mode this is the debugging evidence.
dump_on_failure() {
  local rc=$?
  if [ "$rc" -eq 0 ]; then return 0; fi
  log "SMOKE TEST FAILURE - collecting cluster state"
  {
    echo "# kubectl get all -n ${NAMESPACE}"
    kubectl get all -n "${NAMESPACE}" 2>&1
    echo; echo "# Console CR"
    kubectl get consoles.console.streamshub.github.com "${CONSOLE_NAME}" -n "${NAMESPACE}" -o yaml 2>&1
    echo; echo "# Routes (if any)"
    kubectl get route -n "${NAMESPACE}" -o yaml 2>&1
    echo; echo "# Operator logs"
    kubectl logs deployment/streamshub-console-operator -n "${NAMESPACE}" --tail=200 2>&1
    echo; echo "# Events"
    kubectl get events -n "${NAMESPACE}" --sort-by=.lastTimestamp 2>&1
  } > "${ARTIFACTS_DIR}/cluster-state.txt" 2>&1 || true
  if [ "${CLUSTER_MODE}" = "existing" ]; then
    log "Existing-cluster mode: namespace '${NAMESPACE}' LEFT IN PLACE for debugging"
  fi
}
trap dump_on_failure ERR

TEARDOWN_KUBECONFIG=""
cleanup() {
  local rc=$?
  if [ "${CLUSTER_MODE}" = "kind" ]; then
    if [ "${KEEP_CLUSTER}" = "1" ]; then
      log "KEEP_CLUSTER=1 - keeping kind cluster '${KIND_CLUSTER_NAME}'"
    else
      log "Deleting kind cluster '${KIND_CLUSTER_NAME}'"
      kind delete cluster --name "${KIND_CLUSTER_NAME}" >/dev/null 2>&1 || true
    fi
    [ -n "${TEARDOWN_KUBECONFIG}" ] && rm -f "${TEARDOWN_KUBECONFIG}"
  elif [ "$rc" -eq 0 ] && [ "${KEEP_NAMESPACE}" != "1" ]; then
    log "Cleanup: removing release '${CONSOLE_NAME}-operator' and namespace '${NAMESPACE}'"
    helm uninstall "${CONSOLE_NAME}-operator" -n "${NAMESPACE}" >/dev/null 2>&1 || true
    kubectl delete namespace "${NAMESPACE}" --wait=false >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

setup_kind_cluster() {
  TEARDOWN_KUBECONFIG="$(mktemp)"
  export KUBECONFIG="${TEARDOWN_KUBECONFIG}"

  local kind_config
  kind_config="$(mktemp)"
  cat > "${kind_config}" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: ${KIND_CLUSTER_NAME}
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
  kind delete cluster --name "${KIND_CLUSTER_NAME}" >/dev/null 2>&1 || true
  run kind create cluster --config "${kind_config}"
  rm -f "${kind_config}"

  local url_port=""
  [ "$HTTP_PORT" != "80" ] && url_port=":${HTTP_PORT}"
  CONSOLE_HOST="${FIXTURE_HOST}"
  CONSOLE_URL="http://${CONSOLE_HOST}${url_port}"

  run kubectl apply -f "${INGRESS_NGINX_MANIFEST}"
  # Wait on the Deployment, never on its pods: `kubectl wait pod -l ...`
  # fails instantly with "no matching resources found" when the pods of a
  # fresh Deployment don't exist yet at list time — an occasional race.
  # The Deployment itself exists the moment the apply returns.
  run kubectl -n ingress-nginx wait deployment/ingress-nginx-controller \
    --for=condition=Available --timeout=600s
}

setup_existing_cluster() {
  log "Running against EXISTING cluster kubecontext: $(kubectl config current-context 2>/dev/null || echo "<default>")"
  if kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1; then
    echo "Namespace '${NAMESPACE}' already exists on this cluster - refusing to run." >&2
    echo "Delete it first (kubectl delete ns ${NAMESPACE}) or set NAMESPACE=<other>." >&2
    exit 1
  fi

  # OpenShift detection via ingresscontroller — gives us the apps domain
  # the Console Route hostname must live under.
  if OCP_DOMAIN="$(kubectl get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.status.domain}' 2>/dev/null)" && [ -n "${OCP_DOMAIN}" ]; then
    CONSOLE_HOST="${CONSOLE_NAME}.${OCP_DOMAIN}"
    CONSOLE_URL="https://${CONSOLE_HOST}"
    log "OpenShift detected (apps domain: ${OCP_DOMAIN}), console will be exposed via Route at https://${CONSOLE_HOST}"
  else
    echo "CLUSTER_MODE=existing currently supports OpenShift (console exposed via Route)." >&2
    echo "For plain Kubernetes use the default kind mode." >&2
    exit 1
  fi

  # Never adopt Console CRs outside the test namespace on a shared cluster.
  CHART_SET_ARGS+=(--set-string "watchNamespaces=${NAMESPACE}")
}

# --- 0. Preflight -----------------------------------------------------------
log "Post-release smoke test (mode=${CLUSTER_MODE}, chart version=${CHART_VERSION:-latest})"
require_tools

# --- 1. Cluster -------------------------------------------------------------
if [ "${CLUSTER_MODE}" = "kind" ]; then
  log "Creating kind cluster '${KIND_CLUSTER_NAME}' (ports ${HTTP_PORT}/${HTTPS_PORT})"
  setup_kind_cluster
else
  setup_existing_cluster
fi

# --- 2. Strimzi + Kafka ------------------------------------------------------
log "Installing Strimzi ${STRIMZI_VERSION} (helm)"
run kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
run helm upgrade --install strimzi "${STRIMZI_CHART}" \
  --version "${STRIMZI_VERSION}" \
  --namespace "${NAMESPACE}" \
  --set watchAnyNamespace=true

log "Deploying single-node Kafka '${KAFKA_NAME}' (Kafka ${KAFKA_VERSION})"
sed "s/version: 4.2.0/version: ${KAFKA_VERSION}/" smoketest/fixtures/kafka.yaml \
  | kubectl apply -n "${NAMESPACE}" -f -
for i in $(seq 1 30); do
  kubectl get deployment/strimzi-cluster-operator -n "${NAMESPACE}" >/dev/null 2>&1 && break
  sleep 5
done
run kubectl -n "${NAMESPACE}" wait deployment/strimzi-cluster-operator \
  --for=condition=Available --timeout=600s
run kubectl -n "${NAMESPACE}" wait "kafka/${KAFKA_NAME}" --for=condition=Ready --timeout=900s

log "Waiting for KafkaUser secret and KafkaTopic"
for i in $(seq 1 60); do
  kubectl -n "${NAMESPACE}" get secret "${KAFKA_USER}" >/dev/null 2>&1 && break
  sleep 5
done
if ! kubectl -n "${NAMESPACE}" get secret "${KAFKA_USER}" >/dev/null 2>&1; then
  echo "KafkaUser secret ${KAFKA_USER} never appeared (userOperator not running?)" >&2
  exit 1
fi
run kubectl -n "${NAMESPACE}" wait "kafkatopic/${TOPIC_NAME}" --for=condition=Ready --timeout=600s
KAFKA_USER_PASSWORD="$(kubectl -n "${NAMESPACE}" get secret "${KAFKA_USER}" -o jsonpath='{.data.password}' | base64 -d)"

# --- 3. Console operator FROM THE PUBLISHED CHART ---------------------------
log "Installing RELEASED chart ${HELM_REPO_NAME}/console-operator ${CHART_VERSION:-<latest>} from ${HELM_REPO_URL}"
run helm repo add "${HELM_REPO_NAME}" "${HELM_REPO_URL}" --force-update

# The Pages site can lag a minute behind the gh-pages push right after a
# release; retry the install a bounded number of times so a slow redeploy
# does not flake the test.
HELM_INSTALL_ARGS=(upgrade --install "${CONSOLE_NAME}-operator"
  "${HELM_REPO_NAME}/console-operator" --namespace "${NAMESPACE}")
if [ -n "${CHART_VERSION}" ]; then
  HELM_INSTALL_ARGS+=(--version "${CHART_VERSION}")
fi
HELM_INSTALL_ARGS+=("${CHART_SET_ARGS[@]+"${CHART_SET_ARGS[@]}"}")

for attempt in $(seq 1 10); do
  run helm repo update
  if run helm "${HELM_INSTALL_ARGS[@]}"; then
    break
  fi
  if [ "${attempt}" -eq 10 ]; then
    echo "Could not install released chart after ${attempt} attempts" >&2
    exit 1
  fi
  echo "Chart install failed (attempt ${attempt}/10) - waiting 30s for the Pages site to catch up..." | tee -a "${POST_LOG}"
  sleep 30
done
run kubectl -n "${NAMESPACE}" wait deployment/streamshub-console-operator \
  --for=condition=Available --timeout=600s

# --- 4. Console CR ----------------------------------------------------------
log "Deploying Console CR '${CONSOLE_NAME}' (hostname ${CONSOLE_HOST})"
sed "s/${FIXTURE_HOST}/${CONSOLE_HOST}/" smoketest/fixtures/console.yaml \
  | kubectl apply -n "${NAMESPACE}" -f -
run kubectl -n "${NAMESPACE}" wait "consoles.console.streamshub.github.com/${CONSOLE_NAME}" --for=condition=Ready --timeout=600s

# --- 5. UI check -------------------------------------------------------------
log "Checking Console UI at ${CONSOLE_URL}"
(cd smoketest && node ui-check.mjs \
  --url "${CONSOLE_URL}" \
  --kafka "${KAFKA_NAME}" \
  --topic "${TOPIC_NAME}" \
  --username "${KAFKA_USER}" \
  --password "${KAFKA_USER_PASSWORD}" \
  --out "${ARTIFACTS_DIR}") 2>&1 | tee -a "${POST_LOG}"

# --- 6. Page screenshots ----------------------------------------------------
# Captures how this version looks on its main pages (overview, topics,
# users, nodes, consumer groups); the post-release workflow attaches the
# screenshots to the chart's GitHub release (console-operator-X.Y.Z) as a
# visual record.
log "Capturing Console page screenshots"
(cd smoketest && node screenshot.mjs \
  --url "${CONSOLE_URL}" \
  --kafka "${KAFKA_NAME}" \
  --out "${ARTIFACTS_DIR}") 2>&1 | tee -a "${POST_LOG}"

log "POST-RELEASE SMOKE TEST PASSED — the published chart deploys and the Console UI serves live Kafka data"
