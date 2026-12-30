#!/usr/bin/env bash
#
# e2e smoke check for the rustfs chart in standalone mode; a distributed-* case goes to
# ci/e2e-check-distributed.sh. scripts/e2e-test.sh runs this after the release converges:
#   $1 = release name (== Docker stack name)   $2 = chart directory   $3 = fixture case
# Exit 0 = healthy, non-zero = failure.
#
# A converged task proves rustfs started — and RustFS starts, converges and answers just
# as happily with its public default credentials. So every fixture asserts what the chart
# is FOR, from a throwaway client on the overlay other stacks use (the `edge` fixture:
# through the traefik chart, path-style):
#
#   * an anonymous request is refused, and so are requests signed with the wrong secret
#     and with the public default rustfsadmin pair;
#   * a SigV4-signed PUT of an object reads back byte-for-byte, and an anonymous GET of
#     that same object is refused;
#   * every bucket the fixture lists was created by the chart's bootstrap;
#   * the console listener exists exactly when console.enabled;
#   * `console-edge`: the console is routed through the traefik chart (its UI, the browser
#     redirect to it, and the signed S3 API it also serves) while the S3 host is not;
#   * `oidc`: a 404 for the discovery document at start leaves the server without the
#     provider, nothing restarts while the 404 lasts, and console.oidc.selfHeal restarts it
#     exactly once, past its 3-minute hold, after the document appears. Then the provider
#     was discovered under the chart's default label, the login redirects to its
#     authorization endpoint with the chart's client id and callback (a spoofed Host cannot
#     move it), the client secret reached the server's environment but not `docker inspect`,
#     and a user signs in through the edge and Keycloak's form, and uses the credentials
#     the login returns and an access key created with them;
#   * the raised open-file limit reached the process, and its log reaches `docker service
#     logs` (both are chart settings a render cannot prove the daemon applied);
#   * `metrics`: the collector serves, on the monitoring overlay, every RustFS metric the
#     alert rules and the dashboard read, RustFS itself is not on that overlay, it dumps no
#     metrics into its log, and the alert rules pass promtool. Elsewhere there is no collector.
#
# `buckets` additionally forces a task restart and proves the object survives it and the
# bootstrap passes again over the buckets that now exist (RustFS answers 200 for a bucket
# you already own, as S3 does in us-east-1).
set -euo pipefail

release="$1"
dir="$2"
case="${3:-}"
# mode: distributed has checks of its own, for the same case names without the prefix.
case "$case" in distributed-*) exec "$(dirname "$0")/e2e-check-distributed.sh" "$release" "$dir" "${case#distributed-}" ;; esac

CURL_IMAGE="${RUSTFS_E2E_CURL_IMAGE:-curlimages/curl:latest}"
KEY="${RUSTFS_E2E_ACCESS_KEY:-e2e-access-key}"
SECRET="${RUSTFS_E2E_SECRET_KEY:-e2e/secret+key0123456789abcdef}"
SIG='aws:amz:us-east-1:s3'

svc="${release}_rustfs"
net=rustfs-net
# The alias the chart adds on rustfs-net, which Java clients need: their URI parser rejects
# the '_' in $svc. scripts/e2e-test.sh names releases [a-z0-9-] only, so it needs no mapping.
base="http://${release}-rustfs:9000"
route=()
buckets=""
console=""
case "$case" in
  buckets) buckets="runner-cache e2e.second-bucket" ;;
  traefik) buckets="runner-cache"; console=1 ;;
  ephemeral) buckets="scratch" ;;
  published|console-edge|oidc) console=1 ;;
  edge)
    buckets="runner-cache"
    . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
    # Through the edge with the router's Host — via --connect-to rather than a Host header,
    # so the SigV4 signature covers the name the proxy forwards, exactly as a real client's.
    net="$EDGE_NETWORK"
    base="http://s3.e2e.test"
    route=(--connect-to "s3.e2e.test:80:${EDGE_TARGET}:80")
    ;;
esac

# curl from a throwaway container on $net; prints the body (or -w output) to stdout.
c() {
  docker run --rm -i --network "$net" "$CURL_IMAGE" -sS --max-time 15 ${route[@]+"${route[@]}"} "$@"
}
code() { c -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
signed() { c --aws-sigv4 "$SIG" --user "$KEY:$SECRET" "$@"; }
signed_code() { code --aws-sigv4 "$SIG" --user "$KEY:$SECRET" "$@"; }

diagnose() {
  echo "  --- diagnostics ---"
  docker service ps "$svc" --no-trunc 2>/dev/null | sed -n '1,6p' | sed 's/^/    /' || true
  docker service logs --tail 40 "$svc" 2>&1 | sed 's/^/    /' || true
  if [ "$case" = "oidc" ]; then
    docker service ps "${svc}-login-proxy" --no-trunc 2>/dev/null | sed -n '1,4p' | sed 's/^/    /' || true
    docker service logs --tail 40 "${svc}-login-proxy" 2>&1 | sed 's/^/    /' || true
  fi
}
die() { echo "  FAIL: $*"; diagnose; exit 1; }

# ── the store answers at all (the edge may still be discovering it) ────────────────────
got=""
for _ in $(seq 1 30); do
  got="$(code "$base/")"
  [ "$got" = "403" ] && break
  sleep 3
done
[ "$got" = "403" ] || die "anonymous GET $base/ returned '$got', expected 403 (auth must be enforced)"
echo "  ok: anonymous ListBuckets refused (403)"

got="$(code -X PUT "$base/anonymous-bucket")"
[ "$got" = "403" ] || die "anonymous CreateBucket returned '$got', expected 403"
got="$(code --aws-sigv4 "$SIG" --user "$KEY:wrong-secret" "$base/")"
[ "$got" = "403" ] || die "a request signed with the wrong secret returned '$got', expected 403"
got="$(code --aws-sigv4 "$SIG" --user "rustfsadmin:rustfsadmin" "$base/")"
[ "$got" = "403" ] || die "the public default rustfsadmin pair returned '$got', expected 403"
echo "  ok: anonymous CreateBucket, a wrong-secret signature and the default rustfsadmin pair refused (403)"

# ── the listed buckets exist (the bootstrap runs in the background, so allow it time) ─
for b in $buckets; do
  listing=""
  for _ in $(seq 1 30); do
    listing="$(signed "$base/" 2>/dev/null || true)"
    grep -F "<Name>$b</Name>" <<<"$listing" >/dev/null && break
    sleep 2
  done
  grep -F "<Name>$b</Name>" <<<"$listing" >/dev/null || die "bucket $b was never created (ListBuckets: ${listing:-<empty>})"
  echo "  ok: bucket $b created by the chart"
done

# ── authenticated round trip ──────────────────────────────────────────────────────────
bucket="${buckets%% *}"
if [ -z "$bucket" ]; then
  bucket=e2e-check
  got="$(signed_code -X PUT "$base/$bucket")"
  [ "$got" = "200" ] || [ "$got" = "409" ] || die "signed CreateBucket returned '$got'"
fi
payload="rustfs e2e $release $case $$ $(date +%s)"
got="$(printf '%s' "$payload" | signed_code -X PUT --data-binary @- "$base/$bucket/dir/object.txt")"
[ "$got" = "200" ] || die "signed PUT returned '$got', expected 200"
back="$(signed "$base/$bucket/dir/object.txt")" || die "signed GET failed"
[ "$back" = "$payload" ] || die "the object read back as '$back', expected '$payload'"
got="$(code "$base/$bucket/dir/object.txt")"
[ "$got" = "403" ] || die "anonymous GET of the object returned '$got', expected 403"
echo "  ok: signed PUT/GET round trip (path-style $base/$bucket/…), anonymous GET refused"

# ── what the chart sets on the process ────────────────────────────────────────────────
cid="$(docker ps -q -f "label=com.docker.swarm.service.name=$svc" | sed -n 1p)"
[ -n "$cid" ] || die "no running container of $svc on this node (the e2e swarm is single-node)"
nofile="$(docker exec "$cid" sh -c 'ulimit -n')"
[ "$nofile" = "65536" ] || die "the open-file limit inside the task is $nofile, expected the chart's 65536"
logs="$(docker service logs --raw "$svc" 2>&1 || true)"
grep -F '"level":' <<<"$logs" >/dev/null || die "no server log line in docker service logs; RustFS is still logging to a file"
echo "  ok: nofile 65536 inside the task, server log on docker service logs"

# ── metrics: scraped where Prometheus would scrape it ─────────────────────────────────
# From the monitoring overlay, on the port the discovery label names. RustFS pushes every
# 30 seconds and reads its drive every 60, and the per-bucket series wait for its first
# data-usage scan, which took up to a few minutes in trial runs. The round trip above has
# run, so its PUTs must be counted too. Every name the rules and the dashboard read is
# checked, so a renamed metric fails here rather than in a panel.
metrics_ok=""
msvc="${release}_rustfs-metrics"
if [ "$case" != "metrics" ]; then
  if docker service inspect "$msvc" >/dev/null 2>&1; then die "case $case created $msvc although metrics are off"; fi
else
  mport="$(docker service inspect "$msvc" --format '{{index .Spec.Labels "prometheus.io/port"}}')"
  [ "$mport" = "8889" ] || die "$msvc carries prometheus.io/port='$mport', expected 8889"
  mon="$dir/monitoring"
  # The standalone group of the rules only: the distributed group reads erasure-set series.
  group="$(awk '/^  - name: /{ g = $3 } g == "rustfs"' "$mon/rustfs-rules.yml" | grep -v -E '^[[:space:]]*(#|summary:|description:)' || true)"
  grep -E 'rustfs_[a-z0-9_]+' <<<"$group" >/dev/null || die "monitoring/rustfs-rules.yml has no group 'rustfs' with metrics in it; the extraction is broken"
  want="$( { printf '%s\n' "$group"; grep -F '"expr"' "$mon/rustfs-dashboard.json"; } \
    | grep -oE 'rustfs_[a-z0-9_]+' | sed -E 's/_(bucket|sum|count)$//' | sort -u)"
  [ "$(wc -l <<<"$want")" -ge 15 ] || die "found only $(wc -l <<<"$want") metric names in monitoring/; the extraction is broken"
  m=""; missing="$want"
  for _ in $(seq 1 60); do
    m="$(docker run --rm --network monitoring "$CURL_IMAGE" -sSf --max-time 10 "http://${msvc}:${mport}/metrics" 2>&1 || true)"
    # Nothing to grep before RustFS's first push, about 30s after it starts; ask again then.
    have="$(grep -oE '^rustfs_[a-z0-9_]+' <<<"$m" | sed -E 's/_(bucket|sum|count)$//' | sort -u || true)"
    missing="$(comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$have"))"
    [ -z "$missing" ] && break
    sleep 5
  done
  [ -z "$missing" ] || die "the collector on monitoring:${mport} does not serve $(tr '\n' ' ' <<<"$missing")(got: $(sed -n 1,3p <<<"$m"))"
  # A PUT, which only the round trip sends: the healthcheck's GETs of /health/ready are
  # counted too, so a 2xx or GET count would pass on them alone.
  grep -E '^rustfs_http_server_requests_total\{.*method="PUT".*\} [1-9]' <<<"$m" >/dev/null \
    || die "the collector does not count the round trip's PUTs"
  echo "  ok: the collector on monitoring:${mport} serves all $(wc -l <<<"$want" | tr -d ' ') RustFS metrics the rules and the dashboard read, and counts the round trip's PUTs"
  # By service name, which resolves on every network the service joins (the alias is rustfs-net's).
  got="$(docker run --rm --network monitoring "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${svc}:9000/" 2>/dev/null || true)"
  [ "$got" = "000" ] || die "the S3 port answers HTTP $got from the monitoring overlay; RustFS must not join it"
  # Read again: by now the collector has received several exports, so a stdout exporter would have printed.
  logs="$(docker service logs --raw "$svc" 2>&1 || true)"
  if grep -F 'rustfs_system_process_uptime_seconds' <<<"$logs" >/dev/null; then
    die "RustFS dumps its metrics into docker service logs: it is exporting to stdout as well as to the collector"
  fi
  echo "  ok: RustFS is not on monitoring, and dumps no metrics into its log"
  metrics_ok=", metrics scraped on monitoring"

  # The alert rules the chart ships for operators to load (monitoring/), checked here
  # because nothing deploys them: their logic, under the promtool of a pinned Prometheus.
  # The image follows prometheus-stack's appVersion, which Renovate keeps current.
  chart="$(cd "$dir" && pwd)"
  prom_tag="$(sed -n 's/^appVersion: *"\(.*\)"$/\1/p' "$chart/../prometheus-stack/Chart.yaml")"
  promtool_image="${RUSTFS_E2E_PROMTOOL_IMAGE:-prom/prometheus:${prom_tag:?no appVersion in charts/prometheus-stack/Chart.yaml}}"
  out="$(docker run --rm --entrypoint promtool -v "$chart:/chart:ro" "$promtool_image" \
    test rules /chart/ci/rustfs-rules-test.yml 2>&1)" \
    || die "promtool test rules fails on monitoring/rustfs-rules.yml: $out"
  echo "  ok: the alert rules pass promtool"
  metrics_ok="$metrics_ok, alert rules pass promtool"
fi

# ── the console listener: there exactly when console.enabled ──────────────────────────
if [ "$case" != "edge" ]; then
  got="$(docker run --rm --network rustfs-net "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' \
    --max-time 5 "http://${svc}:9001/rustfs/console/" 2>/dev/null || true)"
  if [ -n "$console" ]; then
    [ "$got" = "200" ] || die "console.enabled but the console UI on :9001 returned '$got', expected 200"
    got="$(docker run --rm --network rustfs-net "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' \
      --max-time 5 "http://${svc}:9001/" 2>/dev/null || true)"
    [ "$got" = "403" ] || [ "$got" = "302" ] || die "anonymous GET / on the console listener returned '$got'"
    echo "  ok: console UI served on :9001"
  else
    [ "$got" = "000" ] || die "console.enabled is off but :9001 answered HTTP $got"
    echo "  ok: no console listener on :9001"
  fi
fi

# ── console-edge: the console through the edge, the S3 API not ───────────────────────
if [ "$case" = "console-edge" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  chost=rustfs-console.e2e.test
  edge_assert_routed "$chost" /rustfs/console/ 200 || die "the console UI is not routed on $chost"
  got="$(docker run --rm --network "$EDGE_NETWORK" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code} %{redirect_url}' \
    --max-time 10 -A 'Mozilla/5.0' --connect-to "$chost:80:${EDGE_TARGET}:80" "http://$chost/" 2>/dev/null || true)"
  [ "$got" = "302 http://$chost/rustfs/console/" ] || die "a browser opening http://$chost/ got '$got', expected a 302 to /rustfs/console/"
  echo "  ok: a browser opening http://$chost/ is redirected to /rustfs/console/"
  # The console host is the whole server: a signed ListBuckets through it succeeds.
  got="$(docker run --rm --network "$EDGE_NETWORK" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' --max-time 15 \
    --connect-to "$chost:80:${EDGE_TARGET}:80" --aws-sigv4 "$SIG" --user "$KEY:$SECRET" "http://$chost/" 2>/dev/null || true)"
  [ "$got" = "200" ] || die "a signed ListBuckets through $chost returned '$got', expected 200"
  echo "  ok: the console host also answers the signed S3 API"
  edge_assert_unrouted s3.example.com || die "ingress.host is routed although exposure.mode is none"
fi

# ── oidc: a 404 at start, then console.oidc.selfHeal ─────────────────────────────────
# ci/e2e-setup.sh starts Keycloak without the release's realm, so with a 404 for its discovery
# document, which RustFS never retries. The server must run without the provider, stay up
# while the 404 lasts (RustFS's validation of the provider fails), and restart exactly once
# after the document appears, no sooner than the loop's 3-minute hold. Timestamps are the daemon's clock throughout.
task_epoch() { docker inspect --format '{{json .Status.Timestamp}}' "$1" | jq -r 'sub("\\.[0-9]+";"") | fromdateiso8601'; }
if [ "$case" = "oidc" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  . "$dir/ci/e2e-sso.sh"
  chost=rustfs-console.e2e.test
  api="http://${svc}:9001/rustfs/admin/v3/oidc"
  got="$(c "$api/authorize/default" 2>/dev/null || true)"
  grep -F 'provider not discovered: default' <<<"$got" >/dev/null \
    || die "with a 404 for the discovery document at start, the login answered '${got:-<empty>}', not 'provider not discovered: default'"
  echo "  ok: a 404 at start left the server without the provider"
  # 3.5 minutes: past the hold, so a restart the failed validation does not stop would show.
  sleep 210
  tasks="$(docker service ps -q "$svc" | wc -l | tr -d ' ')"
  [ "$tasks" = 1 ] || die "the server was restarted ($tasks tasks) while its provider still answered 404"
  echo "  ok: no restart in 3.5 minutes while the provider answered 404"
  # Compared against the secret the task mounts, not a known value: setup keeps a secret left
  # over from an earlier run, and Keycloak's client has to hold the same one.
  oidc_secret="$(docker exec "$cid" cat /run/secrets/rustfs-oidc-client-secret 2>/dev/null || true)"
  [ -n "$oidc_secret" ] || die "the task mounts no (or an empty) /run/secrets/rustfs-oidc-client-secret"
  served="$(docker exec "$cid" date +%s)"
  sso_realm_up "$oidc_secret" "http://$chost/rustfs/admin/v3/oidc/callback/default" || die "the realm RustFS waits for could not be created"
  for _ in $(seq 1 120); do
    tasks="$(docker service ps -q "$svc" | wc -l | tr -d ' ')"
    got="$(code "$api/authorize/default")"
    [ "$tasks" = 2 ] && [ "$got" = 302 ] && break
    sleep 5
  done
  [ "$tasks" = 2 ] && [ "$got" = 302 ] \
    || die "after the provider came up the service has $tasks tasks and the login answers '$got'; expected one restart and a 302"
  stopped="$(task_epoch "$(docker service ps -q --filter desired-state=shutdown "$svc" | sed -n 1p)")"
  [ $((stopped - served)) -ge 180 ] || die "the server stopped $((stopped - served))s after its provider came up, inside the 3-minute hold"
  echo "  ok: the server restarted once, $((stopped - served))s after its provider came up, and discovered it"
  cid="$(docker ps -q -f "label=com.docker.swarm.service.name=$svc" | sed -n 1p)"
  got="$(c "$api/providers" 2>/dev/null || true)"
  grep -F '"provider_id":"default"' <<<"$got" >/dev/null \
    || die "the provider was not loaded (providers: ${got:-<empty>}); was it reachable at start?"
  grep -F '"display_name":"SSO"' <<<"$got" >/dev/null \
    || die "the provider's label is not the chart's default console.oidc.displayName, SSO (providers: $got)"
  echo "  ok: the provider was discovered at start, labelled SSO"
  auth="$SSO_ISSUER/protocol/openid-connect/auth?"
  cb='redirect_uri=http%3A%2F%2Frustfs-console.e2e.test%2Frustfs%2Fadmin%2Fv3%2Foidc%2Fcallback%2Fdefault'
  for host in "${svc}:9001" evil.example; do
    loc="$(c -o /dev/null -w '%{redirect_url}' -H "Host: $host" -H 'X-Forwarded-Proto: http' "$api/authorize/default" 2>/dev/null || true)"
    case "$loc" in "$auth"*) ;; *) die "the login (Host: $host) redirected to '${loc:-<nothing>}', not to Keycloak's authorization endpoint" ;; esac
    grep -E '[?&]client_id=rustfs-e2e(&|$)' <<<"$loc" >/dev/null || die "the login does not carry client_id=rustfs-e2e: $loc"
    grep -E "[?&]$cb(&|\$)" <<<"$loc" >/dev/null || die "the login (Host: $host) does not carry the callback on console.ingress.host: $loc"
  done
  echo "  ok: the login redirects to Keycloak with client_id rustfs-e2e and the http://rustfs-console.e2e.test callback, whatever the Host header says"
  docker exec "$cid" sh -c 'tr "\0" "\n" < /proc/1/environ | grep -Fx "RUSTFS_IDENTITY_OPENID_CLIENT_SECRET=$(cat /run/secrets/rustfs-oidc-client-secret)" >/dev/null' \
    || die "the OIDC client secret did not reach the server's environment"
  if { docker service inspect "$svc"; docker inspect "$cid"; } | grep -F -- "$oidc_secret" >/dev/null; then
    die "the OIDC client secret is visible in docker inspect"
  fi
  echo "  ok: the client secret is in the server's environment and not in docker inspect of the service or task"
  tasks="$(docker service ps -q "$svc" | wc -l | tr -d ' ')"
  [ "$tasks" = 2 ] || die "the server restarted again ($tasks tasks) although it has the provider"
  # The whole login, on the console's host through the edge, and through the login proxy.
  edge_assert_routed "$chost" /rustfs/admin/v3/oidc/providers 200 || die "the sign-on endpoints are not routed on $chost"
  sso_sign_in "$chost" "$EDGE_TARGET" "$EDGE_NETWORK" 1 || die "a user cannot sign in through the provider"
  sso_proxy_log "${release}_rustfs-login-proxy" || die "the login proxy's log is not what it should be"
fi

# ── restart: data persists, bootstrap is idempotent ───────────────────────────────────
if [ "$case" = "buckets" ]; then
  before="$(docker service ps -q --filter desired-state=running "$svc" | sed -n 1p)"
  docker service update --force --detach "$svc" >/dev/null
  back=""
  for _ in $(seq 1 60); do
    now="$(docker service ps -q --filter desired-state=running "$svc" | sed -n 1p)"
    if [ -n "$now" ] && [ "$now" != "$before" ]; then
      back="$(signed "$base/$bucket/dir/object.txt" 2>/dev/null || true)"
      [ "$back" = "$payload" ] && break
    fi
    sleep 3
  done
  [ "$back" = "$payload" ] || die "after a forced restart the object read back as '${back:-<nothing>}'"
  # Both tasks' logs are in `docker service logs`: every bucket must be reported ready
  # twice, once by each, and the second time it already existed.
  logs=""
  for _ in $(seq 1 20); do
    logs="$(docker service logs --raw "$svc" 2>&1 || true)"
    done_all=1
    for b in $buckets; do
      [ "$(grep -cE "^bucket $b: ready \(HTTP (200|409)\)$" <<<"$logs" || true)" -ge 2 ] || done_all=""
    done
    [ -n "$done_all" ] && break
    sleep 3
  done
  [ -n "$done_all" ] || die "after the restart the bootstrap did not report every bucket ready again: $(grep '^bucket ' <<<"$logs" | tr '\n' ';')"
  echo "  ok: forced restart kept the object; the bootstrap passed again over the existing buckets"
fi

# ── published: the ports are on the routing mesh ──────────────────────────────────────
if [ "$case" = "published" ]; then
  pub="$(docker service inspect "$svc" --format '{{range .Endpoint.Ports}}{{.TargetPort}}:{{.PublishedPort}} {{end}}')"
  grep -F '9000:19000' <<<"$pub" >/dev/null || die "the S3 port is not published as 19000 (got: $pub)"
  grep -F '9001:19001' <<<"$pub" >/dev/null || die "the console port is not published as 19001 (got: $pub)"
  echo "  ok: S3 and console published on the routing mesh as 19000 / 19001"
fi

echo "  rustfs [$case]: all checks passed${metrics_ok}"
