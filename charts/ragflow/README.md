# ragflow

[RAGFlow](https://ragflow.io/) retrieval-augmented generation engine on Docker Swarm. The image
runs one server, `ragflow_server` (API, admin API and ingestion workers), behind its own nginx
on port 80. It keeps no local state: everything lives in five backing services, each **embedded**
(run by this stack, the default) or **external** (yours, on its own overlay):

| Service | Role | Embedded image | External |
|---------|------|----------------|----------|
| `ragflow` | web app, API, admin API, document parsing and ingestion | — | — |
| `mysql` | metadata database (users, datasets, documents, chats) | MySQL 8.4 LTS | MySQL 8.x or MariaDB, e.g. the [mariadb](../mariadb) chart |
| `elasticsearch` | document engine: chunks, vectors, full-text | Elasticsearch 8.x, security on | a cluster, e.g. the [elasticsearch](../elasticsearch) chart |
| `rustfs` | object storage for uploaded files (S3 API) | RustFS | any S3-compatible endpoint: the [rustfs](../rustfs) or [seaweedfs](../seaweedfs) chart, AWS S3 |
| `kvrocks` | cache, distributed locks, checkpoints (Redis protocol) | kvrocks | kvrocks or Redis, e.g. the [redis](../redis) chart |
| `nats` | the JetStream queue the ingestion workers consume | NATS | a NATS server with JetStream |

The embedded backends sit on the stack's own `internal` overlay, which is not attachable, and with
persistence on each is pinned to the data node. RAGFlow reaches each at a release-scoped alias,
`<release>-<service>`, never the bare service name, which another stack's service on a shared
overlay such as `traefik-public` could also answer to. RAGFlow itself has no volume and
schedules anywhere.

RAGFlow's image hardcodes every backend's port in its configuration template. The chart sets each
connection setting as a `RAGFLOW_<SECTION>_<KEY>` environment variable instead, which overrides
any key of that configuration, so an external service may listen on any port.

## Prerequisites

1. **Label the data node** (the embedded backends' volumes are node-local):

   ```bash
   docker node update --label-add ragflow-data=true <node>
   ```

   Skip this on a single-node swarm and set `persistence.nodeLabel=""`.

2. **Pre-create the Swarm secrets.** The chart validates them but never creates them. With the
   embedded backends the same secrets also set them up, so both sides agree:

   ```bash
   printf '%s' '<password>'         | docker secret create ragflow_admin_password -  # the superuser
   openssl rand -hex 32    | tr -d '\n' | docker secret create ragflow_secret_key -   # signs sessions
   openssl rand -base64 32 | tr -d '\n' | docker secret create ragflow_connector_key - # see below
   openssl rand -hex 24    | tr -d '\n' | docker secret create ragflow_db_password -
   openssl rand -hex 24    | tr -d '\n' | docker secret create ragflow_elastic_password -
   openssl rand -hex 16    | tr -d '\n' | docker secret create ragflow_s3_access_key -
   openssl rand -hex 32    | tr -d '\n' | docker secret create ragflow_s3_secret_key -
   openssl rand -hex 32    | tr -d '\n' | docker secret create ragflow_redis_password -
   ```

   `ragflow_connector_key` encrypts the credentials of data-source connectors (a database, a
   Confluence, a bucket RAGFlow syncs from) before they reach the database. It must be 32 random
   bytes, base64-encoded on one line, or RAGFlow refuses to start. **Back it up**: with a lost key
   the stored credentials cannot be decrypted and every connector must be entered again.

   The embedded MySQL refuses a database password with a quote or backslash, which its image's
   first-start SQL does not escape. RustFS takes the S3 keys as its root keys: no whitespace,
   never its public default
   `rustfsadmin`. kvrocks' password may not hold whitespace, `#`, a quote or a backslash, which
   its config file would cut or unquote.

3. **`traefik-public`** (traefik and none exposure) and the overlay of every external backend are
   declared `autoCreate: false`: provision them with their charts, or pre-create them.

## Installing

Everything embedded, behind the [traefik](../traefik) chart:

```bash
swarmcli charts install ragflow swarmcli-charts/ragflow \
  --set ingress.host=ragflow.example.com
```

With the backends this repository has charts for running outside the stack (see
[Backing services](#backing-services) for setting each one up):

```bash
swarmcli charts install ragflow swarmcli-charts/ragflow \
  --set ingress.host=ragflow.example.com \
  --set database.mode=external --set database.host=mariadb_mariadb \
  --set elasticsearch.mode=external --set elasticsearch.url=http://elasticsearch:9200 \
  --set storage.mode=external --set storage.endpoint=rustfs-rustfs:9000 \
  --set kvrocks.mode=external --set kvrocks.host=redis_redis
```

The first start takes a few minutes. RAGFlow connects to each backend once at start and exits
while one is not up yet, so Swarm restarts it until all are; then it migrates the database before
it answers. The deploy waits for it (`healthcheck.startPeriod`).

### Deploying with swarmcli-cd

[swarmcli-cd](https://github.com/Eldara-Tech/swarmcli-cd) deploys a release only if its
application's `allow` names every `external:` secret, config, volume and network the release
references, whatever its name. A default install needs:

```yaml
- name: ragflow            # an application in the swarmcli-cd app set
  source: { ... }
  allow:
    secrets:  [ragflow_admin_password, ragflow_secret_key, ragflow_connector_key, ragflow_db_password,
               ragflow_elastic_password, ragflow_s3_access_key, ragflow_s3_secret_key, ragflow_redis_password]
    networks: [traefik-public]
```

Each external backend adds its `network` (`mariadb-net`, `elasticsearch-net`, `rustfs-net`,
`redis-net`, `nats-net` by default), and every `extraNetworks` overlay goes under `networks` too.
Each entry is the name itself, so an override in values needs the same change here. See
[`allow`](https://github.com/Eldara-Tech/swarmcli-cd/blob/main/docs/configuration.md#allow-optional)
in the swarmcli-cd docs.

## Signing in

On its **first** start RAGFlow creates a superuser, `admin.email` (`admin@ragflow.io` by
default), with the password in `ragflow_admin_password`. The superuser signs in to the admin
console at `https://<ingress.host>/admin`, where it creates users and sees the state of every
backend; it cannot sign in to the web app itself. Changing the secret later changes nothing:
change the password in the console.

Public sign-up is **off** (`registration.enabled: false`), unlike upstream's default: users are
created in the admin console. Set it to `true` to let anyone who reaches the web app create an
account.

## Exposure

`exposure.mode` controls how the web app (port 80 in the container: the app, `/api/v1` and
`/api/v1/admin`) is reached:

- **`traefik`** (default) — Traefik deploy labels on `exposure.network`, TLS at the edge. Defaults
  match the [traefik](../traefik) chart (entrypoints `http`/`https`, cert resolver `le`,
  constraint label `traefik-public`, redirect middleware `https-redirect`); override the
  `traefik.*` values if you run your own Traefik.
- **`published`** — publish `publish.port` on the swarm directly (plain HTTP, no proxy).
- **`none`** — no port and no labels; RAGFlow sits on `exposure.network` so your own reverse proxy,
  joined to that overlay, can reach it on port 80.

The image's nginx accepts uploads up to 1 GiB; RAGFlow itself caps one document at 128 MiB
(`MAX_DOCUMENT_UPLOAD_SIZE` through `extraEnv` raises it). Behind Traefik an upload must also
arrive within its entrypoint's read timeout, which the [traefik](../traefik) chart leaves at
Traefik v3's default of 60 seconds.

## Backing services

Each backend's `mode` is `embedded` or `external`. In embedded mode the chart ignores the
backend's address values (RAGFlow dials its alias, `<release>-mysql:3306`,
`http://<release>-elasticsearch:9200`, `<release>-rustfs:9000`, `<release>-kvrocks:6379`,
`<release>-nats:4222`); in external mode it runs nothing and RAGFlow joins the backend's
`network`.

**Switching a backend's mode on an installed release moves no data**: the new backend starts
empty. swarmcli does not prune, so the old embedded service keeps running with its volume until
you remove it (`docker service rm <release>_<service>`); migrate its data first if you need it.

### Database

RAGFlow's metadata database is MySQL or MariaDB here. Its `DB_TYPE` accepts `mysql`,
`oceanbase` and `vastbase`, and it refuses PostgreSQL at start, although its own `.env` lists it.

- **Embedded** — MySQL 8.4 LTS, persistent. MySQL creates `database.name` and
  `database.username` from `ragflow_db_password` on its first start; root has the same password
  and exists only as `root@localhost`, so `docker exec` into the task to administer it.
- **External** — MySQL 8.x or MariaDB. The database must exist with the utf8mb4 character set
  (the default of MySQL 8 and MariaDB 11.6+); RAGFlow creates its tables and needs every
  privilege on that database, nothing more. With the [mariadb](../mariadb) chart:

  ```bash
  swarmcli charts install mariadb swarmcli-charts/mariadb \
    --set auth.appUser.username=ragflow --set auth.appUser.database=rag_flow \
    --set auth.appUser.secretName=ragflow_db_password \
    --set 'extraArgs[0]=--max-connections=1000'
  ```

  and `database.host=mariadb_mariadb` on `database.network=mariadb-net` (the defaults).

RAGFlow pools up to 900 connections per process, above MySQL's default limit of 151. The embedded
MySQL allows 1000; give an external server at least as many.

### Elasticsearch

RAGFlow's client is go-elasticsearch v8.

- **Embedded** — a single-node Elasticsearch 8.x with security on: the `elastic` user's password
  is `ragflow_elastic_password`. `discovery.type=single-node` skips the bootstrap checks, so it
  starts without host changes; for a real corpus set `vm.max_map_count=262144` on the data node
  anyway (`sysctl -w vm.max_map_count=262144`) and size `elasticsearch.embedded.javaOpts` (2 GiB
  heap by default) and `elasticsearch.embedded.resources` above it.
- **External** — `elasticsearch.url` is the one address RAGFlow sends every request to, with
  `elasticsearch.username` and its password in `elasticsearch.passwordSecretName`. For the
  [elasticsearch](../elasticsearch) chart that is its shared alias `http://elasticsearch:9200`
  on `elasticsearch-net`, the `elastic` user and the secret named by its
  `auth.elasticPasswordSecretName`. **RAGFlow does not verify an https certificate**: TLS there
  encrypts, it does not authenticate the cluster.

### Object storage

RAGFlow talks to object storage over the S3 API.

- **Embedded** — RustFS, persistent, with the two S3 secrets as its root keys. RAGFlow creates a
  bucket per dataset.
- **External** — `storage.endpoint` is `host:port`, no scheme; `storage.secure` selects https,
  and `storage.verify` checks its certificate against the system CAs. `storage.bucket` empty
  gives each dataset a bucket of its own, which the access key must be allowed to create; a name
  puts every dataset in that one bucket, which must already exist. `storage.prefixPath` prefixes
  every key either way. For the [rustfs](../rustfs) chart: `storage.endpoint=<release>-rustfs:9000` on
  `rustfs-net`, and the two secret names set to its `s3.accessKeySecret` /
  `s3.secretKeySecret`. For AWS S3:
  `storage.endpoint=s3.<region>.amazonaws.com:443`, `storage.secure=true` and
  `storage.network=""`.

RAGFlow's health report probes the store at `/minio/health/live`, which RustFS and MinIO serve. A
store that does not (AWS S3) shows the storage as unhealthy in `/api/v1/system/healthz` and the
admin console, while uploads work.

### kvrocks

Cache, distributed locks and checkpoints, over the Redis protocol. RAGFlow keeps state there that
it needs across restarts, so it must persist and must never evict keys.

- **Embedded** — kvrocks (Redis protocol on RocksDB, so nothing is evicted), persistent, started
  with `ragflow_redis_password`. It runs as uid 999, not root.
- **External** — kvrocks or Redis, with a password: RAGFlow always authenticates, sends `AUTH
  <password>` without a user name, and speaks neither TLS nor cluster mode. The
  [redis](../redis) chart (`redis_redis` on `redis-net`, persistent with AOF) fits; point its
  `auth.secretName` at `ragflow_redis_password`. `kvrocks.db` picks the database number.

### NATS

The queue the ingestion workers consume, on JetStream. RAGFlow connects **without credentials**: it
has no setting for them.

- **Embedded** — NATS with JetStream, its store persistent.
- **External** — `nats.host`/`nats.port` on `nats.network`. The server must have JetStream on and
  let an anonymous client use it.

### Not included: ClickHouse

Upstream's compose file has a ClickHouse service behind an optional profile. The published image
never connects to it: its ClickHouse driver is a stub in the open-source build, so the chart does
not run one.

## Reaching co-located services

`extraNetworks` lists overlays RAGFlow joins to reach services by name that the backend values do
not cover: an [Ollama](../ollama) or vLLM for models, a database to sync from, an MCP server.
Each must exist already; none is created here.

RAGFlow refuses outbound connections to private addresses, which every Swarm overlay uses, from
agent tools, MCP servers, data-source connectors and cloud model providers, so that a user cannot
aim them at the internal network. Providers meant for local inference (Ollama, vLLM,
OpenAI-API-Compatible, Xinference, LocalAI and others) are exempt: adding Ollama at
`http://ollama:11434` on an overlay in `extraNetworks` needs nothing more.
`allowPrivateHosts: true` (`ALLOW_ANY_HOST`) lifts the check for everything, which a database on
an overlay needs as a data source, at the cost of letting any user reach every service on
RAGFlow's networks. RAGFlow has no narrower allow-list, so keep `extraNetworks` to what RAGFlow
should reach.

**Never select the `local` code sandbox** in the admin console's sandbox settings. It runs agent
code inside the RAGFlow task itself, with no isolation (upstream calls it "not a security
boundary"), and that task holds every backend credential: the code could read them from
`/run/secrets`.

## Storage and backups

With `persistence.enabled` (default) every embedded backend has a named volume and is pinned to
the `persistence.nodeLabel` node. `persistence.enabled: false` drops the volumes and the pin:
every backend restart loses its data, which suits an evaluation only. Each backend's
`embedded.volumePath` bind-mounts a host directory instead of its named volume. The directory must
exist on the data node, owned by the user the backend runs as: uid 1000 for Elasticsearch, 10001
for RustFS, 999 for kvrocks (`install -d -o <uid> <dir>`); MySQL takes ownership of its own, and
NATS runs as root.

A consistent backup covers every backend at the same moment, since the database refers to objects,
index entries and queue state. The simplest is cold, with every service stopped, because a copy
of a running database's or Elasticsearch's data directory may not restore (release `ragflow`):

```bash
docker service scale ragflow_ragflow=0
docker service scale ragflow_mysql=0 ragflow_elasticsearch=0 ragflow_rustfs=0 ragflow_kvrocks=0 ragflow_nats=0
# back up the volumes (or the host paths) on the data node, then:
docker service scale ragflow_mysql=1 ragflow_elasticsearch=1 ragflow_rustfs=1 ragflow_kvrocks=1 ragflow_nats=1
docker service scale ragflow_ragflow=1
```

External backends are backed up where they run, with RAGFlow scaled to 0 meanwhile.

## Upgrades

RAGFlow migrates its database when it starts and refuses to start against a database a newer
version has migrated, so an upgrade cannot be rolled back without restoring the backup taken
before it. The chart stops the old task before it starts the new one (`order: stop-first`). Take a
backup first, and upgrade with the release's own values file (`-f`), not `--reuse-values`, which
drops the defaults a newer chart version adds. A long migration may outlast
`healthcheck.startPeriod`; raise it, and `healthcheck.monitor` with it, before an upgrade across
many releases.

## Metrics

RAGFlow serves no Prometheus metrics and pushes no OpenTelemetry metrics (only traces), so
`metrics.enabled` covers the backends the chart embeds. An external backend is monitored where it
runs: this repository's mariadb, elasticsearch, rustfs and redis charts each have metrics of their
own.

One [OpenTelemetry Collector](https://opentelemetry.io/docs/collector/), `<release>_metrics`, is
the only service on the `monitoring` overlay, with the deploy labels `prometheus.io/scrape=true` and
`prometheus.io/port=8889`, where the [prometheus-stack](../prometheus-stack) chart scrapes by
default, so Prometheus finds it with no scrape config. It scrapes an exporter per embedded backend
over the stack's internal overlay and receives RustFS's own push there:

| Backend | Exporter | Credential |
|---------|----------|------------|
| MySQL | [mysqld-exporter](https://github.com/prometheus/mysqld_exporter) | its own user, `PROCESS` and `REPLICATION CLIENT` only |
| Elasticsearch | [elasticsearch-exporter](https://github.com/prometheus-community/elasticsearch_exporter) | its own user, with a role holding cluster `monitor` only |
| kvrocks | [kvrocks-exporter](https://github.com/RocksLabs/kvrocks_exporter) | kvrocks' password: kvrocks has no ACL |
| NATS | [prometheus-nats-exporter](https://github.com/nats-io/prometheus-nats-exporter) | none |
| RustFS | RustFS itself, pushing OTLP | none |

```bash
openssl rand -hex 24 | tr -d '\n' | docker secret create ragflow_mysql_exporter_password -
openssl rand -hex 24 | tr -d '\n' | docker secret create ragflow_es_exporter_password -
swarmcli charts upgrade ragflow swarmcli-charts/ragflow -f ragflow-values.yaml --set metrics.enabled=true
```

Pass the values you installed with (`-f`, or every `--set` again), not `--reuse-values`: across a
chart-version change that flag replaces the new version's defaults with the old release's values,
so every `metrics.*` key renders as `<no value>`
([swarmcli#687](https://github.com/Eldara-Tech/swarmcli/issues/687)).

- **Turning metrics on or off restarts MySQL and RustFS once.** The embedded MySQL's root exists
  only inside its container, so MySQL itself creates the exporter's user at every start, from an
  init file; RustFS gets its push settings in its environment. Elasticsearch, kvrocks and NATS
  keep running: a one-shot, `<release>_elasticsearch-exporter-user`, creates Elasticsearch's
  exporter user through the security API.
- **Only the collector joins `monitoring`.** mysqld-exporter's `/probe` sends its credentials to
  whatever host a caller names, elasticsearch-exporter's makes requests to any address, and
  kvrocks-exporter holds kvrocks' only credential, so every exporter stays on the stack's internal
  overlay. The collector's OTLP receiver, though, answers on both overlays, unauthenticated, behind
  a `memory_limiter`; it keeps only RustFS's own metric families from a push and labels them as
  RustFS, so a push cannot pose as an exporter's series and hide a backend's outage.
- **Rotating** an exporter password: create a secret under a new name and point
  `metrics.mysql.secretName` or `metrics.elasticsearch.secretName` at it. The MySQL one restarts
  MySQL, the Elasticsearch one runs the one-shot again.
- **An Elasticsearch rebuilt from an empty volume** loses the exporter's user with everything else:
  run the one-shot again, `docker service update --force <release>_elasticsearch-exporter-user`.
  MySQL recreates its exporter user at every start by itself.
- **`metrics.network` must differ from every other overlay of the chart**; the render refuses
  otherwise.
- **Turning metrics off leaves the collector and the exporters running**, because swarmcli deploys
  without pruning: `docker service rm <release>_metrics <release>_mysql-exporter
  <release>_elasticsearch-exporter <release>_elasticsearch-exporter-user <release>_kvrocks-exporter
  <release>_nats-exporter`. The exporters' accounts stay too: drop them with `DROP USER
  'exporter'@'%'` in MySQL (as root, from `docker exec` into its task) and by deleting the
  `ragflow_exporter` user and role through Elasticsearch's security API.
- **RAGFlowRustFSNotReporting** fires only while the release's collector is up, so neither an
  uninstall nor turning metrics off raises it, once the collector is removed as above.
- With **swarmcli-cd**, add the two exporter secrets to `allow.secrets` and `monitoring` to
  `allow.networks`.

### Alerts and a dashboard

The chart ships both under [`monitoring/`](monitoring) for your Prometheus and Grafana, and deploys
neither: scraping is automatic, but which rules and dashboards a monitoring stack loads is its
operator's choice. With the prometheus-stack chart they go in through its own configuration:

```bash
base=https://raw.githubusercontent.com/Eldara-Tech/swarmcli-charts/main/charts/ragflow/monitoring
curl -fsSL -O "$base/ragflow-rules.yml" -O "$base/ragflow-dashboard.json"
v="$(swarmcli charts status mon | sed -n 's/^CHART: prometheus-stack-//p')"
swarmcli charts upgrade mon swarmcli-charts/prometheus-stack --version "${v:?}" --reuse-values \
  --set-file prometheus.extraRules.ragflow=./ragflow-rules.yml \
  --set-file grafana.dashboards.ragflow=./ragflow-dashboard.json
```

`--version` keeps prometheus-stack at the version it runs, the only case in which `--reuse-values`
is safe (Eldara-Tech/swarmcli#687).

A release file and swarmcli-cd take values files only, not `--set-file`, so there both files go in
as values files: each file's content, as it is, indented under its key as a block string. From the
two files downloaded above:

```bash
mkdir -p monitoring/rules monitoring/dashboards
{ printf 'prometheus:\n  extraRules:\n    ragflow: |\n'; sed 's/^./      &/' ragflow-rules.yml; } > monitoring/rules/ragflow.yaml
{ printf 'grafana:\n  dashboards:\n    ragflow: |\n'; sed 's/^./      &/' ragflow-dashboard.json; } > monitoring/dashboards/ragflow.yaml
```

The dashboard stays JSON: converted to YAML it becomes a mapping, which the render refuses (`got
object, want string`). prometheus-stack's README, *Keeping your setup in git*, shows where to list
the two files.

- **Alerts** (`ragflow-rules.yml`). Critical, while RAGFlow loses service, writes or data now:
  `RAGFlowMySQLDown`, `RAGFlowElasticsearchUnreachable`, `RAGFlowElasticsearchClusterRed`,
  `RAGFlowElasticsearchDiskFull` (past the flood stage, indices read-only), `RAGFlowKvrocksDown`,
  `RAGFlowKvrocksDiskFull`, `RAGFlowNATSDown`, `RAGFlowNATSStreamFull` and
  `RAGFlowNATSStorageFull` (either refuses the tasks RAGFlow queues),
  `RAGFlowRustFSNotReporting` and `RAGFlowRustFSDriveOffline`. Warnings for what predicts one of
  those: `RAGFlowExporterDown`, `RAGFlowMySQLConnectionsNearLimit`,
  `RAGFlowElasticsearchHeapTooHigh` (from elasticsearch_exporter's example rules, Apache-2.0, where
  it is critical), `RAGFlowElasticsearchDiskSpaceLow`,
  `RAGFlowKvrocksDiskSpaceLow`, `RAGFlowKvrocksBackgroundErrors`, `RAGFlowNATSStreamNearFull`,
  `RAGFlowNATSStorageNearLimit`, `RAGFlowIngestionStalled` and `RAGFlowRustFSCapacityLow`.
- **Dashboard** (`ragflow-dashboard.json`, uid `ragflow`): each backend's state, then MySQL
  connections and commands, Elasticsearch heap and disk, kvrocks disk, clients and memory, NATS
  stream fill, consumer backlog and JetStream store, RustFS capacity and requests. Pick a release
  by its `stack`.

The dashboard picks a release by the `stack` label prometheus-stack's discovery puts on every
target, and the alerts carry it. Another Prometheus needs the same relabelling of
`__meta_dockerswarm_service_label_com_docker_stack_namespace` to `stack`.

## Values

| Key | Default | Description |
|-----|---------|-------------|
| `image.repository` | `infiniflow/ragflow` | RAGFlow image |
| `image.tag` | `""` | Tag — defaults to `appVersion` in Chart.yaml |
| `ingress.host` / `.tls` | `ragflow.example.com` / `true` | Public address; HTTPS at the edge (traefik mode) |
| `exposure.mode` | `traefik` | `traefik` \| `published` \| `none` |
| `exposure.network` | `traefik-public` | Edge overlay (traefik & none modes) |
| `traefik.*` | see `values.yaml` | Cert resolver / entrypoints / router name / constraint label / redirect middleware |
| `publish.port` / `.mode` | `8080` / `ingress` | Host port + publish mode (published exposure) |
| `admin.email` / `.passwordSecretName` | `admin@ragflow.io` / `ragflow_admin_password` | Superuser created on the first start |
| `secretKey.secretName` | `ragflow_secret_key` | Secret signing session tokens |
| `connectorKey.secretName` | `ragflow_connector_key` | 32-byte base64 key encrypting connector credentials |
| `registration.enabled` | `false` | Public sign-up |
| `allowPrivateHosts` | `false` | Lift RAGFlow's private-address guard (`ALLOW_ANY_HOST`) |
| `persistence.enabled` / `.nodeLabel` | `true` / `ragflow-data` | Embedded backends' volumes and their node pin |
| `placement.constraints` | `[]` | Extra constraints on every service |
| `database.mode` | `embedded` | `embedded` \| `external` |
| `database.host` / `.port` | `mariadb_mariadb` / `3306` | External server |
| `database.name` / `.username` / `.passwordSecretName` | `rag_flow` / `ragflow` / `ragflow_db_password` | Database and account |
| `database.network` | `mariadb-net` | External server's overlay |
| `database.embedded.*` | see `values.yaml` | MySQL image, `volumeName`, `volumePath` |
| `elasticsearch.mode` | `embedded` | `embedded` \| `external` |
| `elasticsearch.url` | `http://elasticsearch:9200` | External cluster's address |
| `elasticsearch.username` / `.passwordSecretName` | `elastic` / `ragflow_elastic_password` | Credentials (embedded: always `elastic`) |
| `elasticsearch.network` | `elasticsearch-net` | External cluster's overlay |
| `elasticsearch.embedded.*` | see `values.yaml` | Image, `javaOpts`, `volumeName`, `volumePath`, `resources` |
| `storage.mode` | `embedded` | `embedded` \| `external` |
| `storage.endpoint` | `rustfs-rustfs:9000` | External S3 endpoint, `host:port` |
| `storage.secure` / `.verify` | `false` / `true` | https to the endpoint; verify its certificate |
| `storage.bucket` / `.prefixPath` | `""` / `""` | One pre-created bucket (empty = a bucket per dataset); a key prefix |
| `storage.accessKeySecretName` / `.secretKeySecretName` | `ragflow_s3_access_key` / `ragflow_s3_secret_key` | S3 key pair |
| `storage.network` | `rustfs-net` | External endpoint's overlay; `""` for none |
| `storage.embedded.*` | see `values.yaml` | RustFS image, `volumeName`, `volumePath` |
| `kvrocks.mode` | `embedded` | `embedded` \| `external` |
| `kvrocks.host` / `.port` / `.db` | `redis_redis` / `6379` / `1` | External server; database number |
| `kvrocks.passwordSecretName` | `ragflow_redis_password` | Password |
| `kvrocks.network` | `redis-net` | External server's overlay |
| `kvrocks.embedded.*` | see `values.yaml` | kvrocks image, `volumeName`, `volumePath` |
| `nats.mode` | `embedded` | `embedded` \| `external` |
| `nats.host` / `.port` | `""` / `4222` | External server (required in external mode) |
| `nats.network` | `nats-net` | External server's overlay |
| `nats.embedded.*` | see `values.yaml` | NATS image, `volumeName`, `volumePath` |
| `metrics.enabled` | `false` | Collector and exporters for the embedded backends (see [Metrics](#metrics)) |
| `metrics.network` | `monitoring` | Overlay the collector shares with Prometheus |
| `metrics.collector.*` | see `values.yaml` | Collector image and memory limit |
| `metrics.mysql.username` / `.secretName` | `exporter` / `ragflow_mysql_exporter_password` | MySQL exporter user |
| `metrics.elasticsearch.username` / `.secretName` | `ragflow_exporter` / `ragflow_es_exporter_password` | Elasticsearch exporter user and role |
| `metrics.<backend>.image` | see `values.yaml` | Exporter images (mysql, elasticsearch, kvrocks, nats) |
| `extraNetworks` | `[]` | Extra external overlays RAGFlow joins |
| `extraEnv` | `{}` | Extra environment for RAGFlow, merged last |
| `resources.*` | `""` | RAGFlow's memory limit / reservation |
| `healthcheck.*` | see `values.yaml` | RAGFlow's healthcheck and rollout monitor window |
| `labels` | `{}` | Extra deploy labels on RAGFlow |
