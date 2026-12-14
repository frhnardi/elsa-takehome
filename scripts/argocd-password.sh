#!/usr/bin/env bash
# Print the initial Argo CD admin password (local demo cluster only).
source "$(dirname "$0")/lib.sh"
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
