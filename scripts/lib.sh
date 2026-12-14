# Sourced by every numbered script.
#
# The scripts need kubectl/helm/k6/terraform, which live in the toolbox
# container. When a script is started on the host (./scripts/20-deploy.sh),
# this file re-runs it inside the toolbox, so the reviewer needs nothing but
# Docker installed.
set -euo pipefail

_caller="${BASH_SOURCE[1]:-$0}"

if [ "${IN_TOOLBOX:-}" != "1" ]; then
  cd "$(dirname "$_caller")/.."
  if [ -z "$(docker compose ps -q toolbox 2>/dev/null)" ]; then
    echo "toolbox container is not running: run 'docker compose up -d' first" >&2
    exit 1
  fi
  tty=-T
  if [ -t 0 ] && [ -t 1 ]; then tty=; fi
  exec docker compose exec $tty toolbox bash "/workspace/scripts/$(basename "$_caller")" "$@"
fi

cd /workspace

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ✓ %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m  ✗ %s\033[0m\n' "$*" >&2; exit 1; }

# Compose project of the container we are running in, to find sibling services.
compose_project() {
  docker inspect "$(hostname)" --format '{{index .Config.Labels "com.docker.compose.project"}}'
}

# Container id of a sibling compose service (including stopped ones).
compose_container() {
  docker ps -aq \
    --filter "label=com.docker.compose.project=$(compose_project)" \
    --filter "label=com.docker.compose.service=$1" | head -n1
}

CLUSTER_NAME="${CLUSTER_NAME:-takehome}"
INGRESS_PORT="${INGRESS_PORT:-8088}"

APP_NS=quote-api
APP_SELECTOR=app.kubernetes.io/name=quote-api
# In-network address of the k3d load balancer, i.e. the same listener the
# host reaches on localhost:$INGRESS_PORT.
INGRESS_URL="http://k3d-${CLUSTER_NAME}-serverlb"

# Wait until an Argo CD Application is Synced + Healthy. With a second
# argument, also wait until the synced Git revision is exactly that commit
# (otherwise "Synced" can still mean "synced to the commit before the last
# CI tag bump", since Argo CD only polls Git every 60 s).
wait_app() {
  local app=$1 want_rev=${2:-} sync health rev
  for _ in $(seq 1 100); do
    sync=$(kubectl -n argocd get application "$app" -o jsonpath='{.status.sync.status}' 2>/dev/null || true)
    health=$(kubectl -n argocd get application "$app" -o jsonpath='{.status.health.status}' 2>/dev/null || true)
    rev=$(kubectl -n argocd get application "$app" -o jsonpath='{.status.sync.revision}' 2>/dev/null || true)
    if [ "$sync" = "Synced" ] && [ "$health" = "Healthy" ] && { [ -z "$want_rev" ] || [ "$rev" = "$want_rev" ]; }; then
      ok "$app: Synced / Healthy${want_rev:+ at ${rev:0:12}}"; return 0
    fi
    sleep 6
  done
  kubectl -n argocd get application "$app" -o yaml | sed -n '/^status:/,$p' | head -40 >&2
  die "$app not Synced/Healthy after 10 min (sync=$sync health=$health)"
}

# Print running app pods with their node's capacity type. Sets OD_COUNT and
# BAD_COUNT (pods on a node that is neither spot nor on-demand).
placement_report() {
  OD_COUNT=0; BAD_COUNT=0
  printf '  %-32s %-24s %s\n' POD NODE CAPACITY
  while read -r pod node; do
    cap=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.acme\.io/capacity}')
    printf '  %-32s %-24s %s\n' "$pod" "$node" "${cap:-<none>}"
    case "$cap" in
      on-demand) OD_COUNT=$((OD_COUNT + 1)) ;;
      spot) ;;
      *) BAD_COUNT=$((BAD_COUNT + 1)) ;;
    esac
  done < <(kubectl -n "$APP_NS" get pods -l "$APP_SELECTOR" --field-selector status.phase=Running -o json \
             | jq -r '.items[] | select(.metadata.deletionTimestamp == null) | "\(.metadata.name) \(.spec.nodeName)"')
  # Terminating pods (still "Running" during preStop) are left out on purpose.
}
