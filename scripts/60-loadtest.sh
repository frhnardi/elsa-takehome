#!/usr/bin/env bash
# Part 6: monitoring stack + load test through the Ingress.
#   1. kube-prometheus-stack (Prometheus, Grafana, kube-state-metrics)
#   2. make ArgoCD re-render the app chart now that the CRDs exist, so the
#      ServiceMonitor, PrometheusRule and dashboard are deployed
#   3. k6 ramp (loadtest/quote-api.js) while sampling the HPA and placement
#   4. fail unless k6 thresholds pass, the HPA went beyond its minimum and
#      every sample kept >=1 pod on on-demand and none off the app pools
# Results: loadtest/results/ (not committed). Re-runnable.
source "$(dirname "$0")/lib.sh"

KPS_VERSION=96.2.1
RESULTS=/workspace/loadtest/results
PROM="curl -sf -H Host:prometheus.localtest.me ${INGRESS_URL}/api/v1/query --data-urlencode"
mkdir -p "$RESULTS"

log "Installing kube-prometheus-stack ${KPS_VERSION}"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
helm upgrade --install kps prometheus-community/kube-prometheus-stack --version "$KPS_VERSION" \
  -n monitoring --create-namespace -f platform/kube-prometheus-stack-values.yaml \
  --wait --timeout 15m >/dev/null
ok "monitoring stack ready"

log "Waiting for the app's monitoring objects (ArgoCD hard refresh)"
# The app chart renders them only when the CRDs exist. ArgoCD caches
# rendered manifests, so a hard refresh is needed after the CRDs appear.
if ! kubectl -n "$APP_NS" get servicemonitor quote-api >/dev/null 2>&1; then
  kubectl -n argocd annotate app quote-api argocd.argoproj.io/refresh=hard --overwrite >/dev/null
fi
for _ in $(seq 60); do
  kubectl -n "$APP_NS" get servicemonitor quote-api >/dev/null 2>&1 && break; sleep 3
done
kubectl -n "$APP_NS" get servicemonitor quote-api >/dev/null || die "ServiceMonitor not deployed by ArgoCD"

for _ in $(seq 40); do
  up=$($PROM 'query=sum(up{namespace="quote-api"})' 2>/dev/null | jq -r '.data.result[0].value[1] // 0')
  [ "${up:-0}" -ge 3 ] && break; sleep 5
done
[ "${up:-0}" -ge 3 ] || die "Prometheus is not scraping quote-api (up=${up:-0})"
ok "Prometheus scrapes ${up} quote-api pods"

# Start from a settled state so the scale-out is the test's doing.
for _ in $(seq 60); do
  cur=$(kubectl -n "$APP_NS" get hpa quote-api -o jsonpath='{.status.currentReplicas}')
  min=$(kubectl -n "$APP_NS" get hpa quote-api -o jsonpath='{.spec.minReplicas}')
  [ "$cur" = "$min" ] && break
  [ "$_" = 1 ] && log "waiting for the HPA to return to ${min} replicas (now ${cur})"
  sleep 10
done

# --- sampler: HPA + placement every 10 s -----------------------------------
NODEMAP=$(kubectl get nodes -o json | jq -c '[.items[] | {key: .metadata.name, value: (.metadata.labels["acme.io/capacity"] // "none")}] | from_entries')
sample() {
  local hpa pods
  hpa=$(kubectl -n "$APP_NS" get hpa quote-api -o json)
  pods=$(kubectl -n "$APP_NS" get pods -l "$APP_SELECTOR" -o json)
  jq -rn --argjson h "$hpa" --argjson p "$pods" --argjson n "$NODEMAP" --arg t "$1" '
    [$p.items[] | select(.metadata.deletionTimestamp == null)] as $live
    | [$live[] | select(.status.phase == "Running") | $n[.spec.nodeName]] as $caps
    | [$t,
       ($h.status.currentMetrics[0].resource.current.averageUtilization // 0 | tostring) + "%",
       $h.status.desiredReplicas, $h.status.currentReplicas,
       ([$caps[] | select(. == "spot")] | length),
       ([$caps[] | select(. == "on-demand")] | length),
       ([$caps[] | select(. != "spot" and . != "on-demand")] | length),
       ([$live[] | select(.status.phase == "Pending")] | length)]
    | @tsv'
}
{
  printf 't_s\tcpu\tdesired\tcurrent\tspot\ton_demand\tother\tpending\n'
  start=$(date +%s)
  while :; do sample $(( $(date +%s) - start )); sleep 10; done
} > "$RESULTS/scaling.tsv" &
SAMPLER=$!
trap 'kill $SAMPLER 2>/dev/null || true' EXIT

log "Running k6 (about 7 min). Grafana: http://grafana.localtest.me:${INGRESS_PORT}/d/quote-api"
set +e
k6 run --no-color loadtest/quote-api.js -e BASE_URL="$INGRESS_URL" \
  --summary-export "$RESULTS/summary.json" 2>&1 | tee "$RESULTS/k6.txt" \
  | grep -E 'http_req_duration|http_req_failed|http_reqs|✓|✗|thresholds'
K6_RC=${PIPESTATUS[0]}
set -e
sleep 10; kill $SAMPLER 2>/dev/null || true

log "Scaling and placement samples ($RESULTS/scaling.tsv)"
expand -t 10 "$RESULTS/scaling.tsv"

read -r MAX_CUR MIN_OD MAX_OTHER < <(awk -F'\t' 'NR>1 {
    if ($4>m) m=$4; if (min=="" || $6<min) min=$6; if ($7>o) o=$7 }
  END {print m+0, min+0, o+0}' "$RESULTS/scaling.tsv")
ALERT=$($PROM 'query=ALERTS{alertname="QuoteApiLatencyHigh"}' | jq -r '.data.result[0].metric.alertstate // "inactive"')

echo
echo "  k6 thresholds        : $([ $K6_RC = 0 ] && echo pass || echo "FAIL (exit $K6_RC)")"
echo "  max replicas         : $MAX_CUR (HPA minimum $min)"
echo "  min pods on on-demand: $MIN_OD"
echo "  pods off app pools   : $MAX_OTHER"
echo "  QuoteApiLatencyHigh  : $ALERT"
[ "$K6_RC" = 0 ]        || die "k6 thresholds failed"
[ "$MAX_CUR" -gt "$min" ] || die "HPA never scaled beyond $min"
[ "$MIN_OD" -ge 1 ]     || die "a sample had no pod on on-demand"
[ "$MAX_OTHER" = 0 ]    || die "pods ran outside the spot/on-demand pools"
ok "load test passed"
