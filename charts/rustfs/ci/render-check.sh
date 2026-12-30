#!/usr/bin/env bash
#
# Render assertions for the rustfs chart in standalone mode; a distributed-* case goes to
# ci/render-check-distributed.sh. scripts/test-charts.sh runs this after a successful
# render:
#   $1 = the rendered stack file   $2 = the fixture case name
# Exit 0 = OK. Data-only (no deploy), so it rides charts.yml / make test.
#
# What it guards is mostly what a deploy cannot see: every one of these mistakes still
# converges to a healthy task.
#
#   * RustFS without credentials starts with the public default pair rustfsadmin /
#     rustfsadmin. The keys have to reach it from the secrets as *_FILE paths, never as
#     values, and the wrapper has to refuse an empty or default key.
#   * The console listener serves the S3 and admin API too, so it must exist only when
#     console.enabled, and be routed or published only then. The S3 API and the console
#     are exposed independently: routing one must not route the other.
#   * A single `$` in the wrapper is interpolated by Docker at deploy time, so the secret
#     would be read on the deploying machine (or read as empty) instead of in the task.
#   * The OIDC client secret has no _FILE form in RustFS, so the wrapper exports it; it
#     must never reach environment:, and RustFS must be told the callback base and the
#     provider's origin, or SSO silently disappears or follows a client's Host header.
#   * Metrics are opt-in, through a collector of their own: RustFS never joins the metrics
#     overlay (everything on it could reach the S3 port), the collector carries exactly the
#     two discovery labels, and RustFS pushes only metrics, keeping its log on stdout. Any
#     OTLP endpoint makes RustFS drop its stdout log unless LOG_STDOUT_ENABLED says otherwise.
#
# No check pipes into `grep -q` (scripts/lint.sh enforces it): match with `grep … >/dev/null`
# or a here-string.
set -euo pipefail

rendered="${1:?rendered stack file}"
case="${2:-}"
# mode: distributed has checks of its own, for the same case names without the prefix.
case "$case" in distributed-*) exec "$(dirname "$0")/render-check-distributed.sh" "$rendered" "${case#distributed-}" ;; esac
# node-proxy is the traefik fixture plus nodeProxy: every traefik check runs on it, which
# proves both routes survive the proxy, and ci/render-check-node-proxy.sh checks the proxy.
proxy=""; [ "$case" = "node-proxy" ] && { proxy=1; case=traefik; }

if ! command -v yq >/dev/null 2>&1 || ! yq --version 2>&1 | grep -F mikefarah >/dev/null; then
  echo "    ERROR: mikefarah yq v4 is required by render-check.sh (a skipped check reads exactly like a passing one)" >&2
  exit 1
fi

fail=0
bad() { echo "    FAIL: $*" >&2; fail=1; }

svc='.services.rustfs'
q() { yq -r "$1" "$rendered"; }

script="$(q "$svc.command[0]")"
[ -n "$script" ] && [ "$script" != "null" ] || bad "the service has no start-up script — every check below would pass vacuously"
env_() { q "$svc.environment.$1"; }

# ── the wrapper and its exec target ───────────────────────────────────────────────────
[ "$(q "$svc.entrypoint | join(\" \")")" = "/bin/sh -c" ] \
  || bad "entrypoint is not [/bin/sh, -c]; the start-up script would not run"
[ "$(q "$svc.command | length")" = "1" ] || bad "command has more than the script; the extra words would become \$0 and \$@"
grep -E 'exec /entrypoint.sh rustfs$' <<<"$script" >/dev/null \
  || bad "the wrapper does not end by exec'ing the image entrypoint — rustfs would not be PID 1, or would not start"

# ── credentials ───────────────────────────────────────────────────────────────────────
access="$(q "$svc.secrets[0]")"
secret="$(q "$svc.secrets[1]")"
[ "$access" != "null" ] && [ "$secret" != "null" ] && [ "$access" != "$secret" ] \
  || bad "the service does not mount two distinct credential secrets (got '$access' / '$secret')"
for s in "$access" "$secret"; do
  [ "$(q ".secrets.\"$s\".external")" = "true" ] || bad "secret $s is not declared external: true"
done
[ "$(env_ RUSTFS_ACCESS_KEY_FILE)" = "/run/secrets/$access" ] \
  || bad "RUSTFS_ACCESS_KEY_FILE is not /run/secrets/$access — RustFS would fall back to rustfsadmin"
[ "$(env_ RUSTFS_SECRET_KEY_FILE)" = "/run/secrets/$secret" ] \
  || bad "RUSTFS_SECRET_KEY_FILE is not /run/secrets/$secret"
for v in RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY RUSTFS_ROOT_USER RUSTFS_ROOT_PASSWORD \
         MINIO_ACCESS_KEY MINIO_SECRET_KEY MINIO_ROOT_USER MINIO_ROOT_PASSWORD \
         MINIO_ACCESS_KEY_FILE MINIO_SECRET_KEY_FILE; do
  [ "$(env_ "$v")" = "null" ] || bad "$v is set in environment:, where it lands in the manifest and docker inspect (and conflicts with the _FILE variant)"
done
grep -F 'for f in "$$RUSTFS_ACCESS_KEY_FILE" "$$RUSTFS_SECRET_KEY_FILE"; do' <<<"$script" >/dev/null \
  && grep -F 'w="$$(wc -w 2>/dev/null < "$$f"' <<<"$script" >/dev/null \
  && grep -F 'if [ "$${w:-0}" != 1 ]; then echo' <<<"$script" >/dev/null \
  || bad "the wrapper does not refuse an empty key, or one with whitespace inside it"
# Comparing only the alphanumerics: RustFS trims every Unicode space, so a check that
# strips less lets `rustfsadmin` plus a vertical tab or a no-break space through.
grep -F 'if [ "$$(LC_ALL=C tr -cd '"'"'[:alnum:]'"'"' < "$$f")" = rustfsadmin ]; then echo' <<<"$script" >/dev/null \
  || bad "the wrapper does not refuse the public default rustfsadmin (compared on alphanumerics only)"
# A key on a command line is readable in /proc/<pid>/cmdline and exec audit logs.
if grep -E -- '(--user|-u) ' <<<"$script" >/dev/null; then
  bad "the wrapper passes credentials to curl as an argument; feed them through -K - instead"
fi
# A single-$ expansion anywhere would be resolved by Docker at deploy time.
if grep -E '(^|[^$])\$[({A-Za-z@]' <<<"$script" >/dev/null; then
  bad "the start-up script has an unescaped \$ ($(grep -oE '(^|[^$])\$[({A-Za-z@][^ ]{0,20}' <<<"$script" | sed -n 1p)): Docker would interpolate it at deploy time"
fi

# ── port wiring: one value drives listener, probe, edge target and publish target ────
port="$(env_ RUSTFS_ADDRESS | sed -n 's/^:\([0-9]*\)$/\1/p')"
[ "$port" = "9000" ] || bad "RUSTFS_ADDRESS is not :9000 (got '$(env_ RUSTFS_ADDRESS)')"
hc="$(q "$svc.healthcheck.test | join(\" \")")"
[ "$hc" = "CMD curl -fsS -o /dev/null http://127.0.0.1:$port/health/ready" ] \
  || bad "the healthcheck does not probe /health/ready on the S3 port $port (got: $hc)"
[ "$(env_ RUSTFS_OBS_LOG_DIRECTORY)" = "" ] || bad "RUSTFS_OBS_LOG_DIRECTORY is not empty: the server log would go to a file inside the container, not docker service logs"
[ "$(env_ RUSTFS_CHECK_UPDATE)" = "false" ] || bad "RUSTFS_CHECK_UPDATE is not false"
[ "$(q "$svc.ulimits.nofile.soft")" = "65536" ] || bad "the nofile ulimit is not raised; RustFS disables its fd cache below 16384"

# ── one process owns /data ────────────────────────────────────────────────────────────
[ "$(q "$svc.deploy.replicas")" = "1" ] || bad "replicas is not 1: two servers would share one /data"
[ "$(q "$svc.deploy.update_config.order")" = "stop-first" ] \
  || bad "update_config.order is not stop-first: old and new tasks would briefly share /data"
[ "$(q "$svc.stop_grace_period")" != "null" ] || bad "no stop_grace_period"

# ── networks ──────────────────────────────────────────────────────────────────────────
nets="$(q "$svc.networks | keys | .[]")"
grep -Fx rustfs-net <<<"$nets" >/dev/null || bad "the service is not on network.name (rustfs-net): other stacks could not reach it"
[ "$(q '.networks."rustfs-net".external')" = "true" ] || bad "rustfs-net is not external — it would be stack-scoped and unreachable by name from other stacks"
# Java clients cannot dial ci_rustfs: java.net.URI rejects the '_' in it.
[ "$(q "$svc.networks.\"rustfs-net\".aliases | join(\" \")")" = "ci-rustfs" ] \
  || bad "the service's alias on rustfs-net is not exactly ci-rustfs, the name without '_' Java clients dial"

# ── the console: a second listener with the full API, only when asked for ─────────────
case "$case" in traefik|published|console-edge|oidc) console=1 ;; *) console="" ;; esac
labels="$(q "$svc.deploy.labels[]")"
# Distributed mode's deploy labels never reach the standalone service: the rollout label
# spaces peers, and the sticky cookie keeps a browser on one of several.
if grep -E 'com\.swarmcli\.rollout|\.sticky\.' <<<"$labels" >/dev/null; then
  bad "case $case: the standalone service carries distributed mode's rollout label or sticky cookie"
fi
if [ -n "$console" ]; then
  [ "$(env_ RUSTFS_CONSOLE_ENABLE)" = "true" ] || bad "case $case: console.enabled but RUSTFS_CONSOLE_ENABLE is not true"
  [ "$(env_ RUSTFS_CONSOLE_ADDRESS)" = ":9001" ] || bad "case $case: the console does not listen on :9001"
else
  [ "$(env_ RUSTFS_CONSOLE_ENABLE)" = "false" ] \
    || bad "case $case: RUSTFS_CONSOLE_ENABLE is not false — RustFS turns the console ON when it is unset"
  [ "$(env_ RUSTFS_CONSOLE_ADDRESS)" = "null" ] || bad "case $case: a console address is set although the console is off"
  if grep -F 'console' <<<"$labels" >/dev/null; then bad "case $case: a console router is rendered although the console is off"; fi
fi

# ── exposure ──────────────────────────────────────────────────────────────────────────
case "$case" in
  traefik|edge|console-edge|oidc)
    grep -Fx traefik-public <<<"$nets" >/dev/null || bad "case $case: not attached to traefik-public"
    for l in 'traefik.enable=true' 'traefik.swarm.network=traefik-public' 'traefik.constraint-label=traefik-public'; do
      grep -Fx "$l" <<<"$labels" >/dev/null || bad "case $case: label $l is missing"
    done
    [ "$(q "$svc.ports")" = "null" ] || bad "case $case: a port is published in traefik mode"
    [ "$(env_ RUSTFS_HTTP1_HEADER_READ_TIMEOUT)" = "120" ] \
      || bad "case $case: RustFS's idle timeout is not raised above Traefik's 90s upstream keep-alive — large PUTs would hit closed connections"
    ;;
  published)
    [ "$(q "$svc.ports[0].target")" = "$port" ] && [ "$(q "$svc.ports[0].published")" = "19000" ] \
      || bad "case $case: the S3 port is not published as 19000 -> $port"
    [ "$(q "$svc.ports[1].target")" = "9001" ] && [ "$(q "$svc.ports[1].published")" = "19001" ] \
      || bad "case $case: the console port is not published as 19001 -> 9001"
    [ "$(q "$svc.ports | length")" = "2" ] || bad "case $case: more than the S3 and console ports are published"
    ;;
  *)
    [ "$(q "$svc.ports")" = "null" ] || bad "case $case: a port is published although exposure.mode is none"
    if grep -F 'traefik.' <<<"$labels" >/dev/null; then bad "case $case: Traefik labels rendered although exposure.mode is none"; fi
    [ "$nets" = "rustfs-net" ] || bad "case $case: attached to more than network.name: $(tr '\n' ' ' <<<"$nets")"
    ;;
esac
case "$case" in traefik|edge|console-edge|oidc) ;; *)
  [ "$(env_ RUSTFS_HTTP1_HEADER_READ_TIMEOUT)" = "null" ] || bad "case $case: the idle timeout is raised outside traefik mode"
esac
# The S3 routers exist exactly when exposure.mode routes the S3 API.
case "$case" in
  traefik|edge)
    for l in "traefik.http.services.ci.loadbalancer.server.port=$port" 'traefik.http.routers.ci-http.service=ci'; do
      grep -Fx "$l" <<<"$labels" >/dev/null || bad "case $case: label $l is missing"
    done
    ;;
  *)
    if grep -E '^traefik\.http\.(routers\.ci-https?|services\.ci)\.' <<<"$labels" >/dev/null; then
      bad "case $case: an S3 router or service is rendered although exposure.mode does not route the S3 API"
    fi
    ;;
esac
case "$case" in
  traefik)
    grep -Fx 'traefik.http.routers.ci-http.middlewares=https-redirect' <<<"$labels" >/dev/null \
      || bad "case $case: tls is on but HTTP does not redirect"
    grep -Fx 'traefik.http.routers.ci-https.rule=Host(`s3-cache.example.com`)' <<<"$labels" >/dev/null \
      || bad "case $case: no HTTPS router for ingress.host"
    grep -Fx 'traefik.http.routers.ci-https.tls.certresolver=le' <<<"$labels" >/dev/null \
      || bad "case $case: the HTTPS router has no certresolver"
    # Two Traefik services on one Swarm service: a router that does not name its own is
    # dropped by Traefik, so the HTTPS router would 404 while the console's works.
    grep -Fx 'traefik.http.routers.ci-https.service=ci' <<<"$labels" >/dev/null \
      || bad "case $case: the HTTPS router does not name its service"
    for l in 'traefik.http.routers.ci-console-https.rule=Host(`rustfs-console.example.com`)' \
             'traefik.http.routers.ci-console-https.service=ci-console' \
             'traefik.http.routers.ci-console-http.middlewares=https-redirect' \
             'traefik.http.services.ci-console.loadbalancer.server.port=9001'; do
      grep -Fx "$l" <<<"$labels" >/dev/null || bad "case $case: console label $l is missing"
    done
    ;;
  edge)
    if grep -F 'https' <<<"$labels" >/dev/null; then bad "case $case: tls is off but an https router or redirect is rendered"; fi
    grep -Fx 'traefik.http.routers.ci-http.rule=Host(`s3.e2e.test`)' <<<"$labels" >/dev/null \
      || bad "case $case: no HTTP router for ingress.host"
    ;;
  # The console alone, plain HTTP: console.ingress.tls, not ingress.tls, decides its routers.
  console-edge)
    if grep -F 'https' <<<"$labels" >/dev/null; then bad "case $case: console.ingress.tls is off but an https router or redirect is rendered"; fi
    for l in 'traefik.http.routers.ci-console-http.rule=Host(`rustfs-console.e2e.test`)' \
             'traefik.http.routers.ci-console-http.service=ci-console' \
             'traefik.http.services.ci-console.loadbalancer.server.port=9001'; do
      grep -Fx "$l" <<<"$labels" >/dev/null || bad "case $case: console label $l is missing"
    done
    ;;
esac

# ── single sign-on: the client secret only through the wrapper ───────────────────────
if [ "$(q "$svc.environment | keys | .[]" | grep -E 'IDENTITY_OPENID_CLIENT_SECRET' || true)" != "" ]; then
  bad "case $case: an OIDC client secret is set in environment:, where it lands in the manifest and docker inspect"
fi
if [ "$case" = "oidc" ]; then
  [ "$(env_ RUSTFS_IDENTITY_OPENID_CONFIG_URL)" = "http://rustfs-e2e-idp:8080/realms/e2e/.well-known/openid-configuration" ] \
    || bad "case $case: RUSTFS_IDENTITY_OPENID_CONFIG_URL is not console.oidc.configUrl"
  [ "$(env_ RUSTFS_IDENTITY_OPENID_CLIENT_ID)" = "rustfs-e2e" ] || bad "case $case: RUSTFS_IDENTITY_OPENID_CLIENT_ID is not console.oidc.clientId"
  [ "$(env_ RUSTFS_IDENTITY_OPENID_DISPLAY_NAME)" = "SSO" ] \
    || bad "case $case: RUSTFS_IDENTITY_OPENID_DISPLAY_NAME is not the default console.oidc.displayName, SSO (got '$(env_ RUSTFS_IDENTITY_OPENID_DISPLAY_NAME)') — the button would read 'Login with default'"
  got="$(for v in SCOPES GROUPS_CLAIM ROLES_CLAIM EMAIL_CLAIM USERNAME_CLAIM; do env_ "RUSTFS_IDENTITY_OPENID_$v"; done | paste -sd ' ' -)"
  [ "$got" = "openid,profile,email groups roles email preferred_username" ] \
    || bad "case $case: the scopes and claims are not console.oidc.*'s defaults (got '$got')"
  [ "$(env_ RUSTFS_BROWSER_REDIRECT_URL)" = "http://rustfs-console.e2e.test" ] \
    || bad "case $case: RUSTFS_BROWSER_REDIRECT_URL is not derived from console.ingress (got '$(env_ RUSTFS_BROWSER_REDIRECT_URL)') — the login would fail"
  [ "$(env_ RUSTFS_IDENTITY_OPENID_REDIRECT_URI_DYNAMIC)" = "off" ] \
    || bad "case $case: RUSTFS_IDENTITY_OPENID_REDIRECT_URI_DYNAMIC is not off — without a callback base RustFS would take it from the request's Host header"
  [ "$(env_ RUSTFS_IDENTITY_OPENID_ALLOW_INSECURE_TRANSPORT)" = "true" ] \
    || bad "case $case: console.oidc.allowInsecureHttp does not set RUSTFS_IDENTITY_OPENID_ALLOW_INSECURE_TRANSPORT — RustFS would refuse the http:// provider"
  [ "$(env_ RUSTFS_OUTBOUND_ALLOW_ORIGINS)" = "http://rustfs-e2e-idp:8080" ] \
    || bad "case $case: RUSTFS_OUTBOUND_ALLOW_ORIGINS is not the origin of console.oidc.configUrl (got '$(env_ RUSTFS_OUTBOUND_ALLOW_ORIGINS)') — RustFS would refuse the provider on its overlay address"
  [ "$(q "$svc.secrets[2]")" = "rustfs-oidc-client-secret" ] && [ "$(q '.secrets."rustfs-oidc-client-secret".external')" = "true" ] \
    || bad "case $case: the OIDC client secret is not mounted as the external secret rustfs-oidc-client-secret"
  grep -F 'done; f=/run/secrets/rustfs-oidc-client-secret; RUSTFS_IDENTITY_OPENID_CLIENT_SECRET="$$(cat "$$f" 2>/dev/null || true)"; if [ -z "$$RUSTFS_IDENTITY_OPENID_CLIENT_SECRET" ]; then echo' <<<"$script" >/dev/null \
    && grep -F 'export RUSTFS_IDENTITY_OPENID_CLIENT_SECRET;' <<<"$script" >/dev/null \
    || bad "case $case: the wrapper does not export the client secret from /run/secrets/rustfs-oidc-client-secret, refusing an empty one"
  # console.oidc.selfHeal, on by default. RustFS never retries a 404 at start, so a loop asks
  # the login endpoint every 30 seconds, stops for good at any answer but "provider not
  # discovered" once the server answers, and restarts the server only after RustFS's own
  # validation of the provider has passed for 3 minutes. Without that gate a provider RustFS
  # refuses would restart the store forever.
  grep -F "api=http://127.0.0.1:$port/rustfs/admin/v3/oidc; since=0; while sleep 30; do" <<<"$script" >/dev/null \
    || bad "case $case: the selfHeal loop does not ask the server's own login endpoint on the S3 port every 30 seconds"
  grep -F 'in *"provider not discovered"*) ;; *" 000"|*" 5"??) since=0; continue ;; *) exit 0 ;; esac;' <<<"$script" >/dev/null \
    || bad "case $case: the selfHeal loop does not wait out a starting server and stop at any answer but 'provider not discovered'"
  grep -F '"config_url":"%s","client_id":"%s"' <<<"$script" >/dev/null \
    && grep -F "| curl -K - -s -o /dev/null -w '%{http_code}' --max-time 150 --aws-sigv4" <<<"$script" >/dev/null \
    && grep -F '"$$RUSTFS_IDENTITY_OPENID_CONFIG_URL" | sed' <<<"$script" >/dev/null \
    && grep -F '"$$RUSTFS_IDENTITY_OPENID_CLIENT_ID" | sed' <<<"$script" >/dev/null \
    && grep -F -- '-X POST --data "$$body" "$$api/validate" || true)" != 200 ]; then since=0; continue; fi;' <<<"$script" >/dev/null \
    || bad "case $case: the selfHeal loop does not gate the restart on a signed validation of the provider from the server's own environment"
  grep -E '"provider not discovered".*/validate.*if \[ "\$\$\(\(now - since\)\)" -lt 180 \]; then continue; fi; echo "console\.oidc\.selfHeal: [^"]*" >&2; kill -TERM 1; exit 0; done \) & exec /entrypoint\.sh rustfs$' <<<"$script" >/dev/null \
    || bad "case $case: the selfHeal loop does not send SIGTERM to PID 1 only after the 3-minute hold, in the background of the server"
  if grep -F '/health/ready' <<<"$script" >/dev/null; then bad "case $case: the standalone selfHeal loop waits on peers"; fi
else
  for v in RUSTFS_IDENTITY_OPENID_CONFIG_URL RUSTFS_IDENTITY_OPENID_CLIENT_ID RUSTFS_IDENTITY_OPENID_REDIRECT_URI_DYNAMIC \
           RUSTFS_IDENTITY_OPENID_DISPLAY_NAME RUSTFS_BROWSER_REDIRECT_URL RUSTFS_OUTBOUND_ALLOW_ORIGINS \
           RUSTFS_IDENTITY_OPENID_SCOPES RUSTFS_IDENTITY_OPENID_GROUPS_CLAIM RUSTFS_IDENTITY_OPENID_ROLES_CLAIM \
           RUSTFS_IDENTITY_OPENID_EMAIL_CLAIM RUSTFS_IDENTITY_OPENID_USERNAME_CLAIM \
           RUSTFS_IDENTITY_OPENID_ALLOW_INSECURE_TRANSPORT; do
    [ "$(env_ "$v")" = "null" ] || bad "case $case: $v is set although oidc is off"
  done
  [ "$(q "$svc.secrets | length")" = "2" ] || bad "case $case: a third secret is mounted although oidc is off"
  if grep -F 'CLIENT_SECRET' <<<"$script" >/dev/null; then bad "case $case: the wrapper reads an OIDC client secret although oidc is off"; fi
  if grep -F 'kill -TERM 1' <<<"$script" >/dev/null; then bad "case $case: the selfHeal loop is rendered although oidc is off"; fi
fi

# ── buckets ───────────────────────────────────────────────────────────────────────────
case "$case" in
  buckets) want='runner-cache e2e.second-bucket' ;;
  traefik|edge) want='runner-cache' ;;
  ephemeral) want='scratch' ;;
  *) want='' ;;
esac
if [ -n "$want" ]; then
  grep -F "for b in $want; do" <<<"$script" >/dev/null || bad "case $case: the bootstrap loop does not iterate exactly '$want'"
  grep -F "\"http://127.0.0.1:$port/\$\$b\"" <<<"$script" >/dev/null \
    || bad "case $case: buckets are not created against the S3 port $port"
  grep -F -- '--aws-sigv4' <<<"$script" >/dev/null || bad "case $case: bucket creation is not signed — it would be refused"
  grep -F '| curl -K - ' <<<"$script" >/dev/null \
    || bad "case $case: curl does not read the key pair from a config on stdin"
  grep -F '[ "$$code" = 200 ]' <<<"$script" >/dev/null \
    || bad "case $case: 200 is not treated as done — RustFS answers an existing bucket with 200, so every restart would retry for five minutes"
  grep -F '[ "$$code" = 409 ]' <<<"$script" >/dev/null \
    || bad "case $case: 409 (bucket exists) is not treated as done"
  grep -F ') & exec /entrypoint.sh' <<<"$script" >/dev/null \
    || bad "case $case: the bootstrap loop does not run in the background — it would block the server it waits for"
else
  if grep -F 'for b in' <<<"$script" >/dev/null; then bad "case $case: a bucket loop is rendered with no buckets"; fi
fi

# ── persistence and placement ─────────────────────────────────────────────────────────
mounts="$(q "$svc.volumes[]")"
constraints="$(q "$svc.deploy.placement.constraints[]")"
case "$case" in
  ephemeral)
    [ "$(q "$svc.volumes")" = "null" ] || bad "case $case: /data is mounted although persistence is off"
    [ "$(q ".volumes")" = "null" ] || bad "case $case: a top-level volume is declared although persistence is off"
    [ "$(q "$svc.deploy.placement")" = "null" ] || bad "case $case: a placement block is rendered although persistence is off"
    ;;
  bind-mount)
    grep -Fx '/tmp/rustfs-e2e/data:/data' <<<"$mounts" >/dev/null || bad "case $case: the host path is not bind-mounted at /data"
    [ "$(q ".volumes")" = "null" ] || bad "case $case: a named volume is declared although volumePath takes precedence"
    grep -Fx 'node.labels.rustfs-e2e-node == true' <<<"$constraints" >/dev/null || bad "case $case: the custom node pin is missing"
    ;;
  *)
    grep -Fx 'rustfs-data:/data' <<<"$mounts" >/dev/null || bad "case $case: the named volume is not mounted at /data"
    [ "$(q '.volumes."rustfs-data"')" != "null" ] || bad "case $case: the named volume is not declared at the top level"
    grep -Fx 'node.labels.rustfs-data == true' <<<"$constraints" >/dev/null || bad "case $case: the data node pin is missing"
    ;;
esac
if [ "$case" = "buckets" ]; then
  grep -Fx 'node.role == manager' <<<"$constraints" >/dev/null || bad "case $case: placement.constraints was not applied"
fi

# ── metrics: a collector RustFS pushes to, the only service on the metrics overlay ────
m='.services."rustfs-metrics"'
services="$(q '.services | keys | join(" ")')"
obs="RUSTFS_OBS_ENDPOINT RUSTFS_OBS_TRACES_EXPORT_ENABLED RUSTFS_OBS_LOGS_EXPORT_ENABLED RUSTFS_OBS_LOG_STDOUT_ENABLED"
if [ -n "$proxy" ]; then "$(dirname "$0")/render-check-node-proxy.sh" "$rendered" 1 shaped || fail=1; fi
login=""
if [ "$case" = "oidc" ]; then
  login=1
  "$(dirname "$0")/render-check-login-proxy.sh" "$rendered" 1 http rustfs-console.e2e.test || fail=1
fi
if [ "$case" != "metrics" ]; then
  [ "$services" = "rustfs${login:+ rustfs-login-proxy}${proxy:+ rustfs-node-proxy}" ] \
    || bad "case $case: services are '$services'; metrics and nodeProxy must be opt-in, and the login proxy is for single sign-on on a routed console"
  [ "$(q '.networks.monitoring')" = "null" ] || bad "case $case: the monitoring overlay is declared although metrics are off"
  for v in $obs; do
    [ "$(env_ "$v")" = "null" ] || bad "case $case: $v is set although metrics are off"
  done
else
  [ "$services" = "rustfs rustfs-metrics" ] || bad "services are '$services', expected rustfs and rustfs-metrics"
  if grep -Fx monitoring <<<"$nets" >/dev/null; then bad "RustFS joins the monitoring overlay; everything on it could reach the S3 port"; fi
  [ "$(q '.networks.monitoring.external')" = "true" ] || bad "the monitoring overlay is not declared external"
  # RustFS appends /v1/metrics to the root endpoint. A per-signal endpoint alone would make it
  # dump every metric to stdout, and any endpoint drops its stdout log unless told otherwise.
  [ "$(env_ RUSTFS_OBS_ENDPOINT)" = "http://ci-rustfs-metrics:4318" ] \
    || bad "RUSTFS_OBS_ENDPOINT is not the collector's alias on rustfs-net (got '$(env_ RUSTFS_OBS_ENDPOINT)')"
  [ "$(env_ RUSTFS_OBS_TRACES_EXPORT_ENABLED)" = "false" ] || bad "trace export is not off; the collector has no traces pipeline"
  [ "$(env_ RUSTFS_OBS_LOGS_EXPORT_ENABLED)" = "false" ] || bad "log export is not off; the server log would leave docker service logs"
  [ "$(env_ RUSTFS_OBS_LOG_STDOUT_ENABLED)" = "true" ] \
    || bad "RUSTFS_OBS_LOG_STDOUT_ENABLED is not true: with an OTLP endpoint set, RustFS (environment production) would stop logging to stdout"
  [ "$(q "$m.image")" = "otel/opentelemetry-collector:$(yq -r '.metrics.image.tag' "$(dirname "$0")/../values.yaml")" ] \
    || bad "the collector image is not values.yaml's metrics.image (got '$(q "$m.image")')"
  [ "$(q "$m.command | join(\" \")")" = "--config=env:COLLECTOR_CONFIG" ] || bad "the collector does not read its config from COLLECTOR_CONFIG"
  cfg="$(q "$m.environment.COLLECTOR_CONFIG")"
  [ "$(yq -r '.receivers.otlp.protocols.http.endpoint' <<<"$cfg")" = "0.0.0.0:4318" ] \
    || bad "the collector does not receive OTLP/HTTP on 0.0.0.0:4318, where RUSTFS_OBS_ENDPOINT points"
  [ "$(yq -r '.receivers.otlp.protocols | keys | join(" ")' <<<"$cfg")" = "http" ] || bad "the collector receives more than OTLP/HTTP"
  [ "$(yq -r '.exporters.prometheus.endpoint' <<<"$cfg")" = "0.0.0.0:8889" ] \
    || bad "the collector's prometheus exporter does not listen on 0.0.0.0:8889, the port the discovery label names"
  [ "$(yq -r '.service.pipelines | keys | join(" ")' <<<"$cfg")" = "metrics" ] \
    && [ "$(yq -r '.service.pipelines.metrics.receivers | join(" ")' <<<"$cfg")" = "otlp" ] \
    && [ "$(yq -r '.service.pipelines.metrics.exporters | join(" ")' <<<"$cfg")" = "prometheus" ] \
    || bad "the collector's only pipeline is not metrics: otlp -> prometheus"
  # Anything on either network can push unauthenticated, so the collector is bounded: the
  # memory_limiter first in the pipeline, refusing pushes below the service's memory limit.
  [ "$(yq -r '.service.pipelines.metrics.processors[0]' <<<"$cfg")" = "memory_limiter" ] \
    || bad "memory_limiter is not the first processor of the collector's pipeline"
  [ "$(yq -r '.processors.memory_limiter | [.check_interval, .limit_mib, .spike_limit_mib] | join(" ")' <<<"$cfg")" = "1s 200 50" ] \
    || bad "the memory_limiter is not check_interval 1s, limit_mib 200, spike_limit_mib 50"
  [ "$(q "$m.deploy.resources.limits.memory")" = "256M" ] \
    || bad "the collector's memory limit is not 256M, above its memory_limiter's 200 MiB (got '$(q "$m.deploy.resources.limits.memory")')"
  # Every deploy label of an opted-in service is readable through Prometheus's targets API.
  [ "$(q "$m.deploy.labels | join(\" \")")" = "prometheus.io/scrape=true prometheus.io/port=8889" ] \
    || bad "collector deploy labels are '$(q "$m.deploy.labels | join(\" \")")', expected exactly the two discovery labels"
  [ "$(q "$m.networks | keys | join(\" \")")" = "monitoring rustfs-net" ] || bad "the collector is not on exactly rustfs-net and monitoring"
  [ "$(q "$m.networks.\"rustfs-net\".aliases | join(\" \")")" = "ci-rustfs-metrics" ] \
    || bad "the collector's alias on rustfs-net is not ci-rustfs-metrics, the name RustFS dials"
  [ "$(q "$m.ports // [] | length")" = "0" ] || bad "the collector publishes a port; neither of its listeners authenticates"
fi

# ── refusals and one-off renders (from the default fixture only) ──────────────────────
if [ "$case" = "default" ]; then
  chart="$(cd "$(dirname "$0")/.." && pwd)"
  tmp="$(mktemp)"
  trap 'rm -f "$tmp" "$tmp.err" "$tmp.values"' EXIT
  render() { "${SWARMCLI:?render-check needs SWARMCLI to render the refusals}" charts template ci "$chart" "$@" >"$tmp" 2>"$tmp.err"; }
  refused() {
    local want="$1"; shift
    if render "$@"; then
      bad "rendered with $* — it must be refused"
    elif ! grep -F "$want" "$tmp.err" >/dev/null; then
      bad "$* failed, but not with \"$want\": $(tr '\n' ' ' <"$tmp.err")"
    fi
  }
  if "${SWARMCLI:?render-check needs SWARMCLI to render the refusals}" charts template my_s3.x "$chart" >"$tmp" 2>"$tmp.err"; then
    [ "$(yq -r "$svc.networks.\"rustfs-net\".aliases[]" "$tmp")" = "my-s3-x-rustfs" ] \
      || bad "release my_s3.x does not get the alias my-s3-x-rustfs: '_' and '.' must become '-'"
  else
    bad "release my_s3.x was refused: $(tr '\n' ' ' <"$tmp.err")"
  fi
  # nodeProxy publishes on the nodes, so it cannot take a port a published listener holds,
  # nor its health port, and it dials the task of the release's own service.
  refused 'nodeProxy.port must differ from publish.port' --set nodeProxy.enabled=true --set exposure.mode=published --set publish.port=9002
  refused 'nodeProxy.port must differ from console.publish.port' --set nodeProxy.enabled=true --set console.enabled=true \
    --set console.exposure.mode=published --set console.publish.port=9002
  refused "s3.port 8405 is nodeProxy's health port" --set nodeProxy.enabled=true --set s3.port=8405
  if "${SWARMCLI:?render-check needs SWARMCLI to render the refusals}" charts template my_s3.x "$chart" --set nodeProxy.enabled=true >"$tmp" 2>"$tmp.err"; then
    grep -Ex ' *server rustfs tasks\.my_s3\.x_rustfs:9000 check' <<<"$(yq -r '.services."rustfs-node-proxy".environment.HAPROXY_CFG' "$tmp")" >/dev/null \
      || bad "release my_s3.x: nodeProxy does not dial tasks.my_s3.x_rustfs, the task of the release's service"
  else
    bad "release my_s3.x with nodeProxy on was refused: $(tr '\n' ' ' <"$tmp.err")"
  fi
  refused 'metrics.network must differ from network.name and exposure.network' --set metrics.enabled=true --set metrics.network=rustfs-net
  refused 'metrics.network must differ from network.name and exposure.network' --set metrics.enabled=true --set metrics.network=traefik-public
  # Distributed mode's host paths are refused rather than ignored, and so is an unknown mode.
  refused 'persistence.volumePaths is for mode: distributed' --set 'persistence.volumePaths[0]=/srv/rustfs'
  # A line break in the host path would start keys of the service itself.
  printf '%s\n' 'persistence:' '  volumePath: "/srv/x:/data\n    cap_add: [SYS_ADMIN]\n    z"' >"$tmp.values"
  refused 'persistence.volumePath must be one line' -f "$tmp.values"
  refused '/mode' --set mode=cluster
  # Standalone carries none of distributed mode's wiring.
  render && [ "$(yq -r "$svc.environment | has(\"RUSTFS_VOLUMES\") or has(\"RUSTFS_LOCAL_ENDPOINT_HOST\")" "$tmp")" = "false" ] \
    && [ "$(yq -r "$svc.deploy | has(\"endpoint_mode\") or has(\"labels\")" "$tmp")" = "false" ] \
    || bad "the standalone render carries distributed mode's volume list, endpoint_mode or rollout label: $(tr '\n' ' ' <"$tmp.err")"
  # While metrics are on, the chart owns RustFS's OTLP wiring; while they are off, extraEnv may set it.
  for k in RUSTFS_OBS_ENDPOINT RUSTFS_OBS_METRIC_ENDPOINT RUSTFS_OBS_TRACE_ENDPOINT RUSTFS_OBS_LOG_ENDPOINT \
           RUSTFS_OBS_TRACES_EXPORT_ENABLED RUSTFS_OBS_LOGS_EXPORT_ENABLED RUSTFS_OBS_LOG_STDOUT_ENABLED; do
    refused "extraEnv: $k is set by the chart while metrics.enabled" --set metrics.enabled=true --set "extraEnv.$k=x"
  done
  # ...and the three that would break the push: a stdout copy of every metric, no push, or a
  # push less often than the collector's 5-minute expiry.
  for k in RUSTFS_OBS_USE_STDOUT RUSTFS_OBS_METRICS_EXPORT_ENABLED RUSTFS_OBS_METER_INTERVAL; do
    refused "extraEnv: $k cannot be set while metrics.enabled" --set metrics.enabled=true --set "extraEnv.$k=x"
    render --set "extraEnv.$k=x" && [ "$(yq -r "$svc.environment.$k" "$tmp")" = "x" ] \
      || bad "extraEnv.$k with metrics off was refused or not passed on: $(tr '\n' ' ' <"$tmp.err")"
  done
  render --set extraEnv.RUSTFS_OBS_ENDPOINT=http://otel:4318 \
    && [ "$(yq -r "$svc.environment.RUSTFS_OBS_ENDPOINT" "$tmp")" = "http://otel:4318" ] \
    || bad "extraEnv.RUSTFS_OBS_ENDPOINT with metrics off was refused or not passed on: $(tr '\n' ' ' <"$tmp.err")"
  if "${SWARMCLI:?render-check needs SWARMCLI to render the refusals}" charts template my_s3.x "$chart" --set metrics.enabled=true >"$tmp" 2>"$tmp.err"; then
    [ "$(yq -r '.services."rustfs-metrics".networks."rustfs-net".aliases[]' "$tmp")" = "my-s3-x-rustfs-metrics" ] \
      && [ "$(yq -r "$svc.environment.RUSTFS_OBS_ENDPOINT" "$tmp")" = "http://my-s3-x-rustfs-metrics:4318" ] \
      || bad "release my_s3.x: the collector alias or RustFS's endpoint is not my-s3-x-rustfs-metrics"
  else
    bad "release my_s3.x with metrics on was refused: $(tr '\n' ' ' <"$tmp.err")"
  fi
  refused 'console.ingress.host is required' --set console.enabled=true --set console.exposure.mode=traefik
  refused 'console.ingress.host must differ from ingress.host' --set exposure.mode=traefik --set console.enabled=true \
    --set console.exposure.mode=traefik --set console.ingress.host=s3.example.com
  refused 'console.publish.port must differ from publish.port' --set exposure.mode=published --set console.enabled=true \
    --set console.exposure.mode=published --set console.publish.port=9000
  refused 'console.port must differ from s3.port' --set console.enabled=true --set console.port=9000
  # extraEnv keys render unquoted: a quoted key would pass every name pattern and still parse as
  # the credential, and a newline would add keys to the service itself.
  printf '%s\n' 'extraEnv:' "  '\"RUSTFS_SECRET_KEY\"': x" >"$tmp.values"
  refused 'is not an environment variable name' -f "$tmp.values"
  printf '%s\n' 'extraEnv:' '  "X: y\n    cap_add: [SYS_ADMIN]\n    Z": z' >"$tmp.values"
  refused 'is not an environment variable name' -f "$tmp.values"
  kc=https://kc.example.com/realms/r/.well-known/openid-configuration
  on=(--set console.enabled=true --set console.oidc.enabled=true)
  kco=("${on[@]}" --set console.oidc.configUrl=$kc --set console.oidc.browserUrl=https://c.example.com)
  refused 'console.oidc.enabled needs console.enabled' --set console.oidc.enabled=true --set console.oidc.configUrl=$kc
  refused 'console.oidc.configUrl must be' "${on[@]}"
  refused 'console.oidc.configUrl must be' "${on[@]}" --set console.oidc.configUrl=https://u:p@kc.example.com/realms/r
  # The derived allow-list must stay one origin: no ',' entry, no '\' that RustFS reads as '/'.
  for u in 'https://kc.example.com,http:\\10.0.0.5:8080/realms/r' 'https://kc.example.com,https://10.0.0.5/realms/r' \
           'https://kc.example.com\\10.0.0.5/realms/r' 'https://kc.example.com /realms/r'; do
    printf '%s\n' 'console:' '  enabled: true' '  oidc:' '    enabled: true' "    configUrl: '$u'" >"$tmp.values"
    refused 'console.oidc.configUrl must be' -f "$tmp.values"
  done
  refused 'console.oidc.configUrl must be' "${on[@]}" --set 'console.oidc.configUrl=https://kc.example.com%2C10.0.0.5/r'
  render "${kco[@]}" --set console.oidc.allowPrivateIdp=true \
    --set 'console.oidc.configUrl=https://kc.example.com/realms/my%20realm/.well-known/openid-configuration' \
    && [ "$(yq -r "$svc.environment.RUSTFS_OUTBOUND_ALLOW_ORIGINS" "$tmp")" = "https://kc.example.com" ] \
    || bad "a configUrl with a percent-encoded path was refused or allow-listed wrongly: $(tr '\n' ' ' <"$tmp.err")"
  # Plain http is opt-in: refused without console.oidc.allowInsecureHttp, and an https
  # provider never gets RustFS's switch unless asked (its discovery document may name http
  # endpoints).
  refused 'console.oidc.configUrl is http://' "${kco[@]}" --set console.oidc.configUrl=http://kc:8080/realms/r
  insecure="$svc.environment.RUSTFS_IDENTITY_OPENID_ALLOW_INSECURE_TRANSPORT"
  render "${kco[@]}" && [ "$(yq -r "$insecure" "$tmp")" = "null" ] \
    || bad "an https provider was refused, or RustFS is told to accept http without console.oidc.allowInsecureHttp: $(tr '\n' ' ' <"$tmp.err")"
  render "${kco[@]}" --set console.oidc.allowInsecureHttp=true && [ "$(yq -r "$insecure" "$tmp")" = "true" ] \
    || bad "console.oidc.allowInsecureHttp was refused or not passed on for an https provider: $(tr '\n' ' ' <"$tmp.err")"
  refused 'extraEnv: RUSTFS_IDENTITY_OPENID_ALLOW_INSECURE_TRANSPORT is set by the chart from console.oidc.allowInsecureHttp' \
    "${kco[@]}" --set extraEnv.RUSTFS_IDENTITY_OPENID_ALLOW_INSECURE_TRANSPORT=x
  refused 'console.oidc.browserUrl must be scheme://host[:port] only' "${kco[@]}" --set console.oidc.browserUrl=https://c.example.com/console
  refused 'console.oidc.browserUrl must be scheme://host[:port] only' "${kco[@]}" --set console.oidc.browserUrl=https://c.example.com//
  # A trailing / is accepted: RustFS strips it from the callback base.
  render "${kco[@]}" --set console.oidc.browserUrl=https://c.example.com/ \
    && [ "$(yq -r "$svc.environment.RUSTFS_BROWSER_REDIRECT_URL" "$tmp")" = "https://c.example.com/" ] \
    || bad "console.oidc.browserUrl with a trailing / was refused or not passed on: $(tr '\n' ' ' <"$tmp.err")"
  # selfHeal: false leaves the restart to the operator: no loop at all.
  render "${kco[@]}" --set console.oidc.selfHeal=false \
    && ! grep -F 'kill -TERM 1' <<<"$(yq -r "$svc.command[0]" "$tmp")" >/dev/null \
    || bad "console.oidc.selfHeal=false was refused, or the restart loop is still rendered: $(tr '\n' ' ' <"$tmp.err")"
  refused 'console.oidc.browserUrl must be scheme://host[:port] only' "${kco[@]}" \
    --set 'console.oidc.browserUrl=https://c.example.com\,evil.example'
  refused 'console.oidc.clientSecretSecret: "x;id" is not a Docker secret name' "${kco[@]}" \
    --set 'console.oidc.clientSecretSecret=x;id'
  refused 'console.oidc.browserUrl is required' "${on[@]}" --set console.oidc.configUrl=$kc
  refused '/console/oidc/clientSecretSecret' "${kco[@]}" --set console.oidc.clientSecretSecret=
  # The login button reads "Login with <displayName>"; empty, RustFS would show "default".
  refused '/console/oidc/displayName' "${kco[@]}" --set console.oidc.displayName=
  render "${kco[@]}" --set 'console.oidc.displayName=Keycloak SSO' \
    && [ "$(yq -r "$svc.environment.RUSTFS_IDENTITY_OPENID_DISPLAY_NAME" "$tmp")" = "Keycloak SSO" ] \
    || bad "console.oidc.displayName was refused or not passed on as RUSTFS_IDENTITY_OPENID_DISPLAY_NAME: $(tr '\n' ' ' <"$tmp.err")"
  for k in RUSTFS_IDENTITY_OPENID_CLIENT_SECRET MINIO_IDENTITY_OPENID_CLIENT_SECRET RUSTFS_IDENTITY_OPENID_CLIENT_SECRET_kc2; do
    refused "extraEnv: $k is a credential" --set "extraEnv.$k=x"
  done
  # OIDC settings in extraEnv are an allow-list: only the unsuffixed tuning keys, only with oidc on.
  # A redirect_uri would beat the chart's callback; a suffix adds a second provider; the label
  # is console.oidc.displayName.
  for k in RUSTFS_IDENTITY_OPENID_CONFIG_URL RUSTFS_IDENTITY_OPENID_CLIENT_ID RUSTFS_IDENTITY_OPENID_REDIRECT_URI \
           RUSTFS_IDENTITY_OPENID_REDIRECT_URI_DYNAMIC RUSTFS_IDENTITY_OPENID_ISSUER RUSTFS_IDENTITY_OPENID_OTHER_AUDIENCES \
           RUSTFS_IDENTITY_OPENID_ENABLE RUSTFS_IDENTITY_OPENID_DISPLAY_NAME RUSTFS_IDENTITY_OPENID_CONFIG_URL_x \
           RUSTFS_IDENTITY_OPENID_SCOPES_x; do
    refused "extraEnv: $k is not an OIDC setting extraEnv may tune" "${kco[@]}" --set "extraEnv.$k=x"
  done
  # RustFS maps only some MINIO_IDENTITY_OPENID_ names (ROLE_POLICY is not one): every one is refused.
  for k in MINIO_IDENTITY_OPENID_SCOPES MINIO_IDENTITY_OPENID_ROLE_POLICY MINIO_IDENTITY_OPENID_CONFIG_URL \
           MINIO_IDENTITY_OPENID_REDIRECT_URI; do
    refused "extraEnv: $k: use the RUSTFS_IDENTITY_OPENID_ spelling" "${kco[@]}" --set "extraEnv.$k=x"
  done
  # The scopes and the other claims are console.oidc.*, so extraEnv refuses them by that name.
  for t in SCOPES:scopes GROUPS_CLAIM:groupsClaim ROLES_CLAIM:rolesClaim EMAIL_CLAIM:emailClaim USERNAME_CLAIM:usernameClaim; do
    refused "extraEnv: RUSTFS_IDENTITY_OPENID_${t%%:*} is set by the chart from console.oidc.${t#*:}" \
      "${kco[@]}" --set "extraEnv.RUSTFS_IDENTITY_OPENID_${t%%:*}=x"
  done
  refused 'console.oidc.scopes must include openid' "${kco[@]}" --set console.oidc.scopes=profile
  refused 'console.oidc.scopes must include openid' "${kco[@]}" --set console.oidc.scopes=
  printf '%s\n' 'console:' '  oidc:' '    scopes: "profile, openid"' '    groupsClaim: rustfs_policies' '    rolesClaim: ""' >"$tmp.values"
  render "${kco[@]}" -f "$tmp.values" \
    && [ "$(yq -r "$svc.environment | [.RUSTFS_IDENTITY_OPENID_SCOPES, .RUSTFS_IDENTITY_OPENID_GROUPS_CLAIM, .RUSTFS_IDENTITY_OPENID_ROLES_CLAIM] | join(\"|\")" "$tmp")" = "profile, openid|rustfs_policies|" ] \
    || bad "console.oidc.scopes / groupsClaim / rolesClaim were refused or not passed on: $(tr '\n' ' ' <"$tmp.err")"
  tune="CLAIM_NAME CLAIM_PREFIX ROLE_POLICY HIDE_FROM_UI"
  sets=(); for t in $tune; do sets+=(--set "extraEnv.RUSTFS_IDENTITY_OPENID_$t=x"); done
  if render "${kco[@]}" "${sets[@]}"; then
    for k in $(printf 'RUSTFS_IDENTITY_OPENID_%s ' $tune); do
      [ "$(yq -r "$svc.environment.$k" "$tmp")" = "x" ] || bad "extraEnv.$k was not rendered"
    done
  else
    bad "the OIDC tuning keys in extraEnv were refused with oidc on: $(tr '\n' ' ' <"$tmp.err")"
  fi
  for k in RUSTFS_IDENTITY_OPENID_SCOPES MINIO_IDENTITY_OPENID_CONFIG_URL; do
    refused "extraEnv: $k configures OIDC" --set "extraEnv.$k=x"
  done
  refused 'extraEnv: RUSTFS_BROWSER_REDIRECT_URL is set by the chart' --set extraEnv.RUSTFS_BROWSER_REDIRECT_URL=x
  refused 'extraEnv: RUSTFS_BROWSER_REDIRECT_URL is set by the chart' "${kco[@]}" --set extraEnv.RUSTFS_BROWSER_REDIRECT_URL=x
  # A console that is not traefik-routed takes its callback base from browserUrl, and dynamic
  # redirects stay off, so RustFS never builds the callback from the request's Host header. An
  # explicit browserUrl wins over the derived one; an extraEnv allow-list replaces the chart's,
  # which widens only on console.oidc.allowPrivateIdp.
  envt() { yq -r "$svc.environment.$1" "$tmp"; }
  if render "${kco[@]}"; then
    [ "$(envt RUSTFS_BROWSER_REDIRECT_URL)" = "https://c.example.com" ] && [ "$(envt RUSTFS_IDENTITY_OPENID_REDIRECT_URI_DYNAMIC)" = "off" ] \
      && [ "$(envt RUSTFS_OUTBOUND_ALLOW_ORIGINS)" = "null" ] \
      && [ "$(yq -r '.services | keys | join(" ")' "$tmp")" = "rustfs" ] \
      || bad "oidc with an unrouted console: callback base '$(envt RUSTFS_BROWSER_REDIRECT_URL)', dynamic redirect '$(envt RUSTFS_IDENTITY_OPENID_REDIRECT_URI_DYNAMIC)', allow-list '$(envt RUSTFS_OUTBOUND_ALLOW_ORIGINS)' (allowPrivateIdp is off), services '$(yq -r '.services | keys | join(" ")' "$tmp")' (no login proxy without a route)"
  else
    bad "oidc with an unrouted console and a browserUrl was refused: $(tr '\n' ' ' <"$tmp.err")"
  fi
  render "${on[@]}" --set console.oidc.configUrl=$kc --set console.exposure.mode=traefik \
    --set console.ingress.host=c.example.com --set console.ingress.tls=false \
    && [ "$(envt RUSTFS_BROWSER_REDIRECT_URL)" = "http://c.example.com" ] \
    || bad "a traefik-routed console without TLS does not derive the callback base http://c.example.com (got '$(envt RUSTFS_BROWSER_REDIRECT_URL)')"
  render "${on[@]}" --set console.oidc.configUrl=$kc --set console.exposure.mode=traefik --set console.ingress.host=c.example.com \
    && [ "$(envt RUSTFS_BROWSER_REDIRECT_URL)" = "https://c.example.com" ] \
    && "$(dirname "$0")/render-check-login-proxy.sh" "$tmp" 1 https c.example.com \
    || bad "a traefik-routed console with TLS does not derive the callback base https://c.example.com (got '$(envt RUSTFS_BROWSER_REDIRECT_URL)'), or its login proxy is wrong"
  render "${kco[@]}" --set console.oidc.allowPrivateIdp=true \
    && [ "$(envt RUSTFS_OUTBOUND_ALLOW_ORIGINS)" = "https://kc.example.com" ] \
    || bad "console.oidc.allowPrivateIdp does not allow-list the origin of configUrl (got '$(envt RUSTFS_OUTBOUND_ALLOW_ORIGINS)')"
  render "${kco[@]}" --set console.exposure.mode=traefik --set console.ingress.host=c.example.com \
    --set console.oidc.browserUrl=https://sso.example.com --set console.oidc.allowPrivateIdp=true \
    --set extraEnv.RUSTFS_OUTBOUND_ALLOW_ORIGINS=https://kc-backchannel:8443 \
    && [ "$(envt RUSTFS_BROWSER_REDIRECT_URL)" = "https://sso.example.com" ] \
    && [ "$(envt RUSTFS_OUTBOUND_ALLOW_ORIGINS)" = "https://kc-backchannel:8443" ] \
    || bad "console.oidc.browserUrl or an extraEnv RUSTFS_OUTBOUND_ALLOW_ORIGINS does not win over the chart's own"
  # A disabled console is exposed nowhere, whatever console.exposure says (prometheus-stack's rule).
  for m in traefik published; do
    if render --set console.exposure.mode="$m"; then
      [ "$(yq -r "$svc.deploy.labels" "$tmp")" = "null" ] && [ "$(yq -r "$svc.ports" "$tmp")" = "null" ] \
        && [ "$(yq -r "$svc.networks | length" "$tmp")" = "1" ] \
        || bad "console.exposure.mode=$m with the console off still routes, publishes or joins the edge"
    else
      bad "console.exposure.mode=$m with the console off was refused: $(tr '\n' ' ' <"$tmp.err")"
    fi
  done
  # ...and an exposed S3 API leaves an enabled console where console.exposure (none) puts it.
  if render --set exposure.mode=traefik --set console.enabled=true --set console.ingress.host=c.example.com; then
    l="$(yq -r "$svc.deploy.labels[]" "$tmp")"
    grep -Fx 'traefik.http.routers.ci-http.service=ci' <<<"$l" >/dev/null \
      || bad "exposure.mode=traefik with an unexposed console: the S3 router is missing"
    if grep -F 'console' <<<"$l" >/dev/null; then bad "exposure.mode=traefik routes the console although console.exposure.mode is none"; fi
  else
    bad "exposure.mode=traefik with the console on was refused: $(tr '\n' ' ' <"$tmp.err")"
  fi
  if render --set exposure.mode=published --set console.enabled=true; then
    [ "$(yq -r "$svc.ports | length" "$tmp")" = "1" ] && [ "$(yq -r "$svc.ports[0].target" "$tmp")" = "9000" ] \
      || bad "exposure.mode=published publishes more than the S3 port although console.exposure.mode is none"
  else
    bad "exposure.mode=published with the console on was refused: $(tr '\n' ' ' <"$tmp.err")"
  fi
fi

exit "$fail"
