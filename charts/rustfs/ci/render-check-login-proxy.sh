#!/usr/bin/env bash
#
# Render assertions for the login proxy, shared by ci/render-check.sh and
# ci/render-check-distributed.sh for the renders with single sign-on on a routed console:
#   $1 = the rendered stack file   $2 = the number of peers (1 = standalone)
#   $3 = http or https, the console's scheme   $4 = console.ingress.host
# Exit 0 = OK. The `oidc` e2e cases sign a user in through it, over http and with the release's
# own names only; this covers https, and the config they cannot tell apart from a working one.
#
# No check pipes into `grep -q` (scripts/lint.sh enforces it): match with `grep … >/dev/null`
# or a here-string.
set -euo pipefail

rendered="${1:?rendered stack file}"
peers="${2:?number of peers}"
scheme="${3:?http or https}"
host="${4:?console host}"

fail=0
bad() { echo "    FAIL(login proxy, $scheme): $*" >&2; fail=1; }
s='.services."rustfs-login-proxy"'
q() { yq -r "$1" "$rendered"; }

[ "$(q "$s")" != "null" ] || { bad "single sign-on on a routed console renders no rustfs-login-proxy service: RustFS 1.1.0 refuses every login without it"; exit 1; }
cfg="$(q "$s.environment.HAPROXY_CFG")"

[ "$(q "$s.image")" = "haproxy:3.4" ] || bad "the image is '$(q "$s.image")', not nodeProxy.image (haproxy:3.4)"
[ "$(q "$s.ports")" = "null" ] || bad "it publishes a port"
[ "$(q "$s.networks | keys | sort | join(\" \")")" = "rustfs-net traefik-public" ] \
  || bad "it joins '$(q "$s.networks | keys | join(" ")")', not network.name and exposure.network"
[ "$(q "[$s.networks[]] | map(select(.aliases != null)) | length")" = "0" ] \
  || bad "it carries a network alias; the store's alias on it would resolve to the proxy as well"

# The routers: exactly these labels, so only the sign-on endpoints leave the console's router.
r="traefik.http.routers.ci-login-$scheme"
want="traefik.constraint-label=traefik-public
traefik.enable=true
$r.entrypoints=$scheme
$r.rule=Host(\`$host\`) && PathPrefix(\`/rustfs/admin/v3/oidc/\`)
$r.service=ci-login"
[ "$scheme" = https ] && want="$want
$r.tls.certresolver=le
$r.tls=true"
want="$want
traefik.http.services.ci-login.loadbalancer.server.port=8080
traefik.swarm.network=traefik-public"
got="$(q "$s.deploy.labels[]" | LC_ALL=C sort)"
[ "$got" = "$(LC_ALL=C sort <<<"$want")" ] || bad "its labels are not one $scheme router for the sign-on endpoints on $host: $(tr '\n' ' ' <<<"$got")"

# The cookie: RustFS's own name, scope and lifetime, only on the redirect to the provider, and
# never beside one RustFS sent. Secure exactly on https: a browser drops it over http.
secure=""; [ "$scheme" = https ] && secure="; Secure"
for l in 'http-request set-var(txn.path) path' \
         'http-response set-var(txn.state) res.fhdr(location),field(2,?),param(state) if { var(txn.path) -m beg /rustfs/admin/v3/oidc/authorize/ }' \
         "http-response add-header Set-Cookie \"rustfs_oidc_state=%[var(txn.state)]; Path=/rustfs/admin/v3/oidc/callback/default; Max-Age=300; HttpOnly; SameSite=Lax$secure\" if { var(txn.state),length gt 0 } !{ res.hdr(set-cookie) -m sub rustfs_oidc_state= }" \
         'option httpchk GET /health/ready' 'http-check expect status 200' 'bind :8080' 'bind :8405' 'monitor-uri /healthz' \
         'nameserver dns 127.0.0.11:53'; do
  grep -Fx "$l" <<<"$(sed 's/^ *//' <<<"$cfg")" >/dev/null || bad "its config lacks: $l"
done
# The query of a callback is the login's code and state.
if grep -E 'option httplog|%HU|%HQ|%\{?[+Q]*\}?r\b' <<<"$cfg" >/dev/null || ! grep -E '^ *log-format .*%HPO' <<<"$cfg" >/dev/null; then
  bad "it logs more of a request than its path"
fi

# Every peer by its task's own address, and in distributed mode the callback to the peer that
# started the login.
if [ "$peers" = 1 ]; then
  want='server rustfs tasks.ci_rustfs:9001 check port 9000'
  if grep -E '^ *cookie ' <<<"$cfg" >/dev/null; then bad "a persistence cookie is set for one server"; fi
else
  want="$(for n in $(seq 1 "$peers"); do echo "server rustfs-$n tasks.ci_rustfs-$n:9001 cookie $n check port 9000"; done)"
  attr=""; [ "$scheme" = https ] && attr=" secure"
  grep -Ex " *cookie rustfs_login_peer insert indirect nocache httponly$attr" <<<"$cfg" >/dev/null \
    || bad "nothing sends a login's callback to the peer that started it"
fi
[ "$(grep -E '^ *server ' <<<"$cfg" | sed 's/^ *//')" = "$want" ] \
  || bad "its servers are not exactly every peer's console port, checked for readiness: $(grep -E '^ *server ' <<<"$cfg" | sed 's/^ *//' | tr '\n' ';')"

exit "$fail"
