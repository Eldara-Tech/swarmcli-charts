#!/usr/bin/env bash
#
# e2e setup for the ragflow chart. scripts/e2e-test.sh runs this BEFORE `swarmcli charts
# install`, once per fixture:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
# It provisions the external prerequisites swarmcli validates but never creates:
#   * every secret the chart mounts, the exporters' included, with dummy values. The database
#     password holds " and $, which would break a value spliced into RAGFlow's YAML template or
#     a shell line (not ', which the embedded MySQL refuses: its image splices the password
#     into SQL unescaped);
#   * the persistence node label, and traefik-public (default/none fixtures);
#   * external: the five backends ci/external-values.yaml points at, each on a NON-default port
#     and an overlay of its own (ragflow-e2e-net-*), so every address reaches RAGFlow through
#     the RAGFLOW_* overrides: MariaDB 12.3 on 3307 (the mariadb chart's series, with its
#     default utf8mb4 collation as there), Elasticsearch 9.5.5 on 9201 (the elasticsearch
#     chart's), RustFS on 9002 as ragflow-e2e_s3 (a host name with '_') with the ragflow-e2e
#     bucket created, Redis 8.10.1 on 6380 (the redis chart's) and NATS with JetStream on 4223.
# ci/e2e-teardown.sh removes everything created here except the shared traefik-public.
#
# INVARIANT: the passwords and keys below equal what ci/e2e-check.sh expects; this hook owns
# both sides.
#
# Idempotent: safe to re-run after a crashed run (every step tolerates "already exists").
set -euo pipefail

case="$3"
ADMIN_PW='rf-e2e-Admin!pw'           # == ci/e2e-check.sh
# shellcheck disable=SC2016 # a literal $, on purpose
DBPW='rf"e2e$db-pw'
ESPW='rf-e2e-es-pw'
S3_KEY=ragflowe2e                    # == ci/e2e-check.sh
S3_SECRET=ragflowe2esecret0123456789 # == ci/e2e-check.sh
REDIS_PW=rfe2eredispw                # == ci/e2e-check.sh

secret() {
  docker secret inspect "$1" >/dev/null 2>&1 || printf '%s' "$2" | docker secret create "$1" - >/dev/null
}
secret ragflow_admin_password "$ADMIN_PW"
secret ragflow_secret_key 'rf-e2e-session-signing-key'
# 32 bytes, base64: RAGFlow refuses to start on any other connector key.
secret ragflow_connector_key "$(printf '%s' 0123456789abcdef0123456789abcdef | base64)"
secret ragflow_db_password "$DBPW"
secret ragflow_elastic_password "$ESPW"
secret ragflow_s3_access_key "$S3_KEY"
secret ragflow_s3_secret_key "$S3_SECRET"
secret ragflow_redis_password "$REDIS_PW"
# The exporters' own users (metrics.enabled, the embedded case).
secret ragflow_mysql_exporter_password rf-e2e-mysql-exporter   # == ci/e2e-check.sh
secret ragflow_es_exporter_password rf-e2e-es-exporter         # == ci/e2e-check.sh

node="$(docker node ls --format '{{.ID}} {{.Self}}' 2>/dev/null | awk '$2=="true"{print $1; exit}')"
[ -n "$node" ] || node="$(docker node ls -q 2>/dev/null | sed -n 1p)"
[ -n "$node" ] && docker node update --label-add ragflow-data=true "$node" >/dev/null
docker network create --driver overlay --attachable traefik-public >/dev/null 2>&1 || true

[ "$case" = "external" ] || exit 0

# Wait for a throwaway service's task to run (an image pull), bounded so a missing image fails
# here rather than at the CI job's own timeout.
wait_running() {
  local state=""
  for _ in $(seq 1 100); do
    state="$(docker service ps "$1" --filter desired-state=running --format '{{.CurrentState}}' 2>/dev/null | sed -n 1p)"
    case "$state" in Running*) return 0 ;; esac
    sleep 3
  done
  echo "  FAIL: $1 never started (last state: '${state:-none}')"
  docker service ps "$1" --no-trunc 2>/dev/null | sed 's/^/    /' || true
  return 1
}
cid_of() { docker ps -q -f "label=com.docker.swarm.service.name=$1" | sed -n 1p; }

for n in db es s3 kv nats; do
  docker network create --driver overlay --attachable "ragflow-e2e-net-$n" >/dev/null 2>&1 || true
done
docker service rm ragflow-e2e-mariadb ragflow-e2e-es ragflow-e2e_s3 ragflow-e2e-redis ragflow-e2e-nats >/dev/null 2>&1 || true

docker service create --detach --name ragflow-e2e-mariadb --network ragflow-e2e-net-db \
  --env MARIADB_DATABASE=rag_flow --env MARIADB_USER=ragflow --env "MARIADB_PASSWORD=$DBPW" \
  --env MARIADB_RANDOM_ROOT_PASSWORD=1 \
  mariadb:12.3 --port=3307 --max-connections=1000 >/dev/null
docker service create --detach --name ragflow-e2e-es --network ragflow-e2e-net-es \
  --env discovery.type=single-node --env xpack.security.enabled=true \
  --env "ELASTIC_PASSWORD=$ESPW" --env http.port=9201 --env "ES_JAVA_OPTS=-Xms512m -Xmx512m" \
  elasticsearch:9.5.5 >/dev/null
docker service create --detach --name ragflow-e2e_s3 --network ragflow-e2e-net-s3 \
  --env RUSTFS_ADDRESS=:9002 --env "RUSTFS_ACCESS_KEY=$S3_KEY" --env "RUSTFS_SECRET_KEY=$S3_SECRET" \
  --env RUSTFS_CONSOLE_ENABLE=false \
  rustfs/rustfs:1.0.7 >/dev/null
docker service create --detach --name ragflow-e2e-redis --network ragflow-e2e-net-kv \
  redis:8.10.1 redis-server --port 6380 --requirepass "$REDIS_PW" --appendonly yes >/dev/null
docker service create --detach --name ragflow-e2e-nats --network ragflow-e2e-net-nats \
  nats:2.14.10-alpine nats-server -js -p 4223 >/dev/null

for s in ragflow-e2e-mariadb ragflow-e2e-es ragflow-e2e_s3 ragflow-e2e-redis ragflow-e2e-nats; do
  wait_running "$s"
done

# RAGFlow creates no bucket when one is configured. RustFS answers once its S3 API is up; 200 and
# 409 both mean the bucket exists.
got=""
for _ in $(seq 1 40); do
  cid="$(cid_of ragflow-e2e_s3)"
  if [ -n "$cid" ]; then
    got="$(docker exec "$cid" curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      --aws-sigv4 'aws:amz:us-east-1:s3' --user "$S3_KEY:$S3_SECRET" -X PUT http://127.0.0.1:9002/ragflow-e2e 2>/dev/null || true)"
  fi
  case "$got" in 200|409) break ;; esac
  sleep 3
done
case "$got" in 200|409) ;; *) echo "  FAIL: could not create the ragflow-e2e bucket on RustFS (last: '$got')"; exit 1 ;; esac
