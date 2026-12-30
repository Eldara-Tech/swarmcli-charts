#!/usr/bin/env bash
#
# Single sign-on for the `oidc` cases, against a real Keycloak: sourced by ci/e2e-setup.sh
# (sso_idp_up) and by ci/e2e-check.sh and ci/e2e-check-distributed.sh (sso_realm_up,
# sso_console_ready, sso_sign_in, sso_proxy_log). It defines functions only. Each prints what went wrong and returns non-zero.
#
# A redirect to the provider proves little: RustFS 1.1.0 redirected correctly and then refused
# every login at the callback (rustfs/rustfs#10808), with this suite green. So the check signs
# a user in as a browser does and uses the credentials the login returns.
#
# Keycloak answers 404 for the discovery document of a realm it does not have, which RustFS
# never retries, so creating the realm later is what console.oidc.selfHeal has to notice.

SSO_IDP=rustfs-e2e-idp
SSO_ISSUER="http://$SSO_IDP:8080/realms/e2e"
SSO_ADMIN_PASSWORD=e2e-admin-password
SSO_USER_PASSWORD=e2e-user-password
SSO_CURL_IMAGE="${RUSTFS_E2E_CURL_IMAGE:-curlimages/curl:latest}"

# sso_idp_up <chart dir>: Keycloak without the realm, of the version the keycloak chart runs.
# On traefik-public as well, so that one client container reaches it and the edge.
sso_idp_up() {
  local version got=""
  version="$(sed -n 's/^appVersion: "\(.*\)"$/\1/p' "$1/../keycloak/Chart.yaml")"
  [ -n "$version" ] || { echo "  FAIL: no appVersion in the keycloak chart"; return 1; }
  docker service rm "$SSO_IDP" >/dev/null 2>&1 || true
  docker service create --detach --name "$SSO_IDP" --network rustfs-net --network traefik-public \
    --env KC_BOOTSTRAP_ADMIN_USERNAME=admin --env KC_BOOTSTRAP_ADMIN_PASSWORD="$SSO_ADMIN_PASSWORD" \
    "quay.io/keycloak/keycloak:$version" start-dev >/dev/null || return 1
  for _ in $(seq 1 60); do
    got="$(docker run --rm --network rustfs-net "$SSO_CURL_IMAGE" -s -o /dev/null -w '%{http_code}' --max-time 5 \
      "http://$SSO_IDP:8080/realms/master/.well-known/openid-configuration" 2>/dev/null || true)"
    got="$got/$(docker run --rm --network rustfs-net "$SSO_CURL_IMAGE" -s -o /dev/null -w '%{http_code}' --max-time 5 \
      "$SSO_ISSUER/.well-known/openid-configuration" 2>/dev/null || true)"
    [ "$got" = "200/404" ] && return 0
    sleep 3
  done
  echo "  FAIL: Keycloak never served its master realm with a 404 for the realm e2e (last: '$got')"
  docker service ps "$SSO_IDP" --no-trunc 2>/dev/null | sed -n '1,4p' | sed 's/^/    /' || true
  docker service logs --tail 20 "$SSO_IDP" 2>&1 | sed 's/^/    /' || true
  return 1
}

# sso_realm <client secret> <callback>: the realm as JSON. The user is in a group named like
# the RustFS policy consoleAdmin, and the client puts the groups in the claim the chart reads
# by default.
sso_realm() {
  jq -n --arg secret "$1" --arg callback "$2" --arg password "$SSO_USER_PASSWORD" '{
    realm: "e2e", enabled: true, sslRequired: "none",
    groups: [{name: "consoleAdmin"}],
    clients: [{
      clientId: "rustfs-e2e", enabled: true, publicClient: false, secret: $secret,
      standardFlowEnabled: true, redirectUris: [$callback],
      attributes: {"pkce.code.challenge.method": "S256"},
      protocolMappers: [{
        name: "groups", protocol: "openid-connect", protocolMapper: "oidc-group-membership-mapper",
        config: {"claim.name": "groups", "full.path": "false", "id.token.claim": "true"}
      }]
    }],
    users: [{
      username: "e2e-user", enabled: true, email: "e2e-user@example.com", emailVerified: true,
      firstName: "E2E", lastName: "User", groups: ["/consoleAdmin"],
      credentials: [{type: "password", value: $password, temporary: false}]
    }]
  }'
}

# sso_realm_up <client secret> <callback>: create the realm, which turns the 404 into a 200.
sso_realm_up() {
  local idp out
  idp="$(docker ps -q -f "label=com.docker.swarm.service.name=$SSO_IDP" | sed -n 1p)"
  [ -n "$idp" ] || { echo "  FAIL: Keycloak has no running task"; return 1; }
  # The password goes in through the environment the container already has.
  # shellcheck disable=SC2016 # expanded by the shell in the container
  out="$(sso_realm "$1" "$2" | docker exec -i "$idp" sh -c 'cd /opt/keycloak/bin &&
    ./kcadm.sh config credentials --config /tmp/kcadm --server http://localhost:8080 --realm master \
      --user "$KC_BOOTSTRAP_ADMIN_USERNAME" --password "$KC_BOOTSTRAP_ADMIN_PASSWORD" &&
    ./kcadm.sh create realms --config /tmp/kcadm -f -' 2>&1)" \
    || { echo "  FAIL: Keycloak did not create the realm e2e:"; sed 's/^/    /' <<<"$out"; return 1; }
}

# sso_console_ready <console host> <edge target> <network>: wait until the edge serves both the
# console and the sign-on endpoints, 8 times in a row. selfHeal has just restarted RustFS, and
# Traefik reads the tasks from Swarm every 15 seconds: until then it has no route to a restarted
# standalone server, or still sends every fourth request to a peer's old task.
sso_console_ready() {
  docker run --rm -i --network "$3" --env HOST="$1" --env EDGE="$2" --entrypoint sh "$SSO_CURL_IMAGE" -s <<'EOS'
row=0
for _ in $(seq 1 90); do
  got=""
  for path in /rustfs/console/ /rustfs/admin/v3/oidc/providers; do
    got="$got $(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --connect-to "$HOST:80:$EDGE:80" "http://$HOST$path")"
  done
  if [ "$got" = " 200 200" ]; then row=$((row + 1)); [ "$row" -lt 8 ] || exit 0; else row=0; sleep 1; fi
done
echo "  FAIL: the edge does not serve the console and the sign-on endpoints on $HOST (last:$got)"
exit 1
EOS
}

# sso_sign_in <console host> <edge target> <network> <n>: sign the user in through the edge,
# from an empty browser each time, and use what the login returns. <n> names this sign-in's
# bucket and access key.
sso_sign_in() {
  docker run --rm -i --network "$3" --env HOST="$1" --env EDGE="$2" --env N="$4" \
    --env PASSWORD="$SSO_USER_PASSWORD" --entrypoint sh "$SSO_CURL_IMAGE" -s <<'EOS'
set -u
fail() { echo "  FAIL: sign-in $N: $*"; exit 1; }
b="http://$HOST"
api="$b/rustfs/admin/v3"
req() { curl -sS --max-time 20 --connect-to "$HOST:80:$EDGE:80" "$@"; }
browser() { req -b /tmp/jar -c /tmp/jar "$@"; }
# RustFS's own message, or, from anything else that answers, the start of what it said.
message() {
  m="$(sed -n 's/.*<Message>\([^<]*\).*/\1/p' "$1" | sed -n 1p)"
  [ -n "$m" ] || m="$(sed -n 1p "$1" | cut -c1-200)"
  echo "$m"
}

# The login button: a redirect to Keycloak's form, which is then sent with the password.
to_idp="$(browser -o /tmp/out -w '%{redirect_url}' "$api/oidc/authorize/default")"
[ -n "$to_idp" ] || fail "the login does not redirect to the provider: $(message /tmp/out)"
form="$(browser "$to_idp" | sed -n 's/.*action="\([^"]*\)".*/\1/p' | sed -n 1p | sed 's/&amp;/\&/g')"
[ -n "$form" ] || fail "Keycloak shows no login form"
callback="$(browser -o /tmp/out -w '%{redirect_url}' --data-urlencode username=e2e-user --data-urlencode "password=$PASSWORD" "$form")"
case "$callback" in "$api/oidc/callback/default?"*code=*) ;; *) fail "Keycloak did not send the user back to the callback with a code" ;; esac

# The same link in a browser that did not start the login is refused.
got="$(req -o /tmp/out -w '%{http_code}' "$callback")"
[ "$got" = 403 ] || fail "the callback in another browser answered $got, expected 403"

got="$(browser -o /tmp/out -w '%{http_code} %{redirect_url}' "$callback")"
case "$got" in "302 $b/rustfs/console/"*) ;; *) fail "the callback answered ${got%% *}, not a redirect into the console: $(message /tmp/out)" ;; esac

# The console reads the session's temporary credentials from the redirect.
field() { printf '%b' "$(echo "${got#* }" | tr '#?&' '\n\n\n' | sed -n "s/^$1=//p" | sed -n 1p | sed 's/+/ /g; s/%/\\x/g')"; }
ak="$(field accessKey)"; sk="$(field secretKey)"; token="$(field sessionToken)"
[ -n "$ak" ] && [ -n "$sk" ] && [ -n "$token" ] || fail "the redirect into the console carries no credentials"
sig=aws:amz:us-east-1:s3
got="$(browser -o /tmp/out -w '%{http_code}' --aws-sigv4 "$sig" --user "$ak:$sk" -H "x-amz-security-token: $token" "$b/")"
[ "$got" = 200 ] || fail "ListBuckets with the login's credentials answered $got: $(message /tmp/out)"

# An access key the user creates for an application works on its own.
key="sso-e2e-key-$N"; secret="sso-e2e-secret-$N-0123456789"
got="$(browser -o /tmp/out -w '%{http_code}' --aws-sigv4 "$sig" --user "$ak:$sk" -H "x-amz-security-token: $token" \
  -H 'Content-Type: application/json' -X PUT --data "{\"accessKey\":\"$key\",\"secretKey\":\"$secret\",\"name\":\"$key\"}" \
  "$api/add-service-accounts")"
[ "$got" = 200 ] || fail "creating an access key as the signed-in user answered $got: $(head -c 300 /tmp/out)"
app() { req --aws-sigv4 "$sig" --user "$key:$secret" "$@"; }
got="$(app -o /tmp/out -w '%{http_code}' -X PUT "$b/sso-e2e-$N")"
[ "$got" = 200 ] || fail "creating a bucket with the user's access key answered $got: $(message /tmp/out)"
echo "signed in $N" >/tmp/object
got="$(app -o /tmp/out -w '%{http_code}' -T /tmp/object "$b/sso-e2e-$N/object")"
[ "$got" = 200 ] || fail "writing an object with the user's access key answered $got: $(message /tmp/out)"
got="$(app -o /tmp/out -w '%{http_code}' "$b/sso-e2e-$N/object")"
[ "$got" = 200 ] && [ "$(cat /tmp/out)" = "signed in $N" ] \
  || fail "reading the object back with the user's access key answered $got: $(message /tmp/out)"
echo "  ok: sign-in $N: Keycloak's form, the callback (refused in another browser), ListBuckets with the login's credentials, and an access key the user created"
EOS
}

# sso_proxy_log <service>: the login proxy logged the callback, without its query: the code and
# the state in it are the login's credentials.
sso_proxy_log() {
  local log
  log="$(docker service logs "$1" 2>&1)"
  grep -E 'GET /rustfs/admin/v3/oidc/callback/default$' <<<"$log" >/dev/null \
    || { echo "  FAIL: $1 logged no callback, so the login did not go through it"; return 1; }
  if grep -E 'code=|state=' <<<"$log" >/dev/null; then echo "  FAIL: $1 logs the login's code or state"; return 1; fi
  echo "  ok: the login went through $1, which logs neither its code nor its state"
}
