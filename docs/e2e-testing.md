# Testing charts end-to-end locally

This repo has **two** test loops. Most of the time you only need the first; reach
for the second when you want to prove a chart actually *runs*, not just that it
renders.

| Loop | Command | Needs a Swarm? | What it proves | Runs in CI? |
|------|---------|----------------|----------------|-------------|
| **Data-only** (`== CI`) | `make test` | no | the template renders to a valid stack | yes |
| **End-to-end** | `make e2e` | **yes** | the stack deploys, converges, and serves | partly — see below |

`make test` is covered in [CONTRIBUTING.md](../CONTRIBUTING.md#testing-locally--ci):
it renders each chart against its `ci/*-values.yaml` fixtures, runs the
`<no value>` guard, `docker compose config`, the security scan, and the
requirements check. It never deploys anything, so it is fast and fork-safe — and
it is exactly what the `charts.yml` workflow runs.

`make e2e` goes the rest of the way: it **deploys each fixture to a real Docker
Swarm**, waits for the services to converge, optionally smoke-tests them, and
tears the release back down. It needs a running Swarm and pulls real images.

Both loops render with **one** swarmcli — whatever `install-swarmcli.sh` built,
which is `main`. Neither proves a chart runs on the *released* swarmcli a user
actually has. That third, orthogonal question has its own check — see
[Verifying the swarmcli floor](#verifying-the-swarmcli-floor).

The `e2e.yml` workflow runs this loop **in CI** on a throwaway single-node swarm
(`E2E_SWARM_INIT=1`), as **one job per chart** (a `strategy.matrix`, so charts run in
parallel and in isolation). Each job runs a **curated fixture subset** (via `E2E_CASES`,
below) — the cheap "does it deploy and come up" smoke — while the **full** local
`make e2e` still runs *every* fixture. It stays fork-safe because it uses only public
images and dummy on-runner secrets, never a repo secret. **Add a chart to CI** with one
`matrix.include` line `{chart, cases, full, timeout}`, plus `ci/e2e-setup.sh` /
`ci/e2e-teardown.sh` (see [Setup / teardown hooks](#setup--teardown-hooks-cie2e-setupsh))
only if the chart needs external resources — charts that converge solo (whoami,
swarm-cronjob) need no hooks.

> **It tests your working tree, not a published chart.** `make e2e` installs the
> chart straight from its local directory (`./charts/<name>`), so you can validate
> a chart you are *still editing* — **before you commit, open a PR, or release
> anything**. Nothing has to be packaged, tagged, or pushed first. (Mechanically,
> swarmcli resolves any chart reference that exists as a local path directly; only
> a `repo/chart` reference falls back to a published `index.yaml`. See
> [Manual lifecycle walkthrough](#manual-lifecycle-walkthrough).)

## Prerequisites

- Everything `make test` needs (`make install-tools` builds the swarmcli
  renderer and reports any missing helpers).
- **A Docker Swarm.** A single node is enough:

  ```bash
  docker swarm init                 # make this host a one-node manager
  docker info --format '{{.Swarm.LocalNodeState}}'   # -> active
  ```

  > To undo it later: `docker swarm leave --force`.

That is all — no registry and no multi-node cluster. Charts pull images from
their public registries (ghcr.io, docker.io) directly.

## Quick start

```bash
make e2e                 # deploy + verify every chart × fixture, then tear down
make e2e CHART=whoami    # just one chart
```

A run looks like:

```
── whoami [default]  (release: e2e-whoami-default)
   smoke: ci/e2e-check.sh
   OK
...
All charts deployed, converged, and tore down cleanly.
```

Tunables (env vars):

- `E2E_TIMEOUT` — convergence wait per release (default `3m`). Raise it on a slow
  link where image pulls dominate: `E2E_TIMEOUT=10m make e2e`.
- `E2E_SWARM_INIT=1` — let the harness run `docker swarm init` for you when no
  swarm is active (handy for throwaway VMs/CI runners; off by default because it
  mutates global Docker state).
- `E2E_CASES` — space/comma-separated fixture **case** names to run (the `<case>` in
  `ci/<case>-values.yaml`); unset ⇒ every fixture (the `make e2e` default). CI sets a
  curated subset per chart; run one case locally with e.g.
  `E2E_CASES=default make e2e CHART=redis`. A set `E2E_CASES` that matches no fixture for
  a chart fails loudly (guards against a typo silently passing green).
- `E2E_FULL_WINDOW` — the cases that sit out the chart's whole `healthcheck.monitor`; every
  other case gets 30 seconds. Unset ⇒ all of them sit it out. `--wait` holds a release for that
  window however soon it is healthy, so `E2E_FULL_WINDOW=default make e2e CHART=keycloak` takes
  a fraction of the time. `e2e.yml` sets it from the matrix's `full`; `nightly.yml` does not, so
  a task that dies late in its window is still caught within a day.

## What `make e2e` does

For every chart × `ci/*-values.yaml` fixture, `scripts/e2e-test.sh`:

1. **pre-cleans** — uninstalls any leftover `e2e-<chart>-<case>` release (and runs
   the teardown hook) from a prior crashed run.
2. **sets up (optional)** — if `charts/<chart>/ci/e2e-setup.sh` is executable, runs
   it *before* install to provision external prerequisites swarmcli validates but
   never creates (external secrets, node labels, a co-located backend). See
   [Setup / teardown hooks](#setup--teardown-hooks-cie2e-setupsh).
3. **installs and converges** — `swarmcli charts install <release> ./charts/<chart> -f <fixture> --wait`,
   straight from your local working-tree directory (no packaging or publishing). A
   non-zero exit (rejected manifest, failed pre-flight) fails the case. swarmcli
   auto-creates any external attachable overlay the chart declares in
   `requirements.yaml` (e.g. `traefik-public`).
4. **waits for convergence** — the same step: `--wait --timeout $E2E_TIMEOUT`
   (default `3m`; raise it for slow image pulls). swarmcli holds until every task
   is actually `Running` on an active node and has survived swarm's own monitor
   window, and it treats a completed one-shot service as converged rather than
   waiting for a task that will never come back.
5. **smoke-tests (optional)** — if `charts/<chart>/ci/e2e-check.sh` is
   executable, runs it (with the case name as `$3`); a non-zero exit fails the case.
6. **tears down** — `swarmcli charts uninstall <release> --purge-volumes` plus the
   optional `ci/e2e-teardown.sh`, always, even when a step above failed.

The run exits non-zero if any case failed. Because every release is torn down,
repeated runs are idempotent and leave no stacks behind.

## Manual lifecycle walkthrough

When something fails and you want to poke at a live release, drive the same
commands the harness wraps (using the built renderer at `.swarmcli-bin/swarmcli`,
or `swarmcli` if it is on your `PATH`):

```bash
BIN=.swarmcli-bin/swarmcli

# Deploy from the local chart directory.
$BIN charts install demo ./charts/whoami \
  -f charts/whoami/ci/default-values.yaml

# Watch the tasks actually come up (Pending -> Preparing -> Running).
docker stack ps demo               # task-level state (start here when stuck)

# Inspect it.
$BIN charts status demo            # release + services overview
$BIN charts list                   # all releases
docker service logs demo_whoami    # service logs (note the <release>_<service> name)

# Change values and preview / apply an upgrade.
$BIN charts diff upgrade demo ./charts/whoami --set replicas=3
$BIN charts upgrade   demo ./charts/whoami --set replicas=3

# Roll back to a previous revision, then remove it.
$BIN charts history  demo
$BIN charts rollback demo 1
$BIN charts uninstall demo --purge-volumes
```

> **On `--wait`.** `swarmcli charts install/upgrade` accept `--wait`, which is
> what `make e2e` uses to decide a release is up. It needs **swarmcli >=
> v1.13.0**: earlier builds counted tasks by *desired* state, so it returned
> while they were still `Pending` (Eldara-Tech/swarmcli#473), and a one-shot
> service hung it until the timeout (#443). Against an older binary, watch
> `docker stack ps <release>` by hand instead.

> Installing from a published repo instead of a local path uses a
> `<repo>/<chart>` reference, e.g.
> `swarmcli charts install demo swarmcli-charts/whoami` (see the
> [README](../README.md#usage)). For chart development you install the **local
> directory** (`./charts/<name>`) so your edits are picked up without packaging.

## Writing a smoke check (`ci/e2e-check.sh`)

A smoke check is an **optional**, executable `charts/<name>/ci/e2e-check.sh`. The
harness runs it after the release converges and treats a non-zero exit as a
failure. Contract:

- `$1` — the release name, which is also the Docker **stack** name. Stack deploy
  prefixes service names, so a service `web` is reachable as `<release>_web`.
- `$2` — the chart directory.
- `$3` — the fixture case name (the `<case>` in `ci/<case>-values.yaml`), so one
  check can assert fixture-specific behaviour.
- Exit `0` for healthy, non-zero to fail the case.

Keep it self-contained and side-effect-free (use `--rm` throwaway containers).
The `whoami` chart ships a real example — `charts/whoami/ci/e2e-check.sh` — that
curls the service directly over its overlay (Traefik is not running in a bare
local swarm, so it tests the service, not ingress):

```bash
docker run --rm --network traefik-public curlimages/curl:latest \
  -fsS --max-time 10 "http://${release}_whoami:80" >/dev/null
```

To assert on a log, capture it to a file and match a literal there —
`docker logs "$cid" >"$log" 2>&1; grep -qF '<line>' "$log"` — inside a bounded retry
that prints what it saw on every attempt, never over a pipe (see
[CONTRIBUTING.md](../CONTRIBUTING.md#ci-and-scripting-semantics-that-have-bitten-this-repo)).
Read the task's own container
(`docker ps -q --filter label=com.docker.swarm.service.name=<release>_<svc>`) rather
than `docker service logs`, which has returned no lines at all for tasks whose
healthcheck was still `starting`.

Charts without a hook (e.g. `swarm-cronjob`) are verified by convergence alone.

## Setup / teardown hooks (`ci/e2e-setup.sh`)

Some charts need external resources swarmcli **validates but never creates** — an
operator-supplied secret, a node label a placement pin requires, a co-located
backend service — so the install pre-flight fails without them. Provide them with
two **optional**, executable per-chart hooks the harness runs around each fixture:

- `charts/<name>/ci/e2e-setup.sh <release> <chart-dir> <case>` — runs **before**
  install. A non-zero exit fails the case (and teardown still runs). Make it
  **idempotent** (every create tolerates "already exists"): the harness also runs
  it after pre-clean, and a crashed run may leave resources behind.
- `charts/<name>/ci/e2e-teardown.sh <release> <chart-dir> <case>` — runs **after**
  the release is uninstalled. Best-effort (tolerate already-gone resources); remove
  exactly what setup created, but **leave shared overlays** like `traefik-public`
  (other releases use them).

A third optional hook, `charts/<name>/ci/e2e-args.sh <release> <chart-dir> <case>`, prints
extra `swarmcli charts install` arguments, one per line, for what depends on the machine
rather than the fixture. traefik's moves HTTPS to `:8443` where something already holds
`:443`, as GitHub does on some of its runners (actions/runner-images#15496).

In all of these hooks `docker` is a wrapper from `scripts/e2e-test.sh` that changes two
commands. `docker service logs` gives up after 60 seconds (`E2E_LOGS_TIMEOUT`) and reads the
service's containers instead, because it can hang for good (moby#41733). `docker network rm`
returns only once the network is gone from the node, so the next fixture can create it again.

Create a helper service with `docker service create --detach`, then wait for it in a
bounded loop that fails loudly (`charts/airbyte/ci/e2e-setup.sh`). Without `--detach`
the command waits for convergence, so an image that can never be pulled blocks it
until the CI job's own timeout. The keycloak, openclaw, superset and vaultwarden setup
hooks, gitlab-runner's `ci/e2e-check.sh` and `scripts/e2e-edge/traefik-edge.sh`
predate this and still create without it.

The `openclaw` chart is the reference: its setup creates the dummy gateway-token
secret and the persistence node label for every fixture, and — for the `backend`
fixture — stands up a mock Ollama backend (`ci/mock-ollama.js` shipped as a swarm
config) on an `ai-internal` overlay, which `ci/e2e-check.sh` then proves the
gateway reaches once OpenClaw is pointed at it via config.

These hooks are what let the `e2e.yml` workflow run a chart's e2e in CI without
any repo secrets: everything the fixture needs is public images plus these
on-runner, dummy-valued resources.

Charts shipping these hooks today — `scripts/lint.sh` requires every chart with a
`ci/e2e-setup.sh` to appear here, because a hook nobody knows about gets reinvented:

- **openclaw** — the reference above.
- **redis**, **mariadb**, **postgres** — dummy auth secret(s) + the persistence node-label
  pin + the bind-mount host dir. redis's `sentinel*` fixtures get node labels
  `redis-data-1` to `-5` on the one node, so every pinned peer and Sentinel schedules there.
- **elasticsearch** — the elastic/kibana_system passwords and the Kibana encryption key, a CA and
  node certificate generated with openssl (kept in `$E2E_ES_TLS_DIR` so `ci/e2e-check.sh` can
  verify the REST API against the same CA), all three node-label pins on the one node, the
  `traefik-public` overlay, `vm.max_map_count` raised through a privileged container when the
  runner's is below 262144, the bind-mount host dir owned 1000:0, and the traefik edge for `edge`.
- **mongodb** — the root, app-user and keyFile secrets + the persistence node-label pin + the
  bind-mount host dir. Its `ci/e2e-check.sh` connects from a throwaway client container on the
  release's overlay rather than `docker exec`, so the `replica-set` fixture exercises the member
  address clients are handed, not just the one the server resolves.
- **traefik** — the `traefik-certs` node-label pin + the certs-bind-mount host dir, and for
  `metrics` the dashboard's htpasswd users as a Swarm secret. `ci/e2e-check.sh` then asks
  the dashboard for 401 without and 200 with those credentials, sends a request no router
  matches (the dashboard's own are uncounted), and scrapes `/metrics` from the `monitoring`
  overlay for the https entrypoint's request count.
- **mariadb-galera** — the three dummy auth secrets + a node label for EVERY peer
  (`mariadb-galera-1` … `-5`) on the single CI node, so the pinned default fixture
  schedules all its peers there. `ci/e2e-check.sh` then asserts one cluster of the right
  size, every peer `Synced`, and a write on the first peer read back from the last.
  The `proxy` fixture additionally scales one peer to 0 and keeps querying through the
  client endpoint, asserting the HAProxy routes around it — the one claim a render
  check cannot stand in for. The `metrics` fixture scrapes every exporter from the
  `monitoring` overlay and asserts `mysql_up 1`, the full cluster size and no failing
  collector, which is how a grant the one-shot forgot would show. `default` also stops
  every peer, one at a time and then all together, and asserts the first re-forms by
  itself and the second elects a peer and re-forms with every row. The `lifecycle`
  fixture runs as a job of its own (`e2e (mariadb-galera lifecycle)`):
  - a peer restart, and a peer rebuilt from an empty volume;
  - an upgrade rolling every peer one at a time, then every peer stopped together and
    recovered by an election;
  - a peer lost for good, the others refusing to elect without it, and recovery with
    `cluster.forceBootstrap` through the README's `--wsrep-recover` runbook, then
    clearing it;
  - a crash of every peer, recovered by an election.
- **postgres-patroni** — the four dummy secrets (superuser, replication, REST API, exporter) + a node
  label for EVERY peer (`postgres-patroni-1` … `-5`) on the single CI node, so the pinned
  fixtures schedule every peer and etcd member there, and for `bind-mount` the host dirs,
  owned by the image's postgres uid (26). `ci/e2e-check.sh` asserts one Patroni leader with
  every other peer streaming and one etcd cluster with one leader, a write through the
  proxy's primary port read back from every replica through its replica port, that nothing
  behind the proxy resolves on the client overlay and that the REST API refuses an
  unauthenticated write; then it stops the leader and asserts writes through the same
  endpoint resume on a new one and the old leader rejoins with every row. The `metrics`
  fixture scrapes every exporter (`pg_up 1`, every collector succeeding) and the collector
  relaying Patroni and etcd (every target up, one primary, a leader on every member) from
  the `monitoring` overlay, checks the exporters' role and that nothing behind them resolves
  there, and runs promtool on the shipped rules. The `lifecycle`
  fixture runs as a job of its own (`e2e (postgres-patroni lifecycle)`): an upgrade rolling
  every peer and etcd member one at a time under a steady writer, losing no acknowledged
  write, with each new task started a monitor window after the one before; a leader crash;
  etcd without quorum (`failsafe_mode` keeps writes going); a replica rebuilt from an empty
  volume; a full stop; an etcd member replaced through the README's `etcdctl member add`
  runbook; and etcd rebuilt from empty volumes under a running primary.
- **keycloak** — the two operator secrets + the DB/ingress overlays + a throwaway
  co-located backend on `keycloak-db-net` — MariaDB, or PostgreSQL for the `postgres` fixture —
  because Keycloak attaches its DB overlay unconditionally and `/health/ready` only passes once
  it has connected and migrated, so every keycloak fixture needs a reachable database.
  The `metrics` fixture scrapes `:9000/metrics` from the `monitoring` overlay, as Prometheus
  would, and asserts JVM and DB-pool series.
- **vaultwarden** — the five dummy secrets + the data node label for every fixture, plus a
  throwaway PostgreSQL/MariaDB named `vw-postgres`/`vw-mariadb` for the `postgres`/`mysql`
  fixtures — deliberately *not* the plain `postgres`/`mariadb` names the keycloak and superset
  hooks use, so the two never collide — and, for `sso`, a stub OpenID provider `vw-e2e-idp`
  on `traefik-public` serving a discovery document and an empty key set; `sso-ca` serves the
  same over https as `vw-e2e-idp-tls`, with a certificate from a private CA the hook
  generates and creates as the `vaultwarden_ca_bundle` config.
- **superset** — the four operator secrets + the `superset-db-net`/`redis-net`/`traefik-public`
  overlays + a throwaway metadata database (PostgreSQL, or MySQL for the `mysql` fixture) and a
  password-protected `redis:7`. The `embedded-redis` fixture deliberately gets **no** Redis from
  the hook, so only the chart's own can make its celery worker healthy.
- **ragflow** — the eight dummy secrets (the database password holds `"` and `$`) and the two
  exporter secrets + the
  `ragflow-data` node label + `traefik-public` for every fixture. For `external`, five
  throwaway servers on non-default ports, each on an overlay of its own (`ragflow-e2e-net-*`):
  MariaDB on 3307, Elasticsearch 9 on 9201, RustFS on 9002 as `ragflow-e2e_s3` (a host name with
  `_`) with the `ragflow-e2e` bucket created, Redis on 6380 and NATS with JetStream on 4223.
  `embedded` gets nothing beyond the secrets: the chart runs every backend itself, with metrics on,
  and swarmcli creates the `monitoring` overlay the check scrapes the collector from.
- **zammad** — the three operator secrets and nothing else: the `embedded-backing` fixture runs
  its own PostgreSQL, Redis, memcached and Elasticsearch, and one dummy password backs both
  sides of each pair (the embedded server reads the same secret the app does). It also turns
  metrics on: `ci/e2e-check.sh` scrapes both exporters from the `monitoring` overlay and proves the
  security-off Elasticsearch is not reachable there.
- **swarmcli-cd** — the admin-token secret + the applications config + the persistence node
  label; per fixture, the external app-set volume (`dir`, left empty on purpose) and a real
  Traefik edge (`edge`). The application is declared `automated: false` because the controller
  refuses to start on an empty set but this run is about the chart, not about converging a swarm.
- **ollama** — the `ollama-data` node-label pin + `traefik-public` + the bind-mount host dir.
  No secret: Ollama has no auth.
- **open-webui** — the nine dummy secrets + the `open-webui-data` node label + `traefik-public`
  for every fixture. Per fixture: PostgreSQL (`owui-e2e-postgres`, a password full of `@ / : #`)
  for `postgres`; a stub OpenID provider (`owui-e2e-idp`) over https, with its private CA as the
  `open_webui_ca_bundle` config, for `oidc`; a mock Ollama (`owui-e2e-mock-ollama`,
  `ci/mock-ollama.js`) on `owui-e2e-backend` and a mock SearXNG (`owui-e2e-mock-searxng`,
  `ci/mock-searxng.js`) on `owui-e2e-search` and the `extraNetworks` overlays
  (`owui-e2e-extra-a`/`-b`) for `backend`; the traefik edge for `edge`; and for
  `scaled` and `upgrade` a pgvector PostgreSQL (`owui-e2e-pgvector`, a plain owner role with the
  extension created by the superuser, as the README says) plus SeaweedFS (`owui-e2e-s3`) with
  the bucket created. `default`'s check backs up to the `owui-e2e-backup` volume, and `upgrade`'s
  runs `swarmcli charts upgrade` itself. `owui-e2e-*` names keep it clear of the other hooks.
- **loki** — the `loki-data` node label + the `monitoring` overlay for every fixture; per
  fixture, the bind-mount host dir, a real Traefik edge (`edge`), and — for `external-config` /
  `external-secret` — a Swarm config/secret holding the chart's own shipped Loki configuration,
  standing in for the operator's. No auth secret: Loki has none. The `metrics` fixtures scrape
  `/metrics` from the `monitoring` overlay at the port the discovery label names, and assert
  `loki_build_info` plus a distributor line count that includes the push.
- **gitlab** — the two dummy secrets (initial root password, SMTP password) + the `gitlab-data`
  node label + `traefik-public`, which is `autoCreate:false`, so the hook stands in for the
  operator. Both secrets are turned on by the fixture on purpose: GitLab `File.read`s them at
  reconfigure time, so a wrong path or mount raises in Ruby and the task never converges —
  convergence *is* the assertion that the secret plumbing works. The fixture also turns
  metrics on, and `ci/e2e-check.sh` scrapes the web metrics server from the `monitoring`
  overlay, which swarmcli creates at install.

- **rustfs** — the two S3 credential secrets (the secret key carries a `/` and a `+`) + the
  `rustfs-data` node label + the `rustfs-net` client overlay for every fixture; per fixture,
  the bind-mount host dir owned by uid 10001 and its node label, a real Traefik edge
  (`edge`, and `console-edge`, which routes only the console), and for `oidc` the client
  secret plus a stub OpenID provider (`busybox httpd` serving a discovery document and an
  empty key set on `rustfs-net`), up before install because RustFS discovers it only at
  start. `ci/e2e-check.sh` signs its requests with the same key pair and also proves the
  public default `rustfsadmin` pair is refused, because RustFS converges just as well on it.
  The `distributed-*` fixtures (`mode: distributed`) get the same, but instead of
  `rustfs-data` a node label for EVERY peer (`rustfs-1` … `-6`) on the single CI node, so the pinned default fixture
  schedules all four peers there: not HA, but one real erasure-coded cluster.
  `ci/e2e-check-distributed.sh` asserts one cluster rather than four stores (every peer's
  admin API reports one erasure set of 4 drives, all 4 peers online), an object written
  through the shared alias read back through every peer, and for `distributed-edge` that
  Traefik balanced over all four peers, from its access log. `distributed-lifecycle` runs as
  a job of its own: an upgrade rolling every peer one at a time while a client keeps writing,
  then every peer stopped together and started again.
- **searxng** — the secret key + `traefik-public` for every fixture; for `limiter`,
  `searxng-net` created up front with the subnet `ci/limiter-values.yaml` passes (swarmcli
  would otherwise create it on install with any subnet), and for `edge` a real Traefik edge.
  `ci/e2e-teardown.sh` removes `searxng-net` after every case for the same reason.
- **seaweedfs** — the two S3 credential secrets (the secret key carries a `/` and a `+`), the
  admin UI's password secret + the `seaweedfs-data` node label + the `seaweedfs-net` client
  overlay for every fixture; per fixture, the bind-mount host dir and its node label, and a real
  Traefik edge (`edge`, `admin-edge`). `ci/e2e-check.sh` signs its requests with the same key
  pair, from a throwaway client on the overlay, because a store with no identity converges just
  as well while serving everyone. The `admin-*` fixtures log in to the web UI with the same
  password (through the edge for `admin-edge`, which also proves the S3 host, `/metrics` and a
  write marked `Sec-Fetch-Site: same-site` are not routed), then stop `weed admin` in the task
  and assert it comes back with its session while S3 serves on, and read `/proc/<pid>/environ`
  (as `seaweed`: root in `docker exec` may not) and `ps` to prove the password reached
  `weed admin` alone. `admin-published` also restarts the task and asserts the old session is
  sent back to `/login`.
  The `oidc` fixture needs no extra setup: the check makes an RSA key per run, uploads a
  discovery document and its JWKS into the chart-created `idp` bucket (the filer serves them
  on the loopback address the fixture names as issuer, and `jwksUri: ""` makes SeaweedFS
  find the keys through discovery) and mints the tokens itself with `openssl`.
  `admin-oidc` runs the SeaweedFS Enterprise image and needs only the OIDC client secret,
  which setup creates for every fixture: the check uploads a discovery document the same
  way, restarts `weed admin` so it reads it, and follows the login button to the stub.
  `admin-oauth2` gets oauth2-proxy's client and cookie secrets and a stub identity provider,
  `ci/oauth2-stub-oidc.js` on `node:22-alpine` as the `seaweedfs-e2e-oidc` service on
  `traefik-public`: setup makes a throwaway CA and a certificate for the service name with the
  runner's `openssl`, the fixture names the CA as `admin.oauth2.caSecret`, and the stub issues
  RS256 ID tokens for the codes it hands out, redeeming them only with the client secret setup
  created. The check signs in as a member of the allowed group and as an outsider.
  The `metrics` fixture scrapes `/metrics` from the `monitoring` overlay, where Prometheus
  would, repeats the anonymous-S3 and closed-internal-port probes there, and runs
  `promtool test rules` on the alert rules under `monitoring/`.
- **gitlab-runner** — the runner authentication-token secret + the `gitlab-runner-data` node
  label, plus the two S3 cache secrets for the `cache` fixture (their values deliberately
  contain the `/` and `+` of a real base64 key, so the TOML quoting is exercised). The mock
  GitLab is the one hook that does **not** live in setup: it has to join the release's own
  overlay (`<release>_default`), which does not exist until the stack is deployed, so
  `ci/e2e-check.sh` creates it after install and removes it again. It is there because
  convergence is a weak signal for this chart — a runner with an empty token, a bogus token or
  an unresolvable url starts, mints a system ID and reports Running — so the check reads the
  token back out of the mock's log and compares it with the mounted secret. A fixture with
  `metrics.enabled` is also scraped from the `monitoring` overlay (swarmcli auto-creates it
  at install) at the port its discovery label names, and one without it must not have
  joined that overlay. Note that the
  fixtures outside the CI subset keep their own `gitlab.url`, so a local `make e2e` will have
  those runners poll it with a dummy token until the case is torn down. `bind-mount` is
  `ci/e2e-render-only`: Swarm refuses a task whose bind source does not exist on the node, and
  the hook's `mkdir` only reaches the node where the node *is* the host — not on a VM-backed
  engine, whose `/tmp` is its own.
- **prometheus-stack** — the two Grafana secrets + the `prometheus-stack-data` node label + the
  `monitoring` and `traefik-public` overlays for every fixture; per fixture, the three host
  directories created through the daemon and owned by the images' users (`bind-mount`), a real
  Traefik edge (`edge`), the Alertmanager webhook's `url_file` secret (`alertmanager-config`),
  the `grafana.extraSecrets` secret (`extras`), and — for `discovery` — the
  `prometheus.extraNetworks` overlay plus three throwaway `/metrics` services: a labelled and an
  unlabelled twin on `monitoring` and a labelled one on the extra overlay. Its
  `ci/e2e-check.sh` then counts the targets Prometheus discovered before relabelling against
  the opted-in tasks the daemon lists, which is what proves the unlabelled twin never reached
  Prometheus at all. The `default` case follows the data end to end: exporters discovered
  through the socket-proxy, the Watchdog alert in Alertmanager, Grafana's datasources and
  dashboards, the proxy's allow-list, and `promtool`/`amtool` on the configs the tasks run.

- **airbyte** — the eight operator secrets + `airbyte-db-net`/`airbyte-e2e-s3-net`/`traefik-public`
  + the `airbyte-data` node label, and three throwaway backends: PostgreSQL, SeaweedFS for S3
  (Airbyte creates its bucket itself; MinIO's images were gone from quay.io and Docker Hub by
  2026-09-25) and an OIDC discovery mock (`ci/mock-oidc.js`) that oauth2-proxy needs to start
  at all. The `mock`, `noauth` and `login` fixtures deploy against them; the others are
  `ci/e2e-render-only`. Convergence is a weak
  signal here too — every service reports Running long before it serves — so
  `ci/e2e-check.sh` runs a source-faker connection check, the one request that crosses the
  server, Temporal, the workload launcher, FakeK8s's Postgres-backed dataplane credentials,
  Docker and S3.
- **harbor** — the ten operator secrets (the secret key at exactly 16 bytes, the CSRF key at
  32, and the registry's htpasswd line hashed by httpd's `htpasswd` from the same password
  the registry-password secret holds) + a throwaway PostgreSQL, `harbor-e2e-db`, on an overlay
  of its own, `harbor-e2e-db-net`, which the e2e fixtures point `database.*` at; for `oidc`,
  also the client secret and a busybox stub OpenID provider on that overlay, the one network
  core shares with it; for `metrics`, the exporter's read-only role, created with the README's
  grants before Harbor's first start. Convergence is a weak signal: every service passes its healthcheck long
  before it can reach the others, so `ci/e2e-check.sh` first waits for Harbor's health API to
  report every component healthy. Then `published` pushes an image with docker through nginx,
  core and the registry, reads it back through the API, pulls it again and has Trivy scan it;
  `metrics` scrapes core, jobservice, the registry and the exporter from the `monitoring`
  overlay (the exporter's project count proves its role can read core's tables) and runs
  promtool on `monitoring/`; `oidc` follows a login to the stub provider's
  authorization endpoint and checks that `CONFIG_OVERWRITE_JSON` applied the settings and made
  them read-only. For `ha` (its own CI job, `harbor ha`) the hook also stands up a SeaweedFS
  S3 store, `harbor-e2e-s3`, on `harbor-e2e-s3-net` with the bucket created, and installs the
  in-repo **redis** chart in sentinel mode as release `harbor-e2e-redis` on `redis-net`,
  whose `redis_password` secret Harbor reads too. The check does what `published` does, then
  asserts two running tasks per replicated service, keys on the Redis master in databases 0,
  1, 2 and 5 (only a client that found the master through the Sentinels writes there),
  pushes and pulls with none failing while core's tasks are replaced, through a killed core
  and registry task, and after the Redis master is stopped (a new push lands on the promoted
  master, a scan succeeds). One node cannot be drained without stopping everything, so
  killing tasks stands in for a node drain, which stays unproven in CI.

`whoami` and `swarm-cronjob` converge solo and ship no hooks.

> **Asserting what the secret wrapper actually produced.** Several charts export a
> credential from an `sh -c` wrapper that reads `/run/secrets/…` with a compose-escaped
> `$$(cat …)`. If that escape is ever eaten, the shell expands `$$` to its own pid and the
> app runs holding the literal `1(cat /run/secrets/…)` — and still converges, because the
> value only fails later, inside the application. `docker exec` shows the image + service
> environment, **not** the wrapper's exports, so the only place the real value is visible is
> PID 1's environment. `charts/vaultwarden/ci/e2e-check.sh` reads
> `/proc/1/environ` and asserts the exact expected `DATABASE_URL` / `ADMIN_TOKEN` /
> `SMTP_PASSWORD`, which is what turns "it came up" into "it came up on the configured
> backend". Do the same in a new chart's check rather than trusting convergence alone.

### Proving Traefik actually routes (the shared edge helper)

The data-only render proves a routed chart *emits* the right `traefik.*` deploy labels, but
not that Traefik **discovers and routes to** it — the "renders fine, silently 404s/502s at
the edge" footgun in [CLAUDE.md](../CLAUDE.md) (wrong/absent constraint-label ⇒ never
discovered). `scripts/e2e-edge/traefik-edge.sh` is a **sourced** helper (not executed —
hooks `. ` it) that stands up the in-repo **traefik** chart as a real edge and asserts an
HTTP request routes *through* it, so the label/discovery contract is exercised at runtime.
Two fixtures consume it:

- **openclaw** and **keycloak** ship an `edge` fixture. Their `ci/e2e-setup.sh` calls
  `edge_up` (installs traefik on `traefik-public` with the dashboard off and a dummy ACME
  email, publishing host ports `:80` and `:8443` — not `:443`, which some GitHub-hosted
  runners already hold, actions/runner-images#15496), and `ci/e2e-check.sh` calls
  `edge_assert_routed <host> <path>` — a curl through the edge with a matching `Host:`
  header must return 200 from the app (`/healthz` for openclaw, `/realms/master` for
  keycloak) — plus `edge_assert_unrouted` for an unknown host (404). The fixture sets
  `ingress.tls: false` so the `http`-entrypoint router forwards straight to the app (no
  HTTPS/ACME router exists in CI). `ci/e2e-teardown.sh` calls `edge_down`.
- **traefik** ships a `routing` fixture where traefik itself is the chart under test: its
  `ci/e2e-setup.sh` uses `edge_whoami_up` to stand up two `whoami` backends — one correctly
  labelled, one **missing only the constraint label** — and `ci/e2e-check.sh` asserts the
  first routes (200) while the second is never discovered (404), reproducing the footgun
  for real.

All curls run from a throwaway `--rm` container on `traefik-public` and hit the traefik
service VIP with an explicit `Host:` header (a bare swarm has no DNS; the header is what
drives Traefik's router rules). Real ACME/TLS is out of reach in CI (no public DNS or cert
issuance), so this verifies **HTTP routing and label discovery**, not certificate
resolution — plain HTTP only.

Some fixtures are deliberately **excluded from the curated CI subset** (they still run in a
full local `make e2e`): `traefik`'s `loki-logging` needs the `loki:latest` Docker
log-driver plugin, which stock runners lack (`docker plugin install
grafana/loki-docker-driver:latest --alias loki:latest --grant-all-permissions` to run it
locally); and `mariadb`'s `bind-mount`, because MariaDB's healthcheck cannot authenticate on a
host bind-mounted datadir in the Swarm CI environment (it works on a named volume, so the
other mariadb fixtures pass, and the host-path render is covered by `charts.yml`). The
`postgres` chart's own `bind-mount` fixture *does* run in CI: its `PGDATA` sits one level below
the mount (`/var/lib/postgresql/<major>/docker`), so initdb never has to chown or empty the
bind-mounted mountpoint itself.

A fixture that can converge **nowhere** — not in CI and not locally — belongs in
`charts/<name>/ci/e2e-render-only` instead (one case name per line): the default sweep skips
it, `scripts/test-charts.sh` still renders it, and naming it explicitly in `E2E_CASES` still
forces it. `keycloak` lists `jdbc-url` (its JDBC URL demands `ssl=require`, and the stock
postgres image ships `ssl=off`; it also carries a `node.labels.keycloak == true` constraint no
e2e node has) and `published-tls` (needs real PEM material). Keycloak's `postgres` fixture, by
contrast, now runs in CI — `ci/e2e-setup.sh` stands up a throwaway PostgreSQL backend for it
(issue #69).

## Trying a chart through the repo flow (local repo)

`make e2e` and `install ./charts/<name>` both load a chart from its **local
directory**. They do not exercise the path a real user takes — `repo add` →
`search` → `install <repo>/<chart>` — which also depends on the chart **packaging
and its index entry** resolving correctly. To dogfood that consumer flow against a
chart you have **not published yet**, stand up a throwaway local repo:

```bash
make local-repo                 # all charts
make local-repo CHART=whoami    # just one
```

That packages the working-tree chart(s), writes an `index.yaml` with relative
tarball URLs, and serves `./.localrepo/` over HTTP (a throwaway `nginx` container)
on `http://localhost:8879`. It **blocks** — leave it running and, in another
terminal:

```bash
# swarmcli refuses plaintext repositories by default; this one is a throwaway
# container on loopback. Export it — the scheme is re-checked on every fetch, so
# opting in on `repo add` alone would only move the refusal to `install`.
export SWARMCLI_CHARTS_ALLOW_PLAINTEXT=1
swarmcli charts repo add localrepo http://localhost:8879
swarmcli charts repo update
swarmcli charts search                                   # lists localrepo/<chart>
swarmcli charts install demo localrepo/whoami --wait
docker stack ps demo                                     # confirm it is Running

# cleanup
swarmcli charts uninstall demo --purge-volumes
swarmcli charts repo remove localrepo
# then Ctrl-C the `make local-repo` terminal (the container is auto-removed)
```

> **Why HTTP and not a path?** swarmcli requires repository URLs to be **http(s)**
> — `file://` and bare filesystem paths are rejected by design — so the charts are
> served over `http://localhost`. Override the port with `LOCALREPO_PORT`. This is
> only for trying the repo UX locally; real distribution goes through a tagged
> release (see the [README](../README.md#releasing-a-new-chart-version)).

> **Why the opt-in?** A repository serves the tarball that *becomes* the deployed
> workload, and the index digest that would attest it travels the same connection —
> so swarmcli refuses plain `http://` unless `SWARMCLI_CHARTS_ALLOW_PLAINTEXT=1`
> (Eldara-Tech/swarmcli#531). A throwaway container on loopback is exactly the
> "internal registry on a network you already trust" the escape hatch names. Never
> set it for a repository reached over a real network.

> **Regression-tested in CI.** The `Integration` workflow runs
> `scripts/local-repo-test.sh`, which stands this server up and asserts
> `repo add` → `update` → `search` lists every chart — so the packaging + index +
> serving path stays green on every PR (no swarm needed). You can run it locally
> too: `SWARMCLI=.swarmcli-bin/swarmcli scripts/local-repo-test.sh`. A Linux runner
> can't reproduce Docker-Desktop/WSL2 serving quirks, so still smoke `make
> local-repo` by hand once on macOS/Windows when you touch the serving path.

## Verifying the swarmcli floor

Every `Chart.yaml` declares `swarmcliVersion` — the oldest swarmcli whose chart
engine renders that chart:

```yaml
# Chart.yaml
swarmcliVersion: ">= 1.11.0"
```

This matters because `make test` and CI render with swarmcli **`main`**, which is
newer than anything a user has installed. A chart can quietly depend on
behaviour that only exists on `main` and still pass every render check — and then
fail on the released swarmcli a user actually runs. That is not hypothetical:
`charts/zammad` uses template control flow in `requirements.yaml` (a feature on
`main`, in no release yet), so it renders in CI and fails on *every* release with
an opaque `parse requirements.yaml: could not find expected ':'`.

**`scripts/floor-check.sh` proves a floor** by downloading a *real* binary of the
declared version and rendering the chart with it — the only thing that settles
whether the chart runs there. It runs in the `Charts` workflow, and locally:

```bash
scripts/floor-check.sh          # render every chart with a real binary of its floor
```

Expect one `rendering with real swarmcli vX.Y.Z → OK` block per chart, then a
summary. It **fails** (exit 1) if a chart does not run on the version it declares.
It needs GNU sed and bash 4 (`mapfile`), so on macOS's stock `/bin/bash` 3.2 and
BSD sed it exits before checking anything; measure the floor by hand there, as below.

- **Raise a floor only to a *released* version.** floor-check downloads that
  version to test it, so a floor naming an unreleased tag cannot be proven: it is
  reported as `NOT verified` (with a `::warning::`) and skipped — visible in the
  log, never silently passed.
- **Find a floor by measuring, not guessing.** Render the chart against
  successively older releases (`SWARMCLI_REF=vX.Y.Z scripts/install-swarmcli.sh
  .floor-bin`, then `make test CHART=<c> SWARMCLI_BIN=$PWD/.floor-bin/swarmcli`); the
  oldest that still renders is the floor.
- **`swarmcli charts lint --for-version X`** is the quick check — but know its
  limit: it tests whether the chart's declared floor *admits* X, i.e. the claim's
  shape, not whether the chart *runs* on X. A swarmcli carries one engine's
  behaviour and cannot emulate another's; only floor-check (a real binary)
  proves runs-on.
- **The floor protects users going forward, not retroactively.** A swarmcli older
  than the check itself parses `Chart.yaml` leniently and ignores `swarmcliVersion`
  entirely; only swarmcli new enough to carry the check enforces it. See the
  `swarmcli floor` note in [CLAUDE.md](../CLAUDE.md).

## Troubleshooting

- **`not a Docker Swarm manager` / exit 2** — run `docker swarm init` (or
  `E2E_SWARM_INIT=1 make e2e`).
- **Install times out / never converges** — read `docker service logs
  <release>_<service>` and `docker stack ps <release> --no-trunc` (the `Error`
  column explains rejected tasks). Common causes: image pull failures/typos, or a
  placement constraint no node satisfies. Raise `E2E_TIMEOUT` if it is just a slow
  pull.
- **`requirements.yaml` pre-flight fails** — a network marked `autoCreate: false`
  must be created by hand first
  (`docker network create --driver overlay --attachable <name>`); secrets/configs
  are never auto-created (`docker secret create …` / `docker config create …`).
  See [CONTRIBUTING.md](../CONTRIBUTING.md#external-resources-requirementsyaml).
- **A release is stuck after a crash** — `swarmcli charts uninstall <release>
  --purge-volumes`, or drop to Docker: `docker stack rm <release>`.
- **A local result disagrees with CI** — `make test` and `make e2e` build
  `.swarmcli-bin/swarmcli` from swarmcli `main` once and reuse it forever, while CI
  builds `main` on every run. It reports its version as `dev`, so judge it by the
  file's date, and rebuild with `rm -rf .swarmcli-bin && make install-tools`. A
  build older than Eldara-Tech/swarmcli#673 does not wait for volumes to be released
  on `uninstall --purge-volumes`, and the harness swallows that error, so
  `e2e-<chart>-<case>_*` volumes survive and the next run mounts them: a check that
  reads stored state can pass on old data. Remove them before such a check.
- **A one-shot is `Rejected` with `invalid pool request: Pool overlaps with other
  one on this address space`** — uninstalling a release frees its overlay's /24,
  and the next install is handed it back before the node has finished removing the
  old network. A service with the default restart policy rides that out with a new
  task; a `restart_policy: condition: none` one-shot cannot, and stays dead. So a
  case that passes alone can fail after another: reproduce with the chart's whole
  case list. A larger `--default-addr-pool` does not help, because the allocator
  always takes the lowest free index.
- **A task list looks nothing like a first deploy** — Swarm keeps terminal tasks
  up to its `--task-history-limit`, so `docker stack ps` on a release deployed
  several times shows their history too. Deploy twice before trusting a check that
  reads the task list.

## Cleanup

The harness removes every release it creates. To tidy up after manual sessions:

```bash
swarmcli charts uninstall <release> --purge-volumes   # release + its volumes
docker network rm traefik-public                       # auto-created shared overlay (if unused)
docker swarm leave --force                              # only if you initialised a throwaway swarm
```
