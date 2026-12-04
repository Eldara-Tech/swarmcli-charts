#!/usr/bin/env bash
#
# e2e setup for the open-webui chart. scripts/e2e-test.sh runs this BEFORE `swarmcli charts
# install`, once per fixture:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# It provisions the external prerequisites swarmcli validates but never creates:
#   * every secret the chart can mount, with dummy values (an unreferenced one is inert);
#   * the persistence node label, and traefik-public;
#   * postgres: PostgreSQL 18 (owui-e2e-postgres) on postgres-net, whose password is full of
#     URL delimiters, so only a percent-encoded DATABASE_URL can log in;
#   * scaled, upgrade: a pgvector PostgreSQL (owui-e2e-pgvector) on postgres-net, set up the
#     way the README tells operators to: a superuser creates the extension, Open WebUI logs in
#     as a plain owner role; and SeaweedFS (owui-e2e-s3) on owui-e2e-s3 with the bucket created;
#   * oidc: a stub OpenID provider (owui-e2e-idp) on traefik-public, over https with a
#     certificate from a private CA generated here, and that CA as the open_webui_ca_bundle
#     Swarm config;
#   * backend: a mock Ollama (owui-e2e-mock-ollama, ci/mock-ollama.js) on owui-e2e-backend,
#     a mock SearXNG (owui-e2e-mock-searxng, ci/mock-searxng.js) on owui-e2e-search, and the
#     extraNetworks overlays owui-e2e-extra-a and owui-e2e-extra-b;
#   * edge: the traefik chart as a real edge (scripts/e2e-edge/traefik-edge.sh);
#   * bind-mount: the host directory.
# ci/e2e-teardown.sh removes everything created here except the shared traefik-public.
#
# INVARIANT: the database password, the S3 keys, the client secret, the admin password and the
# Hugging Face token below equal what ci/e2e-check.sh expects; this hook owns both sides.
#
# Idempotent: safe to re-run after a crashed run (every step tolerates "already exists").
set -euo pipefail

dir="$2"
case="$3"
DBPW='p@ss/w:rd#e2e'                 # == ci/e2e-check.sh; @ / : # all split a raw URL
S3_KEY=owui-e2e
S3_SECRET=owui-e2e-s3-secret
PASSWORD='owui-e2e-Passw0rd'          # == ci/e2e-check.sh; admin.enabled's first administrator
HF_TOKEN='hf_owuiE2eDummyToken'       # == ci/e2e-check.sh; distinctive, for "absent from docker inspect"
CURL_IMAGE=curlimages/curl:8.23.0

secret() {
  docker secret inspect "$1" >/dev/null 2>&1 || printf '%s' "$2" | docker secret create "$1" - >/dev/null
}
secret open_webui_secret_key 'owui-e2e-session-signing-key'
secret open_webui_db_password "$DBPW"
secret open_webui_s3_access_key_id "$S3_KEY"
secret open_webui_s3_secret_access_key "$S3_SECRET"
secret open_webui_redis_password owui-e2e-redis
secret open_webui_openai_api_key owui-e2e-openai
# Distinctive, so ci/e2e-check.sh's "absent from docker inspect" cannot match anything else.
secret open_webui_oidc_client_secret 'sw4rm-owui-oidc-e2e-secret'
secret open_webui_admin_password "$PASSWORD"
secret open_webui_hf_token "$HF_TOKEN"

node="$(docker node ls --format '{{.ID}} {{.Self}}' 2>/dev/null | awk '$2=="true"{print $1; exit}')"
[ -n "$node" ] || node="$(docker node ls -q 2>/dev/null | sed -n 1p)"
[ -n "$node" ] && docker node update --label-add open-webui-data=true "$node" >/dev/null
docker network create --driver overlay --attachable traefik-public >/dev/null 2>&1 || true

# Wait for a throwaway service's task to run (an image pull), bounded so a missing image fails
# here rather than at the CI job's own timeout.
wait_running() {
  local state=""
  for _ in $(seq 1 60); do
    state="$(docker service ps "$1" --filter desired-state=running --format '{{.CurrentState}}' 2>/dev/null | sed -n 1p)"
    case "$state" in Running*) return 0 ;; esac
    sleep 3
  done
  echo "  FAIL: $1 never started (last state: '${state:-none}')"
  docker service ps "$1" --no-trunc 2>/dev/null | sed 's/^/    /' || true
  return 1
}
cid_of() { docker ps -q -f "label=com.docker.swarm.service.name=$1" | sed -n 1p; }
# pg_isready over TCP, not the socket: during first init the entrypoint's temporary server
# listens on the socket only, so a socket probe reports ready while initdb is still running.
wait_pg() { # $1 service  $2 user  $3 database
  for _ in $(seq 1 40); do
    cid="$(cid_of "$1")"
    if [ -n "$cid" ] && docker exec "$cid" pg_isready -h 127.0.0.1 -U "$2" -d "$3" >/dev/null 2>&1; then
      return 0
    fi
    sleep 3
  done
  echo "  FAIL: $1 never accepted connections"
  return 1
}

if [ "$case" = "bind-mount" ]; then
  # == ci/bind-mount-values.yaml. Created from a throwaway container: Docker creates a missing
  # bind source, as root, which the image (root) can write.
  docker run --rm -v /tmp/open-webui-e2e/data:/data busybox:1.37 true >/dev/null
fi

if [ "$case" = "postgres" ]; then
  docker network create --driver overlay --attachable postgres-net >/dev/null 2>&1 || true
  docker service rm owui-e2e-postgres >/dev/null 2>&1 || true
  docker service create --detach --name owui-e2e-postgres --network postgres-net \
    --env POSTGRES_DB=openwebui --env POSTGRES_USER=openwebui --env POSTGRES_PASSWORD="$DBPW" \
    postgres:18 >/dev/null
  wait_running owui-e2e-postgres
  wait_pg owui-e2e-postgres openwebui openwebui
fi

if [ "$case" = "scaled" ] || [ "$case" = "upgrade" ]; then
  docker network create --driver overlay --attachable postgres-net >/dev/null 2>&1 || true
  docker network create --driver overlay --attachable owui-e2e-s3 >/dev/null 2>&1 || true
  docker service rm owui-e2e-pgvector owui-e2e-s3 >/dev/null 2>&1 || true
  docker service create --detach --name owui-e2e-pgvector --network postgres-net \
    --env POSTGRES_USER=postgres --env POSTGRES_PASSWORD=owui-e2e-superuser \
    pgvector/pgvector:pg18 >/dev/null
  # SeaweedFS turns AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY into its only identity and then
  # enforces signatures (charts/airbyte's hook uses it the same way).
  docker service create --detach --name owui-e2e-s3 --network owui-e2e-s3 \
    --env AWS_ACCESS_KEY_ID="$S3_KEY" --env AWS_SECRET_ACCESS_KEY="$S3_SECRET" \
    chrislusf/seaweedfs:4.47 server -s3 >/dev/null
  wait_running owui-e2e-pgvector
  wait_running owui-e2e-s3
  wait_pg owui-e2e-pgvector postgres postgres
  # The README's recipe: a plain role that owns its database, and the extension created by the
  # superuser, because pgvector is not a trusted extension.
  cid="$(cid_of owui-e2e-pgvector)"
  docker exec "$cid" psql -v ON_ERROR_STOP=1 -U postgres -q \
    -c "CREATE ROLE openwebui LOGIN PASSWORD '$DBPW'" \
    -c "CREATE DATABASE openwebui OWNER openwebui" >/dev/null
  docker exec "$cid" psql -v ON_ERROR_STOP=1 -U postgres -d openwebui -q \
    -c "CREATE EXTENSION vector" >/dev/null
  # Open WebUI never creates its bucket. SeaweedFS answers once its S3 gateway is up.
  got=""
  for _ in $(seq 1 40); do
    got="$(docker run --rm --network owui-e2e-s3 "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' --max-time 5 \
      --aws-sigv4 'aws:amz:us-east-1:s3' --user "$S3_KEY:$S3_SECRET" -X PUT http://owui-e2e-s3:8333/open-webui 2>/dev/null || true)"
    case "$got" in 200|409) break ;; esac
    sleep 3
  done
  case "$got" in 200|409) ;; *) echo "  FAIL: could not create the open-webui bucket on SeaweedFS (last: '$got')"; exit 1 ;; esac
fi

# A stub OpenID provider on traefik-public: nginx serving a discovery document and an empty key
# set over https, with a certificate from a private CA generated here, which reaches Open WebUI
# as the open_webui_ca_bundle config. So discovery, and with it the login redirect, works only
# if Open WebUI trusts that CA. Nobody logs in, so the token and userinfo endpoints never
# answer, but they are named. The discovery URL must equal ci/oidc-values.yaml's
# oidc.providerUrl. The config is recreated every run: it is immutable, and one left over from
# an earlier run would name a CA the new certificate does not come from. The PEMs travel
# base64-encoded in the stub's environment (charts/vaultwarden's hook does the same).
if [ "$case" = "oidc" ]; then
  iss=https://owui-e2e-idp:8443/realms/e2e
  discovery="{\"issuer\":\"$iss\",\"authorization_endpoint\":\"$iss/protocol/openid-connect/auth\",\"token_endpoint\":\"$iss/protocol/openid-connect/token\",\"userinfo_endpoint\":\"$iss/protocol/openid-connect/userinfo\",\"jwks_uri\":\"$iss/protocol/openid-connect/certs.json\",\"response_types_supported\":[\"code\"],\"subject_types_supported\":[\"public\"],\"id_token_signing_alg_values_supported\":[\"RS256\"]}"
  tls="$(mktemp -d)"
  trap 'rm -rf "$tls"' EXIT
  printf '[req]\ndistinguished_name=dn\nx509_extensions=v3\nprompt=no\n[dn]\nCN=open-webui e2e CA\n[v3]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n' >"$tls/ca.cnf"
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:owui-e2e-idp\n' >"$tls/idp.ext"
  openssl req -x509 -config "$tls/ca.cnf" -newkey rsa:2048 -nodes -sha256 -days 2 \
    -keyout "$tls/ca.key" -out "$tls/ca.pem" 2>/dev/null
  openssl req -new -newkey rsa:2048 -nodes -sha256 -subj /CN=owui-e2e-idp \
    -keyout "$tls/idp.key" -out "$tls/idp.csr" 2>/dev/null
  openssl x509 -req -sha256 -days 2 -in "$tls/idp.csr" -CA "$tls/ca.pem" -CAkey "$tls/ca.key" \
    -CAcreateserial -extfile "$tls/idp.ext" -out "$tls/idp.pem" 2>/dev/null
  openssl verify -CAfile "$tls/ca.pem" "$tls/idp.pem" >/dev/null \
    || { echo "  FAIL: the stub's certificate does not verify against the CA generated for it"; exit 1; }
  docker config rm open_webui_ca_bundle >/dev/null 2>&1 || true
  docker config create open_webui_ca_bundle "$tls/ca.pem" >/dev/null
  docker service rm owui-e2e-idp >/dev/null 2>&1 || true
  docker service create --detach --name owui-e2e-idp --network traefik-public --env DISCOVERY="$discovery" \
    --env CERT_B64="$(base64 <"$tls/idp.pem" | tr -d '\n')" --env KEY_B64="$(base64 <"$tls/idp.key" | tr -d '\n')" \
    nginx:1.30.8-alpine sh -c 'd=/www/realms/e2e && mkdir -p "$d/.well-known" "$d/protocol/openid-connect" &&
      printf "%s" "$DISCOVERY" > "$d/.well-known/openid-configuration" &&
      printf "{\"keys\":[]}" > "$d/protocol/openid-connect/certs.json" &&
      printf "%s" "$CERT_B64" | base64 -d > /etc/nginx/idp.pem && printf "%s" "$KEY_B64" | base64 -d > /etc/nginx/idp.key &&
      printf "events {}\nhttp { server { listen 8443 ssl; ssl_certificate /etc/nginx/idp.pem; ssl_certificate_key /etc/nginx/idp.key; root /www; default_type application/json; } }\n" > /etc/nginx/nginx.conf &&
      exec nginx -g "daemon off;"' >/dev/null
  # -k: this only waits for it to serve. Whether the CA is trusted is Open WebUI's to prove.
  got=""
  for _ in $(seq 1 40); do
    got="$(docker run --rm --network traefik-public "$CURL_IMAGE" -sk -o /dev/null -w '%{http_code} %{content_type}' \
      --max-time 5 "$iss/.well-known/openid-configuration" 2>/dev/null || true)"
    [ "$got" = "200 application/json" ] && break
    sleep 3
  done
  [ "$got" = "200 application/json" ] || { echo "  FAIL: the stub OpenID provider never served its discovery document (last: '$got')"; exit 1; }
fi

if [ "$case" = "backend" ]; then
  docker network create --driver overlay --attachable owui-e2e-backend >/dev/null 2>&1 || true
  docker service rm owui-e2e-mock-ollama >/dev/null 2>&1 || true
  docker config rm owui-e2e-mock-ollama >/dev/null 2>&1 || true
  docker config create owui-e2e-mock-ollama "$dir/ci/mock-ollama.js" >/dev/null
  docker service create --detach --name owui-e2e-mock-ollama --network owui-e2e-backend \
    --config source=owui-e2e-mock-ollama,target=/mock.js node:22-alpine node /mock.js >/dev/null
  for net in owui-e2e-search owui-e2e-extra-a owui-e2e-extra-b; do
    docker network create --driver overlay --attachable "$net" >/dev/null 2>&1 || true
  done
  docker service rm owui-e2e-mock-searxng >/dev/null 2>&1 || true
  docker config rm owui-e2e-mock-searxng >/dev/null 2>&1 || true
  docker config create owui-e2e-mock-searxng "$dir/ci/mock-searxng.js" >/dev/null
  docker service create --detach --name owui-e2e-mock-searxng --network owui-e2e-search \
    --config source=owui-e2e-mock-searxng,target=/mock.js node:22-alpine node /mock.js >/dev/null
  wait_running owui-e2e-mock-ollama
  wait_running owui-e2e-mock-searxng
fi

if [ "$case" = "edge" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  edge_up
fi
