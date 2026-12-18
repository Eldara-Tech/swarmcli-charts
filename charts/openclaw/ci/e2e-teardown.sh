#!/usr/bin/env bash
#
# e2e teardown for the openclaw chart. scripts/e2e-test.sh runs this AFTER it uninstalls
# the release, once per fixture:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# It removes everything ci/e2e-setup.sh created (the gateway-token secret, the node label,
# and — for the backend fixture — the mock Ollama service, its config, and the ai-internal
# overlay). The shared traefik-public overlay is intentionally LEFT in place (other charts'
# releases share it and it is harmless), matching scripts/e2e-test.sh's own note.
# Best-effort: every step tolerates already-gone resources.
set -uo pipefail

case="$3"

# Remove the traefik edge the edge fixture stood up (issue #63); leaves traefik-public.
if [ "$case" = "edge" ]; then
  . "$2/../../scripts/e2e-edge/traefik-edge.sh"
  edge_down
fi

if [ "$case" = "sandbox" ]; then
  # Sandbox containers outlive the gateway. Remove only those mounting this fixture's data
  # directory, and the image the launch wrapper built, so every run proves it builds it.
  for c in $(docker ps -aq --filter label=openclaw.sandbox=1 2>/dev/null); do
    docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$c" 2>/dev/null \
      | grep -F /tmp/openclaw-e2e-sandbox/ >/dev/null && docker rm -f "$c" >/dev/null 2>&1
  done
  docker image rm openclaw-sandbox:trixie-slim >/dev/null 2>&1 || true
  rm -rf /tmp/openclaw-e2e-sandbox >/dev/null 2>&1 || true
  # The network, its firewall rules and the reachability targets ci/e2e-setup.sh made.
  docker rm -f openclaw-e2e-hostport openclaw-e2e-peer >/dev/null 2>&1 || true
  if sudo -n true 2>/dev/null; then
    while sudo -n iptables -D INPUT -i oc-sandbox -j DROP 2>/dev/null; do :; done
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10; do
      while sudo -n iptables -D DOCKER-USER -i oc-sandbox -d "$net" -j DROP 2>/dev/null; do :; done
    done
    for pid in $(sudo -n ip netns pids openclaw-e2e-lan 2>/dev/null); do sudo -n kill "$pid" 2>/dev/null; done
    sudo -n ip netns del openclaw-e2e-lan >/dev/null 2>&1 || true
  fi
  docker network rm openclaw-sandbox >/dev/null 2>&1 || true
fi

if [ "$case" = "backend" ] || [ "$case" = "backend-secret" ] || [ "$case" = "sandbox" ]; then
  docker service rm mock-ollama >/dev/null 2>&1 || true
  docker config rm mock-ollama-js >/dev/null 2>&1 || true
  # The overlay can linger "in use" for a moment after the services detach; retry a few.
  for _ in $(seq 1 10); do
    docker network rm ai-internal >/dev/null 2>&1 && break
    sleep 1
  done
  # Removal finishes in the background. Wait until the overlay is gone, or the next mock
  # fixture's setup finds it, skips creating it, and attaches mock-ollama to a network that
  # then disappears ("network … not found"): backend runs right after backend-secret.
  for _ in $(seq 1 20); do
    docker network inspect ai-internal >/dev/null 2>&1 || break
    sleep 1
  done
fi

if [ "$case" = "backend-secret" ]; then
  docker secret rm openclaw_e2e_ollama_key >/dev/null 2>&1 || true
fi

if [ "$case" = "oidc" ]; then
  docker service rm openclaw-e2e-oidc >/dev/null 2>&1 || true
  docker config rm openclaw-e2e-mock-oidc >/dev/null 2>&1 || true
  docker secret rm openclaw_gateway_password openclaw_oidc_client_secret openclaw_oidc_cookie_secret \
    >/dev/null 2>&1 || true
fi

if [ "$case" = "host-path" ]; then
  rm -rf /tmp/openclaw-e2e >/dev/null 2>&1 || true
fi

docker secret rm openclaw_gateway_token >/dev/null 2>&1 || true

node="$(docker node ls --format '{{.ID}} {{.Self}}' 2>/dev/null | awk '$2=="true"{print $1; exit}')"
[ -n "$node" ] || node="$(docker node ls -q 2>/dev/null | sed -n 1p)"
[ -n "$node" ] && docker node update --label-rm openclaw-data "$node" >/dev/null 2>&1 || true

exit 0
