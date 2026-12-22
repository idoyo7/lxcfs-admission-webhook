#!/usr/bin/env bash
#
# Reproduce, or prove fixed, the "mutated container cannot restart after an
# LXCFS DaemonSet roll" bug in a throwaway kind cluster.
#
#   hack/repro-stale-subpath.sh --image ghcr.io/idoyo7/lxcfs:7.0.0-4 --expect broken
#   hack/repro-stale-subpath.sh --build --expect fixed
#
# An --image that exists in the local docker is loaded into the cluster.
#
# What it does:
#   1. creates a one-node kind cluster and installs only the chart's DaemonSet
#   2. runs a Pod shaped exactly like one the webhook has mutated
#   3. control: restarts its container BEFORE any roll; this must work
#   4. replaces the DaemonSet Pod
#   5. checks that the still-running container reads LXCFS values again
#   6. restarts the container and reports whether it comes back
#
# "fixed" means both 5 and 6 worked; "broken" means 6 did not.
#
# It uses its own kubeconfig, so your current kubectl context is never read
# or changed. The cluster is deleted on exit unless --keep is given.
#
# Exit status: 0 the outcome matched --expect, 1 it did not, 2 the lab itself
# failed (which says nothing about the bug).
#
# Needs: docker, kind, kubectl, helm. The node installs python3 with apt,
# because lxcfs-mount.sh requires it and the kind node image has none.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
IMAGE="ghcr.io/idoyo7/lxcfs:7.0.0-4"
EXPECT="broken"
BUILD=false
KEEP=false
# Random, not $$: a reused PID could name a cluster an earlier --keep left.
CLUSTER="lxcfs-subpath-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
CREATED=false
APP_IMAGE="${APP_IMAGE:-busybox:1.37}"
RESTART_TIMEOUT="${RESTART_TIMEOUT:-60}"

usage() { awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
lab_fail() { echo "LAB ERROR: $*" >&2; exit 2; }
step() { printf '\n== %s\n' "$*"; }

while (($#)); do
  case $1 in
  --image) IMAGE=${2:?}; shift 2 ;;
  --build) BUILD=true; shift ;;
  --expect) EXPECT=${2:?}; shift 2 ;;
  --keep) KEEP=true; shift ;;
  -h | --help) usage ;;
  *) echo "unknown argument: $1" >&2; usage 2 >&2 ;;
  esac
done
[[ "$EXPECT" == broken || "$EXPECT" == fixed ]] || lab_fail "--expect takes broken or fixed"
for tool in docker kind kubectl helm; do
  command -v "$tool" >/dev/null || lab_fail "$tool not found"
done

WORK=$(mktemp -d)
export KUBECONFIG="$WORK/kubeconfig"
NODE="${CLUSTER}-control-plane"

cleanup() {
  local rc=$?
  if [[ "$KEEP" == true ]]; then
    echo "kept: KUBECONFIG=$KUBECONFIG  (kind delete cluster --name $CLUSTER)"
  else
    if [[ "$CREATED" == true ]]; then
      kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 ||
        echo "WARN: could not delete kind cluster $CLUSTER" >&2
    fi
    if [[ "$BUILD" == true ]]; then
      docker rmi "$IMAGE" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK"
  fi
  exit "$rc"
}
trap cleanup EXIT
# Without this a failing lab command would exit 1, which means "the outcome
# did not match" to a caller.
trap 'lab_fail "command failed at line $LINENO"' ERR

if [[ "$BUILD" == true ]]; then
  IMAGE="lxcfs-repro:$CLUSTER"
  step "build $IMAGE"
  # shellcheck disable=SC1091
  . "$ROOT/lxcfs-image/.env"
  docker build -q -t "$IMAGE" --build-arg "LXCFS_VERSION=$LXCFS_VERSION" "$ROOT/lxcfs-image"
fi

step "create cluster $CLUSTER"
kind create cluster --name "$CLUSTER" --wait 120s
CREATED=true
docker exec "$NODE" sh -c 'command -v python3 >/dev/null ||
  { apt-get update -qq && apt-get install -y -qq python3-minimal; } >/dev/null 2>&1'
if docker image inspect "$IMAGE" >/dev/null 2>&1; then
  kind load docker-image "$IMAGE" --name "$CLUSTER"
fi

step "install the LXCFS DaemonSet ($IMAGE)"
kubectl create namespace lxcfs
helm template lxcfs "$ROOT/charts/lxcfs-admission-webhook" -n lxcfs \
  --show-only templates/daemonset.yaml \
  --set "lxcfs.image.repository=${IMAGE%:*}" \
  --set-string "lxcfs.image.tag=${IMAGE##*:}" \
  --set lxcfs.image.pullPolicy=IfNotPresent >"$WORK/ds.yaml"
kubectl apply -f "$WORK/ds.yaml"
kubectl -n lxcfs rollout status ds/lxcfs-daemonset --timeout=180s

step "run a Pod with the mounts cmd/volume.go injects"
{
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: victim
  annotations:
    mutating.lxcfs-admission-webhook.io/status: mutated
spec:
  terminationGracePeriodSeconds: 0
  containers:
    - name: app
      image: ${APP_IMAGE}
      command: [sleep, "1000000"]
      resources: {limits: {memory: 128Mi, cpu: 100m}}
      volumeMounts:
EOF
  for f in proc/cpuinfo proc/diskstats proc/loadavg proc/meminfo proc/stat \
    proc/swaps proc/uptime sys/devices/system/cpu/online; do
    echo "        - {name: lxcfs, mountPath: /$f, subPath: lxcfs/$f, readOnly: true}"
  done
  cat <<EOF
        - {name: lxcfs, mountPath: /var/lib/lxc/, readOnly: true, mountPropagation: HostToContainer}
  volumes:
    - name: lxcfs
      hostPath: {path: /var/lib/lxc/, type: DirectoryOrCreate}
EOF
} >"$WORK/pod.yaml"
# The default ServiceAccount is created asynchronously.
for _ in {1..30}; do
  kubectl get serviceaccount default >/dev/null 2>&1 && break
  sleep 1
done
kubectl apply -f "$WORK/pod.yaml"
kubectl wait --for=condition=Ready pod/victim --timeout=120s

mem_total() { kubectl exec victim -- head -1 /proc/meminfo 2>&1 | tr -s ' ' | tail -n 1 || true; }

subpath_devices() {
  docker exec "$NODE" awk \
    '/volume-subpaths/ && / - fuse.lxcfs / {n[$3]++} END {for (d in n) print "  dev " d ": " n[d] " bind(s)"}' \
    /proc/1/mountinfo
}

# Stop the container behind kubelet's back, as an OOM kill would, and wait
# for a new one. Returns 1, with $WHY set, if it never comes up.
WHY=""
restart_container() {
  local before after state id i
  before=$(kubectl get pod victim -o 'jsonpath={.status.containerStatuses[0].restartCount}')
  id=$(docker exec "$NODE" crictl ps -q --name '^app$')
  [[ -n "$id" ]] || lab_fail "could not find the running container"
  # Explicit, because set -e is off inside a function called from if or ||.
  docker exec "$NODE" crictl stop -t 0 "$id" >/dev/null || lab_fail "crictl stop failed"
  for ((i = 0; i < RESTART_TIMEOUT; i++)); do
    after=$(kubectl get pod victim -o 'jsonpath={.status.containerStatuses[0].restartCount}')
    state=$(kubectl get pod victim -o 'jsonpath={.status.containerStatuses[0].state.running.startedAt}')
    if [[ -n "$state" ]] && ((after > before)); then
      return 0
    fi
    sleep 1
  done
  # From events, not from the container's waiting reason: kubelet alternates
  # that between the real error and a generic CrashLoopBackOff.
  WHY=$(kubectl get events --field-selector involvedObject.name=victim,type=Warning \
    -o 'jsonpath={range .items[*]}{.reason}: {.message}{"; "}{end}')
  return 1
}

step "control: restart the container before any roll"
echo "MemTotal before: $(mem_total)"
restart_container || lab_fail "container did not restart even without a roll: $WHY"
[[ "$(mem_total)" == "MemTotal: 131072 kB" ]] || lab_fail "LXCFS is not serving the Pod: $(mem_total)"
echo "ok, $(mem_total)"
subpath_devices

step "replace the DaemonSet Pod"
OLD=$(kubectl -n lxcfs get pod -l app=lxcfs-daemonset -o 'jsonpath={.items[0].metadata.name}')
kubectl -n lxcfs delete pod "$OLD" --timeout=120s
kubectl -n lxcfs rollout status ds/lxcfs-daemonset --timeout=180s
RUNNING_MEM=$(mem_total)
echo "running container after the roll: $RUNNING_MEM"
echo "live mount: $(docker exec "$NODE" awk '$5 == "/var/lib/lxc/lxcfs" {print $3}' /proc/1/mountinfo)"
echo "volume-subpaths binds:"
subpath_devices

step "restart the container after the roll"
# So that only errors from this restart can count as the bug.
kubectl delete events --all >/dev/null
if restart_container; then
  RESULT=fixed
  MEM=$(mem_total)
  echo "container came back, $MEM"
  subpath_devices
  # Coming back with the node's own /proc is not a fix.
  [[ "$MEM" == "MemTotal: 131072 kB" ]] || RESULT="unvirtualized"
  [[ "$RUNNING_MEM" == "MemTotal: 131072 kB" ]] || RESULT="running container not restored"
else
  # Only this error is the bug; anything else says nothing about it.
  [[ "$WHY" == *"failed to prepare subPath"* ]] || lab_fail "container did not come back, for another reason: $WHY"
  RESULT=broken
  echo "container did not come back within ${RESTART_TIMEOUT}s"
  echo "  $WHY"
fi

printf '\nRESULT: %s (expected %s)\n' "$RESULT" "$EXPECT"
[[ "$RESULT" == "$EXPECT" ]] || exit 1
