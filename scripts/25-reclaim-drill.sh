#!/usr/bin/env bash
# Part 2: spot reclaim drill.
#
# Drains a spot node that runs quote-api pods while a client keeps calling the
# service through the ingress, shows the pods rescheduling, counts failed
# requests, then uncordons the node.
#
# A drain is what actually happens on AWS when a spot interruption notice
# arrives: the Node Termination Handler (or Karpenter) cordons and drains the
# node inside the 2-minute warning, honouring PodDisruptionBudgets.
source "$(dirname "$0")/lib.sh"

LOG=/tmp/drill-requests.log
RATE_SLEEP=0.2   # ~5 requests/s from one client

kubectl -n "$APP_NS" get deploy quote-api >/dev/null 2>&1 || die "quote-api not deployed: run ./scripts/20-deploy.sh first"

# Spot node currently running the most app pods.
NODE=$(kubectl -n "$APP_NS" get pods -l "$APP_SELECTOR" --field-selector status.phase=Running \
         -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
       | sort | uniq -c | sort -rn \
       | while read -r _ n; do
           [ "$(kubectl get node "$n" -o jsonpath='{.metadata.labels.acme\.io/capacity}')" = spot ] && { echo "$n"; break; }
         done)
[ -n "$NODE" ] || die "no quote-api pod on a spot node to reclaim"

cleanup() {
  [ -n "${LOOP_PID:-}" ] && kill "$LOOP_PID" 2>/dev/null || true
  kubectl uncordon "$NODE" >/dev/null 2>&1 && ok "uncordoned $NODE"
}
trap cleanup EXIT

log "Before: spot node $NODE will be reclaimed"
placement_report

log "Starting client: GET $INGRESS_URL/api/quote every ${RATE_SLEEP}s"
: > "$LOG"
( while :; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$INGRESS_URL/api/quote" || true)
    echo "$(date +%T) $code" >> "$LOG"
    sleep "$RATE_SLEEP"
  done ) &
LOOP_PID=$!
sleep 3

log "Reclaim: cordon + drain $NODE"
START=$(date +%s)
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=180s 2>&1 \
  | grep -E 'cordoned|evicting pod quote-api|evicted|drained' | sed 's/^/  /'

log "Waiting for replacements to be Ready"
for _ in $(seq 1 60); do
  ready=$(kubectl -n "$APP_NS" get deploy quote-api -o jsonpath='{.status.readyReplicas}')
  want=$(kubectl -n "$APP_NS" get deploy quote-api -o jsonpath='{.spec.replicas}')
  pending=$(kubectl -n "$APP_NS" get pods -l "$APP_SELECTOR" --field-selector status.phase=Pending -o name | wc -l)
  [ "${ready:-0}" -ge "$want" ] && [ "$pending" -eq 0 ] && break
  sleep 2
done
ok "$ready/$want ready, $pending pending, $(( $(date +%s) - START ))s after the drain started"

log "Rescheduling events"
kubectl -n "$APP_NS" get events --field-selector reason=Scheduled --sort-by=.eventTime \
  -o custom-columns=TIME:.eventTime,MESSAGE:.message --no-headers | tail -n 4 | sed 's/^/  /'

log "After"
placement_report
on_drained=$(kubectl -n "$APP_NS" get pods -l "$APP_SELECTOR" --field-selector "spec.nodeName=$NODE,status.phase=Running" -o name | wc -l)

sleep 5   # keep the client running a little after recovery
kill "$LOOP_PID" 2>/dev/null; wait "$LOOP_PID" 2>/dev/null || true; LOOP_PID=

total=$(wc -l < "$LOG")
failed=$(awk '$2 != "200"' "$LOG" | wc -l)
log "Client result: $total requests, $failed failed"
awk '$2 != "200"' "$LOG" | head -n 10 | sed 's/^/  /'

[ "$on_drained" -eq 0 ] || die "$on_drained pod(s) still on $NODE"
[ "$OD_COUNT" -ge 1 ]   || die "no replica left on on-demand"
[ "$BAD_COUNT" -eq 0 ]  || die "pod(s) landed outside the spot/on-demand pools"
[ "$failed" -eq 0 ]     || die "$failed request(s) failed during the reclaim"
ok "service answered every request while $NODE was reclaimed"
# cleanup (trap) uncordons the node. Pods are not moved back automatically;
# the descheduler only steps in if the on-demand guarantee is violated.
