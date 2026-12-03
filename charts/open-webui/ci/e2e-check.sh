#!/usr/bin/env bash
#
# e2e smoke check for the open-webui chart. scripts/e2e-test.sh runs this after the release
# converges:
#   $1 = release name (== Docker stack name)   $2 = chart directory   $3 = fixture case
# Exit 0 = healthy, non-zero = failure.
#
# Every case: each task answers /health, and the first account signed up becomes admin. Then
# per case, asserting what convergence cannot:
#   postgres  DATABASE_URL reached PID 1 with the password percent-encoded, and the account
#             landed in PostgreSQL (not in a SQLite fallback);
#   oidc      the login redirects to the stub provider with the configured client id, and the
#             client secret reached PID 1 without appearing in `docker inspect`;
#   backend   Open WebUI lists the mock Ollama's model, which it fetched over the overlay;
#   edge      a request routes through a real Traefik edge;
#   metrics   the collector, scraped from monitoring, serves Open WebUI's series, and the alert
#             rules pass promtool;
#   scaled    exactly one task (slot 1) migrated; an account made through one task signs in
#             through the other; a file uploaded through one downloads through the other, from
#             S3, with its chunks in pgvector; the websockets' state is in the embedded Redis;
#             and each task reports metrics under its own instance.
#
# PID 1's environment is read on purpose: the chart exports credentials from a `bash -c`
# wrapper with compose-escaped `$$(…)`, and `docker exec` sees only the service environment.
set -euo pipefail

release="$1"
dir="$2"
case="${3:-}"
svc="${release}_open-webui"
DBPW_ENC='p%40ss%2Fw%3Ard%23e2e'          # ci/e2e-setup.sh's DBPW, percent-encoded
S3_KEY=owui-e2e
S3_SECRET=owui-e2e-s3-secret
OIDC_SECRET='sw4rm-owui-oidc-e2e-secret'
EMAIL=admin@e2e.test
PASSWORD='owui-e2e-Passw0rd'
CURL_IMAGE=curlimages/curl:8.23.0

diagnose() {
  docker service ps "$svc" --no-trunc 2>/dev/null | sed 's/^/    /' || true
  docker service logs --tail 40 "$svc" 2>&1 | sed 's/^/    /' || true
}
die() { echo "  FAIL: $*"; diagnose; exit 1; }

cids() { docker ps -q -f "label=com.docker.swarm.service.name=$svc"; }
cid_of() { docker ps -q -f "label=com.docker.swarm.service.name=$1" | sed -n 1p; }
pid1_env() { docker exec "$1" sh -c "tr '\\0' '\\n' < /proc/1/environ" 2>/dev/null; }
# curl inside a task, against its own listener: this addresses one task, not the VIP.
api() { local c="$1"; shift; docker exec "$c" curl -s --max-time 60 "$@"; }
json() { docker exec -i "$1" jq -r "$2"; }   # the image ships jq (its own healthcheck uses it)

want=1; [ "$case" = "scaled" ] && want=2
# Every task serves. Running is not serving, and a task may be replaced under us.
ok=0
for _ in $(seq 1 40); do
  n=0
  for c in $(cids); do
    docker exec "$c" curl -sf --max-time 5 http://localhost:8080/health >/dev/null 2>&1 && n=$((n + 1))
  done
  [ "$n" -ge "$want" ] && { ok=1; break; }
  sleep 5
done
[ "$ok" = 1 ] || die "$svc never had $want task(s) answering /health"
a="$(cids | sed -n 1p)"; b="$(cids | sed -n 2p)"; b="${b:-$a}"
echo "  $svc: $want task(s) answer /health"

# The first account becomes admin, whatever ENABLE_SIGNUP says.
body="$(api "$a" -X POST -H 'Content-Type: application/json' \
  -d "{\"name\":\"E2E Admin\",\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" http://localhost:8080/api/v1/auths/signup)"
role="$(json "$a" '.role // empty' <<<"$body")"
token="$(json "$a" '.token // empty' <<<"$body")"
[ "$role" = "admin" ] && [ -n "$token" ] || die "the first signup did not return an admin token: $body"
echo "  signup: the first account is admin"

if [ "$case" = "postgres" ]; then
  pid1_env "$a" | grep -xF "DATABASE_URL=postgresql://openwebui:${DBPW_ENC}@owui-e2e-postgres:5432/openwebui?sslmode=disable" >/dev/null \
    || die "PID 1 does not carry the percent-encoded DATABASE_URL"
  got="$(docker exec "$(cid_of owui-e2e-postgres)" psql -U openwebui -d openwebui -tAc "SELECT role FROM \"user\" WHERE email = '$EMAIL'")"
  [ "$got" = "admin" ] || die "the account is not in PostgreSQL (got '$got')"
  echo "  postgres: DATABASE_URL percent-encodes the password, and the account is in PostgreSQL"
fi

if [ "$case" = "oidc" ]; then
  got="$(api "$a" -o /dev/null -w '%{http_code} %{redirect_url}' http://localhost:8080/oauth/oidc/login)"
  case "$got" in
    "302 http://owui-e2e-idp:8080/realms/e2e/protocol/openid-connect/auth?"*client_id=open-webui-e2e*) ;;
    *) die "/oauth/oidc/login did not redirect to the stub provider with client_id open-webui-e2e: $got" ;;
  esac
  pid1_env "$a" | grep -xF "OAUTH_CLIENT_SECRET=$OIDC_SECRET" >/dev/null || die "PID 1 does not carry OAUTH_CLIENT_SECRET from its secret"
  if { docker service inspect "$svc"; docker inspect "$a"; } | grep -F -- "$OIDC_SECRET" >/dev/null; then
    die "the OIDC client secret appears in docker inspect"
  fi
  echo "  oidc: the login redirects to the provider, and the client secret stays out of docker inspect"
fi

if [ "$case" = "backend" ]; then
  models="$(api "$a" -H "Authorization: Bearer $token" http://localhost:8080/api/models)"
  json "$a" '.data[].id' <<<"$models" | grep -xF 'owui-e2e-model:latest' >/dev/null \
    || die "Open WebUI does not list the mock Ollama's model: $models"
  logs="$(docker service logs owui-e2e-mock-ollama 2>&1)"
  grep -F 'MOCK-OLLAMA GET /api/tags' <<<"$logs" >/dev/null || die "the mock Ollama never saw GET /api/tags"
  echo "  backend: Open WebUI lists the model it fetched from the mock Ollama"
fi

if [ "$case" = "edge" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  edge_assert_routed open-webui.e2e.test /health 200 || exit 1
  edge_assert_unrouted no-such-host.invalid || exit 1
fi

if [ "$case" = "scaled" ]; then
  [ "$a" != "$b" ] || die "expected two tasks"
  # Exactly one task ran the migrations, and it is the one in slot 1. Alembic logs each revision
  # it applies ("Running upgrade <from> -> <to>") through its own logging config; Open WebUI's
  # "Running migrations" is INFO on an unconfigured root logger and never shows.
  logs="$(docker service logs --no-trunc "$svc" 2>&1)"
  migrators="$(grep -F 'Running upgrade' <<<"$logs" | awk '{print $1}' | sort -u || true)"
  [ "$(printf '%s\n' "$migrators" | grep -c . || true)" = 1 ] || die "expected one task to migrate, got: $(tr '\n' ' ' <<<"$migrators")"
  case "$migrators" in "$svc".1.*) ;; *) die "the migrating task is not slot 1: $migrators" ;; esac
  echo "  scaled: only slot 1 migrated ($migrators)"

  # One database and one signing key: a token minted by one task is accepted by the other.
  got="$(api "$b" -H "Authorization: Bearer $token" http://localhost:8080/api/v1/auths/)"
  [ "$(json "$b" '.email // empty' <<<"$got")" = "$EMAIL" ] || die "the other task rejects the first task's session: $got"
  echo "  scaled: a session made on one task is valid on the other"

  # One file store: uploaded through one task, downloaded through the other, whose own data
  # directory never saw it. Processed synchronously, so its chunks are in pgvector on return.
  text='open-webui e2e: one file store for every replica'
  up="$(docker exec "$a" sh -c 'printf "%s\n" "$2" > /tmp/e2e.txt && curl -s --max-time 120 -H "Authorization: Bearer $1" -F file=@/tmp/e2e.txt "http://localhost:8080/api/v1/files/?process_in_background=false"' _ "$token" "$text")"
  id="$(json "$a" '.id // empty' <<<"$up")"
  [ -n "$id" ] || die "the upload returned no file id: $up"
  got="$(api "$b" -H "Authorization: Bearer $token" "http://localhost:8080/api/v1/files/$id/content")"
  [ "$got" = "$text" ] || die "the other task served '$got' for the uploaded file"
  objects="$(docker run --rm --network owui-e2e-s3 "$CURL_IMAGE" -s --max-time 10 --aws-sigv4 'aws:amz:us-east-1:s3' \
    --user "$S3_KEY:$S3_SECRET" 'http://owui-e2e-s3:8333/open-webui?list-type=2')"
  grep -F "${id}_e2e.txt" <<<"$objects" >/dev/null || die "the file is not in the S3 bucket: $objects"
  chunks="$(docker exec "$(cid_of owui-e2e-pgvector)" psql -U postgres -d openwebui -tAc 'SELECT count(*) FROM document_chunk')"
  [ "${chunks:-0}" -gt 0 ] || die "no document chunks in pgvector after processing the upload"
  echo "  scaled: a file uploaded on one task downloads on the other, from S3, with $chunks chunk(s) in pgvector"

  keys="$(docker exec "$(cid_of "${release}_redis")" redis-cli --scan --pattern 'open-webui*')"
  [ -n "$keys" ] || die "no open-webui keys in the embedded Redis"
  echo "  scaled: the embedded Redis holds $(printf '%s\n' "$keys" | grep -c .) open-webui key(s)"
fi

if [ "$case" = "metrics" ] || [ "$case" = "scaled" ]; then
  # Open WebUI pushes every 10 seconds; the healthcheck's /health requests are always there.
  url="http://${release}_open-webui-metrics:8889/metrics"
  m=""
  for _ in $(seq 1 30); do
    m="$(docker run --rm --network monitoring "$CURL_IMAGE" -s --max-time 5 "$url" 2>/dev/null || true)"
    if grep -E '^webui_users_total' <<<"$m" >/dev/null && grep -F 'http_route="/health"' <<<"$m" >/dev/null; then
      [ "$case" = "metrics" ] && break
      grep -E '^http_server_requests_total\{.*instance="1"' <<<"$m" >/dev/null \
        && grep -E '^http_server_requests_total\{.*instance="2"' <<<"$m" >/dev/null && break
    fi
    sleep 5
  done
  grep -E '^webui_users_total' <<<"$m" >/dev/null || die "the collector serves no webui_users_total on monitoring: $(head -c 400 <<<"$m")"
  grep -F 'http_route="/health"' <<<"$m" >/dev/null || die "the collector serves no http_server_requests_total for /health"
  if [ "$case" = "scaled" ]; then
    for i in 1 2; do
      grep -E "^http_server_requests_total\{.*instance=\"$i\"" <<<"$m" >/dev/null || die "no request series from the task in slot $i"
    done
    echo "  metrics: both tasks report under their own instance"
  else
    echo "  metrics: the collector serves Open WebUI's series on monitoring"
    chart="$(cd "$dir" && pwd)"
    prom_tag="$(sed -n 's/^appVersion: *"\(.*\)"$/\1/p' "$chart/../prometheus-stack/Chart.yaml")"
    out="$(docker run --rm --entrypoint promtool -v "$chart:/chart:ro" "prom/prometheus:${prom_tag:?no appVersion in charts/prometheus-stack/Chart.yaml}" \
      test rules /chart/ci/open-webui-rules-test.yml 2>&1)" || die "promtool test rules fails on monitoring/open-webui-rules.yml: $out"
    echo "  metrics: the alert rules pass promtool"
  fi
fi
