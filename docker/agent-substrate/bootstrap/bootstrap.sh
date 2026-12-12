#!/usr/bin/env bash
# Agent Substrate's identity pools and API auth config. kubectl-ate generates the keys, so
# Flux can't; each step is skipped when its Secret/ConfigMap already exists, so reruns are
# safe (to rotate a pool, delete its Secret and rerun).
#
# Runs as the image entrypoint (the agent-substrate-bootstrap Job) and from `just
# substrate-bootstrap` on a workstation. Env:
#   KUBECTL_ATE        kubectl-ate binary (default: kubectl-ate on PATH)
#   CREATE_NAMESPACES  "true" creates the two namespaces first (workstation only; in the
#                      cluster Flux creates them)
set -euo pipefail

ate="${KUBECTL_ATE:-kubectl-ate}"
pods_ns="podcertificate-controller-system"
ate_ns="ate-system"

if [ "${CREATE_NAMESPACES:-false}" = true ]; then
  for ns in "$ate_ns" "$pods_ns"; do
    kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
  done
fi

exists() { kubectl -n "$1" get "$2" "$3" >/dev/null 2>&1; }

pool() { # <name> <namespace> <key-type>
  if exists "$2" secret "$1"; then return; fi
  "$ate" admin make-ca-pool --ca-id=1 --key-type="$3" --name="$1" --secret-namespace="$2"
}

for p in service-dns-ca-pool postgres-ca-pool pod-identity-ca-pool; do
  pool "$p" "$pods_ns" ED25519
done
pool actor-id-ca-pool "$ate_ns" ED25519
pool egress-mitm-ca-pool "$ate_ns" ECDSAP256

if ! exists "$ate_ns" secret actor-id-jwt-pool; then
  "$ate" admin make-jwt-pool --key-id=1 --name=actor-id-jwt-pool --secret-namespace="$ate_ns"
fi

if ! exists "$ate_ns" secret actor-id-ca-certs; then
  root=$(kubectl -n "$ate_ns" get secret actor-id-ca-pool -o jsonpath='{.data.pool}' | base64 --decode \
    | jq -r '.CAs[0].RootCertificateDER' | base64 --decode | openssl x509 -inform der -outform pem)
  kubectl -n "$ate_ns" create secret generic actor-id-ca-certs --from-literal=ca.crt="$root"
fi

# Trust the cluster's own service-account issuer (kind: https://kubernetes.default.svc.cluster.local).
issuer=$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)
authn=$(printf 'jwtProviders:\n- name: kubernetes\n  issuer: %s\n  audiences: [api.ate-system.svc]\n  certificateAuthorityFile: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt\n  discoveryTokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token\n' "$issuer")
kubectl -n "$ate_ns" create configmap ate-api-authentication --from-literal=authentication.yaml="$authn" \
  --dry-run=client -o yaml | kubectl apply -f -
