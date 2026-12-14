#!/usr/bin/env bash
# Wait until the `bootstrap` compose service has finished creating the cluster.
# `docker compose up -d` returns immediately; this is the sync point.
source "$(dirname "$0")/lib.sh"

log "Waiting for cluster bootstrap (first run takes ~2 min)"
bootstrap=$(compose_container bootstrap)
[ -n "$bootstrap" ] || die "no bootstrap container found: run 'docker compose up -d'"

for _ in $(seq 1 200); do
  state=$(docker inspect "$bootstrap" --format '{{.State.Status}} {{.State.ExitCode}}')
  case "$state" in
    "exited 0") break ;;
    exited*)
      docker logs --tail 40 "$bootstrap" >&2
      die "bootstrap failed ($state); logs above. Re-run with: docker compose up -d bootstrap" ;;
  esac
  sleep 3
done
[ "${state:-}" = "exited 0" ] || die "bootstrap still running after 10 min: docker compose logs bootstrap"
ok "bootstrap finished"

kubectl get nodes -L acme.io/capacity -L acme.io/node-type
