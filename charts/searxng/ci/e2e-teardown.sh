#!/usr/bin/env bash
#
# e2e teardown for the searxng chart. scripts/e2e-test.sh runs this AFTER the release is
# uninstalled (best-effort; errors ignored):
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# It removes what ci/e2e-setup.sh created, and searxng-net, which swarmcli creates on install;
# the shared traefik-public stays.
set -uo pipefail

dir="$2"
case="$3"

if [ "$case" = "edge" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  edge_down
fi

# The overlay can linger "in use" for a moment after the stack goes.
for _ in $(seq 1 10); do
  docker network rm searxng-net >/dev/null 2>&1 && break
  docker network inspect searxng-net >/dev/null 2>&1 || break
  sleep 1
done
docker secret rm searxng_secret_key >/dev/null 2>&1 || true

exit 0
