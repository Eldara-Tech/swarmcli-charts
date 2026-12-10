#!/usr/bin/env bash
#
# e2e smoke check for the ragflow chart. scripts/e2e-test.sh runs this after the release
# converged:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# Convergence proves little here: RAGFlow's ping answers before anything is written. So it
# drives the web app's own API through the published port, as a browser would:
#   * GET /api/v1/system/healthz reports the database, kvrocks, Elasticsearch, the object store
#     and NATS all "ok", reached at the addresses the chart set through RAGFLOW_*;
#   * sign-up is off (registration.enabled: false);
#   * the superuser signs in to the admin API with the ragflow_admin_password secret, creates a
#     user, and that user signs in to the web app's API;
#   * the user creates a dataset, uploads a document and downloads it back byte for byte, which
#     writes a metadata row and an object;
#   * no credential appears in `docker service inspect` of RAGFlow.
# Per fixture:
#   * embedded: kvrocks runs as uid 999, not root;
#   * external: the object landed in the configured bucket under the configured prefix, and
#     kvrocks.db took effect (keys in Redis database 2, none in RAGFlow's default 1).
#
# INVARIANT: the passwords below equal ci/e2e-setup.sh's.
set -euo pipefail

release="$1"
case="$3"
ADMIN_PW='rf-e2e-Admin!pw'
S3_KEY=ragflowe2e
S3_SECRET=ragflowe2esecret0123456789
REDIS_PW=rfe2eredispw
USER_EMAIL=e2e@example.com
USER_PW='rf-e2e-User!pw'
# RAGFlow's clients send a password as RSA(base64(password)), and the server stores the superuser
# as a hash over base64(password). A value that does not decrypt is taken as it is, so sending
# base64(password) matches without the server's RSA key, for the superuser and for a user
# created the same way.
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
# == ci/embedded-values.yaml / ci/external-values.yaml publish.port
BASE=http://127.0.0.1:18412
CURL_IMAGE=curlimages/curl:8.23.0

# Only these fixtures publish the web app; the others are checked by convergence alone.
case "$case" in
  embedded|external) ;;
  *) echo "  $case: no published port, convergence only"; exit 0 ;;
esac

fail=0
note() { echo "  $*"; }
bad() { echo "  FAIL: $*"; fail=1; }
# curl from the swarm node's own network namespace, where the published port listens. Only an
# upload reads stdin (api_in), so no other call can swallow the caller's.
api() { docker run --rm --network host "$CURL_IMAGE" -sS --max-time 60 "$@"; }
api_in() { docker run --rm -i --network host "$CURL_IMAGE" -sS --max-time 60 "$@"; }
# The token RAGFlow returns in the Authorization response header of a login.
# awk reads to the end: one that exits at the match breaks the pipe under pipefail.
token() { tr -d '\r' | awk 'tolower($1) == "authorization:" && t == "" { t = $2 } END { print t }'; }
cid_of() { docker ps -q -f "label=com.docker.swarm.service.name=$1" | sed -n 1p; }

pong=""
for _ in $(seq 1 36); do
  pong="$(api "$BASE/api/v1/system/ping" 2>/dev/null || true)"
  [ "$pong" = pong ] && break
  sleep 5
done
[ "$pong" = pong ] || { bad "GET /api/v1/system/ping on the published port answered '$pong'"; exit 1; }
note "ping: pong through nginx on the published port"

health=""
for _ in $(seq 1 24); do
  health="$(api "$BASE/api/v1/system/healthz" 2>/dev/null || true)"
  [ "$(jq -r '.status // empty' <<<"$health" 2>/dev/null)" = ok ] && break
  sleep 5
done
if [ "$(jq -r '.status // empty' <<<"$health" 2>/dev/null)" = ok ]; then
  note "healthz: $(jq -c 'del(._meta)' <<<"$health")"
else
  bad "healthz did not report every component ok: $health"
fi

cfg="$(api "$BASE/api/v1/system/config")"
if [ "$(jq -r '.data.registerEnabled' <<<"$cfg")" = false ]; then
  note "sign-up: off"
else
  bad "registerEnabled is not false: $cfg"
fi

admin="$(api -i -H 'Content-Type: application/json' \
  -d "$(jq -nc --arg e admin@ragflow.io --arg p "$(b64 "$ADMIN_PW")" '{email: $e, password: $p}')" \
  "$BASE/api/v1/admin/login" | token)"
[ -n "$admin" ] || { bad "the superuser could not sign in with the ragflow_admin_password secret"; exit 1; }
note "admin: signed in with the secret's password"

# A rerun of the case on a kept volume finds the user already there.
created="$(api -H "Authorization: $admin" -H 'Content-Type: application/json' \
  -d "$(jq -nc --arg u "$USER_EMAIL" --arg p "$(b64 "$USER_PW")" '{username: $u, password: $p, role: "user"}')" \
  "$BASE/api/v1/admin/users")"
case "$(jq -r '.code' <<<"$created")/$(jq -r '.message' <<<"$created")" in
  0/*|*already\ exists*) ;;
  *) bad "the admin API refused to create $USER_EMAIL: $created" ;;
esac

user="$(api -i -H 'Content-Type: application/json' \
  -d "$(jq -nc --arg e "$USER_EMAIL" --arg p "$(b64 "$USER_PW")" '{email: $e, password: $p}')" \
  "$BASE/api/v1/auth/login" | token)"
[ -n "$user" ] || { bad "$USER_EMAIL could not sign in"; exit 1; }
note "user: $USER_EMAIL created by the admin API and signed in"

# A dataset must name its parsing mode: built-in (1) with the general parser ("naive").
ds="$(api -H "Authorization: $user" -H 'Content-Type: application/json' \
  -d "{\"name\": \"e2e-$(date +%s)\", \"parse_type\": 1, \"parser_id\": \"naive\"}" "$BASE/api/v1/datasets")"
ds_id="$(jq -r '.data.id // empty' <<<"$ds")"
[ -n "$ds_id" ] || { bad "creating a dataset failed: $ds"; exit 1; }

content="ragflow chart e2e $(date +%s)"
up="$(printf '%s\n' "$content" | api_in -H "Authorization: $user" -F 'file=@-;filename=e2e.txt' \
  "$BASE/api/v1/datasets/$ds_id/documents")"
doc_id="$(jq -r 'first(.data | .. | objects | select(has("id")) | .id) // empty' <<<"$up")"
[ -n "$doc_id" ] || { bad "uploading a document failed: $up"; exit 1; }
got="$(api -H "Authorization: $user" "$BASE/api/v1/datasets/$ds_id/documents/$doc_id")"
if [ "$got" = "$content" ]; then
  note "document: uploaded to dataset $ds_id and downloaded back unchanged"
else
  bad "the downloaded document differs: got '$got', want '$content'"
fi

insp="$(docker service inspect "${release}_ragflow")"
leaked=0
for v in "$ADMIN_PW" "$S3_SECRET" "$REDIS_PW" rf-e2e-es-pw rf-e2e-session-signing-key; do
  case "$insp" in *"$v"*) leaked=1 ;; esac
done
if [ "$leaked" -eq 0 ]; then note "inspect: no credential in RAGFlow's service spec"; else bad "a credential is in docker service inspect ${release}_ragflow"; fi

case "$case" in
  embedded)
    uid="$(docker exec "$(cid_of "${release}_kvrocks")" id -u)"
    if [ "$uid" = 999 ]; then note "kvrocks: runs as uid 999"; else bad "kvrocks runs as uid '$uid', not 999"; fi
    ;;
  external)
    listing="$(docker exec "$(cid_of ragflow-e2e_s3)" curl -s --max-time 10 --aws-sigv4 'aws:amz:us-east-1:s3' \
      --user "$S3_KEY:$S3_SECRET" 'http://127.0.0.1:9002/ragflow-e2e?list-type=2&prefix=datasets/')"
    case "$listing" in
      *"<Key>datasets/"*) note "storage: the object is in bucket ragflow-e2e under prefix datasets/" ;;
      *) bad "no object under datasets/ in bucket ragflow-e2e: $listing" ;;
    esac
    rc="$(cid_of ragflow-e2e-redis)"
    db2="$(docker exec -e REDISCLI_AUTH="$REDIS_PW" "$rc" redis-cli -p 6380 -n 2 dbsize)"
    db1="$(docker exec -e REDISCLI_AUTH="$REDIS_PW" "$rc" redis-cli -p 6380 -n 1 dbsize)"
    if [ "$db2" -gt 0 ] && [ "$db1" -eq 0 ]; then
      note "kvrocks.db: $db2 keys in Redis database 2, none in 1"
    else
      bad "kvrocks.db: Redis database 2 holds '$db2' keys and database 1 '$db1'; want >0 and 0"
    fi
    ;;
esac

exit "$fail"
