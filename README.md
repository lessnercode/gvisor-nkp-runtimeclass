# gVisor (`runsc`) RuntimeClass for NKP workers

Status: TESTING. Verified on a local kind cluster (Kubernetes 1.35, containerd 2.x) and run on one real NKP 2.19.1 worker (Kubernetes 1.36.2, containerd 2.3.1, Rocky Linux 9.8, SELinux enforcing, Cilium 1.19.4) with the installer script unchanged; only the node label and a toleration were changed for a dedicated worker pool.

Nutanix does not support gVisor on NKP. This is a self-managed customization that NKP does not ship, validate, or carry through upgrades.

## What it installs

- `00-namespace.yaml`: creates namespace `gvisor-system` with `pod-security.kubernetes.io/enforce: privileged` for the node installer.
- `10-installer-daemonset.yaml`: runs a privileged DaemonSet (`gvisor-installer`) only on nodes labelled `sandbox.nutanix.io/gvisor=true`. Its `initContainer` (`docker.io/library/alpine:3.21.3`) downloads pinned gVisor release `20261207.3` (`gvisor.tar.bz2` and `gvisor.tar.bz2.sha512`) from `https://storage.googleapis.com/gvisor/releases/release/20261207.3/<arch>`, verifies the SHA-512 checksum, and installs `runsc`, `containerd-shim-runsc-v1`, and `gvisor-bin/` into `/usr/local/bin` with mode `0755`. Since July 2026, gVisor ships `runsc`, `containerd-shim-runsc-v1`, and sidecar binaries under `gvisor-bin/` together in the release archive, and `runsc` expects `gvisor-bin/` alongside itself in a world-readable, world-executable location (`https://gvisor.dev/docs/user_guide/install/`).
- Containerd 2.x configuration: registers `runtime_type = "io.containerd.runsc.v1"` under `[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runsc]` for config `version = 3`, or under `[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runsc]` when the root config declares `version = 2` (`https://gvisor.dev/docs/user_guide/containerd/quick_start/`). If `/etc/containerd/config.toml` declares a glob `imports` path, the installer writes `99-gvisor.toml` under that directory. Otherwise it backs up `/etc/containerd/config.toml` to `/etc/containerd/config.toml.gvisor-bak` once and appends the version-matched `runsc` runtime block. Re-running the installer makes no changes.
- Restart and persistence: if the containerd config changed, the `initContainer` restarts `containerd` once via `nsenter -t 1 -m -u -i -n -- systemctl restart containerd`. A `registry.k8s.io/pause:3.10` container then keeps the pod running. In kind, any labelled node automatically receives the DaemonSet pod. On NKP, automatic reinstall on replacement nodes created during an upgrade depends on the node pool re-applying the node label and has not been tested.
- `20-runtimeclass.yaml`: creates `RuntimeClass` `gvisor` with `handler: runsc` and `scheduling.nodeSelector` set to `sandbox.nutanix.io/gvisor: "true"` (`https://gvisor.dev/docs/user_guide/quick_start/kubernetes/`).
- `30-test-pod.yaml`: runs `dmesg` in `docker.io/library/busybox:1.37.0` with `runtimeClassName: gvisor`. Under gVisor, `dmesg` prints the gVisor boot banner (`https://gvisor.dev/docs/user_guide/containerd/quick_start/`).
- `40-harness-example.yaml`: example OpenCode coding-harness Deployment using `runtimeClassName: gvisor`, non-root UID/GID `10001`, `allowPrivilegeEscalation: false`, all Linux capabilities dropped, read-only root filesystem with `emptyDir` scratch mounts, read-only `/etc/opencode` ConfigMap mount, and `NAI_API_KEY` injected from Secret `opencode-nai-api-key`.
- `test-kind.sh`: local verification script that downloads `kind` and `kubectl` into `/tmp/claude-1000/gvisor-kind/`, creates a containerd 2.x kind cluster with two workers (one on kind's default `version = 2` append path and one migrated to `version = 3` with an `imports` drop-in directory), applies `00` through `30`, verifies the gVisor `dmesg` banner on both workers, restarts the DaemonSet to prove idempotency on both paths, and deletes the cluster on exit.
- `examples/`: cleaned lab examples for a dedicated NKP worker pool (`examples/nkp-nodepool`), gVisor agent pods (`examples/agent-pod`), and AHV workspaces with Coder (`examples/coder-ahv`). See `examples/README.md`.

## Label opt-in and dedicated worker pool

Only worker nodes matching the installer `nodeSelector` receive the installer DaemonSet and accept pods requesting `runtimeClassName: gvisor`. Unlabelled control-plane and workload nodes are not modified.

Applying the installer restarts `containerd` on each matched node. On NKP, use a dedicated tainted worker pool instead of labelling existing workers so platform and workload pods are not disrupted. See [examples/nkp-nodepool](examples/nkp-nodepool) for an NKPCluster worker pool patch (`nodepool.json`) and a read-only containerd merge check (`precheck-pod.yaml`).

When using the dedicated worker pool (label `node.cluster.x-k8s.io/gvisor: "true"` and taint `sandbox.nutanix.io/gvisor: "true":NoSchedule`), update the node selector and add a toleration in `10-installer-daemonset.yaml` and `20-runtimeclass.yaml`:

In `10-installer-daemonset.yaml` under `spec.template.spec`:

```yaml
nodeSelector:
  node.cluster.x-k8s.io/gvisor: "true"
tolerations:
  - key: sandbox.nutanix.io/gvisor
    operator: Exists
```

In `20-runtimeclass.yaml` under `scheduling`:

```yaml
scheduling:
  nodeSelector:
    node.cluster.x-k8s.io/gvisor: "true"
  tolerations:
    - key: sandbox.nutanix.io/gvisor
      operator: Exists
```

If you are labelling an existing non-critical worker directly instead of using a dedicated pool, apply the default label:

```sh
kubectl label node <worker-node-name> sandbox.nutanix.io/gvisor=true
```

## Apply

1. Either create a dedicated tainted worker pool with [examples/nkp-nodepool](examples/nkp-nodepool) and apply the edits to files `10` and `20` above, or label the target worker node directly:

```sh
kubectl label node <worker-node-name> sandbox.nutanix.io/gvisor=true
```

2. Apply the namespace, installer DaemonSet, and RuntimeClass. Applying `10-installer-daemonset.yaml` restarts `containerd` on the matched node when the containerd config changes:

```sh
kubectl apply -f 00-namespace.yaml
kubectl apply -f 10-installer-daemonset.yaml
kubectl apply -f 20-runtimeclass.yaml
```

3. Wait for the installer rollout on labelled nodes:

```sh
kubectl -n gvisor-system rollout status daemonset/gvisor-installer
```

4. Verify gVisor with the `dmesg` smoke test pod:

```sh
kubectl apply -f 30-test-pod.yaml
kubectl -n gvisor-system wait --for=jsonpath='{.status.phase}'=Succeeded pod/gvisor-smoke-test --timeout=120s
kubectl -n gvisor-system logs gvisor-smoke-test
```

The log output starts with `[ 0.000000] Starting gVisor...`.

5. Deploy the example OpenCode harness in a dedicated harness namespace after creating Secret `opencode-nai-api-key` (containing key `NAI_API_KEY`), ConfigMap `opencode-managed-config` (containing `opencode.json`), and replacing the placeholder image tag with your signed OpenCode v2.4.1 image:

```sh
kubectl apply -n <harness-namespace> -f 40-harness-example.yaml
```

## Remove and restore host config

1. Delete any workloads using `runtimeClassName: gvisor`, then remove the Kubernetes resources and node labels:

```sh
kubectl delete -f 30-test-pod.yaml --ignore-not-found
kubectl delete -f 20-runtimeclass.yaml --ignore-not-found
kubectl delete -f 10-installer-daemonset.yaml --ignore-not-found
kubectl delete -f 00-namespace.yaml --ignore-not-found
kubectl label node <worker-node-name> sandbox.nutanix.io/gvisor-
```

2. On each previously labelled worker node, remove the installed binaries, restore the original containerd configuration, and restart `containerd`:

```sh
# If a drop-in file was written under the containerd imports directory, remove it:
sudo rm -f /etc/containerd/conf.d/99-gvisor.toml

# If /etc/containerd/config.toml was appended directly, restore the backup:
if [ -f /etc/containerd/config.toml.gvisor-bak ]; then
  sudo mv /etc/containerd/config.toml.gvisor-bak /etc/containerd/config.toml
fi

sudo rm -rf /usr/local/bin/runsc \
  /usr/local/bin/containerd-shim-runsc-v1 \
  /usr/local/bin/gvisor-bin \
  /usr/local/bin/.gvisor-version

sudo systemctl restart containerd
```

Adjust the drop-in path if your node's `/etc/containerd/config.toml` `imports` setting pointed to a directory other than `/etc/containerd/conf.d`.

## kind test result

Output from running `./test-kind.sh` against `kindest/node:v1.35.8` (Kubernetes `v1.35.8`, containerd `v2.3.4`):

```text
=== Versions ===
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.35.8
Kustomize Version: v5.7.1
=== Creating kind cluster gvisor-nkp-test (kindest/node:v1.35.8@sha256:07b2536e30b803ed61d1677a79df6115f798ce64c80f9e22f6ed45afd09323c0) ===
Creating cluster "gvisor-nkp-test" ...
 • Ensuring node image (kindest/node:v1.35.8) 🖼️  ...
 ✓ Ensuring node image (kindest/node:v1.35.8) 🖼️
 • Preparing nodes 📦 📦 📦   ...
 ✓ Preparing nodes 📦 📦 📦 
 • Writing configuration 📜  ...
 ✓ Writing configuration 📜
 • Starting control-plane 🕹️  ...
 ✓ Starting control-plane 🕹️
 • Installing CNI 🔌  ...
 ✓ Installing CNI 🔌
 • Installing StorageClass 💾  ...
 ✓ Installing StorageClass 💾
 • Joining worker nodes 🚜  ...
 ✓ Joining worker nodes 🚜
 • Waiting ≤ 2m0s for control-plane = Ready ⏳  ...
 ✓ Waiting ≤ 2m0s for control-plane = Ready ⏳
 • Ready after 9s 💚
Set kubectl context to "kind-gvisor-nkp-test"
You can now use your cluster with:

kubectl cluster-info --context kind-gvisor-nkp-test --kubeconfig /tmp/claude-1000/gvisor-kind/kubeconfig

Thanks for using kind! 😊
Worker containerd: containerd github.com/containerd/containerd/v2 v2.3.4 db8809540e1a7a9da5d518876894933ff55692ab
=== Waiting for worker nodes to be Ready ===
node/gvisor-nkp-test-worker condition met
node/gvisor-nkp-test-worker2 condition met
=== Preparing gvisor-nkp-test-worker2 with version = 3 config and imports drop-in path ===
node/gvisor-nkp-test-worker2 condition met
gvisor-nkp-test-worker root config header: version = 2 (no imports -> append path)
gvisor-nkp-test-worker2 root config header: version = 3, imports = ['/etc/containerd/conf.d/*.toml'] (drop-in path)
=== Labelling worker nodes ===
node/gvisor-nkp-test-worker labeled
node/gvisor-nkp-test-worker2 labeled
=== Applying 00-namespace, 10-installer-daemonset, 20-runtimeclass ===
namespace/gvisor-system created
daemonset.apps/gvisor-installer created
runtimeclass.node.k8s.io/gvisor created
=== Waiting for gvisor-installer DaemonSet (run 1) ===
daemon set "gvisor-installer" successfully rolled out
Installer run 1 initContainer logs:
--- gvisor-nkp-test-worker2 (gvisor-installer-8rdd5) ---
Downloading gVisor 20261207.3 (x86_64) from https://storage.googleapis.com/gvisor/releases/release/20261207.3/x86_64...
gvisor.tar.bz2: OK
Installed gVisor 20261207.3 to /usr/local/bin.
Wrote containerd drop-in /etc/containerd/conf.d/99-gvisor.toml.
Restarting host containerd via nsenter...
--- gvisor-nkp-test-worker (gvisor-installer-8vft7) ---
Downloading gVisor 20261207.3 (x86_64) from https://storage.googleapis.com/gvisor/releases/release/20261207.3/x86_64...
gvisor.tar.bz2: OK
Installed gVisor 20261207.3 to /usr/local/bin.
Backed up /etc/containerd/config.toml to /etc/containerd/config.toml.gvisor-bak.
Appended runsc runtime section (config version 2) to /etc/containerd/config.toml.
Restarting host containerd via nsenter...
=== Verifying containerd config written on both paths ===
gvisor-nkp-test-worker: verified backup exists and v2 section appended.
gvisor-nkp-test-worker2: verified v3 drop-in /etc/containerd/conf.d/99-gvisor.toml written.
=== Running 30-test-pod on gvisor-nkp-test-worker (v2 append path) ===
pod/gvisor-smoke-test created
gvisor-smoke-test dmesg output on gvisor-nkp-test-worker:
[   0.000000] Starting gVisor...
[   0.462267] Letting the watchdogs out...
[   0.811017] Conjuring /dev/null black hole...
[   1.146585] Creating bureaucratic processes...
[   1.216009] Checking naughty and nice process list...
[   1.405271] Verifying that no non-zero bytes made their way into /dev/zero...
[   1.884997] DeFUSEing fork bombs...
[   2.192803] Adversarially training Redcode AI...
[   2.619634] Searching for socket adapter...
[   3.002912] Synthesizing system calls...
[   3.493574] Accelerating teletypewriter to 9600 baud...
[   3.915657] Ready!
=== Running 30-test-pod on gvisor-nkp-test-worker2 (v3 imports drop-in path) ===
pod/gvisor-smoke-test created
gvisor-smoke-test dmesg output on gvisor-nkp-test-worker2:
[   0.000000] Starting gVisor...
[   0.197610] Singleplexing /dev/ptmx...
[   0.462305] Politicking the oom killer...
[   0.659966] DeFUSEing fork bombs...
[   0.936242] Conjuring /dev/null black hole...
[   1.421535] Letting the watchdogs out...
[   1.668470] Segmenting fault lines...
[   1.721714] Accelerating teletypewriter to 9600 baud...
[   1.745672] Synthesizing system calls...
[   1.779817] Creating process schedule...
[   2.256796] Waiting for children...
[   2.721698] Ready!
=== Verifying idempotency (run 2) ===
daemonset.apps/gvisor-installer restarted
daemon set "gvisor-installer" successfully rolled out
Installer run 2 initContainer logs:
--- gvisor-nkp-test-worker2 (gvisor-installer-6ln49) ---
gVisor 20261207.3 binaries already installed; skipping download.
Containerd drop-in /etc/containerd/conf.d/99-gvisor.toml already up to date.
Containerd configuration unchanged; skipping restart.
--- gvisor-nkp-test-worker (gvisor-installer-zwzj6) ---
gVisor 20261207.3 binaries already installed; skipping download.
Containerd config /etc/containerd/config.toml already configures runsc.
Containerd configuration unchanged; skipping restart.
Idempotency verified on gvisor-nkp-test-worker (PID 817, config.toml sha256 4f93195abed7603a6d6ec7251519b5dd5800401be4c3a7811f4aa0ff3e01ad62) and gvisor-nkp-test-worker2 (PID 892, 99-gvisor.toml sha256 dc0f0b599eab662e1265a0c3626db1f0a198440513d52f1a608b2faf4de70c69).
=== Re-running 30-test-pod after run 2 ===
pod "gvisor-smoke-test" deleted from gvisor-system namespace
pod/gvisor-smoke-test created
=== PASS: gVisor RuntimeClass verified on both v2 append and v3 imports/drop-in paths and confirmed idempotent on containerd 2.x ===
=== Cleanup: deleting kind cluster gvisor-nkp-test ===
```

## Known limits

- Syscall and kernel compatibility gaps for build tools: gVisor implements a subset of the Linux syscall ABI and omits or partially implements several kernel subsystems. In-sandbox cgroups track accounting but do not enforce resource limits between processes inside the same sandbox, block device filesystems (`ext3`, `ext4`, `fat32`) cannot be mounted inside the sandbox, `io_uring` is disabled by default with limited support, `iptables` and `nftables` are only partially implemented, KVM cannot be used inside a sandbox, and custom hardware device files other than NVIDIA GPUs and TPUs are unsupported (`https://gvisor.dev/docs/user_guide/compatibility/`). Compilers, test runners, or container build tools that rely on those interfaces can fail under `runsc`.
- Docker-in-Docker: standard Docker-in-Docker does not work under this default gVisor handler or under the non-root, capabilities-dropped harness pod profile. Running `dockerd` inside gVisor requires enabling raw and packet sockets via `runsc` flags (`--net-raw` and `--allow-packet-socket-write`), starting `dockerd` with `--iptables=false --ip6tables=false` (which breaks `docker run --expose`), and using either a `tmpfs` mount at `/var/lib/docker` or `--feature containerd-snapshotter=false` on Docker v29 (`https://gvisor.dev/docs/tutorials/docker-in-gvisor/`). Workloads that need Docker builds require the AHV VM desktop path or daemonless builders rather than DinD inside gVisor.
- Performance overhead: the Sentry userspace kernel adds memory overhead and extra CPU cycles on every system call, and gVisor's userspace network stack (`netstack`) and filesystem interception add latency and reduce throughput on syscall-heavy, I/O-heavy, or network-heavy workloads compared to native `runc` containers (`https://gvisor.dev/docs/architecture_guide/performance/`).
- Flow CNI compatibility with `runsc` networking: gVisor's `netstack` handles TCP/IP inside the Sentry and writes link-layer packets directly to the virtual interface created in the pod network namespace (`https://gvisor.dev/docs/user_guide/networking/`). The NKP 2.19.1 lab ran Cilium 1.19.4, not Flow CNI, so Nutanix Flow CNI and FNS Next-Gen interoperation with `runsc` `netstack` is untested.

## Checked on NKP 2.19.1

Checked on one dedicated NKP 2.19.1 worker (Kubernetes 1.36.2, containerd 2.3.1, Rocky Linux 9.8, SELinux enforcing, Cilium 1.19.4) with gVisor release `20261207.3`:

- Containerd config path is `/etc/containerd/config.toml`.
- Containerd config is `version = 3` with `conf.d/*.toml` imports, so the installer wrote `/etc/containerd/conf.d/99-gvisor.toml`.
- `/usr/local/bin` is writable on the worker node image.
- `containerd` found `containerd-shim-runsc-v1` in `/usr/local/bin`, and gVisor pods started with kernel `4.19.0-gvisor` and the gVisor `dmesg` banner.
- Pod networking and a deny-all Kubernetes `NetworkPolicy` worked with Cilium 1.19.4.

## Not checked

- NKP 2.18.
- Nutanix Flow CNI.
- The node label returning on a replacement node after an NKP upgrade.

## References

- gVisor Installation Guide: https://gvisor.dev/docs/user_guide/install/
- gVisor Containerd Quick Start: https://gvisor.dev/docs/user_guide/containerd/quick_start/
- gVisor Kubernetes Quick Start: https://gvisor.dev/docs/user_guide/quick_start/kubernetes/
- gVisor Application Compatibility: https://gvisor.dev/docs/user_guide/compatibility/
- gVisor Docker in gVisor: https://gvisor.dev/docs/tutorials/docker-in-gvisor/
- gVisor Performance Guide: https://gvisor.dev/docs/architecture_guide/performance/
- gVisor Networking Guide: https://gvisor.dev/docs/user_guide/networking/

## License

Apache License 2.0. See `LICENSE`.
