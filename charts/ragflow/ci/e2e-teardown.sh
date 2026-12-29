#!/usr/bin/env bash
#
# e2e teardown for the ragflow chart. scripts/e2e-test.sh runs this AFTER the release is
# uninstalled (and before a case, to clean up a crashed run), so it must be idempotent and
# must never fail:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# It removes exactly what ci/e2e-setup.sh created, and leaves the shared traefik-public and the
# monitoring overlay swarmcli creates for metrics.enabled.
set -uo pipefail

docker service rm ragflow-e2e-mariadb ragflow-e2e-es ragflow-e2e_s3 ragflow-e2e-redis ragflow-e2e-nats >/dev/null 2>&1 || true
# An overlay can linger "in use" for a moment after its services go.
for n in db es s3 kv nats; do
  for _ in $(seq 1 10); do
    docker network inspect "ragflow-e2e-net-$n" >/dev/null 2>&1 || break
    docker network rm "ragflow-e2e-net-$n" >/dev/null 2>&1 && break
    sleep 1
  done
done

for s in ragflow_admin_password ragflow_secret_key ragflow_connector_key ragflow_db_password \
         ragflow_elastic_password ragflow_s3_access_key ragflow_s3_secret_key ragflow_redis_password \
         ragflow_mysql_exporter_password ragflow_es_exporter_password; do
  docker secret rm "$s" >/dev/null 2>&1 || true
done

node="$(docker node ls --format '{{.ID}} {{.Self}}' 2>/dev/null | awk '$2=="true"{print $1; exit}')"
[ -n "$node" ] || node="$(docker node ls -q 2>/dev/null | sed -n 1p)"
[ -n "$node" ] && docker node update --label-rm ragflow-data "$node" >/dev/null 2>&1 || true

exit 0
