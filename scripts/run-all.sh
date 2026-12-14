#!/usr/bin/env bash
# Run every numbered task script in order. 99-teardown.sh is excluded.
source "$(dirname "$0")/lib.sh"

for s in /workspace/scripts/[0-8][0-9]-*.sh; do
  log "Running $(basename "$s")"
  bash "$s"
done
log "All scripts finished"
