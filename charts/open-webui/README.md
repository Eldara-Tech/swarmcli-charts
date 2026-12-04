# open-webui

[Open WebUI](https://openwebui.com) for Docker Swarm: a self-hosted chat front end for your
own models. It talks to [Ollama](../ollama) and to any OpenAI-compatible server (vLLM,
llama.cpp, LiteLLM, …), and serves its web app on port 8080.

The chart has two shapes, chosen by `replicas`:

- **One replica** (the default) is pinned to the node that holds its data volume. SQLite, the
  embedded Chroma vector store and uploaded files all live in that volume, so it needs nothing
  else.
- **More than one** runs stateless replicas with no volume. Every replica then has to share
  its state through PostgreSQL, pgvector, S3 and Redis. See [Scaling out](#scaling-out).

## Prerequisites

```bash
# Signs every session. Mandatory: without it each task generates its own key, so every
# restart signs everyone out.
openssl rand -base64 32 | tr -d '\n' | docker secret create open_webui_secret_key -

# The node that holds the data. Skip on a single-node swarm and set persistence.nodeLabel="".
docker node update --label-add open-webui-data=true <node>
```

The default exposure is the [traefik](../traefik) chart's `traefik-public` overlay. It is
declared `autoCreate: false`, so install that chart first or pick another
[exposure](#exposure).

## Installing

```bash
swarmcli charts install open-webui swarmcli-charts/open-webui --set ingress.host=chat.example.com
```

Open `https://chat.example.com`. The first account you create becomes the administrator, and
sign-up then turns itself off. Until then, anyone who reaches the URL can claim it. To have
the administrator exist from the start instead:

```bash
printf '%s' '<password>' | docker secret create open_webui_admin_password -
swarmcli charts install open-webui swarmcli-charts/open-webui --set ingress.host=chat.example.com \
  --set admin.enabled=true --set admin.email=admin@example.com
```

Open WebUI creates that account on its first start, only while it has no users, and turns
sign-up off. Changing `admin.*` later does nothing. Further users are added in the admin
panel, or let in through [single sign-on](#single-sign-on).

## Connecting a model server

```bash
# Ollama from the ollama chart, on its keyless overlay (auth.keylessNetwork.enabled on that
# release), reached without the API key:
swarmcli charts install open-webui swarmcli-charts/open-webui \
  --set backend.enabled=true --set 'ollama.baseUrls={http://ollama_ollama:11434}'

# vLLM's OpenAI-compatible server, with its --api-key in a secret:
printf '%s' '<key>' | docker secret create open_webui_openai_api_key -
swarmcli charts install open-webui swarmcli-charts/open-webui \
  --set 'openai.baseUrls={http://vllm_vllm:8000/v1}' --set openai.apiKey.enabled=true
```

- `backend.enabled` attaches Open WebUI to `backend.network`, `ollama-internal` by default.
  That is the overlay the ollama chart's `auth.keylessNetwork` creates, where Ollama answers
  without its key at `http://<release>_ollama:11434`. Name any other overlay your servers sit
  on, and list more in `extraNetworks`. Servers outside the swarm need no network.
- An Ollama release that publishes its port, or routes through Traefik, without the API-key
  gateway is reachable at its URL as well. Behind the gateway, add the connection's key in
  Open WebUI's admin panel (*Settings → Connections*).
- An empty `ollama.baseUrls` or `openai.baseUrls` switches that connection off. Without this,
  Open WebUI would dial `host.docker.internal:11434` and api.openai.com on its own.
- `openai.apiKey` is sent to every URL in `openai.baseUrls`. Servers that need different keys
  are configured in the admin panel.

## Web search

Open WebUI searches the web through [SearXNG](../searxng)'s JSON output. With the searxng
chart installed as `searxng`, internal-only on its `searxng-net` overlay:

```bash
swarmcli charts install open-webui swarmcli-charts/open-webui --set webSearch.enabled=true
```

- `webSearch.enabled` attaches Open WebUI to `webSearch.network` (`searxng-net`) and sets
  `ENABLE_WEB_SEARCH`, `WEB_SEARCH_ENGINE=searxng` and `SEARXNG_QUERY_URL` to
  `<webSearch.searxngUrl>/search`. The default URL, `http://searxng_searxng:8080`, is the
  searxng chart's service under the release name `searxng`.
- These apply on first start only ([below](#settings-that-apply-on-first-start-only)).
- Another SearXNG must have `json` in its `search.formats`, or it answers Open WebUI with 403.
  With the searxng chart's limiter on, add `searxng-net`'s subnet to its `limiter.passIps`, or
  Open WebUI's requests, which carry no browser headers, are refused.

## Settings that apply on first start only

On its first start Open WebUI copies many settings from the environment into its database,
and from then on the database wins. Changing these values on an existing release does
nothing; change them in the admin panel instead:

- `ollama.baseUrls`, `openai.baseUrls` and whether each connection is on (the API key too);
- `webSearch.*`, apart from the network it joins;
- `webuiUrl` itself, though the CORS origin and the cookie flag derived from it
  ([Exposure](#exposure)) follow it on every start;
- anything in `extraEnv` that Open WebUI also shows in its admin panel, such as
  `ENABLE_SIGNUP`, `DEFAULT_USER_ROLE`, `RAG_EMBEDDING_ENGINE` and `ENABLE_WEB_SEARCH`.

Settings Open WebUI reads on every start are unaffected: the database, vector store, file
storage and Redis, the secret key, metrics, and every `oidc.*` value. To make the environment
win every time, set `extraEnv.ENABLE_PERSISTENT_CONFIG: "False"`. Edits made in the admin
panel then live in the memory of the one task that served them: they are lost on every
restart, and with several replicas each one keeps its own.

## Persistence & node pinning

The data lives on the node-local named volume `open-webui-data` at `/app/backend/data`.
Swarm volumes are node-local, so the task is pinned to the node labelled
`open-webui-data=true`. Docker copies the image's embedding and speech models into a new
named volume, so a first start needs no download.

- `persistence.nodeLabel: ""` skips the pin, for a single-node swarm.
- `persistence.enabled: false` runs without a volume. Everything Open WebUI stores is then
  lost with the task.
- `persistence.volumePath` bind-mounts an absolute host path instead. It is acknowledged as
  `host-mount` in `Chart.yaml`. A bind mount is not seeded from the image, so Open WebUI
  downloads its models from Hugging Face on the first start.

## Backup and restore

With one replica, everything is in the data volume: the SQLite database, the Chroma vector
store and the uploads. Chroma's index files cannot be copied safely while Open WebUI writes
them, so the backup stops it for a moment. On the node labelled `open-webui-data`, for a
release named `open-webui`:

```bash
svc=open-webui_open-webui vol=open-webui_open-webui-data
docker service scale "$svc=0"
docker run --rm -v "$vol":/data:ro -v "$PWD":/backup busybox:1.37 \
  tar czf "/backup/open-webui-$(date +%F).tgz" -C /data .
docker service scale "$svc=1"
```

Open WebUI is down from the first `scale` until it has started again, a minute or two. A
restore is the same, with the volume emptied and the archive unpacked into it:

```bash
docker service scale "$svc=0"
docker run --rm -v "$vol":/data -v "$PWD":/backup busybox:1.37 \
  sh -c 'find /data -mindepth 1 -delete && tar xzf /backup/open-webui-<date>.tgz -C /data'
docker service scale "$svc=1"
```

- Restore into the Open WebUI version that made the archive, or a newer one. Open WebUI
  migrates the database forward on start, never back.
- Keep the `open_webui_secret_key` secret with the archives. It signs every session, and Open
  WebUI encrypts the OAuth tokens it stores with it.
- With `persistence.volumePath`, mount that host path in place of `$vol`.
- PostgreSQL and S3 hold their part of the data outside the volume; back them up with their
  own tools. The scaled shape keeps nothing in its tasks at all.

## Exposure

- **`traefik`** (default) carries Traefik deploy labels on `exposure.network`, with TLS at
  the edge, routed for `ingress.host`. The `traefik.*` defaults match the
  [traefik](../traefik) chart in this repository: entrypoints `http`/`https`, cert resolver
  `le`, constraint label `traefik-public`, redirect middleware `https-redirect`. Override them
  for your own Traefik.
- **`published`** publishes `publish.port` (3000) on the swarm, as plain HTTP.
- **`none`** has no port and no labels. The service sits on `exposure.network` for your own
  reverse proxy, which reaches it as `<release>_open-webui:8080`.

`WEBUI_URL`, the address Open WebUI puts in links and emails, is derived from `ingress.host`
and `ingress.tls`, plus the port in published mode. Set `webuiUrl` when users reach it
somewhere else.

Its origin (`scheme://host[:port]`) is also the only origin Open WebUI accepts cross-origin
requests and websocket connections from. A browser on any other hostname loads the page but
loses the websocket that chat replies stream over. With an `https` URL the session cookies are
`Secure`, so the browser never sends them over plain HTTP. Unlike `WEBUI_URL`, both follow the
values on every start. To allow more origins, set `extraEnv.CORS_ALLOW_ORIGIN` to a
`;`-separated list.

## PostgreSQL

SQLite is the default. PostgreSQL holds the same data, and is the database every replica of
the scaled shape shares. MySQL and MariaDB are not supported by Open WebUI.

```bash
# On the postgres chart's release: a role that owns its database.
docker exec -it $(docker ps -q -f label=com.docker.swarm.service.name=postgres_postgres) \
  psql -U postgres -c "CREATE ROLE openwebui LOGIN PASSWORD '<password>';" \
       -c "CREATE DATABASE openwebui OWNER openwebui;"
printf '%s' '<password>' | docker secret create open_webui_db_password -

swarmcli charts install open-webui swarmcli-charts/open-webui --set database.type=postgres
```

The defaults match a [postgres](../postgres) release named `postgres`: host
`postgres_postgres` on the `postgres-net` overlay. Open WebUI has no way to read a password
from a file, so the chart's launch wrapper reads the secret and builds `DATABASE_URL`, with
the password percent-encoded. It never appears in the compose file or in `docker inspect`.
Switching an existing release from SQLite does not move its data.

## Single sign-on

Open WebUI logs users in through any OpenID Connect provider. With the
[keycloak](../keycloak) chart:

1. In the realm, create a confidential client `open-webui` with the valid redirect URI
   `https://chat.example.com/oauth/oidc/callback`, and copy its secret.
2. Create the secret and install:

```bash
printf '%s' '<client secret>' | docker secret create open_webui_oidc_client_secret -
swarmcli charts install open-webui swarmcli-charts/open-webui --set ingress.host=chat.example.com \
  --set oidc.enabled=true --set oidc.clientId=open-webui --set oidc.providerName=Keycloak \
  --set oidc.providerUrl=https://keycloak.example.com/realms/main/.well-known/openid-configuration
```

- Open WebUI fetches the discovery document server-side, so the provider's URL must resolve
  from inside the task, and its certificate must be trusted there: for a private CA, see
  [Trusting a private CA](#trusting-a-private-ca).
- `oidc.signup` (on) creates an account on a user's first login. With it off, only existing
  accounts can log in.
- `oidc.mergeAccountsByEmail` logs an SSO user into an existing account with the same email.
  Turn it on only for a provider that verifies email addresses.
- Roles and groups from the provider's token map through `extraEnv`, read on every login:
  `ENABLE_OAUTH_ROLE_MANAGEMENT: "true"`, `OAUTH_ROLES_CLAIM`, `OAUTH_ALLOWED_ROLES` and
  `OAUTH_ADMIN_ROLES`, or `ENABLE_OAUTH_GROUP_MANAGEMENT`. To offer only SSO, set
  `ENABLE_LOGIN_FORM: "False"` on the first install (it is a first-start setting).

## Trusting a private CA

An OpenID provider or a model server whose certificate comes from a private CA, such as an
internal Keycloak, is refused until Open WebUI trusts that CA. Put the CA certificate(s), PEM,
in a Swarm **config** and turn on `caBundle`:

```bash
docker config create open_webui_ca_bundle ./ca.pem
swarmcli charts upgrade open-webui swarmcli-charts/open-webui -f open-webui-values.yaml --set caBundle.enabled=true
```

At start the launch wrapper appends the CA to the image's system bundle and points
`SSL_CERT_FILE` (read by aiohttp and httpx) and `REQUESTS_CA_BUNDLE` (read by requests) at the
result, so public CAs keep working. A Swarm config cannot change in place: to rotate the CA,
create it under a new name and set `caBundle.configName`.

## Scaling out

`replicas` above 1 runs stateless replicas behind Swarm's load balancer. Open WebUI's
websockets use no long-polling, so no sticky sessions are needed. Every replica must share
all of its state, so the render refuses until all of the following are set:

| Value | Shared state |
|---|---|
| `database.type: postgres` | accounts, chats, settings |
| `vectorDb.type: pgvector` | document and knowledge-base embeddings, in the same database |
| `storage.provider: s3` | uploaded files |
| `redis.mode: embedded` or `external` | websockets, task stop, rate limits |
| `persistence.enabled: false` | no node-local volume |

**pgvector** needs a PostgreSQL that has the extension, and a superuser to create it once,
because pgvector is not a trusted extension. With the postgres chart, run its image as
`pgvector/pgvector`, which is the official image plus the extension. Its tags do not start
with the PostgreSQL major, from which the postgres chart derives the data directory, so name
the directory explicitly:

```bash
swarmcli charts install postgres swarmcli-charts/postgres \
  --set image.repository=pgvector/pgvector --set image.tag=pg18 \
  --set persistence.pgdata=/var/lib/postgresql/18/docker
# …create the role and database as above, then:
docker exec -it $(docker ps -q -f label=com.docker.swarm.service.name=postgres_postgres) \
  psql -U postgres -d openwebui -c "CREATE EXTENSION vector;"
```

**S3**: Open WebUI never creates its bucket. With the [rustfs](../rustfs) chart:

```bash
swarmcli charts install rustfs swarmcli-charts/rustfs --set 'buckets={open-webui}'
# The same key pair, under the names this chart reads (or point
# storage.s3.accessKeyIdSecretName / secretAccessKeySecretName at rustfs-access-key / rustfs-secret-key):
printf '%s' '<access key id>' | docker secret create open_webui_s3_access_key_id -
printf '%s' '<secret key>' | docker secret create open_webui_s3_secret_access_key -
```

The defaults match a rustfs release named `rustfs`: endpoint `http://rustfs-rustfs:9000` on
`rustfs-net`, with path-style addressing. Use the rustfs chart's alias, not its
`<release>_rustfs` service name: boto3 refuses a host name containing `_`. For AWS S3, set
`storage.s3.endpointUrl` to the regional endpoint and `addressingStyle: auto`.

**Redis**: `embedded` runs a Redis inside the stack, reachable only from the stack's own
overlay, with no password and no volume. Restarting it drops in-flight replies, and the
list of signed-out sessions, which are then valid again until they expire. For a Redis that
survives that, use the [redis](../redis) chart with `redis.mode: external`
(`redis_redis` on `redis-net`, with its password in `open_webui_redis_password`).

```yaml
# scaled-values.yaml
replicas: 3
persistence:
  enabled: false
database:
  type: postgres
vectorDb:
  type: pgvector
storage:
  provider: s3
redis:
  mode: embedded
```

Uploads are still staged in each replica's own data directory before they go to S3, and
every replica keeps a copy of the image's embedding model in memory, so size
`resources.limits.memory` per replica (the docs suggest 2G or more). A replica's local
files, such as Open Terminal machines and files tools write to `/cache`, are not shared.
Tools and functions that pip-install their requirements do so on every replica at
start; for a scaled release, bake those packages into your own image instead and set
`ENABLE_PIP_INSTALL_FRONTMATTER_REQUIREMENTS: "False"`.

## Upgrades

Open WebUI migrates its database when it starts, and must never run two versions against one
database. The chart:

- replaces every task at once and stops the old ones first (`parallelism: 0`,
  `order: stop-first`), so an upgrade is a short outage even with several replicas;
- with PostgreSQL, lets only the task in Swarm slot 1 migrate. The others start with
  `ENABLE_DB_MIGRATIONS=false` and wait, logging `waiting for the task in slot 1 to migrate
  the database`, until the schema is at the revision their image expects. Open WebUI takes no
  lock while migrating, and concurrent migrations can corrupt the schema.

A large database can take minutes to migrate, and Swarm restarts a task whose healthcheck
fails once `healthcheck.startPeriod` (180s) has passed. Before an upgrade across many
releases, raise `healthcheck.startPeriod`, and `healthcheck.monitor` with it.

## Metrics

Open WebUI serves no Prometheus endpoint; it pushes OpenTelemetry metrics.
`metrics.enabled` adds an [OpenTelemetry Collector](https://opentelemetry.io/docs/collector/),
`<release>_open-webui-metrics`, that every task pushes to over the stack's internal overlay.
It serves the metrics on port 8889, carries the deploy labels `prometheus.io/scrape=true`
and `prometheus.io/port=8889`, and joins the `monitoring` overlay, where the
[prometheus-stack](../prometheus-stack) chart scrapes by default. Open WebUI itself never
joins `monitoring`.

```bash
swarmcli charts upgrade open-webui swarmcli-charts/open-webui -f open-webui-values.yaml --set metrics.enabled=true
```

Pass the values you installed with (`-f`, or the same `--set`s), not `--reuse-values`. That
flag merges over the previous release's stored values *instead of* this chart version's
defaults, so every `metrics.*` key would render empty
([swarmcli#687](https://github.com/Eldara-Tech/swarmcli/issues/687)). Turning metrics on or
off restarts Open WebUI once.

You get, labelled `http_method`, `http_route` and `http_status_code`:

- `http_server_requests_total`;
- `http_server_duration_milliseconds`, the time to response headers;
- `webui_users_total`, `webui_users_active` (the last 3 minutes) and
  `webui_users_active_today`.

Each task reports its Swarm slot as `exported_instance`. The user counts are database-wide,
so every task reports the same value: aggregate them with `max`, not `sum`. Open WebUI's
traces and logs stay off.

- **Anything on either overlay can push to the collector** unauthenticated. It is bounded:
  its memory limiter refuses pushes from 150 MiB, below `metrics.resources.limits.memory`.
- **Turning it off** leaves the collector running (swarmcli deploys without `--prune`).
  Remove it yourself: `docker service rm <release>_open-webui-metrics`.

### Alerts and a dashboard

The chart ships both under [`monitoring/`](monitoring) and deploys neither. With the
prometheus-stack chart they go in through its own configuration:

```bash
base=https://raw.githubusercontent.com/Eldara-Tech/swarmcli-charts/main/charts/open-webui/monitoring
curl -fsSL -O "$base/open-webui-rules.yml" -O "$base/open-webui-dashboard.json"
v="$(swarmcli charts status mon | sed -n 's/^CHART: prometheus-stack-//p')"
swarmcli charts upgrade mon swarmcli-charts/prometheus-stack --version "${v:?}" --reuse-values \
  --set-file prometheus.extraRules.open-webui=./open-webui-rules.yml \
  --set-file grafana.dashboards.open-webui=./open-webui-dashboard.json
```

`--version` keeps prometheus-stack at the version it runs, the only case in which
`--reuse-values` is safe (Eldara-Tech/swarmcli#687).

A release file and swarmcli-cd take values files only, not `--set-file`. There, each file
goes in as a values file: its content as it is, indented under its key as a block string.
From the two files downloaded above:

```bash
mkdir -p monitoring/rules monitoring/dashboards
{ printf 'prometheus:\n  extraRules:\n    open-webui: |\n'; sed 's/^./      &/' open-webui-rules.yml; } > monitoring/rules/open-webui.yaml
{ printf 'grafana:\n  dashboards:\n    open-webui: |\n'; sed 's/^./      &/' open-webui-dashboard.json; } > monitoring/dashboards/open-webui.yaml
```

The dashboard stays JSON: converted to YAML it becomes a mapping, which the render refuses.

- **Alerts** (`open-webui-rules.yml`):
  - `OpenWebUINotReporting` (critical): the collector answers but no task reports user
    counts. Its tasks are down, they cannot reach the database, or their export failed.
  - `OpenWebUIServerErrors` (critical): more than 5% of requests answered 5xx, with health
    checks left out and a floor of 30 requests per 5 minutes.
  - `OpenWebUISlowResponses` (warning): a p95 time to response headers over 3 seconds.

  A down collector is prometheus-stack's `TargetDown`.
- **Dashboard** (`open-webui-dashboard.json`, uid `open-webui`): users, active users,
  request rate, error ratio, latency quantiles, requests by route, by status class and by
  task. Pick a release by its `stack`.

The rules and the dashboard pick a release by the `stack` label prometheus-stack's discovery
puts on every target. Another Prometheus needs the same relabelling of
`__meta_dockerswarm_service_label_com_docker_stack_namespace` to `stack`.

## Values

| Key | Default | Description |
|-----|---------|-------------|
| `image.repository` | `ghcr.io/open-webui/open-webui` | Container image |
| `image.tag` | `""` | Image tag, defaults to `appVersion` in Chart.yaml |
| `replicas` | `1` | `1` = single shape; more needs the [scaled shape](#scaling-out) |
| `secretKey.secretName` | `open_webui_secret_key` | Secret holding `WEBUI_SECRET_KEY` (mandatory) |
| `admin.enabled` | `false` | Create the first administrator on the first start, and close sign-up |
| `admin.email` / `.name` | `""` / `Admin` | That administrator's email (required when enabled) and name |
| `admin.passwordSecretName` | `open_webui_admin_password` | Secret holding its password |
| `persistence.enabled` | `true` | Persist `/app/backend/data` and pin to its node; `false` is required for `replicas` > 1 |
| `persistence.volumeName` | `open-webui-data` | Named volume |
| `persistence.volumePath` | `""` | Absolute host path to bind-mount instead (takes precedence) |
| `persistence.nodeLabel` | `open-webui-data` | Node label of the data pin; `""` skips it |
| `exposure.mode` | `traefik` | `traefik` \| `published` \| `none` |
| `exposure.network` | `traefik-public` | External ingress overlay (traefik/none modes) |
| `ingress.host` | `open-webui.example.com` | Public hostname |
| `ingress.tls` | `true` | HTTPS at the edge (traefik/none modes) |
| `webuiUrl` | `""` | `WEBUI_URL`; `""` derives it from `ingress.*` (first start only). Its origin is the CORS origin, and `https` makes cookies `Secure` (every start) |
| `traefik.certResolver` | `le` | Traefik certificate resolver |
| `traefik.entrypoints.http` / `.https` | `http` / `https` | Traefik entrypoints |
| `traefik.routerName` | `""` | Router/service name; `""` = release name |
| `traefik.constraintLabel` | `traefik-public` | Traefik swarm-provider constraint label |
| `traefik.redirectMiddleware` | `https-redirect` | HTTP→HTTPS middleware (with `ingress.tls`) |
| `publish.port` | `3000` | Published port (published mode) |
| `publish.mode` | `ingress` | `ingress` \| `host` |
| `service.port` | `8080` | Port Open WebUI listens on (`PORT`) |
| `database.type` | `sqlite` | `sqlite` \| `postgres` |
| `database.postgres.host` / `.port` | `postgres_postgres` / `5432` | PostgreSQL address |
| `database.postgres.name` / `.username` | `openwebui` / `openwebui` | Database and role |
| `database.postgres.passwordSecretName` | `open_webui_db_password` | Secret holding the password |
| `database.postgres.network` | `postgres-net` | External overlay PostgreSQL is on |
| `database.postgres.sslMode` | `disable` | libpq `sslmode` |
| `vectorDb.type` | `chroma` | `chroma` (embedded, single shape) \| `pgvector` |
| `storage.provider` | `local` | `local` \| `s3` |
| `storage.s3.endpointUrl` | `http://rustfs-rustfs:9000` | S3 endpoint |
| `storage.s3.bucket` / `.region` | `open-webui` / `us-east-1` | Existing bucket and its region |
| `storage.s3.addressingStyle` | `path` | `path` \| `virtual` \| `auto` (boto3 decides) |
| `storage.s3.keyPrefix` | `""` | Object key prefix |
| `storage.s3.accessKeyIdSecretName` | `open_webui_s3_access_key_id` | Secret holding the access key id |
| `storage.s3.secretAccessKeySecretName` | `open_webui_s3_secret_access_key` | Secret holding the secret key |
| `storage.s3.network` | `rustfs-net` | External overlay the S3 endpoint is on |
| `redis.mode` | `none` | `none` \| `embedded` \| `external` |
| `redis.host` / `.port` / `.db` | `redis_redis` / `6379` / `0` | External Redis |
| `redis.network` | `redis-net` | External overlay the Redis is on |
| `redis.auth.enabled` / `.secretName` | `true` / `open_webui_redis_password` | External Redis password |
| `redis.image.repository` / `.tag` | `redis` / pinned in `values.yaml` | Image of the embedded Redis |
| `backend.enabled` / `.network` | `false` / `ollama-internal` | Join the overlay the model servers are on |
| `ollama.baseUrls` | `[]` | Ollama URLs; empty switches Ollama off (first start only) |
| `openai.baseUrls` | `[]` | OpenAI-compatible URLs, e.g. vLLM's `/v1`; empty switches it off (first start only) |
| `openai.apiKey.enabled` / `.secretName` | `false` / `open_webui_openai_api_key` | Secret holding the key sent to every URL |
| `webSearch.enabled` / `.network` | `false` / `searxng-net` | Search the web through SearXNG, and join the overlay it is on (first start only) |
| `webSearch.searxngUrl` | `http://searxng_searxng:8080` | SearXNG's base URL; Open WebUI queries `<searxngUrl>/search` |
| `oidc.enabled` | `false` | OpenID Connect login |
| `oidc.providerUrl` | `""` | The provider's discovery document URL |
| `oidc.clientId` | `""` | Client id |
| `oidc.clientSecretSecretName` | `open_webui_oidc_client_secret` | Secret holding the client secret |
| `oidc.providerName` | `SSO` | Login button label |
| `oidc.scopes` | `openid email profile` | Requested scopes |
| `oidc.signup` | `true` | Create an account on a first SSO login |
| `oidc.mergeAccountsByEmail` | `false` | Log an SSO user into the account with the same email |
| `caBundle.enabled` / `.configName` | `false` / `open_webui_ca_bundle` | Config holding PEM CA certificate(s) to trust besides the public ones |
| `offline` | `false` | `OFFLINE_MODE`: no Hugging Face downloads, no update check |
| `huggingFace.token.enabled` / `.secretName` | `false` / `open_webui_hf_token` | Secret holding a Hugging Face token, read through `HF_TOKEN_PATH`: higher Hub rate limits, and gated models |
| `metrics.enabled` | `false` | Add the OpenTelemetry Collector |
| `metrics.image.repository` / `.tag` | `otel/opentelemetry-collector` / pinned in `values.yaml` | Collector image |
| `metrics.network` | `monitoring` | Overlay Prometheus scrapes on |
| `metrics.resources.limits.memory` | `256M` | Collector memory limit |
| `extraNetworks` | `[]` | More existing overlays to join, to reach services the other `*.network` values do not cover; never created |
| `extraEnv` | `{}` | Extra environment, overriding the chart's, except what the launch wrapper exports (`DATABASE_URL`, `REDIS_URL` with a password, the S3 keys, `OPENAI_API_KEYS`, `OAUTH_CLIENT_SECRET`, `WEBUI_ADMIN_PASSWORD`, `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`) |
| `placement.constraints` | `[]` | Extra scheduling constraints |
| `resources.limits.memory` / `reservations.memory` | `""` | Per-task memory limit / reservation |
| `healthcheck.enabled` | `true` | The image's `/health` check |
| `healthcheck.interval` / `.timeout` / `.retries` | `30s` / `10s` / `3` | Healthcheck timing |
| `healthcheck.startPeriod` | `180s` | Grace period for first start and migrations |
| `healthcheck.monitor` | `5m` | Swarm rollout monitor window; must outlast the healthcheck's worst case |
| `labels` | `{}` | Extra deploy labels |

## Licence

Open WebUI is distributed under its own BSD-3-based
[licence](https://github.com/open-webui/open-webui/blob/main/LICENSE) with a branding clause:
replacing the Open WebUI name or logo needs a licence from its authors unless 50 or fewer
users use it in a 30-day period. This chart deploys the unmodified upstream image.
