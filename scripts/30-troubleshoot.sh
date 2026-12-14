#!/usr/bin/env bash
# Part 3: apply the fixed troubleshoot manifests and run the provided verifier.
# Idempotent: works on a fresh cluster and on top of broken-app.yaml.
source "$(dirname "$0")/lib.sh"

[ -n "$(kubectl get nodes -l acme.io/node-type=gpu -o name)" ] \
  || die "nodes not prepared: troubleshoot/prepare.sh has not run (bootstrap does it)"

log "Applying troubleshoot/fixed-app.yaml"
kubectl apply -f troubleshoot/fixed-app.yaml

log "Running troubleshoot/verify.sh"
# verify.sh uses `kubectl get endpoints`, which prints a deprecation warning
# since Kubernetes 1.33; hide only that line.
sh troubleshoot/verify.sh 2> >(grep -v 'v1 Endpoints is deprecated' >&2) | tee /tmp/verify.out
tail -n 1 /tmp/verify.out | grep -qx PASS || die "verify.sh did not print PASS"
ok "troubleshoot/verify.sh: PASS"
