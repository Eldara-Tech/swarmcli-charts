#!/usr/bin/env bash
#
# Optional e2e smoke check for the openclaw chart. scripts/e2e-test.sh runs this after
# the release converges:
#   $1 = release name (== Docker stack name)   $2 = chart directory   $3 = fixture case
# Exit 0 = healthy, non-zero = failure.
#
# It is run once per fixture, so it probes the running gateway container rather than
# assuming a particular exposure mode: it locates the task container for service
# "<release>_gateway" (a local e2e swarm is single-node) and asks node's global fetch to
# hit /healthz from inside the container — the same call the chart's healthcheck uses, so
# it needs neither curl (absent from the image) nor the operator's gateway token.
#
# For the `extra-config` fixture it checks that an extraConfig entry OpenClaw rejects is
# logged without keeping the gateway from starting.
#
# For the `oidc` fixture it signs in through oauth2-proxy against a provider mock and checks
# who gets in, what reaches the gateway, and which identity OpenClaw recorded.
#
# For the `upgrade` fixture it upgrades the release from the fixture's older image to the
# chart's appVersion on the same data volume, and proves the gateway serves again.
#
# For the `backend` fixture it additionally proves the model-backend wiring the chart
# README describes, in two stages: (a) the chart's backend.network actually lets the gateway
# reach the co-located backend, and (b) once OpenClaw is pointed at it the CORRECT way
# (config — models.providers.<id>.baseUrl — NOT env), OpenClaw really dials it. This is the
# regression guard for issue #60 (env vars like OLLAMA_HOST do NOT wire the backend). It also
# checks that the README's `ollama-local` key resolves, so the model is listed as available.
# The `backend-secret` fixture runs the same stages with a key read from a Swarm secret through
# secretEnv, and checks it reached the backend as the bearer token (#453).
#
# The mock Ollama backend, the gateway-token secret and the node label are provisioned by
# ci/e2e-setup.sh (and removed by ci/e2e-teardown.sh).
set -euo pipefail

release="$1"
case="${3:-}"

gateway_cid() { docker ps -q -f "label=com.docker.swarm.service.name=${release}_gateway" | sed -n 1p; }

# Wait for the gateway HTTP to actually serve. Task "Running" != serving (the image's
# healthcheck has a 120s start period), and an unhealthy task may be replaced under it, so
# re-resolve the container each attempt. Retry for up to ~2.5 min.
wait_healthz() {
  local ok=0
  for _ in $(seq 1 30); do
    cid="$(gateway_cid)"
    if [ -n "$cid" ] && docker exec "$cid" node -e \
        "fetch('http://127.0.0.1:18789/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" \
        2>/dev/null; then
      ok=1
      break
    fi
    sleep 5
  done
  if [ "$ok" -ne 1 ]; then
    echo "  FAIL: ${release}_gateway /healthz never became ready"
    docker service ps "${release}_gateway" --no-trunc 2>/dev/null | sed 's/^/    /' || true
    exit 1
  fi
  cid="$(gateway_cid)"
  echo "  ${release}_gateway: /healthz OK"
}
wait_healthz

# The CLI goes through the running gateway, which requires its token; `docker exec` does not
# inherit the launch wrapper's OPENCLAW_GATEWAY_TOKEN, so load it from the secret as the
# README tells operators to.
oc() {
  docker exec "$cid" sh -c \
    'export OPENCLAW_GATEWAY_TOKEN="$(cat /run/secrets/openclaw_gateway_token)"; exec openclaw "$@"' \
    openclaw "$@"
}

# --- upgrade fixture: the release runs the fixture's older image (ci/upgrade-values.yaml),
# whose config writes left meta.lastTouchedAt in openclaw.json. Upgrade it in place to the
# chart's appVersion, which retired that key, and prove the gateway serves again because the
# launch wrapper repaired the config with Doctor and retried. Runs `swarmcli charts upgrade`
# itself, so it needs $SWARMCLI, as scripts/e2e-test.sh exports it. --------------------
if [ "$case" = "upgrade" ]; then
  SWARMCLI="${SWARMCLI:-swarmcli}"
  chart="$(cd "$2" && pwd)"
  svc="${release}_gateway"
  app="$(sed -n 's/^appVersion: *"\(.*\)"$/\1/p' "$chart/Chart.yaml")"
  from="$(sed -n 's/^  tag: *"\(.*\)"$/\1/p' "$chart/ci/upgrade-values.yaml")"
  image() { docker service inspect -f '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$svc"; }
  legacy_key() {
    docker exec "$cid" node -e \
      "process.exit('lastTouchedAt' in (require('/home/node/.openclaw/openclaw.json').meta || {}) ? 0 : 1)"
  }
  case "$(image)" in *:"$from"|*:"$from"@*) ;; *)
    echo "  FAIL: the release does not run the fixture's image.tag $from: $(image)"; exit 1 ;; esac
  legacy_key || {
    echo "  FAIL: $from did not write meta.lastTouchedAt, so this fixture no longer reproduces the upgrade"
    exit 1
  }
  extra="$(mktemp)"
  trap 'rm -f "$extra"' EXIT
  printf 'image:\n  tag: ""\n' >"$extra"
  if ! out="$("$SWARMCLI" charts upgrade "$release" "$chart" -f "$chart/ci/upgrade-values.yaml" \
      -f "$extra" --wait --timeout 10m 2>&1)"; then
    echo "  FAIL: the upgrade to $app did not roll out"
    printf '%s\n' "$out" | sed 's/^/    /'
    docker service ps "$svc" --no-trunc 2>/dev/null | sed 's/^/    /' || true
    docker service logs --tail 20 "$svc" 2>&1 | sed 's/^/    /' || true
    exit 1
  fi
  case "$(image)" in *:"$app"|*:"$app"@*) ;; *)
    echo "  FAIL: the service does not run $app after the upgrade: $(image)"; exit 1 ;; esac
  wait_healthz
  if legacy_key; then
    echo "  FAIL: meta.lastTouchedAt is still in openclaw.json after the upgrade"
    exit 1
  fi
  logs="$(docker service logs "$svc" 2>&1 || true)"
  grep -qF 'running openclaw doctor --fix --non-interactive' <<<"$logs" || {
    echo "  FAIL: the gateway serves, but the wrapper's Doctor retry never ran, so this proves nothing"
    exit 1
  }
  echo "  upgrade: $from -> $app serves on the old volume; the wrapper repaired the legacy key with Doctor"
  exit 0
fi

# --- extra-config fixture: an extraConfig entry OpenClaw rejects is logged by the launch
# wrapper, and the gateway serves anyway (the /healthz wait above proved the latter). ------
if [ "$case" = "extra-config" ]; then
  logs="$(docker service logs "${release}_gateway" 2>&1 || true)"
  grep -qF 'extraConfig failed, starting without it' <<<"$logs" || {
    echo "  FAIL: the rejected extraConfig entry left no 'extraConfig failed' line in the log"
    exit 1
  }
  echo "  extra-config: the rejected entry was logged, and the gateway serves without it"
  exit 0
fi

# --- oidc fixture: sign in through oauth2-proxy against the provider mock (ci/oidc-client.js
# plays the browser from traefik-public), then ask OpenClaw which identities it has seen: the
# member who signed in, and not the address alice forged in X-Forwarded-Email. -------------
if [ "$case" = "oidc" ]; then
  if ! out="$(docker run --rm --network traefik-public \
      -e PROXY="${release}_oauth2-proxy:4180" -e GATEWAY="${release}_gateway:18789" \
      -e HOST=openclaw.example.com node:22-alpine node -e "$(cat "$2/ci/oidc-client.js")" 2>&1)"; then
    echo "  FAIL: the OIDC sign-in checks failed"
    printf '%s\n' "$out" | sed 's/^/    /'
    docker service logs --tail 30 "${release}_oauth2-proxy" 2>&1 | sed 's/^/    /' || true
    exit 1
  fi
  printf '%s\n' "$out" | sed 's/^/  /'
  # The maintenance password works from loopback only; docker exec does not inherit the
  # launch wrapper's export, so load it from the secret.
  users="$(docker exec "$cid" sh -c \
    'export OPENCLAW_GATEWAY_PASSWORD="$(cat /run/secrets/openclaw_gateway_password)"; openclaw users list --json' 2>&1)" || {
    echo "  FAIL: openclaw users list failed with the maintenance password"
    printf '%s\n' "$users" | sed 's/^/    /'
    exit 1
  }
  grep -qF 'alice@example.com' <<<"$users" || {
    echo "  FAIL: OpenClaw has no profile for alice@example.com after her sign-in"
    printf '%s\n' "$users" | sed 's/^/    /'
    exit 1
  }
  if grep -qF 'admin@example.com' <<<"$users"; then
    echo "  FAIL: a forged X-Forwarded-Email reached OpenClaw as admin@example.com"
    exit 1
  fi
  echo "  oidc: OpenClaw knows alice@example.com, and the forged admin@example.com never reached it"
  # Without the password, a loopback CLI call has no verified user, and OpenClaw refuses it.
  if out="$(docker exec "$cid" openclaw users list --json 2>&1)"; then
    echo "  FAIL: openclaw users list succeeded from loopback without the maintenance password"
    printf '%s\n' "$out" | sed 's/^/    /'
    exit 1
  fi
  echo "  oidc: without the password the CLI is refused:"
  grep -m1 -iE 'refus|denied|unauthori|verified user|failed' <<<"$out" | cut -c1-200 | sed 's/^/    /' || true
  # The password reaches OpenClaw only through the env; a stored gateway.auth.password is
  # dropped under trusted-proxy auth, so the chart must not set it.
  logs="$(docker service logs "${release}_gateway" 2>&1 || true)"
  if grep -qF 'Removed inactive gateway.auth.password' <<<"$logs"; then
    echo "  FAIL: the chart still sets gateway.auth.password, which OpenClaw drops under trusted-proxy auth"
    exit 1
  fi
  exit 0
fi

# --- edge fixture: prove a request routes THROUGH the stood-up traefik edge to the gateway
# (issue #63). The in-container /healthz above proved the app serves; now assert it is
# reachable via the edge with a matching Host header, and that an unknown host 404s. -----
if [ "$case" = "edge" ]; then
  . "$2/../../scripts/e2e-edge/traefik-edge.sh"
  edge_assert_routed openclaw.e2e.test /healthz 200 || exit 1
  edge_assert_unrouted no-such-host.invalid || exit 1
  exit 0
fi

# --- sandbox fixture: a chat's commands run in a container of their own, never in the
# gateway. A fixture file cannot know the runner's Docker socket group, so upgrade the release
# with it first. Then the launch wrapper must build the sandbox image, a chat turn's exec (the
# mock model's tool call) must run in a sandbox container without the socket, and OpenClaw's
# CLI must list that container. The turn uses the main session, which mode "non-main" would run
# in the gateway. Last, a chat on the README's sandbox network must reach the internet but not a
# LAN host, the node itself or another sandbox (ci/e2e-setup.sh made the network and targets). Runs `swarmcli charts upgrade` itself, so it needs
# $SWARMCLI, as scripts/e2e-test.sh exports it. -----------------------------------------
if [ "$case" = "sandbox" ]; then
  SWARMCLI="${SWARMCLI:-swarmcli}"
  chart="$(cd "$2" && pwd)"
  svc="${release}_gateway"
  image="$(docker service inspect -f '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$svc")"
  gid="$(docker run --rm --entrypoint stat -v /var/run/docker.sock:/docker.sock "$image" -c %g /docker.sock)"
  extra="$(mktemp)"
  trap 'rm -f "$extra"' EXIT
  printf 'sandbox:\n  dockerGid: %s\n' "$gid" >"$extra"
  if ! out="$("$SWARMCLI" charts upgrade "$release" "$chart" -f "$chart/ci/sandbox-values.yaml" \
      -f "$extra" --wait --timeout 10m 2>&1)"; then
    echo "  FAIL: the upgrade to the runner's Docker group $gid did not roll out"
    printf '%s\n' "$out" | sed 's/^/    /'
    exit 1
  fi
  wait_healthz
  echo "  sandbox: the gateway runs as $(docker inspect -f '{{.Config.User}}' "$cid")"

  built=0
  for _ in $(seq 1 60); do
    docker image inspect openclaw-sandbox:trixie-slim >/dev/null 2>&1 && { built=1; break; }
    sleep 5
  done
  if [ "$built" -ne 1 ]; then
    echo "  FAIL: the launch wrapper did not build openclaw-sandbox:trixie-slim within 5 minutes"
    docker logs "$cid" 2>&1 | grep -iA20 'sandbox image' | sed 's/^/    /' || true
    exit 1
  fi
  echo "  sandbox: the launch wrapper built openclaw-sandbox:trixie-slim"

  explain="$(oc sandbox explain --json 2>&1 || true)"
  if ! sed -n '/^{/,/^}/p' <<<"$explain" | jq -e \
      '.sandbox.mode == "all" and .sandbox.backend == "docker" and .sandbox.sessionIsSandboxed' >/dev/null; then
    echo "  FAIL: openclaw sandbox explain does not report mode all on the docker backend"
    printf '%s\n' "$explain" | sed -n 1,30p | sed 's/^/    /'
    exit 1
  fi
  echo "  sandbox: OpenClaw reports mode all on the docker backend"
  if ! sed -n '/^{/,/^}/p' <<<"$explain" | jq -e '.sandbox.tools.allow as $a
      | ["dashboard", "show_widget", "screen", "sessions", "workboard_*"] - $a == []' >/dev/null; then
    echo "  FAIL: OpenClaw's sandbox tool allowlist lacks the UI and Workboard tools"
    printf '%s\n' "$explain" | sed -n '/^{/,/^}/p' | jq -c '.sandbox.tools' 2>&1 | sed 's/^/    /'
    exit 1
  fi
  echo "  sandbox: OpenClaw's sandbox tool allowlist has the UI and Workboard tools"

  turn="$(oc agent --session-key agent:main:main --model ollama/mockllama:latest --timeout 300 \
    --message 'RUN: cat /etc/hostname' --json 2>&1 || true)"
  sbx="$(docker ps -q --filter label=openclaw.sandbox=1 | sed -n 1p)"
  if [ -z "$sbx" ]; then
    echo "  FAIL: the chat turn started no sandbox container"
    printf '%s\n' "$turn" | tail -30 | sed 's/^/    /'
    docker service logs mock-ollama 2>&1 | tail -20 | sed 's/^/    /' || true
    exit 1
  fi
  result="$(grep -oE 'TOOL-RESULT<<[^>]*' <<<"$turn" || true)"
  host="$(docker inspect -f '{{.Config.Hostname}}' "$sbx")"
  gwhost="$(docker inspect -f '{{.Config.Hostname}}' "$cid")"
  if [[ "$result" != *"$host"* || "$result" == *"$gwhost"* ]]; then
    echo "  FAIL: exec did not run in the sandbox container $host (gateway: $gwhost); the model saw: ${result:-nothing}"
    printf '%s\n' "$turn" | tail -30 | sed 's/^/    /'
    exit 1
  fi
  echo "  sandbox: the chat's exec ran in sandbox container $host, not in the gateway"
  mounts="$(docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$sbx")"
  if grep -qF docker.sock <<<"$mounts"; then
    echo "  FAIL: the sandbox container mounts the Docker socket: $mounts"; exit 1
  fi
  net="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$sbx")"
  [ "$net" = "openclaw-sandbox" ] || { echo "  FAIL: the sandbox container has network $net, want openclaw-sandbox"; exit 1; }
  echo "  sandbox: it has no Docker socket and is on openclaw-sandbox"

  name="$(docker inspect -f '{{.Name}}' "$sbx")"
  list="$(oc sandbox list --json 2>&1 || true)"
  if ! grep -qF "${name#/}" <<<"$list"; then
    echo "  FAIL: openclaw sandbox list does not show ${name#/}"; exit 1
  fi
  # `openclaw sandbox recreate` would be the way to remove it, but it is offline-only: it refuses
  # while the gateway runs. Teardown removes the container by its label.
  echo "  sandbox: openclaw sandbox list shows it"

  # One chat command probes four addresses and prints their HTTP codes; 000 = unreachable.
  peer="$(docker inspect -f '{{(index .NetworkSettings.Networks "openclaw-sandbox").IPAddress}}' openclaw-e2e-peer)"
  probe="printf NET; for u in https://example.com http://10.200.0.2:8080 http://172.30.250.1:18081 http://$peer:8080; do printf ' %s' \"\$(curl -s -o /dev/null -m 5 -w '%{http_code}' \"\$u\")\"; done"
  turn="$(oc agent --session-key agent:main:net --model ollama/mockllama:latest --timeout 300 \
    --message "RUN: $probe" --json 2>&1 || true)"
  read -r _ web lan node other <<<"$(grep -oE 'NET( [0-9]{3}){4}' <<<"$turn" | sed -n 1p)" || true
  if [ -z "${other:-}" ]; then
    echo "  FAIL: the network probe returned no result"
    printf '%s\n' "$turn" | tail -30 | sed 's/^/    /'
    exit 1
  fi
  case "$web" in 2??|3??) ;; *) echo "  FAIL: a chat cannot reach https://example.com (HTTP $web)"; exit 1 ;; esac
  [ "$lan" = "000" ] || { echo "  FAIL: a chat reaches the LAN host 10.200.0.2 (HTTP $lan)"; exit 1; }
  [ "$node" = "000" ] || { echo "  FAIL: a chat reaches the node's own port (HTTP $node)"; exit 1; }
  [ "$other" = "000" ] || { echo "  FAIL: a chat reaches another sandbox at $peer (HTTP $other)"; exit 1; }
  echo "  sandbox: through openclaw-sandbox a chat reaches the internet (HTTP $web), but not a LAN host, the node or another sandbox"
  exit 0
fi

[ "$case" = "backend" ] || [ "$case" = "backend-secret" ] || exit 0

# --- backend fixture: prove the gateway reaches the co-located backend ----------------

# (a) Deterministic reachability: backend.network must put the gateway on the ai-internal
#     overlay so it resolves and reaches mock-ollama. This isolates the CHART's wiring from
#     OpenClaw's behaviour; a distinct /probe path so it is never confused with (b)'s calls.
if ! docker exec "$cid" node -e \
    "fetch('http://mock-ollama:11434/probe').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"; then
  echo "  FAIL: gateway cannot reach http://mock-ollama:11434 — backend.network wiring is broken"
  exit 1
fi
echo "  backend: gateway reaches mock-ollama over ai-internal"

# (b) The provider came from extraConfig at boot (ci/backend-values.yaml): config, not env.
if ! got="$(oc config get models.providers.ollama.baseUrl 2>&1)" \
    || ! grep -qF 'http://mock-ollama:11434' <<<"$got"; then
  echo "  FAIL: extraConfig did not set models.providers.ollama.baseUrl"
  printf '%s\n' "$got" | sed 's/^/    /'
  exit 1
fi
echo "  backend: extraConfig set the ollama provider at boot"

# (c) Trigger OpenClaw to contact the backend (discovery -> GET /api/tags; a one-shot infer
#     -> /api/chat|/api/generate). Best-effort — the assertion is on what the mock actually
#     received, not these commands' exit codes (their exact flags vary by OpenClaw version).
oc models list --provider ollama >/dev/null 2>&1 || true
oc models list >/dev/null 2>&1 || true
oc infer model run --model ollama/mockllama:latest \
  --prompt 'reply with ok' >/dev/null 2>&1 || true

# (e) The key resolves, so OpenClaw lists the model as available: ollama-local in backend, the
#     secretEnv key in backend-secret. For a host it does not treat as local, such as
#     `<stack>_<service>` (an underscore), ollama-local lists "available": null and the Control
#     UI says the credential "could not be resolved".
avail=""
for _ in $(seq 1 15); do
  listed="$(oc models list --provider ollama --json 2>/dev/null || true)"
  avail="$(sed -n '/^{/,/^}/p' <<<"$listed" | jq -r \
    '.models[]? | select(.key == "ollama/mockllama:latest") | .available' 2>/dev/null || true)"
  [ "$avail" = "true" ] && break
  sleep 2
done
if [ "$avail" != "true" ]; then
  echo "  FAIL: OpenClaw does not list ollama/mockllama:latest as available (${avail:-not listed})"
  printf '%s\n' "$listed" | sed 's/^/    /'
  exit 1
fi
echo "  backend: the apiKey resolves, ollama/mockllama:latest is available"

# (f) backend-secret: the key the launch wrapper read from openclaw_e2e_ollama_key reached the
#     backend as the bearer token (#453).
if [ "$case" = "backend-secret" ]; then
  if ! docker service logs mock-ollama 2>/dev/null | grep -F 'auth=Bearer e2e-ollama-key' >/dev/null; then
    echo "  FAIL: mock-ollama never received the secretEnv key as the bearer token"
    docker service logs mock-ollama 2>&1 | grep -F 'MOCK-OLLAMA' | tail -8 | sed 's/^/    /' || true
    exit 1
  fi
  echo "  backend-secret: the key from openclaw_e2e_ollama_key reached mock-ollama as the bearer token"
fi

# (d) Assert the mock recorded an OpenClaw-originated Ollama API call (NOT the /probe above).
for _ in $(seq 1 15); do
  if docker service logs mock-ollama 2>/dev/null \
      | grep -E 'MOCK-OLLAMA (GET|POST) /api/(tags|show|chat|generate)' >/dev/null; then
    hit="$(docker service logs mock-ollama 2>/dev/null \
      | grep -E 'MOCK-OLLAMA (GET|POST) /api/' | sed -n 1p)"
    echo "  backend: OpenClaw dialed the configured backend (${hit#*MOCK-OLLAMA })"
    exit 0
  fi
  sleep 2
done

echo "  FAIL: OpenClaw did not call the configured backend (mock saw no /api/* request)"
echo "  --- openclaw help (to confirm the discovery/infer subcommands for this version) ---"
docker exec "$cid" openclaw --help 2>&1 | sed 's/^/    /' || true
docker exec "$cid" openclaw models --help 2>&1 | sed 's/^/    /' || true
echo "  --- mock-ollama service logs ---"
docker service logs mock-ollama 2>&1 | tail -20 | sed 's/^/    /' || true
exit 1
