# traefik

Deploys [Traefik](https://traefik.io) v3 as the Docker Swarm edge proxy. Traefik
watches the Swarm API for routing labels on your services, terminates TLS with
Let's Encrypt (ACME), and serves a basic-auth-protected dashboard over HTTPS.
Other stacks expose themselves by attaching to the shared `traefik-public`
overlay and adding `traefik.*` deploy labels.

## Installing

The dashboard host and the ACME email are required:

```bash
swarmcli charts install traefik swarmcli-charts/traefik \
  --set traefik.dashboard.host=traefik.yourdomain.com \
  --set traefik.acme.email=admin@yourdomain.com \
  --set traefik.dashboard.basicAuthUsers='admin:$$apr1$$....'
```

Or with a values file:

```bash
swarmcli charts install traefik swarmcli-charts/traefik -f my-values.yaml
```

Generate the `basicAuthUsers` hash (note the `$$` escaping for compose labels):

```bash
export PASSWORD=changethis
echo $(openssl passwd -apr1 $PASSWORD) | sed 's/\$/\$\$/g'
```

That hash ends up in the service's deploy labels. To keep it out of them, put the
users in an external Swarm secret and set `traefik.dashboard.basicAuthSecret`
instead; with [metrics](#metrics) on, that is required.

## Routing a service

The swarm provider runs with `exposedByDefault=false` **and** a constraint on
`traefik.constraint-label`, so a routed service must opt in with **both**
`traefik.enable=true` and the constraint label — without the latter Traefik does
not discover it at all. `traefik.swarm.network` tells the swarm provider which
overlay to reach the service on (important when the service sits on several
networks). A minimal HTTPS service with HTTP→HTTPS redirect:

```
traefik.enable=true
traefik.constraint-label=traefik-public          # match traefik.constraintLabel
traefik.swarm.network=traefik-public             # match traefik.network
traefik.http.routers.myapp-http.rule=Host(`myapp.example.com`)
traefik.http.routers.myapp-http.entrypoints=http
traefik.http.routers.myapp-http.middlewares=https-redirect
traefik.http.routers.myapp-https.rule=Host(`myapp.example.com`)
traefik.http.routers.myapp-https.entrypoints=https
traefik.http.routers.myapp-https.tls=true
traefik.http.routers.myapp-https.tls.certresolver=le
traefik.http.services.myapp.loadbalancer.server.port=8080
```

The `https-redirect` middleware is always defined by this chart (independent of
the dashboard), so routed services can rely on it. The entrypoints are named
`http` and `https`.

## Values

| Key | Default | Description |
|-----|---------|-------------|
| `image.repository` | `traefik` | Container image |
| `image.tag` | `""` | Image tag — defaults to `appVersion` in Chart.yaml |
| `logging.driver` | `json-file` | Docker logging driver for the Traefik service (empty ⇒ daemon default) |
| `logging.options` | `{max-size: 10m, max-file: 3}` | Logging driver options (e.g. Loki URL/labels) |
| `ports` | `[80, 443]` (host mode) | Published ports (long-form Swarm bindings) |
| `ports[].mode` | `host` | `host` preserves the client source IP; `ingress` uses the routing mesh |
| `configs` | `[]` | Optional Swarm configs exposed to Traefik's file provider at `/config` |
| `deploy.placement.constraints` | cert-volume label | Pins Traefik to the node holding the ACME cert volume (see Requirements) |
| `persistence.volumeName` | `traefik-public-certificates` | Named volume for the ACME store (used when `volumePath` is empty) |
| `persistence.volumePath` | `""` | Absolute host path to bind-mount the ACME store from instead; when set it wins over `volumeName` (see Requirements) |
| `traefik.network` | `traefik-public` | External overlay network Traefik publishes routes on |
| `traefik.constraintLabel` | `traefik-public` | Swarm provider constraint label |
| `traefik.extraEntrypoints` | `[]` | Extra entrypoints (`{name, address}`) beyond http/https; pair each with a `ports` entry |
| `traefik.certResolver` | `le` | Let's Encrypt (ACME) cert resolver name |
| `traefik.trustedIPs` | RFC1918 + loopback | Trusted proxy / LB CIDRs for forwarded-headers and proxy-protocol |
| `traefik.acme.email` | `""` | **Required** — Let's Encrypt account email |
| `traefik.hsts.enabled` | `true` | Define the HSTS middleware and apply it on the https entrypoint |
| `traefik.hsts.stsSeconds` | `31536000` | HSTS `max-age` |
| `traefik.hsts.includeSubdomains` | `true` | HSTS `includeSubDomains` |
| `traefik.hsts.preload` | `true` | HSTS `preload` |
| `traefik.hsts.forceSTSHeader` | `false` | Always send the STS header |
| `traefik.dashboard.enabled` | `true` | Serve the Traefik dashboard over HTTPS |
| `traefik.dashboard.host` | `""` | **Required when enabled** — dashboard FQDN |
| `traefik.dashboard.insecure` | `false` | Expose the insecure `:8080` API — keep `false` in production |
| `traefik.dashboard.basicAuthUsers` | `""` | htpasswd users; empty ⇒ no basic-auth middleware is attached |
| `traefik.dashboard.basicAuthSecret` | `""` | External Swarm secret holding the htpasswd lines instead; keeps the hash out of the labels (required with metrics) |
| `traefik.apiPort` | `8080` | Internal Traefik API port the dashboard load-balances to |
| `traefik.bufferingMaxRequestBodyBytes` | `2000000` | Max buffered request body in bytes (0 disables) |
| `traefik.log.enabled` | `true` | Traefik log |
| `traefik.log.access` | `true` | Access log |
| `traefik.log.level` | `INFO` | Log level |
| `metrics.enabled` | `false` | Prometheus metrics on a dedicated entrypoint, labelled for service discovery. See *Metrics* |
| `metrics.port` | `8082` | Container port of the metrics entrypoint; never published |
| `metrics.network` | `monitoring` | External overlay Traefik shares with Prometheus (auto-created) |
| `extraLabels` | `{}` | Extra deploy labels appended verbatim |
| `extraCommands` | `[]` | Extra Traefik CLI flags appended to the command block |

## Metrics

`metrics.enabled` turns on Traefik's Prometheus metrics, served at `/metrics` on an
entrypoint of their own (`metrics`, port `metrics.port`, 8082) that is never
published. The service carries the deploy labels `prometheus.io/scrape=true` and
`prometheus.io/port=8082` and joins the `monitoring` overlay, which is where the
prometheus-stack chart scrapes by default, so Prometheus
finds Traefik with no scrape config. Any Prometheus using Docker Swarm service
discovery on those labels works the same way.

```bash
printf 'admin:%s\n' "$(openssl passwd -apr1 changethis)" \
  | docker secret create traefik_dashboard_users -
# drop traefik.dashboard.basicAuthUsers from traefik-values.yaml first
swarmcli charts upgrade traefik swarmcli-charts/traefik -f traefik-values.yaml \
  --set traefik.dashboard.basicAuthSecret=traefik_dashboard_users \
  --set metrics.enabled=true
```

Pass the values you installed with (`-f`, or the same `--set`s), not `--reuse-values`.
That flag merges over the previous release's stored values *instead of* this chart
version's defaults, so every `metrics.*` key would render empty
([swarmcli#687](https://github.com/Eldara-Tech/swarmcli/issues/687)).

Turning metrics on or off changes Traefik's command and networks, so Swarm replaces
its one task: every routed service is unreachable for the few seconds the new task
takes to bind the host-mode ports.

You get request counts and durations per entrypoint and per service
(`traefik_entrypoint_*`, `traefik_service_*`), open connections, configuration
reloads and certificate expiry (`traefik_tls_certs_not_after`). The per-service
series cover every chart routed through Traefik, including whoami, ollama and
openclaw, which serve no metrics of their own. Per-router series are off, as in
Traefik itself; add `--metrics.prometheus.addRoutersLabels=true` to `extraCommands`
for them. Traefik runs as one replicated task, so its `instance` label is the
task's address and changes when the task is replaced; the `node` label is stable.

No router lands on the metrics entrypoint by accident. A router that names no
entrypoint is served on every default one, and while none is flagged that is every
entrypoint, so with metrics on the chart marks `http`, `https` and each
`extraEntrypoints` entry `asDefault`: the default set stays what it was.

**The dashboard's users move into a secret.** Once a service is discovered, every
one of its deploy labels is readable through Prometheus's targets API, and
`traefik.dashboard.basicAuthUsers` writes the dashboard's password hash into one.
With metrics on, the render refuses it, and any `extraLabels` key ending in
`basicauth.users`, `digestauth.users` or `customrequestheaders.authorization`
(`basicauth.usersfile` is fine). `traefik.dashboard.basicAuthSecret` names an
external Swarm secret holding the htpasswd lines (one `user:hash` per line, no `$$`
escaping) instead; Traefik reads it from `/run/secrets` through the middleware's
`usersfile` option. It works without metrics too. To rotate, create a secret under
a new name and point `basicAuthSecret` at it.

**What the `monitoring` overlay can reach.** Joining it gives every service on
`monitoring` the access to Traefik that services on `traefik-public` already have:

- `:80` and `:443` directly, past the published ports. The default
  `traefik.trustedIPs` trusts all of `10.0.0.0/8`, which covers every overlay, for
  forwarded headers and PROXY protocol, so such a service can claim any client IP.
  That defeats IP-allowlist middlewares and skews the access log; narrow
  `trustedIPs` to your real load balancers if either matters.
- `/metrics` itself, which answers on every network the task is on,
  `traefik-public` included.

The render also refuses metrics together with `traefik.dashboard.insecure: true`.
That API on `:8080` authenticates nobody, and its `/api/rawdata` and
`/api/http/middlewares` return every middleware's configuration, so the basic-auth
users and hashes of every stack Traefik routes would be one request away for anything
on `monitoring`.

With swarmcli-cd, allow the `monitoring` network and the users secret.

### Alerts and a dashboard

The chart ships both under [`monitoring/`](monitoring) for your Prometheus and Grafana,
and deploys neither: scraping is automatic, but which rules and dashboards a monitoring
stack loads is its operator's choice. With the prometheus-stack chart they go in
through its own configuration:

```bash
base=https://raw.githubusercontent.com/Eldara-Tech/swarmcli-charts/main/charts/traefik/monitoring
curl -fsSL -O "$base/traefik-rules.yml" -O "$base/traefik-dashboard.json"
v="$(swarmcli charts status mon | sed -n 's/^CHART: prometheus-stack-//p')"
swarmcli charts upgrade mon swarmcli-charts/prometheus-stack --version "${v:?}" --reuse-values \
  --set-file prometheus.extraRules.traefik=./traefik-rules.yml \
  --set-file grafana.dashboards.traefik=./traefik-dashboard.json
```

`--version` keeps prometheus-stack at the version it runs, the only case in which `--reuse-values`
is safe (Eldara-Tech/swarmcli#687).

A release file and swarmcli-cd take values files only, not `--set-file`, so there both
files go in as values files: each file's content, as it is, indented under its key as a
block string. From the two files downloaded above:

```bash
mkdir -p monitoring/rules monitoring/dashboards
{ printf 'prometheus:\n  extraRules:\n    traefik: |\n'; sed 's/^./      &/' traefik-rules.yml; } > monitoring/rules/traefik.yaml
{ printf 'grafana:\n  dashboards:\n    traefik: |\n'; sed 's/^./      &/' traefik-dashboard.json; } > monitoring/dashboards/traefik.yaml
```

The dashboard stays JSON: converted to YAML it becomes a mapping, which the render
refuses (`got object, want string`). prometheus-stack's README, *Keeping your setup in
git*, shows where to list the two files.

- **Alerts** (`traefik-rules.yml`): `TraefikTLSCertificatesExpiring` under 7 days and
  `TraefikTLSCertificatesExpiringSoon` under 14, derived from the
  [traefik-mixin](https://github.com/grafana/jsonnet-libs/tree/master/traefik-mixin)
  (Apache-2.0) and counting only the newest certificate per SAN list, since Traefik
  keeps reporting a renewed one's predecessor. Traefik keeps trying to renew every
  certificate in `acme.json` and never resets the expiry gauge, so a certificate for
  a domain no longer pointed here eventually trips the critical alert (and goes
  negative after expiry) until it is removed from `acme.json` and Traefik restarted.
  Then `TraefikServiceHighErrorRate` while more than 5% of a service's responses are
  5xx, which covers routed charts with no metrics of their own. It cannot see a
  service with no running, healthy task: Traefik drops that service, and its requests
  become 404s.
- **Dashboard** (`traefik-dashboard.json`, uid `traefik`): requests, server errors,
  open connections and the next certificate expiry; requests and connections per
  entrypoint, responses by status class and days left per certificate; then
  requests, 5xx share, mean response time and traffic per service. Its layout
  borrows from Traefik's own
  [`contrib/grafana`](https://github.com/traefik/traefik/tree/master/contrib/grafana)
  dashboard and the
  [traefik-mixin](https://github.com/grafana/jsonnet-libs/tree/master/traefik-mixin)'s.
  Pick a release by its `stack`.

The dashboard picks a release by the `stack` label prometheus-stack's discovery puts on
every target, and the alerts carry it. Another Prometheus needs the same relabelling of
`__meta_dockerswarm_service_label_com_docker_stack_namespace` to `stack`.

## Logging

The Traefik service logs via Docker's logging driver. It defaults to `json-file`
with rotation; point it at another driver (e.g. Loki) by overriding `logging`:

```yaml
logging:
  driver: loki:latest
  options:
    loki-url: http://127.0.0.1:3100/loki/api/v1/push
    loki-external-labels: "app=traefik"
    # Without these three, Traefik freezes when Loki is down (see the loki chart).
    loki-retries: "2"
    loki-max-backoff: "1s"
    loki-timeout: "1s"
```

The URL is a **host** address, not a service name: a log-driver plugin runs in the
daemon, outside every overlay network, so `http://loki:3100` does not resolve for
it however well it resolves for a container. Point it at a Loki that publishes its
port on the swarm — `127.0.0.1:3100` reaches the routing mesh on the node, and the
[loki](../loki) chart's `exposure.mode: published` is what puts it there.

Set `logging:` empty to drop the block and inherit the daemon's default driver.
(This is the Docker *container* log driver — separate from Traefik's own access
and application logs under `traefik.log.*`.)

## Custom entrypoints

To route a non-HTTP service (e.g. GitLab SSH on a custom port), add an entrypoint
and publish its port — both are needed:

```yaml
ports:
  - target: 80
    published: 80
    protocol: tcp
    mode: host
  - target: 443
    published: 443
    protocol: tcp
    mode: host
  - target: 2222          # publish the custom port
    published: 2222
    protocol: tcp
    mode: host
traefik:
  extraEntrypoints:
    - name: gitlab-ssh    # --entrypoints.gitlab-ssh.address=:2222
      address: ":2222"
```

The routed service itself supplies the matching router. For raw SSH that's a TCP
router on its own deploy labels, e.g.:

```
traefik.tcp.routers.gitlab-ssh.entrypoints=gitlab-ssh
traefik.tcp.routers.gitlab-ssh.rule=HostSNI(`*`)
traefik.tcp.services.gitlab-ssh.loadbalancer.server.port=22
```

The [gitlab](../gitlab) chart renders exactly those labels for `ssh.mode: traefik`
— see its Prerequisites for the paired configuration. Note that the entrypoint must
be **dedicated** to one service: raw SSH carries no SNI, so the rule matches any and
the entrypoint alone selects the router.

## Requirements

- **External `traefik-public` overlay network.** Declared in this chart's
  `requirements.yaml`; swarmcli auto-creates it as an attachable overlay on
  install if missing, and leaves it in place on uninstall (it is shared with the
  services Traefik routes to).
- **One labelled manager node for certificates.** Traefik's ACME account and
  issued certificates live in a single node-local volume
  (`persistence.volumeName`, default `traefik-public-certificates`). By default
  the chart pins Traefik with `node.labels.traefik-certs == true`, so that label
  must be set on **exactly one manager node**:

  ```bash
  docker node update --label-add traefik-certs=true <node>
  ```

  To keep the store under a directory you choose instead (e.g. to back up
  `acme.json` directly), set `persistence.volumePath` to an absolute path — it
  takes precedence over `volumeName` and `/certificates` is **bind-mounted** from
  that path on the pinned node. The directory must already exist there; keep it
  private (`acme.json` holds the ACME account key and certificate private keys,
  Traefik enforces `0600` on the file). A bind mount is direct host-filesystem
  access, acknowledged via the chart's `swarmcli-charts/allow` annotation. (A
  host path in `volumeName` is rejected at render time — that field is a Docker
  named-volume name and cannot contain `/`.)

- **Public DNS + reachable `:80`/`:443`.** ACME `tlschallenge` needs the
  dashboard host (and any routed host) to resolve to the node and ports 80/443 to
  be reachable from the internet.
- **Docker socket.** The chart mounts `/var/run/docker.sock` **read-only** so
  Traefik's swarm provider can discover routes (acknowledged in `Chart.yaml` via
  `swarmcli-charts/allow: "docker-socket"`).
