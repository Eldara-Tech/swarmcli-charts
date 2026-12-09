# searxng

[SearXNG](https://docs.searxng.org) for Docker Swarm: a privacy-respecting metasearch engine
that asks many search engines and merges their answers. This chart runs it as the web-search
backend for Open WebUI and other in-swarm clients. It is internal by default, has its JSON
output on, and keeps no state, so `replicas` is free.

## Prerequisites

```bash
# server.secret_key, which signs SearXNG's preference cookies and image-proxy URLs.
openssl rand -hex 32 | docker secret create searxng_secret_key -
```

## Installing

```bash
swarmcli charts install searxng swarmcli-charts/searxng --set contactUrl=mailto:ops@example.com
```

SearXNG is then reachable only on the `searxng-net` overlay, which swarmcli creates on the
first install, as `http://searxng_searxng:8080`. A client that joins `searxng-net` searches
with `GET /search?q=<query>&format=json`. Everything on that overlay can search,
unauthenticated, so keep it to trusted stacks.

`contactUrl` is SearXNG's `general.contact_url`. Wikipedia, Wikidata and OpenStreetMap refuse
to load without one, because their API policies ask clients for a contact. Without it they
log an error at start and the other engines carry on.

## Web search in Open WebUI

Open WebUI calls SearXNG from its server, so it only has to join `searxng-net`. The
[open-webui](../open-webui) chart's `webSearch` values join it and point Open WebUI here. Set
them on its first install (they are first-start settings, changed later in *Admin → Settings →
Web Search*):

```bash
swarmcli charts install open-webui swarmcli-charts/open-webui --set webSearch.enabled=true
```

Their default URL, `http://searxng_searxng:8080`, is this chart installed as `searxng`. Open
WebUI asks for `format=json`, which this chart enables. SearXNG's own default allows
only HTML, and answers anything else with 403.

## Exposure

- **`internal`** (default): no port and no Traefik labels; reachable on `network.name` only.
- **`traefik`** carries Traefik deploy labels on `exposure.network`, with TLS at the edge,
  routed for `ingress.host`. The `traefik.*` defaults match the [traefik](../traefik) chart
  in this repository.
- **`published`** publishes `publish.port` (8888) on the swarm, as plain HTTP.

A public instance draws bot traffic, and SearXNG passes it on to the search engines, which
then rate-limit it or answer with CAPTCHAs. Before exposing it, turn on the
[limiter](#the-limiter).

## The limiter

The limiter is SearXNG's bot protection. It keeps its counters in Valkey, so it needs
`valkey.mode`:

- **`embedded`** runs a Valkey inside the stack, reachable only from the stack's own overlay,
  with no password and no volume. A restart forgets the counters.
- **`external`** uses an operator-provided Valkey or Redis, such as the [redis](../redis)
  chart: `redis_redis` on `redis-net`, with its password in `searxng_valkey_password`.

```bash
swarmcli charts upgrade searxng swarmcli-charts/searxng -f searxng-values.yaml \
  --set limiter.enabled=true --set valkey.mode=embedded
```

It judges `/search` requests by their browser headers, so it refuses clients that call
SearXNG from a server, such as Open WebUI, unless their addresses are on `limiter.passIps`.
Behind Traefik it also needs to believe Traefik's `X-Forwarded-For`, or every visitor counts
as the proxy, so put Traefik's overlay on `limiter.trustedProxies`:

```yaml
limiter:
  enabled: true
  # docker network inspect searxng-net -f '{{(index .IPAM.Config 0).Subnet}}'
  passIps: ["10.0.12.0/24"]
  # docker network inspect traefik-public -f '{{(index .IPAM.Config 0).Subnet}}'
  trustedProxies: ["10.0.1.0/24"]
valkey:
  mode: embedded
```

Never trust the routing mesh's own network in published mode: a client could then set its
own `X-Forwarded-For`.

## Settings

The chart writes SearXNG's `settings.yml` with `use_default_settings`, so upstream's defaults
apply to everything it does not name. It removes the `ahmia` and `torch` engines, which need
Tor, and sets `search.formats` to `[html, json]`. `settings` is merged over that (maps merge,
a list replaces the chart's), and SearXNG then applies the result over its defaults, matching
`engines` entries by name:

```yaml
settings:
  search:
    safe_search: 1
  engines:
    - name: wikipedia
      disabled: true
```

Keep `json` in `search.formats` if Open WebUI uses this instance. The file reaches SearXNG
through a Swarm config rendered from the service's environment, so changing `settings`
restarts SearXNG with the new file. The secret key never goes into it; the launch wrapper
exports it as `SEARXNG_SECRET`.

SearXNG runs as its own `searxng` user (uid 977) rather than the image's default root.

## Values

| Key | Default | Description |
|-----|---------|-------------|
| `image.repository` | `searxng/searxng` | Container image |
| `image.tag` | `""` | Image tag, defaults to `appVersion` in Chart.yaml |
| `replicas` | `1` | Stateless; any count |
| `secretKey.secretName` | `searxng_secret_key` | Secret holding `server.secret_key` (mandatory) |
| `network.name` | `searxng-net` | Overlay clients reach SearXNG on; created if missing |
| `exposure.mode` | `internal` | `internal` \| `traefik` \| `published` |
| `exposure.network` | `traefik-public` | External ingress overlay (traefik mode) |
| `ingress.host` | `searxng.example.com` | Public hostname (traefik mode) |
| `ingress.tls` | `true` | HTTPS at the edge (traefik mode) |
| `traefik.certResolver` | `le` | Traefik certificate resolver |
| `traefik.entrypoints.http` / `.https` | `http` / `https` | Traefik entrypoints |
| `traefik.routerName` | `""` | Router/service name; `""` = release name |
| `traefik.constraintLabel` | `traefik-public` | Traefik swarm-provider constraint label |
| `traefik.redirectMiddleware` | `https-redirect` | HTTP→HTTPS middleware (with `ingress.tls`) |
| `publish.port` | `8888` | Published port (published mode) |
| `publish.mode` | `ingress` | `ingress` \| `host` |
| `service.port` | `8080` | Port SearXNG listens on (`GRANIAN_PORT`) |
| `baseUrl` | `""` | `SEARXNG_BASE_URL`; `""` builds links from each request's host |
| `contactUrl` | `""` | `SEARXNG_CONTACT_URL`; needed by Wikipedia, Wikidata and OpenStreetMap |
| `limiter.enabled` | `false` | SearXNG's bot limiter; needs `valkey.mode` |
| `limiter.passIps` | `[]` | Addresses or CIDRs never limited (server-side clients) |
| `limiter.trustedProxies` | `[]` | Proxies whose `X-Forwarded-For` is believed |
| `valkey.mode` | `none` | `none` \| `embedded` \| `external` |
| `valkey.host` / `.port` / `.db` | `redis_redis` / `6379` / `0` | External Valkey or Redis |
| `valkey.network` | `redis-net` | External overlay it is on |
| `valkey.auth.enabled` / `.secretName` | `true` / `searxng_valkey_password` | External password |
| `valkey.image.repository` / `.tag` | `valkey/valkey` / pinned in `values.yaml` | Image of the embedded Valkey |
| `settings` | `{}` | `settings.yml`, merged over the chart's |
| `extraEnv` | `{}` | Extra environment, overriding the chart's, except what the launch wrapper exports (`SEARXNG_SECRET`, `SEARXNG_VALKEY_URL` with a password) |
| `placement.constraints` | `[]` | Extra scheduling constraints |
| `resources.limits.memory` / `reservations.memory` | `""` | Per-task memory limit / reservation |
| `healthcheck.enabled` | `true` | `GET /healthz` |
| `healthcheck.interval` / `.timeout` / `.retries` | `30s` / `5s` / `3` | Healthcheck timing |
| `healthcheck.startPeriod` | `30s` | Grace period at start |
| `healthcheck.monitor` | `2m` | Swarm rollout monitor window; must outlast the healthcheck's worst case |
| `labels` | `{}` | Extra deploy labels |

## Licence

SearXNG is licensed under the
[AGPL-3.0-or-later](https://github.com/searxng/searxng/blob/master/LICENSE). This chart deploys
the unmodified upstream image.
