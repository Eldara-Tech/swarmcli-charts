#!/usr/bin/env bash
#
# Render-time assertions for the open-webui chart, run by scripts/test-charts.sh after a
# fixture renders + validates:  $1 = rendered stack file   $2 = fixture case name
# Exit 0 = OK, non-zero = fail. Data-only (no deploy), so it rides charts.yml / make test.
#
# What `docker compose config` cannot judge:
#   1. no credential is ever rendered in plaintext, and every /run/secrets/<name> the service
#      reads is a secret it mounts and the stack declares external;
#   2. every task is replaced at once, stop-first (two versions must never share a database);
#   3. the data-node pin travels with the volume;
#   4. a connection whose URL list is empty is switched off, not left at upstream's default;
#      web search is SearXNG on its overlay, only when enabled; every extraNetworks overlay is
#      joined and declared external;
#   5. OIDC and metrics settings render only when enabled, and the metrics collector carries
#      exactly the two discovery labels while Open WebUI stays off the monitoring overlay;
#   6. with PostgreSQL, only the task in slot 1 migrates, and the others wait for it;
#   7. CORS is WEBUI_URL's origin and cookies are Secure exactly with https; the admin password
#      reaches only slot 1; a CA bundle is appended to the system one, only when enabled; the
#      Hugging Face token is a mounted secret huggingface_hub reads, only when enabled;
#   8. the render refuses replicas > 1 without shared state, and the other invalid combinations.
set -euo pipefail

out="$1"
case="${2:-}"

fail=0
note() { echo "   FAIL: $1"; fail=1; }

# Hard failure, never a skip (a skipped check is indistinguishable from a passing one).
if ! command -v yq >/dev/null 2>&1 || ! yq --version 2>/dev/null | grep -i mikefarah >/dev/null; then
  echo "   FAIL: mikefarah yq v4 is required by the open-webui render checks but was not found" >&2
  exit 1
fi

# No check below pipes into `grep -q`: under `pipefail` an early match makes the producer die of
# SIGPIPE and the check report "no match". Here-strings are fine (scripts/lint.sh has the why).

app='.services["open-webui"]'
env_of() { yq -r "$app.environment.\"$1\" // \"\"" "$out"; }
has_env() { yq -r "$app.environment | has(\"$1\")" "$out"; }
cmd="$(yq -r "$app.command[2] // \"\"" "$out")"
svc_secrets="$(yq -r "$app.secrets // [] | .[]" "$out")"
app_nets="$(yq -r "$app.networks // [] | .[]" "$out")"

# 1. No plaintext credential, in any render.
for k in WEBUI_SECRET_KEY DATABASE_URL OAUTH_CLIENT_SECRET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY OPENAI_API_KEYS WEBUI_ADMIN_PASSWORD HF_TOKEN; do
  [ "$(has_env "$k")" = "false" ] || note "$case: $k is rendered into the environment; it must come from a secret"
done
case "$(env_of REDIS_URL)" in *@*) note "$case: REDIS_URL carries credentials in the environment" ;; esac
[ "$(env_of WEBUI_SECRET_KEY_FILE)" = "/run/secrets/open_webui_secret_key" ] \
  || note "$case: WEBUI_SECRET_KEY_FILE is '$(env_of WEBUI_SECRET_KEY_FILE)', expected /run/secrets/open_webui_secret_key"
read_secrets="$( { grep -oE '/run/secrets/[A-Za-z0-9_.-]+' <<<"$cmd" || true; echo "/run/secrets/open_webui_secret_key"; env_of HF_TOKEN_PATH; } | sed 's|/run/secrets/||' | grep . | sort -u)"
for s in $read_secrets; do
  grep -Fx "$s" <<<"$svc_secrets" >/dev/null || note "$case: reads /run/secrets/$s but does not mount it"
  [ "$(yq -r ".secrets.\"$s\".external // false" "$out")" = "true" ] || note "$case: $s is not declared external"
done

# 2. All at once, stop-first.
[ "$(yq -r "$app.deploy.update_config.parallelism" "$out")/$(yq -r "$app.deploy.update_config.order" "$out")" = "0/stop-first" ] \
  || note "$case: update_config is not parallelism 0 + order stop-first, so an upgrade would mix versions on one database"

# 3. The pin exists exactly when the data volume does.
vols="$(yq -r "$app.volumes // [] | length" "$out")"
pin="$(yq -r "$app.deploy.placement.constraints // [] | map(select(. == \"node.labels.open-webui-data == true\")) | length" "$out")"
if [ "$vols" = "0" ]; then
  [ "$pin" = "0" ] || note "$case: the data-node pin is rendered without a volume, stranding the task Pending on a missing label"
else
  [ "$pin" = "1" ] || note "$case: a volume is mounted without the data-node pin"
fi

# 4. An empty URL list switches its connection off.
want_ollama=false; [ "$case" = "backend" ] && want_ollama=true
[ "$(env_of ENABLE_OLLAMA_API)" = "$want_ollama" ] || note "$case: ENABLE_OLLAMA_API is '$(env_of ENABLE_OLLAMA_API)', expected $want_ollama"
want_openai=false; [ "$case" = "scaled-external" ] && want_openai=true
[ "$(env_of ENABLE_OPENAI_API)" = "$want_openai" ] || note "$case: ENABLE_OPENAI_API is '$(env_of ENABLE_OPENAI_API)', expected $want_openai"
if [ "$case" = "scaled-external" ]; then
  # One key per URL, read from the secret, in the wrapper.
  grep -F 'k="$$(cat /run/secrets/open_webui_openai_api_key)"; export OPENAI_API_KEYS="$$k;$$k"' <<<"$cmd" >/dev/null \
    || note "$case: the wrapper does not export the OpenAI key once per URL: $cmd"
fi

# 4b. Web search only when enabled: SearXNG at <searxngUrl>/search, the fixture's trailing slash
#     not doubled, on webSearch.network.
ws="$(env_of ENABLE_WEB_SEARCH)|$(env_of WEB_SEARCH_ENGINE)|$(env_of SEARXNG_QUERY_URL)"
if [ "$case" = "backend" ]; then
  [ "$ws" = "true|searxng|http://owui-e2e-mock-searxng:8080/search" ] || note "$case: web search renders as '$ws'"
  grep -Fx owui-e2e-search <<<"$app_nets" >/dev/null || note "$case: Open WebUI does not join webSearch.network"
  [ "$(yq -r '.networks["owui-e2e-search"].external // false' "$out")" = "true" ] || note "$case: owui-e2e-search is not declared external"
else
  [ "$ws" = "||" ] || note "$case: web search renders as '$ws' although webSearch.enabled is false"
  grep -Fx searxng-net <<<"$app_nets" >/dev/null && note "$case: Open WebUI joins searxng-net although webSearch.enabled is false"
fi

# 4c. extraNetworks: the backend fixture's two overlays, joined and external.
extra_nets="$(grep -E '^owui-e2e-extra-' <<<"$app_nets" | tr '\n' ',' || true)"
if [ "$case" = "backend" ]; then
  [ "$extra_nets" = "owui-e2e-extra-a,owui-e2e-extra-b," ] || note "$case: Open WebUI joins extraNetworks '$extra_nets', expected owui-e2e-extra-a and -b"
  for n in owui-e2e-extra-a owui-e2e-extra-b; do
    [ "$(yq -r ".networks[\"$n\"].external // false" "$out")" = "true" ] || note "$case: $n is not declared external"
  done
else
  [ -z "$extra_nets" ] || note "$case: Open WebUI joins '$extra_nets' although extraNetworks is empty"
fi

# 5a. OIDC only when enabled.
oauth_keys="$(yq -r "$app.environment | keys | .[] | select(test(\"^(OAUTH_|OPENID_|ENABLE_OAUTH_)\"))" "$out")"
if [ "$case" = "oidc" ]; then
  for kv in "OPENID_PROVIDER_URL=https://owui-e2e-idp:8443/realms/e2e/.well-known/openid-configuration" \
            "OAUTH_CLIENT_ID=open-webui-e2e" "OAUTH_PROVIDER_NAME=E2E" "OAUTH_SCOPES=openid email profile" \
            "ENABLE_OAUTH_SIGNUP=true" "OAUTH_MERGE_ACCOUNTS_BY_EMAIL=false"; do
    [ "$(env_of "${kv%%=*}")" = "${kv#*=}" ] || note "$case: ${kv%%=*} is '$(env_of "${kv%%=*}")', expected '${kv#*=}'"
  done
  grep -F 'export OAUTH_CLIENT_SECRET="$$(cat /run/secrets/open_webui_oidc_client_secret)"' <<<"$cmd" >/dev/null \
    || note "$case: the wrapper does not export OAUTH_CLIENT_SECRET from its secret"
else
  [ -z "$oauth_keys" ] || note "$case: OAuth variables rendered although oidc.enabled is false: $(tr '\n' ' ' <<<"$oauth_keys")"
fi

# 5b. Metrics: the collector, its two labels, and Open WebUI kept off monitoring.
collector="$(yq -r '.services | has("open-webui-metrics")' "$out")"
if [ "$case" = "metrics" ] || [ "$case" = "scaled" ]; then
  [ "$collector" = "true" ] || note "$case: metrics.enabled but no open-webui-metrics service"
  [ "$(yq -r '.services["open-webui-metrics"].deploy.labels | join(",")' "$out")" = "prometheus.io/scrape=true,prometheus.io/port=8889" ] \
    || note "$case: the collector's deploy labels are not exactly the two discovery labels"
  [ "$(yq -r '.services["open-webui-metrics"].networks | join(",")' "$out")" = "internal,monitoring" ] \
    || note "$case: the collector is not on exactly the internal overlay and monitoring"
  grep -Fx monitoring <<<"$app_nets" >/dev/null && note "$case: Open WebUI joins monitoring, where everything can reach every port of it"
  for kv in "ENABLE_OTEL=true" "ENABLE_OTEL_METRICS=true" "OTEL_METRICS_OTLP_SPAN_EXPORTER=http" \
            "OTEL_METRICS_EXPORTER_OTLP_ENDPOINT=http://open-webui-metrics:4318/v1/metrics" \
            "OTEL_RESOURCE_ATTRIBUTES=service.instance.id={{.Task.Slot}}"; do
    [ "$(env_of "${kv%%=*}")" = "${kv#*=}" ] || note "$case: ${kv%%=*} is '$(env_of "${kv%%=*}")', expected '${kv#*=}'"
  done
  grep -Fx internal <<<"$app_nets" >/dev/null || note "$case: Open WebUI is not on the internal overlay it pushes metrics over"
else
  [ "$collector" = "false" ] || note "$case: the metrics collector renders although metrics.enabled is false"
  [ "$(has_env ENABLE_OTEL)" = "false" ] || note "$case: ENABLE_OTEL renders although metrics.enabled is false"
fi

# 6. With PostgreSQL, slot 1 migrates and every other task waits for the schema.
gate='if [ "$$TASK_SLOT" != 1 ]; then export ENABLE_DB_MIGRATIONS=false; until'
case "$case" in
  postgres|scaled|scaled-external|upgrade)
    [ "$(env_of TASK_SLOT)" = "{{.Task.Slot}}" ] || note "$case: TASK_SLOT is '$(env_of TASK_SLOT)', expected the Swarm template {{.Task.Slot}}"
    grep -F "$gate" <<<"$cmd" >/dev/null || note "$case: the wrapper does not keep tasks other than slot 1 from migrating"
    # open_webui.env exits on an empty WEBUI_SECRET_KEY, which the image sets, so without the key
    # the check never succeeds and every task but slot 1 waits forever.
    grep -F 'WEBUI_SECRET_KEY="$$(cat /run/secrets/open_webui_secret_key)" python3 -m alembic current 2>&1' <<<"$cmd" >/dev/null \
      || note "$case: the migration wait runs alembic without WEBUI_SECRET_KEY, so it can never see the schema"
    case "$cmd" in *"; exec bash start.sh") ;; *) note "$case: the wrapper does not end by exec-ing start.sh: $cmd" ;; esac
    ;;
  *)
    [ "$(has_env TASK_SLOT)" = "false" ] || note "$case: TASK_SLOT renders without PostgreSQL"
    grep -F "$gate" <<<"$cmd" >/dev/null && note "$case: the wrapper gates migrations on the slot without PostgreSQL"
    ;;
esac

# The embedded Redis exists exactly in the embedded fixtures, and the websockets use it.
if [ "$case" = "scaled" ] || [ "$case" = "upgrade" ]; then
  [ "$(yq -r '.services | has("redis")' "$out")" = "true" ] || note "$case: redis.mode embedded but no redis service"
  [ "$(env_of REDIS_URL)/$(env_of WEBSOCKET_MANAGER)" = "redis://redis:6379/0/redis" ] \
    || note "$case: REDIS_URL/WEBSOCKET_MANAGER are '$(env_of REDIS_URL)/$(env_of WEBSOCKET_MANAGER)'"
  [ "$(yq -r '.networks.internal.external // false' "$out")" = "false" ] || note "$case: the internal overlay is declared external"
else
  [ "$(yq -r '.services | has("redis")' "$out")" = "false" ] || note "$case: a redis service renders although redis.mode is not embedded"
fi
if [ "$case" = "scaled-external" ]; then
  grep -F 'export REDIS_URL="redis://:$$(urlenc /run/secrets/open_webui_redis_password)@redis_redis:6379/0"' <<<"$cmd" >/dev/null \
    || note "$case: the wrapper does not export REDIS_URL with the percent-encoded password"
  [ "$(env_of WEBSOCKET_MANAGER)" = "redis" ] || note "$case: WEBSOCKET_MANAGER is not redis with an external Redis"
  [ "$(has_env S3_ADDRESSING_STYLE)" = "false" ] || note "$case: addressingStyle auto still renders S3_ADDRESSING_STYLE"
fi
if [ "$case" = "postgres" ]; then
  grep -F 'export DATABASE_URL="postgresql://openwebui:$$(urlenc /run/secrets/open_webui_db_password)@owui-e2e-postgres:5432/openwebui?sslmode=disable"' <<<"$cmd" >/dev/null \
    || note "$case: the wrapper does not export DATABASE_URL with the percent-encoded password"
fi

# 7a. CORS is WEBUI_URL's origin, and the session cookie is Secure exactly when that is https.
webui_url="$(env_of WEBUI_URL)"
origin="$(sed -E 's#^([a-z]+://[^/]+).*#\1#' <<<"$webui_url")"
[ "$(env_of CORS_ALLOW_ORIGIN)" = "$origin" ] || note "$case: CORS_ALLOW_ORIGIN is '$(env_of CORS_ALLOW_ORIGIN)', expected WEBUI_URL's origin '$origin'"
case "$case" in
  default)   [ "$origin" = "https://open-webui.example.com" ] || note "$case: WEBUI_URL's origin is '$origin'" ;;
  published) [ "$origin" = "http://localhost:3000" ] || note "$case: WEBUI_URL's origin is '$origin'" ;;
esac
case "$webui_url" in
  https://*) [ "$(env_of WEBUI_SESSION_COOKIE_SECURE)" = "true" ] || note "$case: WEBUI_URL is https but the session cookie is not Secure" ;;
  *) [ "$(has_env WEBUI_SESSION_COOKIE_SECURE)" = "false" ] || note "$case: WEBUI_SESSION_COOKIE_SECURE renders for a plain-http WEBUI_URL" ;;
esac

# 7b. The first administrator: only in scaled, and its password only in slot 1.
admin_gate='if [ "$${TASK_SLOT:-1}" = 1 ]; then export WEBUI_ADMIN_PASSWORD="$$(cat /run/secrets/open_webui_admin_password)"; fi'
if [ "$case" = "scaled" ]; then
  [ "$(env_of WEBUI_ADMIN_EMAIL)/$(env_of WEBUI_ADMIN_NAME)" = "admin@e2e.test/Admin" ] \
    || note "$case: WEBUI_ADMIN_EMAIL/NAME are '$(env_of WEBUI_ADMIN_EMAIL)/$(env_of WEBUI_ADMIN_NAME)'"
  grep -F "$admin_gate" <<<"$cmd" >/dev/null || note "$case: the wrapper does not give the admin password to slot 1 alone: $cmd"
else
  [ "$(has_env WEBUI_ADMIN_EMAIL)" = "false" ] || note "$case: WEBUI_ADMIN_EMAIL renders although admin.enabled is false"
  grep -F WEBUI_ADMIN_PASSWORD <<<"$cmd" >/dev/null && note "$case: the wrapper exports WEBUI_ADMIN_PASSWORD although admin.enabled is false"
fi

# 7c. The CA bundle, only in oidc: the mounted CA appended to the system bundle, never instead.
bundle='cat /etc/ssl/certs/ca-certificates.crt /run/configs/open-webui-ca.pem > /tmp/ca-bundle.crt || exit 1; export SSL_CERT_FILE=/tmp/ca-bundle.crt REQUESTS_CA_BUNDLE=/tmp/ca-bundle.crt; '
mounts="$(yq -r "$app.configs // [] | map(.source + \">\" + .target) | join(\",\")" "$out")"
if [ "$case" = "oidc" ]; then
  case "$cmd" in "$bundle"*) ;; *) note "$case: the wrapper does not start by appending the CA to the system bundle: $cmd" ;; esac
  [ "$mounts" = "open_webui_ca_bundle>/run/configs/open-webui-ca.pem" ] || note "$case: the CA config mounts are '$mounts'"
  [ "$(yq -r '.configs.open_webui_ca_bundle.external // false' "$out")" = "true" ] || note "$case: open_webui_ca_bundle is not declared external"
else
  [ -z "$mounts" ] || note "$case: configs mounted although caBundle.enabled is false: $mounts"
  [ "$(yq -r '.configs // {} | length' "$out")" = "0" ] || note "$case: top-level configs render although caBundle.enabled is false"
  grep -F SSL_CERT_FILE <<<"$cmd" >/dev/null && note "$case: the wrapper sets SSL_CERT_FILE although caBundle.enabled is false"
fi

# 7d. The Hugging Face token, only in published: a path into the mounted secret, never the token.
if [ "$case" = "published" ]; then
  [ "$(env_of HF_TOKEN_PATH)" = "/run/secrets/open_webui_hf_token" ] || note "$case: HF_TOKEN_PATH is '$(env_of HF_TOKEN_PATH)'"
else
  [ "$(has_env HF_TOKEN_PATH)" = "false" ] || note "$case: HF_TOKEN_PATH renders although huggingFace.token.enabled is false"
  grep -Fx open_webui_hf_token <<<"$svc_secrets" >/dev/null && note "$case: the Hugging Face token is mounted although huggingFace.token.enabled is false"
fi

# 8. The refusals, rendered from this chart with the renderer test-charts.sh exports, once,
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
refused "replicas: 2 needs every replica to share its state, so also set: database.type: postgres, vectorDb.type: pgvector, storage.provider: s3, redis.mode: embedded or external, persistence.enabled: false" \
  --set replicas=2
refused "replicas: 2 needs every replica to share its state, so also set: redis.mode: embedded or external" \
  -f "$chart/ci/scaled-values.yaml" --set redis.mode=none
refused "replicas: 2 needs every replica to share its state, so also set: persistence.enabled: false" \
  -f "$chart/ci/scaled-values.yaml" --set persistence.enabled=true
refused "vectorDb.type: pgvector stores its tables in the main database" --set vectorDb.type=pgvector
refused "oidc.providerUrl is required" --set oidc.enabled=true --set oidc.clientId=x
refused "oidc.clientId is required" --set oidc.enabled=true --set oidc.providerUrl=http://idp/.well-known/openid-configuration
refused "openai.apiKey.enabled needs at least one openai.baseUrls entry" --set openai.apiKey.enabled=true
refused "extraEnv: ENABLE_OTEL is set by the chart while metrics.enabled" --set metrics.enabled=true --set extraEnv.ENABLE_OTEL=false
refused "persistence.volumeName is a Docker named-volume name" --set persistence.volumeName=a/b
refused "is also one of Open WebUI's own networks" --set metrics.enabled=true --set metrics.network=traefik-public
refused "is also one of Open WebUI's own networks" --set metrics.enabled=true --set 'extraNetworks={monitoring}'
refused "admin.email is required when admin.enabled=true" --set admin.enabled=true
refused "must be an absolute http:// or https:// URL" --set webuiUrl=open-webui.example.com
# A webuiUrl with a port and a path: the origin keeps the port and drops the path.
if render --set webuiUrl=https://chat.example.com:8443/ui/ >"$tmp/url.out" 2>"$tmp/err"; then
  got="$(yq -r "$app.environment.CORS_ALLOW_ORIGIN" "$tmp/url.out")"
  [ "$got" = "https://chat.example.com:8443" ] || note "webuiUrl https://chat.example.com:8443/ui/: CORS_ALLOW_ORIGIN is '$got'"
else
  note "webuiUrl https://chat.example.com:8443/ui/ was refused: $(cat "$tmp/err")"
fi
# The scaled fixture itself renders: the refusals above are about what is missing, not about scale.
render -f "$chart/ci/scaled-values.yaml" >/dev/null 2>"$tmp/err" || note "the scaled fixture was refused: $(cat "$tmp/err")"
# A password-protected external Redis WITHOUT PostgreSQL still gets the encoder its URL uses.
if render --set redis.mode=external >"$tmp/redis.out" 2>"$tmp/err"; then
  rcmd="$(yq -r "$app.command[2]" "$tmp/redis.out")"
  case "$rcmd" in
    "urlenc() {"*'export REDIS_URL="redis://:$$(urlenc /run/secrets/open_webui_redis_password)@'*) ;;
    *) note "redis.mode=external alone: the wrapper uses urlenc without defining it first: $rcmd" ;;
  esac
else
  note "redis.mode=external was refused: $(cat "$tmp/err")"
fi

exit "$fail"
