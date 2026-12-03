#!/usr/bin/env bash
#
# e2e setup for the searxng chart. scripts/e2e-test.sh runs this BEFORE `swarmcli charts
# install`, once per fixture:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# It provisions what swarmcli validates but never creates:
#   * the secret key, with a dummy value;
#   * traefik-public;
#   * limiter: searxng-net with the subnet ci/limiter-values.yaml passes (swarmcli would
#     otherwise create it with whatever subnet Docker picks);
#   * edge: the traefik chart as a real edge (scripts/e2e-edge/traefik-edge.sh).
# ci/e2e-teardown.sh removes everything created here except the shared traefik-public.
#
# INVARIANT: the key below equals what ci/e2e-check.sh expects; this hook owns both sides.
#
# Idempotent: safe to re-run after a crashed run.
set -euo pipefail

dir="$2"
case="$3"
KEY='sxng-e2e-secret-key-0123456789'   # == ci/e2e-check.sh

docker secret inspect searxng_secret_key >/dev/null 2>&1 \
  || printf '%s' "$KEY" | docker secret create searxng_secret_key - >/dev/null
docker network create --driver overlay --attachable traefik-public >/dev/null 2>&1 || true

if [ "$case" = "limiter" ]; then
  # == limiter.passIps. A searxng-net left by an earlier case has another subnet.
  for _ in $(seq 1 10); do
    docker network rm searxng-net >/dev/null 2>&1 || true
    docker network inspect searxng-net >/dev/null 2>&1 || break
    sleep 1
  done
  docker network create --driver overlay --attachable --subnet 10.231.0.0/24 searxng-net >/dev/null
fi

if [ "$case" = "edge" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  edge_up
fi
