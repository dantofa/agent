# The agent-substrate-bootstrap Job's image: kubectl-ate plus the tools bootstrap.sh uses.
# Build context is this directory.
FROM alpine:3.22

# renovate: datasource=github-releases depName=kagent-dev/substrate
ARG KUBECTL_ATE_VERSION=v1.0.0

# pipefail for the `uname | sed` below (busybox ash supports it).
SHELL ["/bin/ash", "-o", "pipefail", "-c"]
WORKDIR /tmp
# Alpine packages are not version-pinned: the base image tag pins the release they come
# from, and Renovate bumps that.
# hadolint ignore=DL3018
RUN apk add --no-cache bash curl jq openssl kubectl \
  && arch=$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/') \
  && base="https://github.com/kagent-dev/substrate/releases/download/${KUBECTL_ATE_VERSION}" \
  && curl -fsSLO "${base}/kubectl-ate-linux-${arch}" \
  && curl -fsSLO "${base}/kubectl-ate-linux-${arch}.sha256" \
  && sha256sum -c "kubectl-ate-linux-${arch}.sha256" \
  && install -m 0755 "kubectl-ate-linux-${arch}" /usr/local/bin/kubectl-ate \
  && rm -f /tmp/kubectl-ate-*

WORKDIR /

COPY bootstrap.sh /usr/local/bin/bootstrap.sh

USER 65532:65532
ENTRYPOINT ["/usr/local/bin/bootstrap.sh"]
