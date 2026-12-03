#!/usr/bin/env bash
#
# Render-time assertions for the searxng chart, run by scripts/test-charts.sh after a fixture
# renders + validates:  $1 = rendered stack file   $2 = fixture case name
# Exit 0 = OK, non-zero = fail. Data-only (no deploy), so it rides charts.yml / make test.
#
# What `docker compose config` cannot judge:
#   1. the secret key is never rendered in plaintext, and every /run/secrets/<name> the service
#      reads is a secret it mounts and the stack declares external; it runs as uid 977;
#   2. settings.yml always has the JSON output Open WebUI calls, the operator's settings merge
#      over the chart's, and a `$` in them is escaped for compose;
#   3. exposure: internal has no port and no labels, published a port, traefik the labels;
#   4. the limiter renders exactly with its fixtures, with Valkey and its lists;
#   5. the render refuses the limiter without Valkey.
set -euo pipefail

out="$1"
case="${2:-}"

fail=0
note() { echo "   FAIL: $1"; fail=1; }

# Hard failure, never a skip (a skipped check is indistinguishable from a passing one).
if ! command -v yq >/dev/null 2>&1 || ! yq --version 2>/dev/null | grep -i mikefarah >/dev/null; then
  echo "   FAIL: mikefarah yq v4 is required by the searxng render checks but was not found" >&2
  exit 1
fi

# No check below pipes into `grep -q`: under `pipefail` an early match makes the producer die of
# SIGPIPE and the check report "no match". Here-strings are fine (scripts/lint.sh has the why).

app='.services.searxng'
env_of() { yq -r "$app.environment.\"$1\" // \"\"" "$out"; }
has_env() { yq -r "$app.environment | has(\"$1\")" "$out"; }
cmd="$(yq -r "$app.entrypoint[2] // \"\"" "$out")"
svc_secrets="$(yq -r "$app.secrets // [] | .[]" "$out")"
nets="$(yq -r "$app.networks // [] | join(\",\")" "$out")"

# 1. No plaintext key; every secret read is mounted and external; uid 977.
[ "$(has_env SEARXNG_SECRET)" = "false" ] || note "$case: SEARXNG_SECRET is rendered into the environment; it must come from the secret"
case "$(env_of SEARXNG_VALKEY_URL)" in *@*) note "$case: SEARXNG_VALKEY_URL carries credentials in the environment" ;; esac
grep -F 'export SEARXNG_SECRET="$$(cat /run/secrets/searxng_secret_key)"' <<<"$cmd" >/dev/null \
  || note "$case: the wrapper does not export SEARXNG_SECRET from its secret: $cmd"
case "$cmd" in *"; exec /usr/local/searxng/entrypoint.sh") ;; *) note "$case: the wrapper does not end by exec-ing the image's entrypoint: $cmd" ;; esac
for s in $( { grep -oE '/run/secrets/[A-Za-z0-9_.-]+' <<<"$cmd" || true; } | sed 's|/run/secrets/||' | sort -u); do
  grep -Fx "$s" <<<"$svc_secrets" >/dev/null || note "$case: reads /run/secrets/$s but does not mount it"
  [ "$(yq -r ".secrets.\"$s\".external // false" "$out")" = "true" ] || note "$case: $s is not declared external"
done
[ "$(yq -r "$app.user" "$out")" = "977:977" ] || note "$case: SearXNG does not run as its uid 977"

# 2. settings.yml: the config, the JSON output, the merge and the escape.
[ "$(yq -r "$app.configs // [] | map(select(.source == \"settings\")) | .[0].target // \"\"" "$out")" = "/etc/searxng/settings.yml" ] \
  || note "$case: the settings config is not mounted at /etc/searxng/settings.yml"
[ "$(yq -r '.configs.settings.file + "|" + .configs.settings.template_driver' "$out")" = "files/settings.yml.tmpl|golang" ] \
  || note "$case: the settings config is not files/settings.yml.tmpl rendered by Swarm's golang driver"
settings="$(env_of SEARXNG_SETTINGS_YML)"
[ "$(yq -r '.search.formats | join(",")' <<<"$settings")" = "html,json" ] || note "$case: search.formats is not [html, json], so Open WebUI's JSON calls are refused"
[ "$(yq -r '.use_default_settings.engines.remove | join(",")' <<<"$settings")" = "ahmia,torch" ] \
  || note "$case: use_default_settings does not keep upstream's defaults minus the Tor engines"
if [ "$case" = "settings" ]; then
  [ "$(yq -r '.search.safe_search' <<<"$settings")" = "1" ] || note "$case: the operator's search.safe_search is not merged in"
  [ "$(yq -r '.general.instance_name' <<<"$settings")" = 'Search $$HOME' ] || note "$case: a \$ in settings is not escaped for compose: $(yq -r '.general.instance_name' <<<"$settings")"
  [ "$(env_of SEARXNG_BASE_URL)" = "https://search.example.com/" ] || note "$case: SEARXNG_BASE_URL is '$(env_of SEARXNG_BASE_URL)'"
else
  [ "$(has_env SEARXNG_BASE_URL)" = "false" ] || note "$case: SEARXNG_BASE_URL renders although baseUrl is empty"
fi

# 3. Exposure.
ports="$(yq -r "$app.ports // [] | length" "$out")"
labels="$(yq -r "$app.deploy.labels // [] | map(select(test(\"^traefik\"))) | length" "$out")"
case "$case" in
  published|limiter)
    [ "$(yq -r "$app.ports[0].published" "$out")/$(yq -r "$app.ports[0].target" "$out")" = "8888/8080" ] || note "$case: not published on 8888 -> 8080"
    [ "$labels" = "0" ] || note "$case: Traefik labels render in published mode" ;;
  edge)
    [ "$ports" = "0" ] || note "$case: a port is published in traefik mode"
    [ "$labels" -gt 0 ] || note "$case: no Traefik labels in traefik mode"
    [ "$nets" = "searxng-net,traefik-public" ] || note "$case: networks are '$nets', expected searxng-net,traefik-public" ;;
  *)
    [ "$ports/$labels" = "0/0" ] || note "$case: internal exposure renders $ports port(s) and $labels Traefik label(s)" ;;
esac
case "$case" in
  default|published|settings) [ "$nets" = "searxng-net" ] || note "$case: networks are '$nets', expected only searxng-net" ;;
esac

# 4. The limiter, exactly where a fixture turns it on.
limiter_cfg="$(yq -r "$app.configs // [] | map(select(.source == \"limiter\")) | .[0].target // \"\"" "$out")"
valkey_svc="$(yq -r '.services | has("valkey")' "$out")"
case "$case" in
  limiter)
    [ "$(env_of SEARXNG_LIMITER)" = "true" ] || note "$case: SEARXNG_LIMITER is not true"
    [ "$limiter_cfg" = "/etc/searxng/limiter.toml" ] || note "$case: limiter.toml is not mounted"
    [ "$(yq -r '.configs.limiter.file + "|" + .configs.limiter.template_driver' "$out")" = "files/limiter.toml|golang" ] \
      || note "$case: the limiter config is not files/limiter.toml rendered by Swarm's golang driver"
    toml="$(env_of SEARXNG_LIMITER_TOML)"
    grep -Fx 'pass_ip = ["10.231.0.0/24"]' <<<"$toml" >/dev/null || note "$case: limiter.toml does not pass 10.231.0.0/24: $toml"
    grep -Fx 'trusted_proxies = ["10.232.0.0/24"]' <<<"$toml" >/dev/null || note "$case: limiter.toml does not trust 10.232.0.0/24: $toml"
    [ "$valkey_svc" = "true" ] || note "$case: valkey.mode embedded but no valkey service"
    [ "$(env_of SEARXNG_VALKEY_URL)" = "valkey://valkey:6379/0" ] || note "$case: SEARXNG_VALKEY_URL is '$(env_of SEARXNG_VALKEY_URL)'"
    # SearXNG pings Valkey once at start; without an answer the limiter stays off.
    grep -F "until python3 -c 'import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 3)' valkey 6379" <<<"$cmd" >/dev/null \
      || note "$case: the wrapper does not wait for the embedded Valkey before starting SearXNG: $cmd"
    [ "$nets" = "searxng-net,internal" ] || note "$case: networks are '$nets', expected searxng-net,internal"
    [ "$(yq -r '.networks.internal.external // false' "$out")" = "false" ] || note "$case: the internal overlay is declared external"
    [ "$(env_of SEARXNG_CONTACT_URL)" = "mailto:e2e@example.com" ] || note "$case: SEARXNG_CONTACT_URL is '$(env_of SEARXNG_CONTACT_URL)'" ;;
  valkey-external)
    [ "$(env_of SEARXNG_LIMITER)" = "true" ] || note "$case: SEARXNG_LIMITER is not true"
    [ "$valkey_svc" = "false" ] || note "$case: a valkey service renders with an external Valkey"
    case "$cmd" in
      "urlenc() {"*'export SEARXNG_VALKEY_URL="valkey://:$$(urlenc /run/secrets/searxng_valkey_password)@redis_redis:6379/0"'*) ;;
      *) note "$case: the wrapper does not export SEARXNG_VALKEY_URL with the percent-encoded password: $cmd" ;;
    esac
    [ "$(has_env SEARXNG_VALKEY_URL)" = "false" ] || note "$case: SEARXNG_VALKEY_URL is in the environment, where the wrapper's export would not reach it"
    grep -F "int(sys.argv[2])), 3)' redis_redis 6379" <<<"$cmd" >/dev/null \
      || note "$case: the wrapper does not wait for the external Valkey before starting SearXNG: $cmd"
    [ "$nets" = "searxng-net,redis-net" ] || note "$case: networks are '$nets', expected searxng-net,redis-net" ;;
  *)
    [ "$(env_of SEARXNG_LIMITER)" = "false" ] || note "$case: SEARXNG_LIMITER is not false"
    [ -z "$limiter_cfg" ] || note "$case: limiter.toml is mounted although the limiter is off"
    [ "$(yq -r '.configs | has("limiter")' "$out")" = "false" ] || note "$case: the limiter config renders although the limiter is off"
    [ "$valkey_svc" = "false" ] || note "$case: a valkey service renders although valkey.mode is not embedded"
    [ "$(has_env SEARXNG_VALKEY_URL)" = "false" ] || note "$case: SEARXNG_VALKEY_URL renders without Valkey"
    grep -F 'waiting for Valkey' <<<"$cmd" >/dev/null && note "$case: the wrapper waits for a Valkey it does not use" ;;
esac

# 5. The refusals, rendered from this chart with the renderer test-charts.sh exports, once,
#    from the default fixture.
[ "$case" = "default" ] || exit "$fail"
chart="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
render() { "${SWARMCLI:?render-check needs SWARMCLI to test the refusals}" charts template r "$chart" "$@"; }
refused() {
  local want="$1"; shift
  if render "$@" >/dev/null 2>"$tmp/err"; then
    note "rendered with $* — it must be refused"
  elif ! grep -F "$want" "$tmp/err" >/dev/null; then
    note "$* failed, but not with \"$want\": $(cat "$tmp/err")"
  fi
}
refused "limiter.enabled needs Valkey for its counters" --set limiter.enabled=true

exit "$fail"
