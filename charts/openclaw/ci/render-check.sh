#!/usr/bin/env bash
#
# Render-time assertions for the openclaw chart, run by scripts/test-charts.sh after a fixture
# renders + validates:  $1 = rendered stack file   $2 = fixture case name
# Exit 0 = OK, non-zero = fail.
#
# sandbox.enabled hands the gateway the node's Docker socket, so the keys that keep every chat's
# commands in a sandbox container must come with it: they sit in the chart's own, fatal config
# batch (the first --batch-json), and in oidc mode both roles require the sandbox. Every other
# fixture must render no socket, no user override and none of those keys.
set -euo pipefail

out="$1"
case="${2:-}"

afail=0
bad() { echo "  FAIL($case): $1"; afail=1; }

launch="$(yq -r '.services.gateway.command[2]' "$out")"
batch="$(grep -o "\-\-batch-json '[^']*'" <<<"$launch" | sed -n "1s/^--batch-json '\(.*\)'$/\1/p")"
key() { jq -c --arg p "$1" '.[] | select(.path == $p) | .value' <<<"$batch"; }
vols="$(yq -r '.services.gateway.volumes // [] | .[]' "$out")"

case "$case" in
  sandbox|oidc-sandbox)
    [ "$(yq -r '.services.gateway.user' "$out")" = "1000:999" ] || bad "the gateway does not run as 1000:<sandbox.dockerGid>"
    for v in /var/run/docker.sock:/var/run/docker.sock /usr/bin/docker:/usr/local/bin/docker:ro \
        /usr/libexec/docker/cli-plugins:/usr/libexec/docker/cli-plugins:ro; do
      grep -qxF "$v" <<<"$vols" || bad "the gateway lacks the bind $v"
    done
    [ "$(key agents.defaults.sandbox.mode)" = '"all"' ] || bad "the chart batch does not set sandbox mode all"
    [ "$(key agents.defaults.sandbox.backend)" = '"docker"' ] || bad "the chart batch does not set the docker backend"
    [ "$(key agents.defaults.sandbox.scope)" = '"session"' ] || bad "the chart batch does not set scope session"
    [ "$(key tools.elevated.enabled)" = 'false' ] || bad "the chart batch does not turn elevated off"
    grep -qF '/app/scripts/sandbox-image-build.sh' <<<"$launch" || bad "the launch wrapper does not build the sandbox image"
    # The UI and Workboard tools come back in a non-fatal batch of their own, right after the
    # chart's batch, so the extraConfig batch after it can replace the list.
    ui="$(grep -o "\-\-batch-json '[^']*' || echo 'sandbox UI tools not allowed" <<<"$launch" \
      | sed -n "s/^--batch-json '\(.*\)' || echo.*$/\1/p" || true)"
    [ "$(jq -c . <<<"${ui:-null}")" = '[{"path":"tools.sandbox.tools.alsoAllow","value":["dashboard","show_widget","screen","sessions","workboard_*"]}]' ] \
      || bad "the launch wrapper does not allow the UI tools in a non-fatal batch of their own"
    [ "$(grep -o "\-\-batch-json '[^']*'" <<<"$launch" | grep -vxF -e "--batch-json '$batch'" | sed -n 1p)" = "--batch-json '$ui'" ] \
      || bad "the UI tools batch is not the one right after the chart's batch"
    if [ "$case" = "oidc-sandbox" ]; then
      for r in member administrator; do
        [ "$(key gateway.roles | jq -r --arg r "$r" '.definitions[$r].sandbox')" = "required" ] \
          || bad "the $r role does not require the sandbox"
      done
    fi
    ;;
  *)
    grep -qF 'docker.sock' <<<"$vols" && bad "the gateway binds the Docker socket without sandbox.enabled"
    [ "$(yq -r '.services.gateway.user // "none"' "$out")" = "none" ] || bad "the gateway sets a user without sandbox.enabled"
    [ -z "$(key agents.defaults.sandbox.mode)" ] || bad "the chart batch sets a sandbox mode without sandbox.enabled"
    grep -qF 'tools.sandbox.tools.alsoAllow' <<<"$launch" && bad "the launch wrapper allows sandbox tools without sandbox.enabled"
    ;;
esac

# secretEnv (#453): backend-secret reads OLLAMA_API_KEY from a secret the gateway mounts and the
# stack declares external, and only the ${NAME} reference reaches the config batch. Every other
# fixture mounts the gateway's own secret alone.
secrets="$(yq -r '.services.gateway.secrets | .[]' "$out")"
if [ "$case" = "backend-secret" ]; then
  grep -qF 'export OLLAMA_API_KEY="$$(cat /run/secrets/openclaw_e2e_ollama_key)";' <<<"$launch" \
    || bad "the launch wrapper does not read OLLAMA_API_KEY from its secret"
  grep -qxF openclaw_e2e_ollama_key <<<"$secrets" || bad "the gateway does not mount openclaw_e2e_ollama_key"
  [ "$(yq -r '.secrets.openclaw_e2e_ollama_key.external' "$out")" = "true" ] \
    || bad "the stack does not declare openclaw_e2e_ollama_key external"
  grep -qF '"value":"$${OLLAMA_API_KEY}"' <<<"$launch" || bad "the apiKey is not the \${OLLAMA_API_KEY} reference"
else
  [ "$(wc -l <<<"$secrets" | tr -d ' ')" = 1 ] || bad "the gateway mounts more than its own secret without secretEnv"
fi

exit "$afail"
