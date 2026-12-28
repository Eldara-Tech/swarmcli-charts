#!/usr/bin/env bash
#
# e2e smoke check for the open-webui chart. scripts/e2e-test.sh runs this after the release
# converges:
#   $1 = release name (== Docker stack name)   $2 = chart directory   $3 = fixture case
# Exit 0 = healthy, non-zero = failure.
#
# Every case: each task answers /health, and the first account signed up becomes admin (in
# scaled, Open WebUI created it from admin.*, and sign-up is closed). Then per case, asserting
# what convergence cannot:
#   default   only WEBUI_URL's origin passes CORS and opens a websocket; the session cookie is
#             Secure; and the README's cold backup, taken before a file is deleted and restored
#             after, brings the file and its vectors back;
#   published the session cookie is not Secure over plain http; huggingface_hub resolves the
#             Hugging Face token from its secret, which stays out of `docker inspect`;
#   postgres  DATABASE_URL reached PID 1 with the password percent-encoded, and the account
#             landed in PostgreSQL (not in a SQLite fallback);
#   oidc      the login redirects to the stub provider, over https from a private CA, with the
#             configured client id; aiohttp, httpx and requests all trust that CA; and the
#             client secret reached PID 1 without appearing in `docker inspect`;
#   backend   Open WebUI lists the mock Ollama's model, which it fetched over the overlay, a web
#             search returns the mock SearXNG's result, over the other overlay, and the task is
#             attached to both extraNetworks overlays;
#   edge      a request routes through a real Traefik edge;
#   metrics   the collector, scraped from monitoring, serves Open WebUI's series, and the alert
#             rules pass promtool;
#   scaled    exactly one task (slot 1) migrated and got the admin password, and there is one
#             account; a session made through one task is valid on the other; a file uploaded
#             through one downloads through the other, from S3, with its chunks in pgvector;
#             the websockets' state is in the embedded Redis; and each task reports metrics
#             under its own instance;
#   upgrade   `swarmcli charts upgrade` from the fixture's older Open WebUI to the chart's
#             appVersion replaces both tasks, only the new slot 1 applies the migrations, and
#             the account made before still signs in through both.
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
HF_TOKEN='hf_owuiE2eDummyToken'   # == ci/e2e-setup.sh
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

want=1; case "$case" in scaled|upgrade) want=2 ;; esac
# Every task serves, then a and b name them. Running is not serving, and a task may be
# replaced under us.
serving() {
  local ok=0 n c
  for _ in $(seq 1 60); do
    n=0
    for c in $(cids); do
      docker exec "$c" curl -sf --max-time 5 http://localhost:8080/health >/dev/null 2>&1 && n=$((n + 1))
    done
    [ "$n" -ge "$want" ] && { ok=1; break; }
    sleep 5
  done
  [ "$ok" = 1 ] || die "$svc never had $want task(s) answering /health"
  a="$(cids | sed -n 1p)"; b="$(cids | sed -n 2p)"; b="${b:-$a}"
}
serving
# Down to no container, and back up to one that answers. Detached, because `docker service
# scale` otherwise sits out healthcheck.monitor (5m) each time, whichever way it scales.
stop() {
  docker service scale --detach "$svc=0" >/dev/null || die "could not scale $svc to 0"
  for _ in $(seq 1 60); do [ -n "$(cids)" ] || return 0; sleep 2; done
  die "$svc still has a container 2 minutes after it was scaled to 0"
}
start() { docker service scale --detach "$svc=1" >/dev/null || die "could not scale $svc back to 1"; serving; }
echo "  $svc: $want task(s) answer /health"
signin() { api "$1" -X POST -H 'Content-Type: application/json' -d "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" "${@:2}" http://localhost:8080/api/v1/auths/signin; }

if [ "$case" = "scaled" ]; then
  # admin.enabled: Open WebUI made the account itself, and a stranger can no longer sign up.
  body="$(signin "$a")"
  code="$(api "$a" -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    -d '{"name":"Intruder","email":"intruder@e2e.test","password":"intruder-Passw0rd"}' http://localhost:8080/api/v1/auths/signup)"
  [ "$code" = 403 ] || die "sign-up is still open after the admin was created from admin.* (HTTP $code)"
else
  # The first account becomes admin, whatever ENABLE_SIGNUP says.
  body="$(api "$a" -X POST -H 'Content-Type: application/json' \
    -d "{\"name\":\"E2E Admin\",\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" http://localhost:8080/api/v1/auths/signup)"
fi
role="$(json "$a" '.role // empty' <<<"$body")"
token="$(json "$a" '.token // empty' <<<"$body")"
[ "$role" = "admin" ] && [ -n "$token" ] || die "the admin account did not sign in: $body"
if [ "$case" = "scaled" ]; then
  echo "  admin: Open WebUI created the admin from admin.*, and sign-up is closed"
else
  echo "  signup: the first account is admin"
fi

# Through one task; processed synchronously, so its chunks are in the vector store on return.
text='open-webui e2e: one file store for every replica'
upload() {
  docker exec "$a" sh -c 'printf "%s\n" "$2" > /tmp/e2e.txt && curl -s --max-time 120 -H "Authorization: Bearer $1" -F file=@/tmp/e2e.txt "http://localhost:8080/api/v1/files/?process_in_background=false"' _ "$token" "$text"
}

if [ "$case" = "default" ] || [ "$case" = "published" ]; then
  # Secure exactly when WEBUI_URL is https: the default fixture's is, the published one's is not.
  cookie="$(signin "$a" -D - -o /dev/null | tr -d '\r' | grep -i '^set-cookie: token=' || true)"
  [ -n "$cookie" ] || die "the sign-in set no token cookie"
  secure=no; grep -qiE ';[[:space:]]*secure([;[:space:]]|$)' <<<"$cookie" && secure=yes
  expect=yes; [ "$case" = "published" ] && expect=no
  [ "$secure" = "$expect" ] || die "the session cookie's Secure flag is '$secure', expected '$expect': $cookie"
  echo "  cookie: Secure is '$secure' for this fixture's WEBUI_URL"
fi

if [ "$case" = "published" ]; then
  # huggingface_hub's own lookup, the one its downloads use, in the task's environment.
  # The last line is the token, or the error: any warning the import prints comes before it.
  got="$(docker exec "$a" python3 -c 'from huggingface_hub import get_token; print(get_token())' 2>&1 | tail -n 1 || true)"
  [ "$got" = "$HF_TOKEN" ] || die "huggingface_hub does not resolve the token from its secret: $got"
  if { docker service inspect "$svc"; docker inspect "$a"; } | grep -F -- "$HF_TOKEN" >/dev/null; then
    die "the Hugging Face token appears in docker inspect"
  fi
  echo "  huggingface: huggingface_hub reads the token from its secret, which stays out of docker inspect"
fi

if [ "$case" = "default" ]; then
  # Only WEBUI_URL's origin may make cross-origin calls or open the websocket chats stream over.
  own=https://open-webui.example.com
  evil=https://evil.e2e.test
  preflight() { api "$a" -o /dev/null -w '%{http_code}' -X OPTIONS -H "Origin: $1" -H 'Access-Control-Request-Method: POST' http://localhost:8080/api/v1/auths/signin || true; }
  websocket() {
    api "$a" -o /dev/null -w '%{http_code}' --max-time 5 -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
      -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' -H "Origin: $1" \
      'http://localhost:8080/ws/socket.io/?EIO=4&transport=websocket' || true
  }
  [ "$(preflight "$own")" = 200 ] || die "a CORS preflight from $own was refused: $(preflight "$own")"
  [ "$(preflight "$evil")" = 400 ] || die "a CORS preflight from $evil was not refused: $(preflight "$evil")"
  [ "$(websocket "$own")" = 101 ] || die "a websocket from $own was not accepted: $(websocket "$own")"
  got="$(websocket "$evil")"
  [ "$got" != 101 ] || die "a websocket from $evil was accepted"
  echo "  cors: only $own passes a preflight and opens a websocket ($evil: $got)"

  # The README's backup and restore, cold, with a volume as the backup target (ci/e2e-teardown.sh
  # removes it). A file is uploaded, the volume is backed up, the file is deleted (which also
  # drops its vectors), and the restore must bring both back.
  vol="${release}_open-webui-data"
  bk=owui-e2e-backup
  up="$(upload)"
  id="$(json "$a" '.id // empty' <<<"$up")"
  [ -n "$id" ] || die "the upload returned no file id: $up"
  query() { api "$a" -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -d "{\"collection_name\":\"file-$id\",\"query\":\"one file store\",\"k\":1}" http://localhost:8080/api/v1/retrieval/query/doc; }
  stop
  docker run --rm -v "$vol":/data:ro -v "$bk":/backup busybox:1.37 tar czf /backup/open-webui.tgz -C /data . \
    || die "the backup's tar failed"
  start
  code="$(api "$a" -o /dev/null -w '%{http_code}' -X DELETE -H "Authorization: Bearer $token" "http://localhost:8080/api/v1/files/$id")"
  [ "$code" = 200 ] || die "deleting the file answered HTTP $code"
  code="$(api "$a" -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" "http://localhost:8080/api/v1/files/$id/content")"
  [ "$code" = 404 ] || die "the deleted file still answers HTTP $code"
  stop
  docker run --rm -v "$vol":/data -v "$bk":/backup busybox:1.37 sh -c 'find /data -mindepth 1 -delete && tar xzf /backup/open-webui.tgz -C /data' \
    || die "the restore failed"
  start
  got="$(api "$a" -H "Authorization: Bearer $token" "http://localhost:8080/api/v1/files/$id/content")"
  [ "$got" = "$text" ] || die "after the restore the file reads '$got'"
  got="$(query)"
  grep -F "$text" <<<"$got" >/dev/null || die "after the restore the file's vectors do not answer a query: $got"
  echo "  backup: a cold backup restored the deleted file and its vectors, and the session survived"
fi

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
    "302 https://owui-e2e-idp:8443/realms/e2e/protocol/openid-connect/auth?"*client_id=open-webui-e2e*) ;;
    *) die "/oauth/oidc/login did not redirect to the stub provider with client_id open-webui-e2e: $got" ;;
  esac
  # The redirect needed discovery over https, so httpx (authlib) trusts the CA. Open WebUI's other
  # clients are aiohttp (model servers, tools) and requests (web loaders): each fetches the
  # discovery document with PID 1's CA settings, and, as the control, without them, where both
  # must refuse the certificate. The bundle must also keep every public CA.
  ca_env="$(pid1_env "$a" | grep -E '^(SSL_CERT_FILE|REQUESTS_CA_BUNDLE)=' | sort | tr '\n' ' ')"
  [ "$ca_env" = "REQUESTS_CA_BUNDLE=/tmp/ca-bundle.crt SSL_CERT_FILE=/tmp/ca-bundle.crt " ] \
    || die "PID 1 does not point SSL_CERT_FILE and REQUESTS_CA_BUNDLE at /tmp/ca-bundle.crt: '$ca_env'"
  fetch() {
    docker exec "$@" "$a" python3 -c '
import asyncio, sys, aiohttp, requests
url = sys.argv[1]
async def via_aiohttp():
    try:
        async with aiohttp.ClientSession() as s:
            async with s.get(url) as r:
                return r.status
    except Exception as e:
        return type(e).__name__
def via_requests():
    try:
        return requests.get(url, timeout=10).status_code
    except Exception as e:
        return type(e).__name__
print(asyncio.run(via_aiohttp()), via_requests())' https://owui-e2e-idp:8443/realms/e2e/.well-known/openid-configuration 2>&1 | tail -n 1
  }
  got="$(fetch -e SSL_CERT_FILE=/tmp/ca-bundle.crt -e REQUESTS_CA_BUNDLE=/tmp/ca-bundle.crt)"
  [ "$got" = "200 200" ] || die "aiohttp and requests do not both trust the private CA: $got"
  got="$(fetch -e OWUI_E2E=control)"
  case " $got " in *" 200 "*) die "without the bundle aiohttp or requests still accepts the stub's certificate ($got), so the check above proves nothing" ;; esac
  certs() { local n; n="$(docker exec "$a" grep -c 'BEGIN CERTIFICATE' "$1" 2>/dev/null || true)"; echo "${n:-0}"; }
  sys="$(certs /etc/ssl/certs/ca-certificates.crt)"; ca="$(certs /run/configs/open-webui-ca.pem)"; all="$(certs /tmp/ca-bundle.crt)"
  [ "$ca" -ge 1 ] && [ "$sys" -ge 1 ] && [ "$all" -eq $((sys + ca)) ] \
    || die "/tmp/ca-bundle.crt holds $all certificates, expected the system bundle's $sys plus the mounted CA's $ca"
  echo "  oidc: httpx, aiohttp and requests trust the private CA, and the bundle keeps all $sys public CAs"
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
  # webSearch: the search the chat's web search runs, as the admin.
  got="$(api "$a" -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -d '{"queries":["swarm"]}' http://localhost:8080/api/v1/retrieval/process/web/search)"
  json "$a" '.items[]?.title' <<<"$got" | grep -xF 'owui-e2e search result' >/dev/null \
    || die "Open WebUI's web search did not return the mock SearXNG's result: $got"
  logs="$(docker service logs owui-e2e-mock-searxng 2>&1)"
  grep -F 'MOCK-SEARXNG GET /search?q=swarm&format=json' <<<"$logs" >/dev/null \
    || die "the mock SearXNG never saw Open WebUI's JSON search: $logs"
  echo "  backend: a web search returns the result Open WebUI fetched from the mock SearXNG"
  attached="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "$a")"
  for net in owui-e2e-extra-a owui-e2e-extra-b; do
    grep -xF "$net" <<<"$attached" >/dev/null || die "the task is not attached to extraNetworks' $net: $(tr '\n' ' ' <<<"$attached")"
  done
  echo "  backend: the task is attached to both extraNetworks overlays"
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

  # Only slot 1 got the admin password, so only it could create the account, and there is one.
  slot_of() { docker inspect -f '{{index .Config.Labels "com.docker.swarm.task.name"}}' "$1" | awk -F. '{print $(NF-1)}'; }
  for c in "$a" "$b"; do
    if [ "$(slot_of "$c")" = 1 ]; then
      pid1_env "$c" | grep -xF "WEBUI_ADMIN_PASSWORD=$PASSWORD" >/dev/null || die "the task in slot 1 lacks WEBUI_ADMIN_PASSWORD"
    elif pid1_env "$c" | grep -E '^WEBUI_ADMIN_PASSWORD=' >/dev/null; then
      die "the task in slot $(slot_of "$c") was given WEBUI_ADMIN_PASSWORD"
    fi
  done
  if { docker service inspect "$svc"; docker inspect "$a" "$b"; } | grep -F -- "$PASSWORD" >/dev/null; then
    die "the admin password appears in docker inspect"
  fi
  got="$(docker exec "$(cid_of owui-e2e-pgvector)" psql -U postgres -d openwebui -tAc 'SELECT count(*), min(role) FROM "user"')"
  [ "$got" = "1|admin" ] || die "expected one admin account, got '$got'"
  echo "  scaled: only slot 1 had the admin password, and there is exactly one account"

  # One database and one signing key: a token minted by one task is accepted by the other.
  got="$(api "$b" -H "Authorization: Bearer $token" http://localhost:8080/api/v1/auths/)"
  [ "$(json "$b" '.email // empty' <<<"$got")" = "$EMAIL" ] || die "the other task rejects the first task's session: $got"
  echo "  scaled: a session made on one task is valid on the other"

  # One file store: uploaded through one task, downloaded through the other, whose own data
  # directory never saw it.
  up="$(upload)"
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

if [ "$case" = "upgrade" ]; then
  # Runs `swarmcli charts upgrade` itself, so it needs $SWARMCLI, as scripts/e2e-test.sh exports
  # it. The same values with the fixture's old tag dropped: the chart's appVersion.
  SWARMCLI="${SWARMCLI:-swarmcli}"
  chart="$(cd "$dir" && pwd)"
  app="$(sed -n 's/^appVersion: *"\(.*\)"$/\1/p' "$chart/Chart.yaml")"
  from="$(sed -n 's/^  tag: *"\(.*\)"$/\1/p' "$chart/ci/upgrade-values.yaml")"
  image() { docker service inspect -f '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$svc"; }
  old="$(image)"
  case "$old" in *:"$from"|*:"$from"@*) ;; *) die "the release does not run the fixture's image.tag $from: $old" ;; esac
  before="$(docker service ps -q --no-trunc --filter desired-state=running "$svc" | sort)"
  extra="$(mktemp)"
  trap 'rm -f "$extra"' EXIT
  printf 'image:\n  tag: ""\n' >"$extra"
  out="$("$SWARMCLI" charts upgrade "$release" "$chart" -f "$chart/ci/upgrade-values.yaml" -f "$extra" --wait --timeout 12m 2>&1)" \
    || die "the upgrade to $app did not roll out: $out"
  case "$(image)" in *:"$app"|*:"$app"@*) ;; *) die "the service does not run $app after the upgrade: $(image)" ;; esac
  serving
  after="$(docker service ps -q --no-trunc --filter desired-state=running "$svc" | sort)"
  [ "$(grep -c . <<<"$after")" = 2 ] && [ -z "$(comm -12 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))" ] \
    || die "the upgrade did not replace both tasks (before: $(tr '\n' ' ' <<<"$before"); after: $(tr '\n' ' ' <<<"$after"))"
  # Only the new task in slot 1 ran Alembic: filter the service's log to the new tasks.
  logs="$(docker service logs --no-trunc "$svc" 2>&1)"
  migrators="$(grep -F 'Running upgrade' <<<"$logs" | awk '{print $1}' | grep -F -f <(printf '%s\n' "$after") | sort -u || true)"
  [ "$(printf '%s\n' "$migrators" | grep -c . || true)" = 1 ] || die "expected one new task to migrate, got: $(tr '\n' ' ' <<<"$migrators")"
  case "$migrators" in "$svc".1.*) ;; *) die "the migrating task is not slot 1: $migrators" ;; esac
  n="$(grep -F "$migrators" <<<"$logs" | grep -cF 'Running upgrade' || true)"
  echo "  upgrade: $from -> $app replaced both tasks, and only slot 1 applied the $n migration(s)"
  for c in "$a" "$b"; do
    got="$(api "$c" -H "Authorization: Bearer $token" http://localhost:8080/api/v1/auths/)"
    [ "$(json "$c" '.email // empty' <<<"$got")" = "$EMAIL" ] || die "after the upgrade a task rejects the session made before it: $got"
  done
  echo "  upgrade: the session made before the upgrade is valid on both new tasks"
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
