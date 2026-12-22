# Cluster-ops recipes (`just cluster ...`) from the dantofa platform devbox plugin.
import '.just/cluster.just'

ate_version := "v1.0.0"

# The six reconcile roots, applied in dependency order by the deploy recipes.
roots := "flux/agents-base.yaml flux/agentgateway.yaml flux/agentgateway-config.yaml flux/substrate.yaml flux/kagent.yaml flux/agents.yaml"

# Deploy the agent stack to the local kind cluster
deploy-local:
  #!/usr/bin/env bash
  set -euo pipefail
  dctl local cluster push --name agent
  just substrate-bootstrap
  just apply-roots OCIRepository

# Deploy the agent stack to the DOKS cluster KUBECONFIG points at (${DOKS_CLUSTER:-doks}).
# Needs DIGITALOCEAN_ACCESS_TOKEN (dctl reads it directly): `bws run -- just deploy-doks`.
# Snapshots go to a dedicated Spaces bucket <cluster>-agent-snapshots with a bucket-scoped key,
# not the in-cluster rustfs the kind deploy uses.
deploy-doks:
  #!/usr/bin/env bash
  set -euo pipefail
  cluster="${DOKS_CLUSTER:-doks}"
  bucket="${cluster}-agent-snapshots"
  dctl flux source create agent --type git
  just substrate-bootstrap
  # Mint the bucket-scoped key (idempotent; rerun rotates it). `link` stores it with the
  # platform's key names; atelet reads the AWS_* names.
  dctl digitalocean space link "$bucket" --cluster "$cluster" --namespace ate-system \
    --secret-name agent-spaces-link --configmap-name agent-spaces-target --secret-format barman
  kubectl -n ate-system create secret generic kagent-spaces-credentials \
    --from-literal=AWS_ACCESS_KEY_ID="$(kubectl -n ate-system get secret agent-spaces-link -o jsonpath='{.data.ACCESS_KEY_ID}' | base64 -d)" \
    --from-literal=AWS_SECRET_ACCESS_KEY="$(kubectl -n ate-system get secret agent-spaces-link -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d)" \
    --dry-run=client -o yaml | kubectl apply -f -
  # The roots substitute these (optional ConfigMap; the kind defaults live in the manifests).
  kubectl -n flux-system create configmap agent-vars \
    --from-literal=snapshot_bucket="$bucket" \
    --from-literal=snapshot_endpoint="$(kubectl -n ate-system get configmap agent-spaces-target -o jsonpath='{.data.endpoint}')" \
    --from-literal=snapshot_region="$(kubectl -n ate-system get configmap agent-spaces-target -o jsonpath='{.data.region}')" \
    --from-literal=snapshot_path_style=false \
    --from-literal=snapshot_secret=kagent-spaces-credentials \
    --from-literal=rustfs_enabled=false \
    --dry-run=client -o yaml | kubectl apply -f -
  just apply-roots GitRepository cluster

# Apply the roots, filling the two values kubectl would not substitute: ${source_kind}, the kind
# of our own `agent` source (not cluster-vars' source_kind, which is the platform's), and
# ${gateway_api_crds_root}, the Kustomization agentgateway waits on for the Gateway API CRDs.
apply-roots source_kind gateway_api_crds_root='gateway-api-crds':
  #!/usr/bin/env bash
  set -euo pipefail
  export source_kind={{source_kind}} gateway_api_crds_root={{gateway_api_crds_root}}
  for f in {{roots}}; do envsubst '${source_kind} ${gateway_api_crds_root}' < "$f"; echo; done | kubectl apply -f -

# Agent Substrate's identity pools and API auth config (scripts/substrate-bootstrap.sh).
# kubectl-ate generates the keys, so Flux can't; each step is skipped when it already
# exists, so reruns are safe (to rotate a pool, delete its Secret and rerun).
substrate-bootstrap:
  #!/usr/bin/env bash
  set -euo pipefail
  ate=".cache/kubectl-ate-{{ate_version}}"
  if [ ! -x "$ate" ]; then
    mkdir -p .cache
    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    arch=$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')
    url="https://github.com/kagent-dev/substrate/releases/download/{{ate_version}}/kubectl-ate-$os-$arch"
    curl -fsSL -o "$ate.tmp" "$url"
    echo "$(curl -fsSL "$url.sha256" | cut -d' ' -f1)  $ate.tmp" | sha256sum -c -
    chmod +x "$ate.tmp"
    mv "$ate.tmp" "$ate"
  fi
  KUBECTL_ATE="$PWD/$ate" CREATE_NAMESPACES=true scripts/substrate-bootstrap.sh

# Gate: Flux healthy, kagent and its database up and the agentgateway Gateway programmed
verify:
  #!/usr/bin/env bash
  set -euo pipefail
  timeout="${FLUX_TIMEOUT:-15m}"
  kubectl -n flux-system wait kustomization/agents-base kustomization/agentgateway kustomization/agentgateway-config kustomization/substrate kustomization/kagent kustomization/agents --for=condition=Ready --timeout="$timeout"
  kubectl -n agent wait cluster.postgresql.cnpg.io/kagent-db --for=condition=Ready --timeout="$timeout"
  kubectl -n agentgateway-system wait gateway/agentgateway-proxy --for=condition=Programmed --timeout="$timeout"

lint: yamllint actionlint shellcheck kubeconform

yamllint:
  #!/usr/bin/env bash
  echo "== yamllint"
  yamllint flux .github .yamllint

actionlint:
  #!/usr/bin/env bash
  echo "== actionlint"
  actionlint

hadolint:
  #!/usr/bin/env bash
  echo "== hadolint"
  find . -name Dockerfile -not -path './.devbox/*' -not -path './node_modules/*' -print0 | xargs -0 -r hadolint

shellcheck:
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

kubeconform:
  #!/usr/bin/env bash
  set -euo pipefail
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
