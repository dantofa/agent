# Cluster-ops recipes (`just cluster ...`) from the dantofa platform devbox plugin.
import '.just/cluster.just'

# Deploy the agent stack to the local kind cluster
deploy:
  #!/usr/bin/env bash
  set -euo pipefail
  dctl local cluster push --name agent
  just substrate-bootstrap
  kubectl apply -f flux/agent.yaml -f flux/agent-substrate.yaml -f flux/agent-gateway.yaml -f flux/agent-models.yaml -f flux/agent-kagent.yaml

# Agent Substrate's identity pools and API auth config, from the same script the
# agent-substrate-bootstrap image runs (docker/agent-substrate/bootstrap). kubectl-ate
# generates the keys, so Flux can't; each step is skipped when it already exists, so reruns
# are safe (to rotate a pool, delete its Secret and rerun).
substrate-bootstrap:
  #!/usr/bin/env bash
  set -euo pipefail
  # Keep in step with KUBECTL_ATE_VERSION in the bootstrap Dockerfile.
  version=$(sed -nE 's/^ARG KUBECTL_ATE_VERSION=(.*)/\1/p' docker/agent-substrate/bootstrap/Dockerfile)
  ate=".cache/kubectl-ate-$version"
  if [ ! -x "$ate" ]; then
    mkdir -p .cache
    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    arch=$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')
    curl -fsSL -o "$ate" "https://github.com/kagent-dev/substrate/releases/download/$version/kubectl-ate-$os-$arch"
    chmod +x "$ate"
  fi
  KUBECTL_ATE="$PWD/$ate" CREATE_NAMESPACES=true docker/agent-substrate/bootstrap/bootstrap.sh

# Gate: Flux healthy, kagent and its database up and the agentgateway Gateway programmed
verify:
  #!/usr/bin/env bash
  set -euo pipefail
  timeout="${FLUX_TIMEOUT:-15m}"
  kubectl -n flux-system wait kustomization/agent kustomization/agent-substrate kustomization/agent-gateway kustomization/agent-kagent --for=condition=Ready --timeout="$timeout"
  kubectl -n agent wait cluster.postgresql.cnpg.io/kagent-db --for=condition=Ready --timeout="$timeout"
  kubectl -n agentgateway-system wait gateway/agentgateway-proxy --for=condition=Programmed --timeout="$timeout"

# Static checks: shellcheck (scripts and this justfile's own recipes), yamllint, actionlint,
# hadolint, and kubeconform over every kustomization and Flux root. kubeconform fetches CRD
# schemas from the datreeio catalog; kinds it has none for (Substrate's WorkerPool) are skipped.
lint:
  #!/usr/bin/env bash
  set -euo pipefail
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT

  echo "== shellcheck"
  mapfile -t scripts < <(find . -name '*.sh' -not -path './.devbox/*' -not -path './.just/*' -not -path './node_modules/*' -not -path './.cache/*')
  # This justfile's shebang recipes (not the imported cluster module's), one file each.
  dump=$(just --dump --dump-format json)
  while IFS= read -r name; do
    jq -r --arg n "$name" '.recipes[$n].body | map(map(select(type == "string")) | join("")) | join("\n")' <<<"$dump" > "$tmp/$name.sh"
    scripts+=("$tmp/$name.sh")
  done < <(jq -r '.recipes | to_entries[] | select(.value.shebang and (.key | startswith("cluster") | not)) | .key' <<<"$dump")
  shellcheck "${scripts[@]}"

  echo "== yamllint"
  yamllint flux .github .yamllint

  echo "== actionlint"
  actionlint

  echo "== hadolint"
  find . -name Dockerfile -not -path './.devbox/*' -not -path './node_modules/*' -print0 | xargs -0 -r hadolint

  echo "== kubeconform"
  catalog='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{{{.Group}}/{{{{.ResourceKind}}_{{{{.ResourceAPIVersion}}.json'
  for dir in flux/*/; do
    [ -f "$dir/kustomization.yaml" ] || continue
    echo "$dir"
    kubectl kustomize "$dir" | kubeconform -strict -summary -ignore-missing-schemas \
      -schema-location default -schema-location "$catalog" -
  done
  echo "flux roots"
  kubeconform -strict -summary -ignore-missing-schemas \
    -schema-location default -schema-location "$catalog" flux/*.yaml
