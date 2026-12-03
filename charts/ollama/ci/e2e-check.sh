#!/usr/bin/env bash
#
# Optional e2e smoke check for the ollama chart. scripts/e2e-test.sh runs this after the
# release converges:
#   $1 = release name (== Docker stack name)   $2 = chart directory   $3 = fixture case
# Exit 0 = healthy, non-zero = failure.
#
# It probes the running server rather than assuming an exposure mode: it locates the task
# container for service "<release>_ollama" (a local e2e swarm is single-node) and runs
# `ollama list` inside it — which talks to the local API and exits 0 once the server is
# serving (an empty model list is fine; we do NOT pull a model — too large/slow for CI).
# The node label / traefik-public / bind dir / key secret are provisioned by ci/e2e-setup.sh.
# The auth.enabled fixtures (auth, edge) then probe the gateway with and without the key.
set -euo pipefail

release="$1"
case="${3:-}"

ollama_cid() { docker ps -q -f "label=com.docker.swarm.service.name=${release}_ollama" | sed -n 1p; }

# Wait for the API to actually serve. Task "Running" != serving (the image may take a moment
# to start the server), and an unhealthy task may be replaced under us, so re-resolve the
# container each attempt. Retry for up to ~2.5 min.
ok=0
for _ in $(seq 1 30); do
  cid="$(ollama_cid)"
  if [ -n "$cid" ] && docker exec "$cid" ollama list >/dev/null 2>&1; then
    ok=1
    break
  fi
  sleep 5
done
if [ "$ok" -ne 1 ]; then
  echo "  FAIL: ${release}_ollama API never became ready"
  docker service ps "${release}_ollama" --no-trunc 2>/dev/null | sed 's/^/    /' || true
  exit 1
fi
cid="$(ollama_cid)"
echo "  ${release}_ollama: API serving (ollama list OK)"

# --- bind-mount fixture: confirm the model store is a mount at /root/.ollama (persistence
# actually took effect), not the container's ephemeral layer. --------------------------
if [ "$case" = "bind-mount" ]; then
  if docker exec "$cid" sh -c 'grep -q " /root/.ollama " /proc/mounts'; then
    echo "  bind-mount: /root/.ollama is persisted (mounted)"
  else
    echo "  FAIL: /root/.ollama is not mounted — persistence did not take effect"
    exit 1
  fi
fi

# --- auth / edge fixtures (auth.enabled): the gateway lets a request through only with the
# exact key. The wrong key is the real one with its trailing `*` replaced, so a wildcard
# comparison would let it in. ------------------------------------------------------------
KEY='e2e-ollama-key*'   # = ci/e2e-setup.sh

# expect <code> <tries> <probe> <Authorization value>: retry the probe until it prints <code>.
expect() {
  local want="$1" tries="$2" got=""
  shift 2
  for _ in $(seq 1 "$tries"); do
    got="$("$@")"
    [ "$got" = "$want" ] && return 0
    sleep 3
  done
  echo "  FAIL: $1 with Authorization '${2:-<none>}' -> HTTP ${got:-<none>}, want $want"
  return 1
}

# --- auth fixture: the published port belongs to the gateway. Probed from inside the gateway
# task (busybox wget) rather than through the routing mesh, which a Docker-in-VM host
# (colima, Docker Desktop) does not expose; the request still travels gateway -> ollama. ---
if [ "$case" = "auth" ]; then
  ports() { docker service inspect "${release}_$1" --format '{{range .Endpoint.Ports}}{{.PublishMode}}:{{.PublishedPort}}->{{.TargetPort}} {{end}}'; }
  [ "$(ports gateway)" = "ingress:11434->11434 " ] \
    || { echo "  FAIL: ${release}_gateway publishes '$(ports gateway)', want ingress:11434->11434"; exit 1; }
  [ -z "$(ports ollama)" ] || { echo "  FAIL: ${release}_ollama publishes '$(ports ollama)'; only the gateway may"; exit 1; }
  gw="$(docker ps -q -f "label=com.docker.swarm.service.name=${release}_gateway" | sed -n 1p)"
  [ -n "$gw" ] || { echo "  FAIL: no running ${release}_gateway container"; exit 1; }
  via_gateway() {
    { docker exec "$gw" wget -S -q -O /dev/null ${1:+--header "Authorization: $1"} \
        http://127.0.0.1:11434/api/version 2>&1 || true; } \
      | awk '{for (i = 1; i < NF; i++) if ($i ~ /^HTTP\//) c = $(i + 1)} END {print c}'
  }
  expect 401 1 via_gateway "" || exit 1
  expect 401 1 via_gateway "Bearer e2e-ollama-keyX" || exit 1
  expect 200 20 via_gateway "Bearer $KEY" || exit 1
  echo "  auth: the gateway publishes 11434 and answers 401 without the key, 200 with it"
fi

# --- edge fixture: prove a request routes THROUGH the stood-up traefik edge and the gateway
# to Ollama — refused without the key, served with it — that an unknown host 404s, and that
# nothing on traefik-public can reach ollama around the gateway. ------------------------
if [ "$case" = "edge" ]; then
  . "$2/../../scripts/e2e-edge/traefik-edge.sh"
  edge_assert_routed ollama.e2e.test /api/version 401 || exit 1
  via_edge() {
    docker run --rm --network "$EDGE_NETWORK" "$EDGE_CURL_IMAGE" -s -o /dev/null -w '%{http_code}' \
      --max-time 10 -H "Host: ollama.e2e.test" -H "Authorization: $1" \
      "http://${EDGE_TARGET}:80/api/version" 2>/dev/null || true
  }
  expect 401 1 via_edge "Bearer e2e-ollama-keyX" || exit 1
  expect 200 20 via_edge "Bearer $KEY" || exit 1
  edge_assert_unrouted no-such-host.invalid || exit 1
  bypass="$(docker run --rm --network "$EDGE_NETWORK" "$EDGE_CURL_IMAGE" -s -o /dev/null -w '%{http_code}' \
    --max-time 5 "http://${release}_ollama:11434/api/version" 2>/dev/null || true)"
  [ "$bypass" = "000" ] || { echo "  FAIL: ${release}_ollama answers on ${EDGE_NETWORK} (HTTP $bypass), around the gateway"; exit 1; }
  echo "  edge: ${release}_ollama is unreachable on ${EDGE_NETWORK}; only the gateway serves it"
  # auth.keylessNetwork: a stack on that overlay reaches ollama itself, with no key.
  via_keyless() {
    docker run --rm --network ollama-internal "$EDGE_CURL_IMAGE" -s -o /dev/null -w '%{http_code}' \
      --max-time 10 "http://${release}_ollama:11434/api/version" 2>/dev/null || true
  }
  expect 200 20 via_keyless "" || exit 1
  echo "  edge: ${release}_ollama answers without the key on ollama-internal"
fi

exit 0
