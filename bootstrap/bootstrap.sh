#!/usr/bin/env bash
# Cluster bootstrap. Runs as the one-shot `bootstrap` compose service on every
# `docker compose up`, so every step here must be idempotent.
#
#   1. create (or restart) the k3d cluster: 1 server + 4 agents
#   2. attach the toolbox container(s) to the k3d network
#   3. write an in-network kubeconfig to the shared volume
#   4. wait for nodes + core add-ons, then run troubleshoot/prepare.sh once
#
# scripts/00-wait-cluster.sh waits for this container to exit 0.
set -euo pipefail

CLUSTER="${CLUSTER_NAME:-takehome}"
AGENTS="${AGENTS:-4}"
K3S_IMAGE="${K3S_IMAGE:-rancher/k3s:v1.36.7-k3s1}"
INGRESS_PORT="${INGRESS_PORT:-8088}"
API_PORT="${API_PORT:-6550}"

NET="k3d-${CLUSTER}"
SERVER="k3d-${CLUSTER}-server-0"
KUBE_DIR=/root/.kube

log() { echo "[bootstrap] $(date +%H:%M:%S) $*"; }

# --- 0. host limits --------------------------------------------------------
# Every k3s node runs containerd + kubelet, each holding inotify instances.
# The common kernel default (128 per user, shared by ALL containers on the
# host) runs out with 5 nodes plus other workloads: containerd then fails
# with "too many open files" and the node never becomes Ready. Raise it to
# 512 if lower (not persistent: reset on host reboot). Needs a privileged
# container, which Docker already allows here (k3d nodes are privileged).
min_inotify=512
cur=$(cat /proc/sys/fs/inotify/max_user_instances)
if [ "$cur" -lt "$min_inotify" ]; then
  log "raising host fs.inotify.max_user_instances $cur -> $min_inotify"
  docker run --rm --privileged --entrypoint sysctl "$(docker inspect "$(hostname)" --format '{{.Config.Image}}')" \
    -w "fs.inotify.max_user_instances=$min_inotify" >/dev/null
  # After a host reboot the node containers restart on their own, before this
  # runs, and a node whose containerd already failed stays broken. Restart
  # the cluster once so every node starts under the new limit.
  if k3d cluster get "$CLUSTER" >/dev/null 2>&1; then
    log "restarting cluster '$CLUSTER' under the new limit"
    k3d cluster stop "$CLUSTER"
  fi
fi

# --- 1. cluster -------------------------------------------------------------
if k3d cluster get "$CLUSTER" >/dev/null 2>&1; then
  log "cluster '$CLUSTER' exists, making sure it is started"
  # After a host reboot the nodes restart on their own, and k3d's load
  # balancer can come up before the node names resolve (nginx: "host not
  # found in upstream"); k3d then gives up after 30 s. A retry succeeds.
  for attempt in 1 2 3; do
    k3d cluster start "$CLUSTER" --wait --timeout 300s && break
    [ "$attempt" = 3 ] && exit 1
    log "cluster start failed (attempt $attempt), retrying in 10 s"
    sleep 10
  done
else
  # Kubernetes >= 1.35 kubelet refuses to start on cgroup v1 hosts
  # (failCgroupV1 defaults to true). WSL2 and older distros can still run
  # Docker on cgroup v1, so opt out there only; cgroup v2 hosts are untouched.
  extra=()
  if [ "$(docker info --format '{{.CgroupVersion}}')" = "1" ]; then
    log "Docker host uses cgroup v1: setting kubelet fail-cgroupv1=false"
    extra+=(--k3s-arg "--kubelet-arg=fail-cgroupv1=false@server:*"
            --k3s-arg "--kubelet-arg=fail-cgroupv1=false@agent:*")
  fi
  log "creating cluster '$CLUSTER' ($AGENTS agents, $K3S_IMAGE)"
  k3d cluster create "$CLUSTER" "${extra[@]}" \
    --image "$K3S_IMAGE" \
    --agents "$AGENTS" \
    --api-port "$API_PORT" \
    --port "${INGRESS_PORT}:80@loadbalancer" \
    --k3s-arg "--tls-san=${SERVER}@server:0" \
    --kubeconfig-update-default=false \
    --kubeconfig-switch-context=false \
    --wait --timeout 300s
fi

# --- 2. network -------------------------------------------------------------
# k3d nodes are sibling containers on the host's Docker. The toolbox reaches
# the API server by joining the k3d network instead of going through the host.
PROJECT=$(docker inspect "$(hostname)" \
  --format '{{index .Config.Labels "com.docker.compose.project"}}')
for c in $(hostname) $(docker ps -q \
    --filter "label=com.docker.compose.project=${PROJECT}" \
    --filter "label=com.docker.compose.service=toolbox"); do
  if docker inspect "$c" --format '{{json .NetworkSettings.Networks}}' | grep -q "\"${NET}\""; then
    log "container $c already on $NET"
  else
    log "connecting container $c to $NET"
    docker network connect "$NET" "$c"
  fi
done

# --- 3. kubeconfig ----------------------------------------------------------
mkdir -p "$KUBE_DIR"
k3d kubeconfig get "$CLUSTER" \
  | sed -E "s#server: https://[^[:space:]]+#server: https://${SERVER}:6443#" \
  > "${KUBE_DIR}/config.tmp"
chmod 600 "${KUBE_DIR}/config.tmp"
mv "${KUBE_DIR}/config.tmp" "${KUBE_DIR}/config"

# --- 4. nodes + add-ons -----------------------------------------------------
want=$((AGENTS + 1))
log "waiting for $want nodes to register"
# The API server may still be starting (right after a cluster restart):
# kubectl failing here must mean "not yet", not abort the script.
for _ in $(seq 1 60); do
  have=$(kubectl get nodes --no-headers 2>/dev/null | wc -l || true)
  [ "$have" -ge "$want" ] && break
  sleep 3
done
# After a restart, nodes keep their old Ready=True until the kubelet
# reports again, so wait for a fresh Ready rather than trusting the first
# answer; retry while the API is flapping.
for attempt in $(seq 1 12); do
  kubectl wait --for=condition=Ready node --all --timeout=30s >/dev/null 2>&1 && break
  [ "$attempt" = 12 ] && { kubectl get nodes; exit 1; }
  sleep 5
done
kubectl get nodes

log "waiting for coredns and traefik"
kubectl -n kube-system rollout status deploy/coredns --timeout=180s
for _ in $(seq 1 60); do
  kubectl -n kube-system get deploy/traefik >/dev/null 2>&1 && break
  sleep 3
done
kubectl -n kube-system rollout status deploy/traefik --timeout=180s

# Platform overrides for k3s-bundled components (HA ingress, see the file).
kubectl apply -f /workspace/platform/k3s/
kubectl -n kube-system rollout status deploy/traefik --timeout=180s

# prepare.sh says "run ONCE". It is idempotent (--overwrite), but we still
# only run it when the GPU node is not labeled yet, to honour that contract.
if [ -n "$(kubectl get nodes -l acme.io/node-type=gpu -o name)" ]; then
  log "nodes already prepared, skipping troubleshoot/prepare.sh"
else
  log "running troubleshoot/prepare.sh"
  sh /workspace/troubleshoot/prepare.sh
fi

kubectl get nodes -L acme.io/capacity -L acme.io/node-type
log "cluster ready"
