#!/usr/bin/env bash
#
# e2e setup for the openclaw chart. scripts/e2e-test.sh runs this BEFORE `swarmcli charts
# install`, once per fixture:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# It provisions the external prerequisites swarmcli validates but never creates (so the
# requirements pre-flight would otherwise reject the install), and — for the `backend`
# fixture — stands up a mock Ollama backend on the ai-internal overlay so ci/e2e-check.sh
# can prove the gateway reaches it. ci/e2e-teardown.sh removes everything created here.
#
# Idempotent: safe to re-run after a crashed run (every create tolerates "already exists").
set -euo pipefail

dir="$2"
case="$3"

# The always-required, operator-supplied gateway token secret (dummy value for e2e).
docker secret inspect openclaw_gateway_token >/dev/null 2>&1 \
  || printf 'test' | docker secret create openclaw_gateway_token - >/dev/null

# Pin: label this (single-node) swarm's node so the persistence.nodeLabel constraint
# schedules. Harmless for the ephemeral fixture (no pin rendered).
node="$(docker node ls --format '{{.ID}} {{.Self}}' 2>/dev/null | awk '$2=="true"{print $1; exit}')"
[ -n "$node" ] || node="$(docker node ls -q 2>/dev/null | sed -n 1p)"
[ -n "$node" ] && docker node update --label-add openclaw-data=true "$node" >/dev/null

# Shared ingress overlay the traefik/none exposure modes attach to (autoCreate:false in
# requirements.yaml — the operator/traefik chart owns it; here we stand in for them).
docker network create --driver overlay --attachable traefik-public >/dev/null 2>&1 || true

# --- host-path fixture only: pre-create the bind-mount dirs, writable by the container's
# non-root node user (paths match ci/host-path-values.yaml) --------------------------
if [ "$case" = "host-path" ]; then
  mkdir -p /tmp/openclaw-e2e/data /tmp/openclaw-e2e/auth
  chmod -R 0777 /tmp/openclaw-e2e
fi

# --- sandbox fixture only: the data directory, a host path because OpenClaw mounts each
# sandbox's workspace from it (path matches ci/sandbox-values.yaml) -------------------
if [ "$case" = "sandbox" ]; then
  mkdir -p /tmp/openclaw-e2e-sandbox/data
  chmod -R 0777 /tmp/openclaw-e2e-sandbox

  # The README's sandbox network (section "Sandboxed tool execution"), with three things a chat
  # must not reach through it: a host on a private LAN (a network namespace at 10.200.0.2), a
  # port on the node itself (a host-network listener) and another sandbox. The firewall rules
  # need root, so this fixture runs where sudo needs no password, as on CI runners.
  sudo -n true || { echo "the sandbox fixture applies iptables rules and needs passwordless sudo" >&2; exit 1; }
  docker network create -d bridge --subnet 172.30.250.0/24 \
    -o com.docker.network.bridge.name=oc-sandbox \
    -o com.docker.network.bridge.enable_icc=false openclaw-sandbox >/dev/null
  srv="require('http').createServer((q, s) => s.end('ok')).listen(Number(process.argv[1]))"
  sudo -n ip netns add openclaw-e2e-lan
  sudo -n ip link add oc-e2e-lan type veth peer name oc-e2e-lan-ns
  sudo -n ip link set oc-e2e-lan-ns netns openclaw-e2e-lan
  sudo -n ip addr add 10.200.0.1/24 dev oc-e2e-lan
  sudo -n ip link set oc-e2e-lan up
  sudo -n ip netns exec openclaw-e2e-lan ip addr add 10.200.0.2/24 dev oc-e2e-lan-ns
  sudo -n ip netns exec openclaw-e2e-lan ip link set oc-e2e-lan-ns up
  sudo -n nohup ip netns exec openclaw-e2e-lan "$(command -v node)" -e "$srv" 8080 >/dev/null 2>&1 &
  docker run -d --name openclaw-e2e-hostport --network host node:22-alpine node -e "$srv" 18081 >/dev/null
  docker run -d --name openclaw-e2e-peer --network openclaw-sandbox node:22-alpine node -e "$srv" 8080 >/dev/null

  # Control: before the rules, the LAN host and the node's port answer on this network, so
  # the check's "unreachable" is the rules' doing. (Sandboxes cannot reach each other even
  # without them: that is the network's enable_icc=false.)
  if ! docker run --rm --network openclaw-sandbox node:22-alpine node -e "
      const urls = process.argv.slice(1);
      (async () => {
        for (let i = 0; i < 20; i++) {
          const ok = await Promise.all(urls.map((u) => fetch(u, { signal: AbortSignal.timeout(2000) }).then((r) => r.ok, () => false)));
          if (ok.every(Boolean)) process.exit(0);
          await new Promise((r) => setTimeout(r, 500));
        }
        process.exit(1);
      })();" http://10.200.0.2:8080 http://172.30.250.1:18081; then
    echo "the LAN host or the node's port is unreachable even without the firewall rules" >&2
    exit 1
  fi

  # The README's rules, verbatim, without node addresses: a single-node swarm has no other node.
  sudo -n iptables -I INPUT -i oc-sandbox -j DROP
  for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10; do
    sudo -n iptables -I DOCKER-USER -i oc-sandbox -d "$net" -j DROP
  done
fi

# --- backend and sandbox fixtures: a co-located mock Ollama on its own overlay --------
if [ "$case" = "backend" ] || [ "$case" = "backend-secret" ] || [ "$case" = "sandbox" ]; then
  docker network create --driver overlay --attachable ai-internal >/dev/null 2>&1 || true

  # Ship the mock server as a swarm config (no image build needed) and run it on a stock
  # node image, attached to ai-internal so the gateway can reach it as `mock-ollama`.
  docker service rm mock-ollama >/dev/null 2>&1 || true
  docker config rm mock-ollama-js >/dev/null 2>&1 || true
  docker config create mock-ollama-js "$dir/ci/mock-ollama.js" >/dev/null
  docker service create --name mock-ollama --network ai-internal \
    --config source=mock-ollama-js,target=/mock.js \
    node:22-alpine node /mock.js >/dev/null

  # Wait for the mock task to actually run before the chart installs (image pull).
  for _ in $(seq 1 40); do
    state="$(docker service ps mock-ollama --filter desired-state=running \
      --format '{{.CurrentState}}' 2>/dev/null | sed -n 1p)"
    case "$state" in Running*) break ;; esac
    sleep 3
  done
fi

# --- backend-secret fixture: the API key secretEnv reads into OLLAMA_API_KEY (#453) ---------
if [ "$case" = "backend-secret" ]; then
  docker secret inspect openclaw_e2e_ollama_key >/dev/null 2>&1 \
    || printf 'e2e-ollama-key' | docker secret create openclaw_e2e_ollama_key - >/dev/null
fi

# --- oidc fixture only: the three secrets auth.mode oidc needs, and the OIDC provider mock
# (ci/mock-oidc.js) on traefik-public, where oauth2-proxy and ci/e2e-check.sh's sign-in client
# reach it. oauth2-proxy exits at startup when discovery fails, so it must run first. --------
if [ "$case" = "oidc" ]; then
  docker secret inspect openclaw_gateway_password >/dev/null 2>&1 \
    || printf 'e2e-maintenance' | docker secret create openclaw_gateway_password - >/dev/null
  docker secret inspect openclaw_oidc_client_secret >/dev/null 2>&1 \
    || printf 'e2e-client-secret' | docker secret create openclaw_oidc_client_secret - >/dev/null
  docker secret inspect openclaw_oidc_cookie_secret >/dev/null 2>&1 \
    || openssl rand -hex 16 | tr -d '\n' | docker secret create openclaw_oidc_cookie_secret - >/dev/null

  docker service rm openclaw-e2e-oidc >/dev/null 2>&1 || true
  docker config rm openclaw-e2e-mock-oidc >/dev/null 2>&1 || true
  docker config create openclaw-e2e-mock-oidc "$dir/ci/mock-oidc.js" >/dev/null
  docker service create --name openclaw-e2e-oidc --network traefik-public \
    --config source=openclaw-e2e-mock-oidc,target=/mock.js \
    --env ISSUER=http://openclaw-e2e-oidc:8080/realms/test \
    node:22-alpine node /mock.js >/dev/null   # ISSUER == ci/oidc-values.yaml oidc.issuerUrl
  for _ in $(seq 1 40); do
    state="$(docker service ps openclaw-e2e-oidc --filter desired-state=running \
      --format '{{.CurrentState}}' 2>/dev/null | sed -n 1p)"
    case "$state" in Running*) break ;; esac
    sleep 3
  done
fi

# --- edge fixture only: stand up the traefik chart as a REAL edge on traefik-public, so
# ci/e2e-check.sh can prove a request routes THROUGH it to the gateway (shared helper,
# issue #63). Removed again by ci/e2e-teardown.sh. -------------------------------------
if [ "$case" = "edge" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  edge_up
fi
