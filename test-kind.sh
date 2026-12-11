#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH_DIR="/tmp/claude-1000/gvisor-kind"
CLUSTER_NAME="gvisor-nkp-test"

KIND_VERSION="v0.33.0"
KUBECTL_VERSION="v1.35.8"
NODE_IMAGE="kindest/node:v1.35.8@sha256:07b2536e30b803ed61d1677a79df6115f798ce64c80f9e22f6ed45afd09323c0"

KIND="${SCRATCH_DIR}/kind"
KUBECTL="${SCRATCH_DIR}/kubectl"
KUBECONFIG_PATH="${SCRATCH_DIR}/kubeconfig"
KIND_CONFIG="${SCRATCH_DIR}/kind-config.yaml"

mkdir -p "${SCRATCH_DIR}"

case "$(uname -m)" in
  x86_64)  BIN_ARCH="amd64" ;;
  aarch64) BIN_ARCH="arm64" ;;
  *)
    echo "Unsupported host architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

cleanup() {
  local rc=$?
  echo "=== Cleanup: deleting kind cluster ${CLUSTER_NAME} ==="
  if [ -x "${KIND}" ]; then
    "${KIND}" delete cluster --name "${CLUSTER_NAME}" >/dev/null 2>&1 || true
  fi
  rm -f "${KUBECONFIG_PATH}" "${KIND_CONFIG}"
  exit "${rc}"
}
trap cleanup EXIT

download_tools() {
  if [ ! -x "${KIND}" ]; then
    echo "Downloading kind ${KIND_VERSION} (${BIN_ARCH}) into ${SCRATCH_DIR}..."
    curl -fsSL -o "${KIND}" "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${BIN_ARCH}"
    chmod +x "${KIND}"
  fi
  if [ ! -x "${KUBECTL}" ]; then
    echo "Downloading kubectl ${KUBECTL_VERSION} (${BIN_ARCH}) into ${SCRATCH_DIR}..."
    curl -fsSL -o "${KUBECTL}" "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${BIN_ARCH}/kubectl"
    chmod +x "${KUBECTL}"
  fi
}

kctl() {
  "${KUBECTL}" --kubeconfig "${KUBECONFIG_PATH}" "$@"
}

wait_for_installer() {
  local expected="$1"
  local gen obs desired updated ready
  for _ in $(seq 1 120); do
    gen="$(kctl -n gvisor-system get daemonset gvisor-installer -o jsonpath='{.metadata.generation}' 2>/dev/null || echo 0)"
    obs="$(kctl -n gvisor-system get daemonset gvisor-installer -o jsonpath='{.status.observedGeneration}' 2>/dev/null || echo 0)"
    desired="$(kctl -n gvisor-system get daemonset gvisor-installer -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null || echo 0)"
    updated="$(kctl -n gvisor-system get daemonset gvisor-installer -o jsonpath='{.status.updatedNumberScheduled}' 2>/dev/null || echo 0)"
    ready="$(kctl -n gvisor-system get daemonset gvisor-installer -o jsonpath='{.status.numberReady}' 2>/dev/null || echo 0)"
    if [ "${obs}" = "${gen}" ] && [ "${desired}" = "${expected}" ] && [ "${updated}" = "${expected}" ] && [ "${ready}" = "${expected}" ]; then
      kctl -n gvisor-system rollout status daemonset/gvisor-installer --timeout=120s
      return 0
    fi
    sleep 2
  done
  echo "Timed out waiting for gvisor-installer DaemonSet (expected=${expected} gen=${gen} obs=${obs} desired=${desired} updated=${updated} ready=${ready})" >&2
  kctl -n gvisor-system get pods -o wide >&2 || true
  kctl -n gvisor-system describe pods -l app=gvisor-installer >&2 || true
  return 1
}

wait_for_test_pod() {
  local phase=""
  for _ in $(seq 1 60); do
    phase="$(kctl -n gvisor-system get pod gvisor-smoke-test -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    if [ "${phase}" = "Succeeded" ]; then
      return 0
    fi
    if [ "${phase}" = "Failed" ]; then
      echo "Test pod failed:" >&2
      kctl -n gvisor-system describe pod gvisor-smoke-test >&2 || true
      kctl -n gvisor-system logs gvisor-smoke-test >&2 || true
      return 1
    fi
    sleep 2
  done
  echo "Timed out waiting for gvisor-smoke-test pod (last phase: ${phase})" >&2
  kctl -n gvisor-system describe pod gvisor-smoke-test >&2 || true
  return 1
}

print_installer_logs() {
  local pod node
  for pod in $(kctl -n gvisor-system get pods -l app=gvisor-installer -o jsonpath='{.items[*].metadata.name}'); do
    node="$(kctl -n gvisor-system get pod "${pod}" -o jsonpath='{.spec.nodeName}')"
    echo "--- ${node} (${pod}) ---"
    kctl -n gvisor-system logs "${pod}" -c install-gvisor
  done
}

run_smoke_test_on_node() {
  local target="$1"
  local other="$2"
  local actual dmesg_out
  kctl -n gvisor-system delete pod gvisor-smoke-test --ignore-not-found --wait=true >/dev/null
  kctl cordon "${other}" >/dev/null
  kctl apply -f "${SCRIPT_DIR}/30-test-pod.yaml"
  wait_for_test_pod
  kctl uncordon "${other}" >/dev/null

  actual="$(kctl -n gvisor-system get pod gvisor-smoke-test -o jsonpath='{.spec.nodeName}')"
  if [ "${actual}" != "${target}" ]; then
    echo "Expected gvisor-smoke-test on ${target}, got: ${actual}" >&2
    exit 1
  fi
  dmesg_out="$(kctl -n gvisor-system logs gvisor-smoke-test)"
  echo "gvisor-smoke-test dmesg output on ${target}:"
  printf '%s\n' "${dmesg_out}"
  if ! printf '%s\n' "${dmesg_out}" | grep -q "Starting gVisor"; then
    echo "Expected gVisor banner ('Starting gVisor') in dmesg output on ${target}" >&2
    exit 1
  fi
}

download_tools

echo "=== Versions ==="
"${KIND}" version
"${KUBECTL}" version --client

echo "=== Creating kind cluster ${CLUSTER_NAME} (${NODE_IMAGE}) ==="
"${KIND}" delete cluster --name "${CLUSTER_NAME}" >/dev/null 2>&1 || true
cat > "${KIND_CONFIG}" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    image: ${NODE_IMAGE}
  - role: worker
    image: ${NODE_IMAGE}
  - role: worker
    image: ${NODE_IMAGE}
EOF

"${KIND}" create cluster --name "${CLUSTER_NAME}" --config "${KIND_CONFIG}" --kubeconfig "${KUBECONFIG_PATH}" --wait 120s

WORKER_V2="${CLUSTER_NAME}-worker"
WORKER_DROPIN="${CLUSTER_NAME}-worker2"

CONTAINERD_VER="$(docker exec "${WORKER_V2}" containerd --version)"
echo "Worker containerd: ${CONTAINERD_VER}"
if ! printf '%s\n' "${CONTAINERD_VER}" | grep -Eq 'v2\.[0-9]+\.[0-9]+'; then
  echo "Expected containerd 2.x on ${WORKER_V2}, got: ${CONTAINERD_VER}" >&2
  exit 1
fi

echo "=== Waiting for worker nodes to be Ready ==="
kctl wait --for=condition=Ready "node/${WORKER_V2}" "node/${WORKER_DROPIN}" --timeout=120s

echo "=== Preparing ${WORKER_DROPIN} with version = 3 config and imports drop-in path ==="
docker exec "${WORKER_DROPIN}" sh -eu -c '
  containerd --config /etc/containerd/config.toml config migrate 2>/dev/null \
    | sed "s/^version = 4/version = 3/" > /etc/containerd/config.toml.v3
  mv /etc/containerd/config.toml.v3 /etc/containerd/config.toml
  systemctl restart containerd
'
kctl wait --for=condition=Ready "node/${WORKER_DROPIN}" --timeout=120s
echo "${WORKER_V2} root config header: $(docker exec "${WORKER_V2}" grep -m1 '^version =' /etc/containerd/config.toml) (no imports -> append path)"
echo "${WORKER_DROPIN} root config header: $(docker exec "${WORKER_DROPIN}" grep -m1 '^version =' /etc/containerd/config.toml), $(docker exec "${WORKER_DROPIN}" grep -m1 '^imports =' /etc/containerd/config.toml) (drop-in path)"

echo "=== Labelling worker nodes ==="
kctl label node "${WORKER_V2}" "${WORKER_DROPIN}" sandbox.nutanix.io/gvisor=true --overwrite

echo "=== Applying 00-namespace, 10-installer-daemonset, 20-runtimeclass ==="
kctl apply -f "${SCRIPT_DIR}/00-namespace.yaml"
kctl apply -f "${SCRIPT_DIR}/10-installer-daemonset.yaml"
kctl apply -f "${SCRIPT_DIR}/20-runtimeclass.yaml"

echo "=== Waiting for gvisor-installer DaemonSet (run 1) ==="
wait_for_installer 2

INSTALLER_NODES="$(kctl -n gvisor-system get pods -l app=gvisor-installer -o jsonpath='{.items[*].spec.nodeName}' | tr ' ' '\n' | sort | tr '\n' ' ')"
EXPECTED_NODES="$(printf '%s\n%s\n' "${WORKER_V2}" "${WORKER_DROPIN}" | sort | tr '\n' ' ')"
if [ "${INSTALLER_NODES}" != "${EXPECTED_NODES}" ]; then
  echo "Expected installer pods only on [${EXPECTED_NODES}], got: [${INSTALLER_NODES}]" >&2
  exit 1
fi
echo "Installer run 1 initContainer logs:"
print_installer_logs

echo "=== Verifying containerd config written on both paths ==="
docker exec "${WORKER_V2}" test -f /etc/containerd/config.toml.gvisor-bak
if ! docker exec "${WORKER_V2}" grep -Fq '[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runsc]' /etc/containerd/config.toml; then
  echo "Expected v2 section [plugins.\"io.containerd.grpc.v1.cri\".containerd.runtimes.runsc] in ${WORKER_V2} /etc/containerd/config.toml" >&2
  exit 1
fi
if docker exec "${WORKER_V2}" grep -Fq 'io.containerd.cri.v1.runtime' /etc/containerd/config.toml; then
  echo "Unexpected v3 plugin ID in v2 config on ${WORKER_V2}" >&2
  exit 1
fi
echo "${WORKER_V2}: verified backup exists and v2 section appended."

docker exec "${WORKER_DROPIN}" test -f /etc/containerd/conf.d/99-gvisor.toml
if docker exec "${WORKER_DROPIN}" test -f /etc/containerd/config.toml.gvisor-bak; then
  echo "Unexpected backup file on drop-in node ${WORKER_DROPIN}" >&2
  exit 1
fi
if ! docker exec "${WORKER_DROPIN}" grep -Fq "[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runsc]" /etc/containerd/conf.d/99-gvisor.toml; then
  echo "Expected v3 section in ${WORKER_DROPIN} /etc/containerd/conf.d/99-gvisor.toml" >&2
  exit 1
fi
echo "${WORKER_DROPIN}: verified v3 drop-in /etc/containerd/conf.d/99-gvisor.toml written."

echo "=== Running 30-test-pod on ${WORKER_V2} (v2 append path) ==="
run_smoke_test_on_node "${WORKER_V2}" "${WORKER_DROPIN}"

echo "=== Running 30-test-pod on ${WORKER_DROPIN} (v3 imports drop-in path) ==="
run_smoke_test_on_node "${WORKER_DROPIN}" "${WORKER_V2}"

echo "=== Verifying idempotency (run 2) ==="
PID_V2_BEFORE="$(docker exec "${WORKER_V2}" pidof containerd)"
PID_DROPIN_BEFORE="$(docker exec "${WORKER_DROPIN}" pidof containerd)"
CFG_V2_BEFORE="$(docker exec "${WORKER_V2}" sha256sum /etc/containerd/config.toml | awk '{print $1}')"
CFG_DROPIN_BEFORE="$(docker exec "${WORKER_DROPIN}" sha256sum /etc/containerd/conf.d/99-gvisor.toml | awk '{print $1}')"

kctl -n gvisor-system rollout restart daemonset/gvisor-installer
wait_for_installer 2

echo "Installer run 2 initContainer logs:"
print_installer_logs

PID_V2_AFTER="$(docker exec "${WORKER_V2}" pidof containerd)"
PID_DROPIN_AFTER="$(docker exec "${WORKER_DROPIN}" pidof containerd)"
CFG_V2_AFTER="$(docker exec "${WORKER_V2}" sha256sum /etc/containerd/config.toml | awk '{print $1}')"
CFG_DROPIN_AFTER="$(docker exec "${WORKER_DROPIN}" sha256sum /etc/containerd/conf.d/99-gvisor.toml | awk '{print $1}')"

if [ "${PID_V2_BEFORE}" != "${PID_V2_AFTER}" ]; then
  echo "Idempotency check failed on ${WORKER_V2}: containerd PID changed (${PID_V2_BEFORE} -> ${PID_V2_AFTER})" >&2
  exit 1
fi
if [ "${PID_DROPIN_BEFORE}" != "${PID_DROPIN_AFTER}" ]; then
  echo "Idempotency check failed on ${WORKER_DROPIN}: containerd PID changed (${PID_DROPIN_BEFORE} -> ${PID_DROPIN_AFTER})" >&2
  exit 1
fi
if [ "${CFG_V2_BEFORE}" != "${CFG_V2_AFTER}" ]; then
  echo "Idempotency check failed on ${WORKER_V2}: config.toml sha256 changed (${CFG_V2_BEFORE} -> ${CFG_V2_AFTER})" >&2
  exit 1
fi
if [ "${CFG_DROPIN_BEFORE}" != "${CFG_DROPIN_AFTER}" ]; then
  echo "Idempotency check failed on ${WORKER_DROPIN}: 99-gvisor.toml sha256 changed (${CFG_DROPIN_BEFORE} -> ${CFG_DROPIN_AFTER})" >&2
  exit 1
fi
echo "Idempotency verified on ${WORKER_V2} (PID ${PID_V2_AFTER}, config.toml sha256 ${CFG_V2_AFTER}) and ${WORKER_DROPIN} (PID ${PID_DROPIN_AFTER}, 99-gvisor.toml sha256 ${CFG_DROPIN_AFTER})."

echo "=== Re-running 30-test-pod after run 2 ==="
kctl -n gvisor-system delete pod gvisor-smoke-test --wait=true
kctl apply -f "${SCRIPT_DIR}/30-test-pod.yaml"
wait_for_test_pod
if ! kctl -n gvisor-system logs gvisor-smoke-test | grep -q "Starting gVisor"; then
  echo "Expected gVisor banner after second installer run" >&2
  exit 1
fi

echo "=== PASS: gVisor RuntimeClass verified on both v2 append and v3 imports/drop-in paths and confirmed idempotent on containerd 2.x ==="
