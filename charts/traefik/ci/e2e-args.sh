#!/usr/bin/env bash
#
# Extra `swarmcli charts install` arguments for the traefik chart's e2e, one per line.
# scripts/e2e-test.sh runs this after ci/e2e-setup.sh, once per fixture:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
#
# Some GitHub-hosted runners hold 127.0.0.2:443 from boot (actions/runner-images#15496), and
# any listener on a port makes a host-mode publish of it fail. There, and only there, HTTPS is
# published on :8443 instead; ci/e2e-check.sh uses no host port. ci/render-check.sh covers the
# default ports. An ingress-mode port is not bound that way and needs no change.
set -euo pipefail

[ "$3" != ingress-ports ] || exit 0
command -v ss >/dev/null 2>&1 || exit 0

# The previous fixture's traefik may still be letting go of the port, so look for 10 seconds.
for _ in $(seq 1 10); do
  [ -n "$(ss -Hltn 'sport = :443')" ] || exit 0
  sleep 1
done
echo "   note: port 443 is taken on this machine; publishing HTTPS on :8443 instead" >&2
printf '%s\n' --set 'ports[1].target=443' --set 'ports[1].published=8443'
