# Toolbox image: every CLI the scripts need, pinned.
# Binaries come from each project's official image (multi-arch, so the same
# Dockerfile builds on amd64 and arm64) instead of curl | sh installers.
ARG K3D_VERSION=5.9.0
ARG KUBECTL_VERSION=v1.36.8
ARG HELM_VERSION=4.3.3
ARG TERRAFORM_VERSION=1.17.3
ARG K6_VERSION=2.4.0
ARG DOCKER_CLI_VERSION=29-cli

FROM ghcr.io/k3d-io/k3d:${K3D_VERSION} AS k3d
FROM registry.k8s.io/kubectl:${KUBECTL_VERSION} AS kubectl
FROM alpine/helm:${HELM_VERSION} AS helm
FROM hashicorp/terraform:${TERRAFORM_VERSION} AS terraform
FROM grafana/k6:${K6_VERSION} AS k6
FROM docker:${DOCKER_CLI_VERSION} AS docker

FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates curl jq git gettext-base procps \
 && rm -rf /var/lib/apt/lists/*

COPY --from=k3d       /bin/k3d                /usr/local/bin/k3d
COPY --from=kubectl   /bin/kubectl            /usr/local/bin/kubectl
COPY --from=helm      /usr/bin/helm           /usr/local/bin/helm
COPY --from=terraform /bin/terraform          /usr/local/bin/terraform
COPY --from=k6        /usr/bin/k6             /usr/local/bin/k6
COPY --from=docker    /usr/local/bin/docker   /usr/local/bin/docker

# Marks "we are inside the toolbox" so scripts/lib.sh does not re-exec.
ENV IN_TOOLBOX=1 \
    KUBECONFIG=/root/.kube/config
WORKDIR /workspace
# Runs as root on purpose: it drives k3d through the host's Docker socket,
# which is root-equivalent no matter what USER is set, and it is a local-only
# tool that never runs in the cluster. The app image does run as non-root.
# nosemgrep: dockerfile.security.missing-user.missing-user
CMD ["sleep", "infinity"]
