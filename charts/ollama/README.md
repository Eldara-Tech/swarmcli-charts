# ollama

[Ollama](https://ollama.com) self-hosted LLM server for Docker Swarm. Runs models
**offline** on your own node — prompts and data never leave the box. Serves the Ollama HTTP
API on port **11434** and stores pulled models under `/root/.ollama` on a node-local Swarm
volume, so it is a **single-replica, node-pinned** service. GPU acceleration is opt-in.

## Installing

```bash
# Default: publish the API on the swarm at :11434 (plain HTTP — see Exposure).
swarmcli charts install ollama swarmcli-charts/ollama
```

Pull a model once it is running (data persists in the volume):

```bash
# by service task, on any swarm node:
docker exec $(docker ps -q -f name=ollama_ollama) ollama pull llama3
```

## Persistence & node pinning

Models live on the node-local named volume `ollama-data` at `/root/.ollama`. Because a Swarm
volume is node-local, the service is pinned to the node holding the data via a label —
label exactly **one** node before installing:

```bash
docker node update --label-add ollama-data=true <node>
```

Set `persistence.nodeLabel: ""` to skip the pin (e.g. a single-node swarm), or
`persistence.enabled: false` for an ephemeral instance (models re-pull on restart). To store
models under a host directory instead of a Docker volume, set an absolute
`persistence.volumePath` (bind mount; acknowledged as `host-mount` in `Chart.yaml`).

## Exposure

Ollama has **no built-in authentication** — see [Protecting the API](#protecting-the-api)
for the opt-in API key. Choose how it is reached with `exposure.mode`:

- **`published`** (default) — publishes `publish.port` (11434) directly on the swarm. Reach it
  at `http://<node>:11434`. Only do this on a trusted network.
- **`traefik`** — Traefik deploy labels on `exposure.network`, TLS at the edge, routed for
  `ingress.host`. The `traefik.*` defaults match the [traefik](../traefik) chart in this repo
  (entrypoints `http`/`https`, cert resolver `le`, constraint label `traefik-public`, redirect
  middleware `https-redirect`); override them for your own Traefik. Turn on `auth.enabled`
  if it faces anything untrusted.
- **`none`** — no port, no labels; the service sits on `exposure.network` so your own reverse
  proxy or other stacks reach it as `ollama:11434` (e.g. an [openclaw](../openclaw) gateway
  pointed at `http://ollama:11434`).

`traefik` and `none` attach the service to the external overlay `exposure.network`
(`traefik-public` by default), declared in `requirements.yaml` with `autoCreate: false` —
provision it with the traefik chart / your operator. `published` mode needs no external
network.

## Protecting the API

`auth.enabled: true` puts an API key in front of Ollama. A `gateway` service
([Caddy](https://caddyserver.com), `auth.image`) answers `401` unless a request carries
`Authorization: Bearer <key>`, removes that header, and streams the request on to Ollama. That
header is what the API-key field of Open WebUI, OpenClaw, Continue and the OpenAI SDKs sends.

Create the key as an external Swarm secret first (`auth.secretName`, default `ollama_api_key`):

```bash
openssl rand -hex 32 | docker secret create ollama_api_key -
swarmcli charts install ollama swarmcli-charts/ollama --set auth.enabled=true
```

The gateway takes Ollama's place in every exposure mode: it publishes `publish.port`, carries
the Traefik labels (and `labels`), and joins `exposure.network`. It runs beside Ollama, under
the same placement constraints. Ollama itself keeps only the stack's internal network, so
nothing on the swarm's networks reaches it without the key — in-swarm clients included, which
dial `http://<release>_gateway:11434` instead of `ollama:11434`.

To keep a keyless path for trusted in-swarm clients such as Open WebUI, set
`auth.keylessNetwork.enabled: true`. Ollama itself then also joins that overlay
(`ollama-internal` by default; swarmcli creates it if missing). Stacks that join it dial
`http://<release>_ollama:11434` without the key, while the published port and the Traefik route
still require it. Everything on that network skips the key, so the render refuses
`exposure.network` as its name.

```bash
curl -H "Authorization: Bearer $KEY" https://ollama.example.com/api/tags
```

In Open WebUI, set the connection's API key; with an OpenAI SDK, pass it as `api_key` with
`base_url` set to `https://ollama.example.com/v1`. The `ollama` CLI cannot send a key at all, so
run it inside the task (`docker exec … ollama pull`) as above.

- The key is compared exactly, as the whole secret minus a trailing newline. Generate it as
  above.
- `published` mode is still plain HTTP, so the key crosses the network in clear text. Use
  `traefik` mode (TLS at the edge) for anything beyond a trusted network.
- To rotate the key, create a new secret and upgrade with your values plus
  `--set auth.secretName=<new>` (an upgrade starts from the chart defaults, so pass `-f` too);
  Swarm secrets are immutable.
- A browser page calling the API directly fails: its CORS preflight carries no key, so the
  gateway answers it with 401. Use a server-side client such as Open WebUI.
- Turning `auth.enabled` on for an existing `published` release fails with `port '11434' is
  already in use`: the port changes hands within one deploy, which Swarm refuses. Free it
  first, then upgrade: `docker service update --publish-rm 11434 <release>_ollama`.
- Turning `auth.enabled` off again leaves the gateway running, because an upgrade never
  removes a service, and its port and Traefik routers then collide with Ollama's. Remove it
  before that upgrade: `docker service rm <release>_gateway`.

## GPU (NVIDIA)

Set `gpu.enabled: true` to request a GPU. In Docker **Swarm** a GPU is scheduled as a
**generic resource**, not via `--gpus` / `deploy.resources.reservations.devices` — that
Compose form validates but is a **silent no-op under `docker stack deploy`** (Ollama would
quietly fall back to CPU). This chart renders the Swarm-native form:

```yaml
resources:
  reservations:
    generic_resources:
      - discrete_resource_spec:
          kind: NVIDIA-GPU     # gpu.kind — must match the node advertisement below
          value: 1             # gpu.count
```

The swarm node must **advertise** the GPU first, or the task stays `Pending`:

1. Install the [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
   and make `nvidia` the default runtime.
2. Advertise the GPU to the daemon in `/etc/docker/daemon.json`, then restart Docker:
   ```json
   { "node-generic-resources": ["NVIDIA-GPU=GPU-<uuid>"] }
   ```
   (`<uuid>` from `nvidia-smi -a | grep UUID`.) The `kind` before `=` must equal `gpu.kind`.
3. Pin the service to that node (`persistence.nodeLabel`) so it schedules where the GPU is.

## Offline (no cloud)

Recent Ollama can route to hosted **cloud models** on `ollama.com`. Since the point of this
chart is running models on your own node, `offline: true` (the default) sets
`OLLAMA_NO_CLOUD`, which blocks all cloud routing — nothing leaves the box. Set
`offline: false` to allow cloud/remote models (or override `OLLAMA_NO_CLOUD` via `extraEnv`).

## Preload models

By default the server starts empty and you pull models yourself (`docker exec … ollama pull
llama3`). To have the stack come up with models already present, list them in `models`:

```yaml
models:
  - llama3.2:3b
  - qwen2.5-coder:7b
```

This renders a one-shot `model-init` sidecar (`modelInitImage`, `curlimages/curl` by default)
that waits for the API and `POST /api/pull`s each model, then exits (`restart_policy:
condition: none`). It shares Ollama's network, so it reaches the server as `ollama:<service.port>`.
Pulls are large — the first deploy takes as long as the downloads. Empty `models` (the
default) renders no sidecar.

## Values

| Key | Default | Description |
|-----|---------|-------------|
| `image.repository` | `ollama/ollama` | Container image |
| `image.tag` | `""` | Image tag — defaults to `appVersion` in Chart.yaml |
| `replicas` | `1` | Pinned to 1 (stateful, node-local volume) |
| `persistence.enabled` | `true` | Persist models to a named volume |
| `persistence.volumeName` | `ollama-data` | Named volume mounted at `/root/.ollama` |
| `persistence.volumePath` | `""` | Absolute host path — bind-mount instead of the named volume |
| `persistence.nodeLabel` | `ollama-data` | Node label the service is pinned to (`""` = no pin) |
| `exposure.mode` | `published` | `published` \| `traefik` \| `none` |
| `exposure.network` | `traefik-public` | External ingress overlay (traefik & none modes) |
| `auth.enabled` | `false` | Put the API-key gateway in front of Ollama (see Protecting the API) |
| `auth.secretName` | `ollama_api_key` | External Swarm secret holding the key |
| `auth.image` | pinned in values.yaml | Gateway image (Caddy). Kept fresh by Renovate. |
| `auth.keylessNetwork.enabled` | `false` | Also attach Ollama to a keyless overlay for trusted in-swarm clients |
| `auth.keylessNetwork.name` | `ollama-internal` | That overlay (created if missing; must not be `exposure.network`) |
| `ingress.host` | `ollama.example.com` | Host for the Traefik router (proxied modes) |
| `ingress.tls` | `true` | Terminate TLS at the edge (traefik mode) |
| `traefik.certResolver` | `le` | Traefik cert resolver |
| `traefik.entrypoints.http` / `.https` | `http` / `https` | Traefik entrypoint names |
| `traefik.constraintLabel` | `traefik-public` | Swarm-provider discovery constraint label |
| `traefik.redirectMiddleware` | `https-redirect` | HTTP→HTTPS middleware (when `ingress.tls`) |
| `traefik.routerName` | `""` | Router/service object base name (`""` = release name) |
| `publish.port` | `11434` | Host port in `published` mode |
| `publish.mode` | `ingress` | `ingress` (routing mesh) or `host` (pinned node) |
| `service.port` | `11434` | Container API port (LB / publish / dial target) |
| `placement.constraints` | `[]` | Extra scheduling constraints (the gateway shares Ollama's, data pin included) |
| `resources.limits.memory` | `""` | Optional memory limit, e.g. `"16G"` |
| `resources.reservations.memory` | `""` | Optional memory reservation (scheduler places on a node with this free), e.g. `"4G"` |
| `gpu.enabled` | `false` | Reserve a GPU via Swarm generic resources |
| `gpu.kind` | `NVIDIA-GPU` | Generic-resource kind (matches the node advertisement) |
| `gpu.count` | `1` | Number of GPUs to reserve |
| `offline` | `true` | Set `OLLAMA_NO_CLOUD` to block cloud/remote models (fully offline) |
| `models` | `[]` | Models to preload on deploy via a one-shot init sidecar |
| `modelInitImage` | pinned in values.yaml | Image for the preload sidecar (needs curl). Kept fresh by Renovate. |
| `extraEnv` | `{}` | Extra env vars, e.g. `OLLAMA_KEEP_ALIVE` (`OLLAMA_HOST` is bound to `0.0.0.0:<service.port>` automatically; override here) |
| `healthcheck.enabled` | `true` | `ollama list` liveness probe |
| `healthcheck.monitor` | `3m` | Rollout watch window. Must cover `startPeriod + interval x retries` (150s) — see below |
| `labels` | `{}` | Extra deploy labels (on the gateway when `auth.enabled`) |

### Why `healthcheck.monitor` exists

Swarm watches a task for `update_config.monitor` **after creating it**, and only a
failure inside that window counts against the rollout. Leave it unset and swarm
applies a 5s default — so a container that takes longer than that to be declared
unhealthy never fails the deploy: the rollout is reported complete and the task
quietly restart-loops. `swarmcli charts lint` warns when `monitor` is shorter
than `start_period + interval x retries`.

**Raise it if you raise the healthcheck values above**, or the lint will tell you.
