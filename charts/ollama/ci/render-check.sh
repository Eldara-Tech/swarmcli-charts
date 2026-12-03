#!/usr/bin/env bash
#
# Render-time assertions for the ollama chart, run by scripts/test-charts.sh after a fixture
# renders + validates:  $1 = rendered stack file   $2 = fixture case name
# Exit 0 = OK, non-zero = fail. Data-only (no deploy), so it rides charts.yml / make test on
# a GPU-less runner — this is the "dedicated GPU test".
#
# The gpu case is the point: Docker SWARM schedules a GPU via a generic-resources
# reservation, NOT the Compose `deploy.resources.reservations.devices` / `driver: nvidia`
# form — that renders fine but is a SILENT no-op under `docker stack deploy` (Ollama would
# quietly run on CPU). This asserts the chart emits the Swarm-native form and never the
# no-op one, so a regression to `devices:` fails here rather than in production.
#
# The auth and edge cases carry auth.enabled: the gateway must be the only way in — it takes
# the published port, the Traefik labels and exposure.network, and ollama keeps none of them.
# Every other fixture must render no gateway at all.
set -euo pipefail

out="$1"
case="${2:-}"

q() { yq -r "$1" "$out"; }
afail=0
bad() { echo "  FAIL($case): $1"; afail=1; }

case "$case" in
  auth|edge)
    [ "$(q '.services.ollama.ports // "none"')" = "none" ] || bad "ollama publishes a port; with auth only the gateway may"
    # The stack's own network only, plus the keyless overlay where the fixture opts in (edge).
    want=""; [ "$case" = "edge" ] && want="default,ollama-internal"
    nets="$(q '(.services.ollama.networks // []) | join(",")')"
    [ "$nets" = "$want" ] || bad "ollama joins '$nets', want '$want'"
    [ "$(q '.services.ollama.deploy.labels // "none"')" = "none" ] || bad "ollama carries deploy labels; with auth they belong on the gateway"
    q '.services.gateway.networks[]' | grep -Fx default >/dev/null || bad "the gateway is not on the stack's default network, where ollama is"
    # Full service name: on a shared overlay a short `ollama` can resolve to another stack.
    q '.services.gateway.environment.OLLAMA_UPSTREAM' | grep -Ex '[^:]+_ollama:11434' >/dev/null \
      || bad "the gateway does not dial ollama by full service name: $(q '.services.gateway.environment.OLLAMA_UPSTREAM')"
    [ "$(q '.services.gateway.secrets[] | select(.target == "api_key") | .source')" = "ollama_api_key" ] \
      || bad "the key secret is not mounted at /run/secrets/api_key, where files/Caddyfile reads it"
    [ "$(q '.secrets.ollama_api_key.external')" = "true" ] || bad "the key secret is not external"
    [ "$(q '.services.gateway.configs[] | select(.target == "/etc/caddy/Caddyfile") | .source')" = "gateway-caddyfile" ] \
      || bad "the Caddyfile config is not mounted at /etc/caddy/Caddyfile"
    [ "$(q '.configs.gateway-caddyfile.file')" = "files/Caddyfile" ] || bad "the Caddyfile config does not read files/Caddyfile"
    q '.configs.gateway-caddyfile.name' | grep -E '_gateway-caddyfile_[0-9]+\.[0-9]+\.[0-9]+$' >/dev/null \
      || bad "the Caddyfile config name does not rotate with the chart version"
    ;;
  *)
    [ "$(q '.services.gateway // "none"')" = "none" ] || bad "a gateway renders with auth off"
    ;;
esac
case "$case" in
  auth)
    [ "$(q '.services.gateway.ports[0] | "\(.published)->\(.target)"')" = "11434->11434" ] \
      || bad "the gateway does not publish 11434 -> 11434"
    q '.services.gateway.deploy.labels[]' | grep -Fx 'e2e.fixture=auth' >/dev/null || bad "the extra labels did not follow the gateway"
    q '.services.ollama.deploy.placement.constraints[]' | grep -Fx 'node.labels.ollama-data == true' >/dev/null \
      || bad "the fixture no longer renders the persistence pin it exists to check"
    q '.services.ollama.deploy.placement.constraints[]' | grep -Fx 'node.role == manager' >/dev/null \
      || bad "placement.constraints are not applied to ollama"
    # The gateway runs beside ollama, so a host-mode port stays on the data node.
    [ "$(q '.services.gateway.deploy.placement.constraints')" = "$(q '.services.ollama.deploy.placement.constraints')" ] \
      || bad "the gateway's constraints differ from ollama's: $(q '.services.gateway.deploy.placement.constraints | join(", ")')"
    ;;
  edge)
    q '.services.gateway.networks[]' | grep -Fx traefik-public >/dev/null || bad "the gateway is not on exposure.network"
    q '.services.gateway.deploy.labels[]' | grep -Fx 'traefik.enable=true' >/dev/null || bad "the Traefik labels are not on the gateway"
    [ "$(q '.networks.ollama-internal.external')" = "true" ] || bad "the keyless overlay is not declared external"
    # Keyless on the edge overlay would hand every routed stack the API without the key.
    if "${SWARMCLI:?render-check needs SWARMCLI to test the refusal}" charts template r "$(dirname "$0")/.." \
        -f "$(dirname "$0")/edge-values.yaml" --set auth.keylessNetwork.name=traefik-public >/dev/null 2>"$out.refusal"; then
      bad "rendered with auth.keylessNetwork.name=traefik-public; it must be refused"
    elif ! grep -F 'is exposure.network' "$out.refusal" >/dev/null; then
      bad "auth.keylessNetwork.name=traefik-public failed, but not with the exposure.network refusal: $(cat "$out.refusal")"
    fi
    rm -f "$out.refusal"
    ;;
esac
[ "$afail" -eq 0 ] || exit 1
case "$case" in auth|edge) echo "  $case: the gateway fronts every exposure; ollama has no port, label or edge network" ;; esac

[ "$case" = "gpu" ] || exit 0   # only the gpu fixture carries a GPU reservation

fail=0

# Must emit the Swarm generic-resources reservation with the requested kind/value.
grep -q 'generic_resources:'                "$out" || { echo "  FAIL(gpu): no generic_resources block";      fail=1; }
grep -q 'discrete_resource_spec:'           "$out" || { echo "  FAIL(gpu): no discrete_resource_spec";       fail=1; }
grep -Eq 'kind:[[:space:]]*"?NVIDIA-GPU"?'  "$out" || { echo "  FAIL(gpu): reservation kind not NVIDIA-GPU"; fail=1; }
grep -Eq 'value:[[:space:]]*[1-9][0-9]*'    "$out" || { echo "  FAIL(gpu): no positive reservation value";   fail=1; }

# Must NOT emit the Compose devices/nvidia form (a no-op under docker stack deploy).
if grep -Eq '^[[:space:]]*devices:|driver:[[:space:]]*"?nvidia"?|capabilities:[[:space:]]*\[?.*gpu' "$out"; then
  echo "  FAIL(gpu): found the no-op devices/nvidia GPU form — Swarm ignores it; use generic_resources"
  fail=1
fi

[ "$fail" -eq 0 ] || exit 1
echo "  gpu: Swarm generic_resources reservation present (no no-op devices form)"
