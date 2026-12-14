#!/usr/bin/env bash
# Delete the k3d cluster. Its node containers live on the host's Docker, so
# `docker compose down` alone would leave them (and ports 8088/6550) behind.
# Afterwards: docker compose down -v
source "$(dirname "$0")/lib.sh"

if k3d cluster get "$CLUSTER_NAME" >/dev/null 2>&1; then
  log "Deleting k3d cluster $CLUSTER_NAME"
  k3d cluster delete "$CLUSTER_NAME"
else
  ok "cluster $CLUSTER_NAME does not exist"
fi
echo "Now run: docker compose down -v"
