#!/usr/bin/env bash
#
# e2e teardown for the open-webui chart. scripts/e2e-test.sh runs this AFTER the release is
# uninstalled (best-effort; errors ignored):
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# It removes exactly what ci/e2e-setup.sh created, and leaves the shared traefik-public and
# postgres-net overlays (other charts' hooks use them).
set -uo pipefail

dir="$2"
case="$3"

if [ "$case" = "edge" ]; then
  . "$dir/../../scripts/e2e-edge/traefik-edge.sh"
  edge_down
fi

case "$case" in
  default)  docker volume rm owui-e2e-backup >/dev/null 2>&1 || true ;;
  postgres) docker service rm owui-e2e-postgres >/dev/null 2>&1 || true ;;
  scaled|upgrade) docker service rm owui-e2e-pgvector owui-e2e-s3 >/dev/null 2>&1 || true ;;
  oidc)
    docker service rm owui-e2e-idp >/dev/null 2>&1 || true
    docker config rm open_webui_ca_bundle >/dev/null 2>&1 || true
    ;;
  backend)
    docker service rm owui-e2e-mock-ollama owui-e2e-mock-searxng >/dev/null 2>&1 || true
    docker config rm owui-e2e-mock-ollama owui-e2e-mock-searxng >/dev/null 2>&1 || true
    ;;
esac
# The overlays this hook owns. One can linger "in use" for a moment after its service goes.
for net in owui-e2e-s3 owui-e2e-backend owui-e2e-search owui-e2e-extra-a owui-e2e-extra-b; do
  case "$case/$net" in scaled/owui-e2e-s3|upgrade/owui-e2e-s3|backend/*) ;; *) continue ;; esac
  for _ in $(seq 1 10); do
    docker network rm "$net" >/dev/null 2>&1 && break
    sleep 1
  done
done

for s in open_webui_secret_key open_webui_db_password open_webui_s3_access_key_id \
         open_webui_s3_secret_access_key open_webui_redis_password open_webui_openai_api_key \
         open_webui_oidc_client_secret open_webui_admin_password open_webui_hf_token; do
  docker secret rm "$s" >/dev/null 2>&1 || true
done

node="$(docker node ls --format '{{.ID}} {{.Self}}' 2>/dev/null | awk '$2=="true"{print $1; exit}')"
[ -n "$node" ] || node="$(docker node ls -q 2>/dev/null | sed -n 1p)"
[ -n "$node" ] && docker node update --label-rm open-webui-data "$node" >/dev/null 2>&1 || true

# bind-mount: the host directory is root-owned, so remove it from a throwaway root container.
if [ "$case" = "bind-mount" ]; then
  docker run --rm -v /tmp:/host-tmp busybox:1.37 sh -c 'rm -rf /host-tmp/open-webui-e2e' >/dev/null 2>&1 || true
fi

exit 0
