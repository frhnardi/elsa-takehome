#!/usr/bin/env bash
# Part 2: install Argo CD, then let Argo CD deploy quote-api from this repo's
# Helm chart (charts/quote-api). There is no `helm install` of the app itself.
source "$(dirname "$0")/lib.sh"

ARGOCD_CHART_VERSION=10.20.9

log "Installing Argo CD (chart $ARGOCD_CHART_VERSION)"
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
helm repo update argo >/dev/null
helm upgrade --install argocd argo/argo-cd --version "$ARGOCD_CHART_VERSION" \
  --namespace argocd --create-namespace \
  --values argocd/values.yaml \
  --wait --timeout 10m >/dev/null
ok "Argo CD running"

log "Registering Argo CD Applications"
kubectl apply -f argocd/apps/
wait_app descheduler

# Make Argo CD fetch Git now and wait for the exact commit on main, so the
# script never reports success while an older image is still running.
REPO=$(kubectl -n argocd get application quote-api -o jsonpath='{.spec.source.repoURL}')
HEAD=$(git ls-remote "$REPO" refs/heads/main | cut -f1)
kubectl -n argocd annotate application quote-api argocd.argoproj.io/refresh=normal --overwrite >/dev/null
wait_app quote-api "$HEAD"
kubectl -n "$APP_NS" rollout status deploy/quote-api --timeout=300s

log "Waiting for the HPA minimum of 3 ready replicas"
for _ in $(seq 1 60); do
  ready=$(kubectl -n "$APP_NS" get deploy quote-api -o jsonpath='{.status.readyReplicas}')
  [ "${ready:-0}" -ge 3 ] && break
  sleep 3
done
[ "${ready:-0}" -ge 3 ] || die "only ${ready:-0} ready replicas"
kubectl -n "$APP_NS" get hpa quote-api

log "Placement"
placement_report
[ "$BAD_COUNT" -eq 0 ] || die "$BAD_COUNT pod(s) outside the spot/on-demand pools"
if [ "$OD_COUNT" -ge 1 ]; then
  ok "$OD_COUNT replica(s) on on-demand, the rest on spot"
else
  # The descheduler restores this within ~1 min if a previous scale-down or
  # drain left the on-demand node empty.
  log "No replica on on-demand yet, waiting for the descheduler"
  for _ in $(seq 1 30); do sleep 5; placement_report >/dev/null; [ "$OD_COUNT" -ge 1 ] && break; done
  placement_report
  [ "$OD_COUNT" -ge 1 ] || die "no replica on the on-demand node"
fi

log "Calling the service through the ingress"
for _ in 1 2 3 4 5; do
  curl -fsS --max-time 5 "$INGRESS_URL/api/quote"
done

cat <<MSG

  From your host:
    curl http://localhost:${INGRESS_PORT}/api/quote
    Argo CD UI: http://argocd.localtest.me:${INGRESS_PORT}  (user: admin)
    password:   ./scripts/argocd-password.sh
MSG
