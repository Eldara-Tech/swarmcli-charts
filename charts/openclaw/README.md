# openclaw

[OpenClaw](https://openclaw.ai) — a self-hosted personal AI assistant — packaged as a
Docker Swarm stack. This chart runs the OpenClaw **gateway** (control plane + Control UI,
HTTP port `18789`): stateful (config, SQLite DB and workspace on a node-local named
volume; OAuth token encryption keys on a second one), single-node pinned, and fronted by
Traefik with TLS by default. The gateway API token comes from an external Swarm secret.
The model backend is configured inside OpenClaw (`openclaw.json` / Control UI), not by this
chart — for a network-reachable backend such as a co-located Ollama, `backend.network` joins
the gateway to the backend's overlay so it can reach it (see [Wiring a model
backend](#wiring-a-model-backend)).

> **Never expose the gateway (`:18789`) to the internet without TLS and a token.** The
> gateway token is always required (OpenClaw is fail-closed without auth); the defaults
> (Traefik + TLS at the edge) satisfy the TLS half — keep them unless you front the gateway
> with your own TLS-terminating proxy.

## Prerequisites

1. Label the node that will hold the data volumes (Swarm volumes are node-local, so the
   service is pinned to exactly one node while `persistence.enabled`; the pin is dropped
   together with persistence, and `persistence.nodeLabel: ""` skips it, e.g. on a
   single-node swarm):

   ```bash
   docker node update --label-add openclaw-data=true <node>
   ```

2. Pre-create the gateway token secret. The chart **validates** this secret but never
   creates it (its content is operator-supplied):

   ```bash
   printf 'S3cr3t' | docker secret create openclaw_gateway_token -
   ```

3. An external ingress overlay named `traefik-public` (traefik & none modes), provisioned
   by the [traefik](../traefik) chart or your operator. It is `autoCreate:false` — swarmcli
   validates it exists and never creates it.

4. Provision **≥ 2 GB RAM** for the gateway (`--set resources.limits.memory=2G`); it can
   OOM (exit 137) at 1 GB.

**First boot:** the volumes start empty. The gateway launches with `--allow-unconfigured`
(see `allowUnconfigured`) so it boots without a pre-seeded `gateway.mode=local` — OpenClaw's
config guard would otherwise abort startup; auth stays enforced. Configure the assistant
through the Control UI at `https://<ingress.host>` after the stack converges. To seed
`openclaw.json` (or the OAuth keys) declaratively instead, write them into the
`openclaw-data` / `openclaw-auth` volumes on the pinned node before first start (e.g.
`docker run --rm -v openclaw-data:/d busybox …`) and you may then set `allowUnconfigured=false`.

**Approving your browser (first login):** a non-loopback browser reaching the Control UI is
shown "pairing required" with the exact device request ID (loopback `127.0.0.1` connections
are auto-approved, which is why the container health check needs no pairing). Approve it from
inside the running gateway container:

```bash
cid=$(docker ps -q -f "label=com.docker.swarm.service.name=<release>_gateway")   # on the pinned node
docker exec -it "$cid" sh -c \
  'export OPENCLAW_GATEWAY_TOKEN="$(cat /run/secrets/openclaw_gateway_token)"; openclaw devices approve <requestId>'
```

If the CLI returns `unknown requestId` (a known OpenClaw bug), approve the device from the
Control UI dashboard instead. For the gateway to see your real browser IP (not Traefik's) in
proxied modes, set `trustedProxies` to your ingress overlay's subnet.

## Installing

```bash
swarmcli charts install openclaw swarmcli-charts/openclaw \
  --set ingress.host=openclaw.example.com \
  --set resources.limits.memory=2G
```

### Deploying with swarmcli-cd

[swarmcli-cd](https://github.com/Eldara-Tech/swarmcli-cd) deploys a release only if its
application's `allow` names every `external:` secret, config, volume and network the release
references, whatever its name. A default install needs:

```yaml
- name: openclaw          # an application in the swarmcli-cd app set
  source: { ... }
  allow:
    secrets:  [openclaw_gateway_token]
    networks: [traefik-public]
```

`backend.enabled` adds `backend.network` (`openclaw-backend` by default) to `networks`. Each
entry is the name itself, so an override in values needs the same change here. See
[`allow`](https://github.com/Eldara-Tech/swarmcli-cd/blob/main/docs/configuration.md#allow-optional) in the swarmcli-cd docs.

## Upgrading

Every boot re-applies the chart-managed keys with `openclaw config set` before the gateway
starts. A newer image can reject a key an older one wrote into `openclaw.json` (2026.12.8 <!-- appversion-ok -->
retired `meta.lastTouchedAt`), so when `config set` fails the launch wrapper runs
`openclaw doctor --fix --non-interactive` once and retries. The gateway exits only if the retry
fails too, and Doctor's output in the task log says why.

## Single sign-on (OIDC)

`auth.mode: oidc` puts [oauth2-proxy](https://oauth2-proxy.github.io/oauth2-proxy/) in front
of the gateway. It signs people in against your OIDC provider (Keycloak, for example) and passes
their e-mail address to OpenClaw's
[trusted-proxy auth](https://docs.openclaw.ai/gateway/trusted-proxy-auth). There is no shared
token, and a new browser is approved automatically. OpenClaw has no OIDC login of its own, so a
proxy like this is the supported way to do it.

One gateway serves one team. OpenClaw supports "a single operator or a mutually trusting team"
per gateway: sessions, agents and memory are shared across the team, and the per-person profiles
are not a security boundary between colleagues.

**How it is wired.**
- Requests go Traefik → oauth2-proxy → gateway.
- The gateway leaves `exposure.network` for the stack's private `oidc` overlay, which only
  oauth2-proxy shares. OpenClaw trusts that overlay's subnet (`oidc.networkSubnet`) for the
  identity header, so pick a subnet no other network in the swarm uses.
- oauth2-proxy keeps sessions in an ephemeral Redis: when Redis restarts, people sign in again.
- `exposure.mode` must be `traefik` or `none`.

**Setting it up.**

1. In the provider, create a confidential client with the redirect URI
   `https://<ingress.host>/oauth2/callback`. In Keycloak:
   - turn on client authentication and the standard flow;
   - add a "Group Membership" mapper with token claim name `groups` and "Full group path" off,
     so `oidc.allowedGroups` can name the group.
2. Create the secrets:

   ```bash
   printf '%s' '<client secret>' | docker secret create openclaw_oidc_client_secret -
   openssl rand -hex 16 | tr -d '\n' | docker secret create openclaw_oidc_cookie_secret -
   openssl rand -hex 32 | tr -d '\n' | docker secret create openclaw_gateway_password -
   ```

3. Install or upgrade with values like these:

   ```yaml
   auth:
     mode: oidc
   oidc:
     issuerUrl: https://keycloak.example.com/realms/main
     clientId: openclaw
     allowedGroups: [openclaw-team]
     admins: [you@example.com]
   ```

4. Everyone who signs in gets the `member` role. A member can chat, use every agent and answer
   approvals, but cannot change gateway settings. An admin in `oidc.admins` signs in once, then
   needs the `administrator` role, because the role caps their `operator.admin` grant until
   then. The maintenance password works from inside the container only:

   ```bash
   cid=$(docker ps -q -f "label=com.docker.swarm.service.name=<release>_gateway")
   oc() { docker exec -it "$cid" sh -c 'export OPENCLAW_GATEWAY_PASSWORD="$(cat /run/secrets/openclaw_gateway_password)"; exec openclaw "$@"' openclaw "$@"; }
   oc users list --json
   oc gateway call users.setRole --params '{"profileId":"<profile id>","role":"administrator"}'
   ```

   A plain `docker exec … openclaw` has no password, so OpenClaw refuses it: "operator role
   policies require a verified user identity for this authentication method". The chart does
   not put the password on the CLI's path for you, because agents' own commands would then run
   as owner too.

**What to know about this mode.**
- The chart owns `gateway.auth`, `gateway.trustedProxies`, `gateway.publicOrigin` and
  `gateway.roles`, and re-applies them on every boot.
- Going back to `auth.mode: token` is not automatic. The gateway keeps
  `gateway.auth.mode: trusted-proxy` in its config, then refuses to start next to the token.
- The mobile app and a remote `openclaw` CLI are not covered. They would need the proxy to admit
  them some other way, and OpenClaw documents that only for Cloudflare Access.
- With swarmcli-cd, the application's `allow` needs the three secrets above under `secrets`,
  and `traefik-public` under `networks`.

## Exposure modes

Set `exposure.mode`:

- `traefik` *(default)* — Traefik router labels on `exposure.network`; TLS at the edge via
  `traefik.certResolver`. Set `ingress.host` and `ingress.tls`.
- `published` — publish `publish.port` on the Swarm directly (plain HTTP). Front it with
  your own TLS; set `allowedOrigins` explicitly.
- `none` — no port and no labels; the gateway sits on `exposure.network` for a reverse
  proxy you manage.

## Wiring a model backend

**The backend is configured inside OpenClaw, not through this chart's environment.** OpenClaw
does not select or point at a backend from env vars — provider selection and endpoints live in
its config (`openclaw.json`, editable via the Control UI or `openclaw config set`). Env vars
such as `OLLAMA_HOST` / `*_BASE_URL` are **not** honored; see the authoritative list of what
OpenClaw does read from the environment: <https://docs.openclaw.ai/help/environment>.

**API provider (OpenAI, Anthropic, …).** OpenClaw reads provider API *keys* from its process
environment, so pass the key via `extraEnv` and configure the provider in OpenClaw:

```bash
--set extraEnv.OPENAI_API_KEY=sk-…
```

Then, in the Control UI (or `openclaw config set`), select the provider/model. An `extraEnv`
value is plain text in the compose file and `docker inspect`; to keep a key out of both, put
it in a Swarm secret and use `secretEnv` instead (see [An API key from a
secret](#an-api-key-from-a-secret)).

**Network-reachable backend (e.g. a co-located Ollama).** Two steps: (1) join the backend's
overlay so the gateway can reach it by service name, and (2) point OpenClaw at that address in
its **config** — the `baseUrl` cannot come from env:

```bash
# 1. give the gateway network reachability to the backend
--set backend.enabled=true \
--set backend.network=ai-internal
```

```yaml
# 2. point OpenClaw at it: extraConfig is applied to OpenClaw's config on every boot
extraConfig:
  - path: models.providers.ollama.baseUrl
    value: http://ollama:11434        # the backend's service name on backend.network, no /v1
  - path: models.providers.ollama.api
    value: ollama
  - path: models.providers.ollama.apiKey
    value: ollama-local               # OpenClaw's marker for a keyless local Ollama
```

Use the service's short name, which Swarm sets as its alias on the network, not
`<stack>_<service>` (`ollama`, not `ollama_ollama`). OpenClaw accepts `ollama-local` only for a
hostname without an underscore. Otherwise chats still work, but Settings → Models
shows "The configured credential could not be resolved" and no model as available.

The installed models are then discovered. Pick the default once in the Control UI or with
`openclaw models set ollama/<model>`, not through `extraConfig`: `config set` refuses a model it
cannot resolve yet, as while the backend is still starting. An `extraConfig` entry OpenClaw
rejects is logged as `extraConfig failed` in the task log, and the gateway starts without it.

(Setting only `OLLAMA_API_KEY` via `extraEnv` makes OpenClaw auto-discover from
`http://127.0.0.1:11434` — localhost *inside* the gateway container — which is not your
co-located Ollama; use the config `baseUrl` above.)

### An API key from a secret

A backend that needs a real key, such as an Ollama behind an authenticating proxy, takes it
from a Swarm secret. `secretEnv` maps an env var to an external secret; the launch wrapper reads
the secret into that variable at boot, as it does the gateway token, and `${NAME}` in
`extraConfig` points the provider at it:

```bash
printf '%s' '<api key>' | docker secret create openclaw_ollama_api_key -
```

```yaml
secretEnv:
  OLLAMA_API_KEY: openclaw_ollama_api_key
extraConfig:
  - path: models.providers.ollama.baseUrl
    value: https://ollama.example.com
  - path: models.providers.ollama.api
    value: ollama
  - path: models.providers.ollama.apiKey
    value: ${OLLAMA_API_KEY}
```

OpenClaw keeps `${OLLAMA_API_KEY}` in `openclaw.json` as a reference and resolves it at runtime,
so the key reaches neither the compose file, `docker inspect` nor the config;
`openclaw secrets audit` reports it as resolved. The same works for any credential OpenClaw
accepts a SecretRef for. With swarmcli-cd, each secret goes in the application's `allow` under
`secrets`. To rotate a key, create a secret under a new name and point `secretEnv` at it: a
Swarm secret cannot be changed in place.

## Sandboxed tool execution

With `sandbox.enabled`, each chat runs its commands (`exec` and the file tools) in a throwaway
container of its own, OpenClaw's [Docker sandbox](https://docs.openclaw.ai/gateway/sandboxing),
instead of inside the gateway. The gateway starts these containers on its own node through the
node's Docker socket. They are plain containers, not Swarm services, with no network and a
read-only root by default, and OpenClaw removes them after 24 hours idle.

```yaml
persistence:
  dataPath: /srv/openclaw/data   # owned by uid 1000
sandbox:
  enabled: true
  dockerGid: 999                 # stat -c %g /var/run/docker.sock, on the gateway's node
```

`persistence.dataPath` is required: OpenClaw mounts each sandbox's workspace from the data
directory, and Docker cannot mount that from a named volume. The chart then:
- runs the gateway as `1000:<dockerGid>` and binds the node's socket, `docker` CLI and CLI
  plugin directory (`sandbox.socketPath`, `dockerCliPath`, `cliPluginsPath`), because the image
  has no CLI of its own;
- sets, on every boot, sandbox mode `all` (the main chat too), backend `docker`, scope `session`
  (one container per chat) and `tools.elevated.enabled: false`, so no command leaves the sandbox
  on request. In oidc mode both roles get `sandbox: "required"`, so no one who signs in can run
  a chat outside it, administrators included;
- allows back, on every boot, the tools OpenClaw's sandbox tool policy hides although they run
  no command: `dashboard`, `show_widget`, `screen`, `sessions` and the Workboard plugin's
  `workboard_*` (`tools.sandbox.tools.alsoAllow`). `extraConfig` can replace that list. OpenClaw
  refuses it next to a `tools.sandbox.tools.allow` of your own; the gateway then starts without
  it and logs `sandbox UI tools not allowed`;
- builds OpenClaw's sandbox image, `openclaw-sandbox:trixie-slim`, in the background on boot
  when the node lacks it; it is not published. Until it is built, a chat's commands fail rather
  than run in the gateway. A custom `agents.defaults.sandbox.docker.image` is not built for you.

Network, limits and lifetime are OpenClaw settings, so they go in `extraConfig`:

```yaml
extraConfig:
  - path: agents.defaults.sandbox.docker.memory
    value: 4g
  - path: agents.defaults.sandbox.docker.cpus
    value: 2
  - path: agents.defaults.sandbox.prune.idleHours
    value: 1
  - path: agents.defaults.sandbox.docker.network   # default none: no network at all
    value: openclaw-sandbox                        # see "Internet access" below
```

**Security.** Read this before enabling it:
- **Whoever administers OpenClaw is root on that node.** The gateway holds the Docker socket.
  An `operator.admin` can change the config live, switch the sandbox off and run a command in
  the gateway; the chart re-applies its keys only on the next boot. In token mode the token
  holder can do the same.
- **Never on a manager**, where the socket controls the whole swarm. Pin the gateway to a
  worker you trust with it (`persistence.nodeLabel` pins it already).
- The sandbox containers never get the socket or the gateway's environment, but a sandbox is a
  container, not a VM: escaping it is root on the node.
- With a network, anything a chat reads can carry instructions that make it send out what the
  chat holds, or reach whatever trusts the node's address. See "Internet access" below.

**Internet access.** If chats need the internet, give them a bridge network of their own on the
gateway's node that reaches the internet but not private addresses, the swarm's other nodes, the
node itself or other sandboxes. As root on that node:

```sh
docker network create -d bridge --subnet 172.30.250.0/24 \
  -o com.docker.network.bridge.name=oc-sandbox \
  -o com.docker.network.bridge.enable_icc=false openclaw-sandbox
iptables -I INPUT -i oc-sandbox -j DROP
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10 \
           <each other swarm node's address>; do
  iptables -I DOCKER-USER -i oc-sandbox -d "$net" -j DROP
done
```

Then set `agents.defaults.sandbox.docker.network: openclaw-sandbox` as above.
- `enable_icc=false` keeps sandboxes apart.
- The `INPUT` rule keeps them off the node's own ports.
- The `DOCKER-USER` rules keep them off private ranges and the other nodes. This includes
  published ports, which Docker forwards to private container addresses.
- The rules need Docker's iptables integration, which provides the `DOCKER-USER` chain. Docker
  28 and newer query the node's DNS servers from the node itself, so names still resolve.
- iptables rules are lost on reboot, so persist them, for example with `iptables-persistent`.
- The `sandbox` e2e applies these exact commands and checks that a chat reaches the internet but
  not a LAN host, the node or another sandbox.

**Moving from a named volume.** Scale the gateway to 0, copy the volume's content into
`dataPath` (`rsync -a "$(docker volume inspect -f '{{.Mountpoint}}' <stack>_openclaw-data)/"
<dataPath>/`, as root on the node), then upgrade.

**Turning it off.** `sandbox.enabled: false` alone leaves sandbox mode `all` in `openclaw.json`,
and without the socket every chat's command then fails. Also set
`agents.defaults.sandbox.mode` to `off` with `extraConfig` or `openclaw config set`.

**swarmcli-cd.** The application's `allow.hostPaths` must list `dataPath`, `socketPath`,
`dockerCliPath` and `cliPluginsPath`.

## Values

| Key | Default | Description |
|-----|---------|-------------|
| `image.repository` | `ghcr.io/openclaw/openclaw` | Image repository |
| `image.tag` | `""` | Tag — defaults to `appVersion` in Chart.yaml |
| `replicas` | `1` | Replica count (must stay 1 — node-local volumes) |
| `persistence.enabled` | `true` | Mount the named state volumes |
| `persistence.dataVolume` | `openclaw-data` | Named volume for `/home/node/.openclaw` (config, DB, workspace) |
| `persistence.authVolume` | `openclaw-auth` | Named volume for `/home/node/.config/openclaw` (OAuth keys) |
| `persistence.dataPath` | `""` | Host dir for `/home/node/.openclaw`; when set, bind-mounts it and takes precedence over `dataVolume` (needs the `host-mount` acknowledgment) |
| `persistence.authPath` | `""` | Host dir for `/home/node/.config/openclaw`; when set, bind-mounts it and takes precedence over `authVolume` |
| `persistence.nodeLabel` | `openclaw-data` | Node label the data pin renders from (`node.labels.<nodeLabel> == true`); dropped when persistence is off, `""` skips the pin |
| `auth.mode` | `token` | `token` (shared gateway token, devices approved by hand) \| `oidc` (single sign-on, see [Single sign-on (OIDC)](#single-sign-on-oidc)) |
| `auth.secretName` | `openclaw_gateway_token` | External Swarm secret holding the gateway API token (token mode) |
| `auth.passwordSecretName` | `openclaw_gateway_password` | External Swarm secret holding the loopback-only maintenance password (oidc mode) |
| `oidc.provider` | `keycloak-oidc` | oauth2-proxy provider: `keycloak-oidc` or `oidc` |
| `oidc.issuerUrl` / `oidc.clientId` | Keycloak example / `openclaw` | The OIDC client oauth2-proxy signs people in with |
| `oidc.clientSecretName` / `oidc.cookieSecretName` | `openclaw_oidc_client_secret` / `openclaw_oidc_cookie_secret` | External Swarm secrets for oauth2-proxy |
| `oidc.allowedGroups` | `[]` | Groups allowed to sign in (the `groups` claim); empty ⇒ anyone the provider signs in |
| `oidc.admins` | `[]` | E-mail addresses granted `operator.admin` (`gateway.auth.identityScopes`) |
| `oidc.networkSubnet` | `10.250.250.0/27` | Subnet of the private overlay between oauth2-proxy and the gateway; OpenClaw trusts it for the identity header |
| `oidc.cookieRefresh` / `oidc.scope` / `oidc.cookieName` / `oidc.upstreamTimeout` | see `values.yaml` | oauth2-proxy session and upstream settings |
| `oidc.trustedProxyIp` | `10.0.0.0/8` | Addresses oauth2-proxy accepts `X-Forwarded-*` from (your Traefik) |
| `oauth2Proxy.image` / `redis.image` | see `values.yaml` | oauth2-proxy and its session Redis (oidc mode) |
| `exposure.mode` | `traefik` | `traefik` \| `published` \| `none` |
| `exposure.network` | `traefik-public` | External ingress overlay (traefik & none modes) |
| `ingress.host` | `openclaw.example.com` | Public hostname (Traefik rule + default allowed origin) |
| `ingress.tls` | `true` | Public endpoint is HTTPS (proxied modes) |
| `traefik.certResolver` | `le` | Traefik ACME cert resolver |
| `traefik.routerName` | `""` | Base name for the Traefik router/service objects (`<name>-http`/`-https`); empty ⇒ release name |
| `traefik.constraintLabel` | `traefik-public` | Value of the `traefik.constraint-label` the swarm provider filters on (match your Traefik) |
| `traefik.redirectMiddleware` | `https-redirect` | Middleware on the HTTP router redirecting to HTTPS; the default is always defined by the [traefik chart](../traefik) |
| `traefik.entrypoints.http` / `.https` | `http` / `https` | Traefik entrypoint names (the traefik chart's) |
| `publish.port` | `18789` | Published port (published mode) |
| `publish.mode` | `ingress` | `ingress` (routing mesh) or `host` (pinned node) |
| `service.port` | `18789` | Container HTTP port (Traefik LB / publish target) |
| `allowedOrigins` | `[]` | Control-UI allowed origins (`gateway.controlUi.allowedOrigins`, list) — required for non-loopback; empty ⇒ `["<scheme>://<host>"]` |
| `trustedProxies` | `[]` | Proxy IPs/CIDRs to trust for `X-Forwarded-*` (`gateway.trustedProxies`, proxied modes); e.g. `["10.0.1.0/24"]`. In oidc mode, added to `oidc.networkSubnet` |
| `gatewayBind` | `lan` | Gateway bind interface, passed as `--bind` (`lan` so the proxy can reach it) |
| `allowUnconfigured` | `true` | Launch with `--allow-unconfigured` so the gateway boots from empty state (auth still enforced); set `false` only if you pre-seed `openclaw.json` |
| `backend.enabled` | `false` | Join `backend.network` for a network-reachable backend |
| `backend.network` | `openclaw-backend` | External overlay to join when `backend.enabled` |
| `extraEnv` | `{}` | Extra env vars OpenClaw reads from its process environment (e.g. a provider API key); not a way to select/point at a backend — see [Wiring a model backend](#wiring-a-model-backend) |
| `secretEnv` | `{}` | Env vars read from external Swarm secrets at boot, as `{NAME: secret}`; refer to one from `extraConfig` as `${NAME}`, see [An API key from a secret](#an-api-key-from-a-secret) |
| `extraConfig` | `[]` | Extra OpenClaw settings as `{path, value}` (`openclaw config set --batch-json` format), applied on every boot after the chart's own keys; a failing entry is logged and skipped |
| `sandbox.enabled` | `false` | Run each chat's commands in a container of its own through the node's Docker socket; needs `persistence.dataPath`, see [Sandboxed tool execution](#sandboxed-tool-execution) |
| `sandbox.dockerGid` | `""` | Group owning the node's Docker socket (`stat -c %g /var/run/docker.sock`); required when enabled |
| `sandbox.socketPath` / `.dockerCliPath` / `.cliPluginsPath` | `/var/run/docker.sock` / `/usr/bin/docker` / `/usr/libexec/docker/cli-plugins` | The node's Docker socket, CLI and CLI plugin directory, bound into the gateway |
| `placement.constraints` | `[]` | Extra scheduling constraints (the data pin comes from `persistence.nodeLabel`) |
| `resources.limits.memory` | `""` | Swarm deploy memory limit (set `2G`) |
| `healthcheck.*` | see `values.yaml` | `node fetch()` `/healthz` healthcheck |
| `healthcheck.monitor` | `4m` | Rollout watch window. Must cover `startPeriod + interval x retries` (210s) — see below |
| `labels` | `{}` | Extra deploy labels |

## Requirements

External resources (declared in `requirements.yaml`, validated by swarmcli's pre-flight):

- **Network** `traefik-public` (traefik & none modes) — `autoCreate:false`, operator/traefik-provisioned.
- **Network** `backend.network` (only when `backend.enabled`) — `autoCreate:false`, provisioned by the backend's operator.
- **Secret** `openclaw_gateway_token` (token mode) — operator-created, never chart-created.
- **Secrets** `openclaw_gateway_password`, `openclaw_oidc_client_secret`, `openclaw_oidc_cookie_secret` (oidc mode) — operator-created.
- **Secrets** named in `secretEnv` — operator-created.

## Security note

The gateway's launch wrapper reads the token from its mounted secret file into the
`OPENCLAW_GATEWAY_TOKEN` env at runtime (`export OPENCLAW_GATEWAY_TOKEN="$(cat
/run/secrets/openclaw_gateway_token)"`), so the token value never lands in the compose file
or `docker inspect` — only the `cat` of the secret path does; `secretEnv` secrets are read the
same way. By default state
uses node-local named volumes (no host bind mounts), and the container runs as the image's
non-root `node` user; the chart adds no `docker.sock`, `privileged`, host network/PID or
`cap_add`. The only host-filesystem access is the **opt-in** `persistence.dataPath` /
`authPath` (bind-mounting operator-chosen host directories); it is off by default and
acknowledged via `annotations: { swarmcli-charts/allow: "host-mount" }` in `Chart.yaml`,
so the security scan flags it only when you configure a host path. The equally opt-in
`sandbox.enabled` binds the node's Docker socket (acknowledged as `docker-socket`); see
[Sandboxed tool execution](#sandboxed-tool-execution).

### Why `healthcheck.monitor` exists

Swarm watches a task for `update_config.monitor` **after creating it**, and only a
failure inside that window counts against the rollout. Leave it unset and swarm
applies a 5s default — so a container that takes longer than that to be declared
unhealthy never fails the deploy: the rollout is reported complete and the task
quietly restart-loops. `swarmcli charts lint` warns when `monitor` is shorter
than `start_period + interval x retries`.

**Raise it if you raise the healthcheck values above**, or the lint will tell you.
