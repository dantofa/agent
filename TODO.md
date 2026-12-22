# TODO — dantofa.agent (agentic software factory)

Status: exploration. Facts about third-party projects are from web searches and memory;
items marked **(verify)** need confirming against current docs before we depend on them.

## Stack overview ("kagent stack")

Goal: a software factory on a dantofa platform cluster. Work comes in (issue/spec), a coding
agent edits and tests code in an isolated checkout, and a PR comes out. We extend it as a
product, run it on our own repos (trusted code), with minute-scale jobs, and swap models
(Claude, DeepSeek, others) interchangeably.

```
issue/spec ──> kagent Agent (type: BYO) ──A2A──> adapter ──> harness (Claude Code first)
                                                                  │
                                              model calls (Anthropic-compatible)
                                                                  ▼
                                                 agentgateway ──> Claude / DeepSeek / …
```

| Layer           | Choice                                                                        | Platform convention it must follow                               |
| --------------- | ----------------------------------------------------------------------------- | ---------------------------------------------------------------- |
| Agent framework | kagent; coding agent is a BYO agent (serves A2A)                              | Flux reconcile root, `dantofa.dev/tenant` namespace label        |
| Harness (first) | Claude Code, headless, behind the adapter                                     | non-root, requests + memory limit, no `:latest`                  |
| Model access    | agentgateway as the single model endpoint                                     | provider keys via ESO/Bitwarden                                  |
| State           | kagent on external CNPG Postgres (bundled DB disabled)                        | CNPG `Cluster` in our root, barman archiving, `enablePodMonitor` |
| Isolation       | hardened containers first (trusted code); gVisor / Agent Substrate deferred   | restricted Pod Security                                          |
| Observability   | OTel GenAI traces to the platform's Alloy receiver; ServiceMonitor/PodMonitor | no app-shipped Prometheus/Loki/Tempo                             |

Design rule: the adapter interface is harness-agnostic (task in: repo, ref, instructions,
model; result out: branch, PR, summary), so other harnesses can be added later.

## Why Claude Code first

- Mature headless harness, so the POC tests the pipeline instead of the agent.
- Routed through agentgateway from day one (`ANTHROPIC_BASE_URL`), which keeps the model seam open.
- Anthropic does not support non-Claude models through a gateway **(verify current terms)**.
  Fair model comparisons later use a neutral harness (Pi, Deep Agents, OpenHands, mini-swe-agent).

## TODO — POC

- [x] Refresh the platform skill (`devbox shell`) — local copy lacks the Postgres section
- [x] CNPG `Cluster` for kagent declared in `flux/agents-base/database.yaml` (not yet deployed)
- [x] `.trivyignore-cluster` entries added for the postgres image and barman sidecar (trivy scan of both images)
- [ ] Re-scan and drop `.trivyignore-cluster` entries on each Postgres image bump; ask the platform to bump plugin-barman-cloud for PyJWT/certifi (CVE-2026-102268, CVE-2026-144304); confirm with `just cluster verify image-scan` on a real cluster
- [x] Gateway API CRDs: shipped by the platform (dantofa/platform#122, v1.7.0, standard channel); our vendored copy is removed. Our agentgateway root must `dependsOn: [{name: gateway-api-crds, namespace: flux-system}]`; verify v1.7.0 against the agentgateway release we install
- [x] agentgateway 1.8.1 deployed (`flux/agentgateway`, Gateway in `flux/agentgateway-config`) with a DeepSeek backend (`flux/agentgateway-config`, key `DEEPSEEK_TOKEN` via ESO); a request to `/deepseek` returned 200. The backend needs an explicit `path: /chat/completions`. Images scanned, 0 CRITICALs; ServiceMonitor/PodMonitor enabled
- [ ] Claude backend: create the bws secret `ANTHROPIC_API_KEY`, then add an `anthropic` AgentgatewayBackend and route (no key in Bitwarden yet)
- [ ] Deploy kagent 1.0.2 (Helm OCI `ghcr.io/kagent-dev/kagent/helm/kagent`). The chart no longer takes a DB `url`: it needs two login secrets (`database.postgres.ownerConnectionStringSecretRef`, `readWriteConnectionStringSecretRef`) and roles `kagent_owner` / `kagent_readwrite` with logins `kagent_owner_user` / `kagent_readwrite_user` and schema `kagent`, created by kagent's `postgressetup/setup.sql` run as a DB admin. Plan that setup on `kagent-db` (CNPG managed roles plus a setup Job or post-init SQL)
- [ ] kagent 1.0.2 has built-in Agent Substrate support (`substrateWorkerPool`, `harnesses` incl. a Claude runtime, `config.substrate`, all off by default); read it when we reach the sandbox item below
- [ ] Build the adapter: A2A server that runs headless Claude Code on a repo, runs tests, pushes a branch, opens a PR
- [ ] Register it as a kagent BYO agent **(verify port and card path)**
- [ ] Check Claude Code in a restricted pod (writable home, non-root)
- [ ] Emit OTel GenAI spans; confirm they reach Tempo
- [ ] End-to-end: one issue-to-PR task on local kind
- [ ] Wire `just` recipes and a verify gate (`just cluster verify health` plus an agent smoke test)

## TODO — SSO for the kagent UI (Zitadel)

Goal: expose the kagent dashboard, or only the agent chat route, on local and prod behind
Zitadel OIDC. Zitadel is deployed by `dantofa.auth` at `auth.${base_domain}`.

What we found (kagent chart 1.0.2, Traefik, Zitadel):

- The platform's Traefik has no OIDC middleware, and the DOKS ingress class is
  `cloudflare-tunnel`, where Traefik `Middleware` does nothing. So use oauth2-proxy as the
  reverse proxy behind a plain `Ingress`, as `dantofa.scout/docs/public-access.md` designs it.
- The kagent chart bundles an `oauth2-proxy` subchart (`oauth2-proxy.enabled: true`). It
  fronts the `kagent-ui` Service (port 8080) on 4180, with a branded login page and
  `skip-jwt-bearer-tokens` for API clients. Values to set: `config.existingSecret`
  (keys `client-id`, `client-secret`, `cookie-secret`), `OIDC_ISSUER_URL`, `OIDC_REDIRECT_URL`.
- `config.server.auth.mode: trusted-proxy` makes the controller take the user from the
  bearer JWT (claim `sub` by default). It does **not** verify the signature, so only
  oauth2-proxy may reach the UI and controller Services (NetworkPolicy, not optional).
  In that mode `X-User-Id` no longer selects the user, so A2A curl tests need a bearer token.
- The UI is a static app on nginx. Its only forwards to the controller are `/api/`, `/a2a/`,
  `/mcp` and `/.well-known/jwks.json`; everything else is static files. The chart has no
  option to narrow them further.
- The UI uses `/oauth2/userinfo` and `/oauth2/start`, which the subchart provides.

Open questions:

- Chat route only: the chart gives the whole dashboard. Narrowing needs an allowlist of the
  `/api/` gRPC-web methods the chat page uses (seen in controller logs: `SessionService`,
  `AgentService`, `HarnessService`, `A2AService/SendStreamingMessage`). **(verify against
  the browser's network calls; needs an extra nginx or Traefik layer)**
- Zitadel emits roles as a map claim (`urn:zitadel:iam:org:project:roles`) and only with the
  project-audience scope. **(verify oauth2-proxy `--allowed-group` accepts it; otherwise a
  Zitadel Action to flatten it)**
- Local kind: pods resolve `auth.local.dantofa.dev` to their own loopback and do not trust
  the local CA. Use `--skip-oidc-discovery` with in-cluster token/JWKS URLs, or a CoreDNS
  rewrite plus `--provider-ca-file`. Prefer testing on a DOKS preview.
- Cost control: each admitted user can spend the DeepSeek key. Per-user limits belong in an
  agentgateway `rateLimit` policy.

Steps:

- [ ] Zitadel client: a `Terraform` object using `flux/terraform/zitadel-app` from `dantofa.auth` (`name: kagent`, role `kagent-user`, redirect `https://${base_domain}/kagent/oauth2/callback`); copy `client_id`/`client_secret` from `kagent-outputs` into the oauth2-proxy secret (ESO) plus a generated cookie secret
- [ ] Decide the public path: `${base_domain}/kagent` (set `ui.basePath`) versus a dedicated host
- [ ] Enable `oauth2-proxy` and `trusted-proxy` in `flux/kagent/release.yaml`; Ingress points at oauth2-proxy
- [ ] NetworkPolicy: `kagent-ui` and `kagent-controller` reachable only from oauth2-proxy (and the in-cluster callers kagent needs, such as Substrate); confirm the CNI enforces it with a probe pod
- [ ] Update the A2A smoke test to send a bearer token instead of `X-User-Id`
- [ ] Decide dashboard versus chat-only; if chat-only, add the `/api/` method allowlist
- [ ] Verify gates in `just verify`: unauthenticated `GET /` returns 302 to Zitadel; the controller Service is unreachable from another namespace; a user without `kagent-user` is refused after login
- [ ] Per-user rate limit on the gateway if needed

## TODO — later

- [ ] Second model (DeepSeek) through agentgateway; compare tool-calling behavior
- [ ] Neutral harness for fair model comparison (Pi, Deep Agents, OpenHands, mini-swe-agent)
- [ ] Sandbox layer if needed (gVisor / Agent Substrate; provider constraints from earlier discussion)
  - [ ] Research Agent Substrate's install model (runtime class, controller) and how it launches workloads **(verify)**
  - [ ] Check whether kagent can start agent pods with a custom runtime class; if not, have the adapter create the sandboxes **(verify)**
  - [ ] Check the Kyverno tenant baseline against substrate pods; ask the platform for an exception or a separate namespace if needed
  - [ ] Pick a provider with gVisor support (DOKS has none; GKE has it natively)
  - [ ] Keep the harness and workspace inside the adapter boundary until then, so the substrate can sit behind the adapter without changing the A2A interface or the kagent registration
- [ ] Preview / prod bootstrap

## Evaluation framework: Harbor (first iteration)

Purpose: measure pass rate, cost per resolved task and time per task across stacks (harness x
model), on public benchmarks and on private tasks built from our own repos.

Choice: Harbor. It is built for agents running in containers, which matches the adapter
design, and it hosts Terminal-Bench 2.0 and SWE-Bench Pro as datasets
(`harbor run -d ...`). A task is an instruction, a Docker image, tests, a reference solution
and a time limit, and agents are external processes, so a harness is judged as it really runs.

Known risks to settle early:

- Smaller ecosystem than general eval frameworks; reporting and scoring options may be thin **(verify)**.
- How Harbor runs against our cluster, versus beside it on a runner, is unclear **(verify)**.
- Built-in adapters for specific harnesses (Claude Code etc.) are unconfirmed **(verify)**; we may write our own agent adapter.

Criteria for the first iteration:

1. Can it drive our adapter (A2A) or a harness subprocess unchanged?
2. Can it run our private task set beside the public benchmarks?
3. Does it capture token cost and time per task, or can it join with our gateway data?
4. Can it run on or beside local kind without special infrastructure?

## TODO — evaluation setup

- [ ] Read Harbor docs: task format, agent interface, environment providers, result output **(verify)**
- [ ] Run a public benchmark subset (a Terminal-Bench subset or SWE-Bench Pro sample) with mini-swe-agent as the baseline, to validate the pipeline
- [ ] Wrap Claude Code (or our adapter) as a Harbor agent and run the same subset
- [ ] Build a private task set in Harbor's task format from our own repos (pre-fix commit, issue text, PR tests as the grader)
- [ ] Wire cost: per-request tokens from agentgateway plus GenAI span attributes, tagged by model and stack
- [ ] Report format: pass rate, cost per resolved task, time per task, per stack and per model
- [ ] Run candidate stacks (Claude Code first; others later) on the same tasks
- [ ] Add a `just` recipe to run the evals
