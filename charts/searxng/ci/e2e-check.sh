#!/usr/bin/env bash
#
# e2e smoke check for the searxng chart. scripts/e2e-test.sh runs this after the release
# converges:
#   $1 = release name (== Docker stack name)   $2 = chart directory   $3 = fixture case
# Exit 0 = healthy, non-zero = failure.
#
# Every case: the task answers /healthz, runs as uid 977, got its key only as a file, and Swarm
# rendered settings.yml from the chart's environment; a client on searxng-net gets a JSON search
# answer, the way Open WebUI asks. Then per case:
#   published  the port answers through the routing mesh;
#   edge       a request routes through a real Traefik edge;
#   limiter    the client on searxng-net is on the pass list and searches, while a request
#              through the published port, without browser headers, is refused; SearXNG
#              found its Valkey.
set -euo pipefail

release="$1"
dir="$2"
case="${3:-}"
svc="${release}_searxng"
KEY='sxng-e2e-secret-key-0123456789'   # == ci/e2e-setup.sh
CURL_IMAGE=curlimages/curl:8.23.0

diagnose() {
  docker service ps "$svc" --no-trunc 2>/dev/null | sed 's/^/    /' || true
  docker service logs --tail 40 "$svc" 2>&1 | sed 's/^/    /' || true
}
die() { echo "  FAIL: $*"; diagnose; exit 1; }

cid() { docker ps -q -f "label=com.docker.swarm.service.name=$svc" | sed -n 1p; }
c=""
for _ in $(seq 1 30); do
  c="$(cid)"
  [ -n "$c" ] && [ "$(docker exec "$c" wget -q -O - http://127.0.0.1:8080/healthz 2>/dev/null || true)" = OK ] && break
  c=""
  sleep 3
done
[ -n "$c" ] || die "$svc never answered /healthz"
echo "  $svc: answers /healthz"

# uid 977, and the key reached SearXNG from its secret without appearing in docker inspect.
# Granian retitles PID 1 and its workers (GRANIAN_PROCESS_NAME), which overwrites the memory
# /proc/<pid>/environ reads, so the key is looked for in every process of the task; a child
# Python process keeps the environment readable. SearXNG exits at start on its default key,
# so serving at all already proves the wrapper set one.
uid="$(docker exec "$c" awk '/^Uid:/ {print $2}' /proc/1/status)"
[ "$uid" = 977 ] || die "PID 1 runs as uid '$uid', not 977"
docker exec "$c" sh -c 'for p in /proc/[0-9]*; do tr "\0" "\n" < "$p/environ" 2>/dev/null; done' | grep -xF "SEARXNG_SECRET=$KEY" >/dev/null \
  || die "no SearXNG process carries SEARXNG_SECRET from its secret"
if { docker service inspect "$svc"; docker inspect "$c"; } | grep -F -- "$KEY" >/dev/null; then
  die "the secret key appears in docker inspect"
fi
echo "  $svc: runs as uid 977, and its key stays out of docker inspect"

# Swarm rendered settings.yml from the environment (template_driver: golang).
settings="$(docker exec "$c" cat /etc/searxng/settings.yml)"
grep -F '{{' <<<"$settings" >/dev/null && die "settings.yml was not rendered by Swarm: $settings"
grep -xE ' *- json' <<<"$settings" >/dev/null || die "settings.yml does not enable the json format: $settings"

# A client on searxng-net asks for JSON, as Open WebUI does. The engines may not all answer from
# CI, so the shape is asserted, not the results.
got="$(docker run --rm --network searxng-net "$CURL_IMAGE" -s --max-time 60 -w '\n%{http_code}' \
  "http://${svc}:8080/search?q=swarm&format=json" || true)"
code="$(tail -n 1 <<<"$got")"
body="$(sed '$d' <<<"$got")"
[ "$code" = 200 ] || die "a JSON search from searxng-net answered HTTP $code: $(head -c 300 <<<"$body")"
[ "$(jq -r '.query // empty' <<<"$body")" = swarm ] || die "the JSON search did not answer for the query: $(head -c 300 <<<"$body")"
echo "  search: a client on searxng-net gets JSON ($(jq -r '.results | length' <<<"$body") result(s))"

# Through the routing mesh, from the node's own network (a Docker-in-VM host does not expose it).
mesh() { docker run --rm --network host "$CURL_IMAGE" -s --max-time 60 "$@"; }

if [ "$case" = "published" ]; then
  [ "$(mesh http://127.0.0.1:8888/healthz || true)" = OK ] || die "the published port 8888 does not answer /healthz"
  # The control for `limiter`: without the limiter the same header-less request is answered.
  code="$(mesh -o /dev/null -w '%{http_code}' 'http://127.0.0.1:8888/search?q=swarm&format=json' || true)"
  [ "$code" = 200 ] || die "without the limiter a header-less search through 8888 answered HTTP $code"
  echo "  published: 8888 answers /healthz, and a header-less search there without the limiter"
fi

if [ "$case" = "edge" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  edge_assert_routed searxng.e2e.test /healthz 200 || exit 1
  edge_assert_unrouted no-such-host.invalid || exit 1
fi

if [ "$case" = "limiter" ]; then
  docker exec "$c" cat /etc/searxng/limiter.toml | grep -xF 'pass_ip = ["10.231.0.0/24"]' >/dev/null \
    || die "limiter.toml does not pass 10.231.0.0/24: $(docker exec "$c" cat /etc/searxng/limiter.toml)"
  # The search above came from searxng-net, on the pass list. Through the published port the
  # request comes from the ingress network, without a browser's headers: the limiter refuses it.
  code="$(mesh -o /dev/null -w '%{http_code}' 'http://127.0.0.1:8888/search?q=swarm&format=json' || true)"
  [ "$code" != 200 ] && [ -n "$code" ] && [ "$code" != 000 ] \
    || die "the limiter let a header-less request through the published port answer HTTP '$code'"
  if docker service logs "$svc" 2>&1 | grep -F 'The limiter requires Valkey' >/dev/null; then
    die "SearXNG did not find its Valkey"
  fi
  echo "  limiter: the pass-listed overlay searches, a header-less request from outside gets HTTP $code"
fi
