# Sourced by every numbered script.
#
# The scripts need kubectl/helm/k6/terraform, which live in the toolbox
# container. When a script is started on the host (./scripts/20-deploy.sh),
# this file re-runs it inside the toolbox, so the reviewer needs nothing but
# Docker installed.
set -euo pipefail

_caller="${BASH_SOURCE[1]}"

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
