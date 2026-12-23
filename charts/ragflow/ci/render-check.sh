#!/usr/bin/env bash
#
# Render-time assertions for the ragflow chart, run by scripts/test-charts.sh after a fixture
# renders + validates:  $1 = rendered stack file   $2 = fixture case name
# Exit 0 = OK, non-zero = fail. Data-only (no deploy), so it rides charts.yml / make test.
#
# It asserts the properties a refactor could silently break and that `docker compose config`
# does not check:
#   1. no credential lands in an `environment:` map, and RAGFlow's launch wrapper exports every
#      one from /run/secrets before it execs the image entrypoint;
#   2. each backend's mode renders what it promises: embedded runs the service on the internal
#      overlay and RAGFlow dials its release-scoped alias there; external runs no service,
#      RAGFlow joins the external overlay and dials the configured address through RAGFLOW_*;
#   3. exposure.mode renders the right edge surface (Traefik labels / a published port / neither);
#   4. persistence toggles the volumes and the node pin together, on the backends only;
#   5. extraNetworks, allowPrivateHosts, registration and extraEnv reach RAGFlow, and only it;
#   6. metrics: nothing while off; while on, the collector is the only service on the metrics
#      overlay, with exactly the two discovery labels, scraping one exporter per embedded backend
#      that sits on the internal overlay alone, and receiving RustFS's push only when RustFS is
#      embedded;
#   7. every render-time refusal still fires (default fixture).
set -euo pipefail

out="$1"
case="${2:-}"

fail=0
note() { echo "   FAIL: $1"; fail=1; }

# Hard failure, never a skip (a skipped check is indistinguishable from a passing one).
if ! command -v yq >/dev/null 2>&1 || ! yq --version 2>/dev/null | grep -i mikefarah >/dev/null; then
  echo "   FAIL: mikefarah yq v4 is required by the ragflow render checks but was not found" >&2
  exit 1
fi

# No check below pipes into `grep -q`: under the `pipefail` above that makes a check that DID
# match report "no match". A here-string (`grep -q … <<<"$x"`) is fine. scripts/lint.sh has the why.

has_svc() { [ "$(yq -r ".services | has(\"$1\")" "$out")" = "true" ]; }
env_of() { yq -r ".services.ragflow.environment.$1 // \"<unset>\"" "$out"; }
expect_env() {
  local got; got="$(env_of "$1")"
  [ "$got" = "$2" ] || note "RAGFlow's $1 is '$got', want '$2'"
}
ragflow_nets="$(yq -r '.services.ragflow.networks[]' "$out")"
on_net() { grep -qxF "$1" <<<"$ragflow_nets"; }

# 1. Credentials. `// {}` keeps a service without an environment: map from aborting `keys`.
env_keys="$(yq -r '(.services[].environment // {}) | keys | .[]' "$out")"
leak="$(grep -E '^(DEFAULT_SUPERUSER_PASSWORD|ADMIN_DEFAULT_PASSWORD|RAGFLOW_SECRET_KEY|RAGFLOW_CONNECTOR_KEY|RAGFLOW_[A-Z_]*PASSWORD|RAGFLOW_MINIO_USER|MYSQL_PASSWORD|MYSQL_ROOT_PASSWORD|ELASTIC_PASSWORD|RUSTFS_ACCESS_KEY|RUSTFS_SECRET_KEY)$' <<<"$env_keys" || true)"
[ -z "$leak" ] || note "a credential is set in an environment: map: $(tr '\n' ' ' <<<"$leak")"
wrapper="$(yq -r '.services.ragflow.command[0]' "$out")"
for v in DEFAULT_SUPERUSER_PASSWORD RAGFLOW_SECRET_KEY RAGFLOW_CONNECTOR_KEY RAGFLOW_MYSQL_PASSWORD \
         RAGFLOW_ES_PASSWORD RAGFLOW_MINIO_USER RAGFLOW_MINIO_PASSWORD RAGFLOW_KVROCKS_PASSWORD; do
  grep -qE "^export $v=\"\\\$\\\$\\(cat /run/secrets/[^)]+\\)\"$" <<<"$wrapper" \
    || note "the launch wrapper does not export $v from a mounted secret"
done
[ "$(tail -n 1 <<<"$wrapper")" = "exec ./entrypoint.sh" ] \
  || note "the launch wrapper does not end by exec'ing the image entrypoint"
[ "$(yq -r '.services.ragflow.command | length' "$out")" = 1 ] \
  || note "RAGFlow's command must be the one wrapper script"

# 2. Backends. Which mode each fixture renders.
db=embedded; es=embedded; s3=embedded; kv=embedded; nats=embedded
case "$case" in
  external) db=external; es=external; s3=external; kv=external; nats=external ;;
  extra-networks) s3=external ;;
esac
backend() { # $1 mode  $2 service  $3 env key  $4 embedded value  $5 external value  $6 external overlay
  if [ "$1" = embedded ]; then
    has_svc "$2" || note "$2 is embedded but not rendered"
    [ "$(yq -r ".services.\"$2\".networks | keys | join(\",\")" "$out")" = internal ] \
      || note "embedded $2 must sit on the internal overlay only"
    # The alias RAGFlow dials: never the bare service name, which another stack's service on a
    # shared overlay can answer to.
    [ "$(yq -r ".services.\"$2\".networks.internal.aliases | join(\",\")" "$out")" = "ci-$2" ] \
      || note "embedded $2 does not carry the release-scoped alias ci-$2 on the internal overlay"
    [ "$(yq -r ".services.\"$2\".healthcheck.test | length" "$out")" -gt 0 ] || note "embedded $2 has no healthcheck"
    expect_env "$3" "$4"
  else
    has_svc "$2" && note "$2 is external but rendered in the stack"
    if [ -n "$6" ]; then
      on_net "$6" || note "RAGFlow does not join $2's external overlay $6"
      [ "$(yq -r ".networks.\"$6\".external // false" "$out")" = true ] || note "$6 is not declared external"
    fi
    expect_env "$3" "$5"
  fi
}
backend "$db" mysql RAGFLOW_MYSQL_HOST ci-mysql ragflow-e2e-mariadb ragflow-e2e-net-db
backend "$es" elasticsearch RAGFLOW_ES_HOSTS http://ci-elasticsearch:9200 http://ragflow-e2e-es:9201 ragflow-e2e-net-es
backend "$kv" kvrocks RAGFLOW_KVROCKS_HOST ci-kvrocks:6379 ragflow-e2e-redis:6380 ragflow-e2e-net-kv
backend "$nats" nats RAGFLOW_NATS_HOST ci-nats ragflow-e2e-nats ragflow-e2e-net-nats
if [ "$case" = extra-networks ]; then
  backend "$s3" rustfs RAGFLOW_MINIO_HOST ci-rustfs:9000 s3.eu-central-1.amazonaws.com:443 ""
else
  backend "$s3" rustfs RAGFLOW_MINIO_HOST ci-rustfs:9000 ragflow-e2e_s3:9002 ragflow-e2e-net-s3
fi
if [ "$case" = external ]; then
  expect_env RAGFLOW_MYSQL_PORT 3307
  expect_env RAGFLOW_KVROCKS_DB 2
  expect_env RAGFLOW_NATS_PORT 4223
  expect_env RAGFLOW_MINIO_BUCKET ragflow-e2e
  expect_env RAGFLOW_MINIO_PREFIX_PATH datasets
  [ "$(yq -r '.services | keys | join(",")' "$out")" = ragflow ] || note "external: RAGFlow must be the only service"
  [ "$(yq -r '.networks | has("internal")' "$out")" = false ] || note "external: nothing is embedded, so there must be no internal overlay"
else
  expect_env RAGFLOW_MYSQL_PORT 3306
  expect_env RAGFLOW_NATS_PORT 4222
  on_net internal || note "RAGFlow does not join the internal overlay its embedded backends sit on"
  [ "$(yq -r '.networks.internal.driver' "$out")" = overlay ] || note "the internal overlay is not chart-managed"
  [ "$(yq -r '.networks.internal.attachable // false' "$out")" = false ] || note "the internal overlay must not be attachable"
fi
# An embedded store gives each dataset its own bucket; the bucket values are external-only.
if [ "$s3" = embedded ]; then
  expect_env RAGFLOW_MINIO_BUCKET '<unset>'
  expect_env RAGFLOW_MINIO_SECURE false
fi
# Elasticsearch 8 refuses an ELASTIC_PASSWORD_FILE other than 400/600; Swarm's default is 0444.
if [ "$es" = embedded ]; then
  [ "$(yq -r '.services.elasticsearch.secrets[0] | "\(.uid)/\(.mode)"' "$out")" = 1000/256 ] \
    || note "the embedded Elasticsearch's password secret is not mounted 0400 for uid 1000"
fi
# The MySQL image splices the password into its first-start SQL unescaped, so the wrapper must
# refuse a quote or backslash and then hand over to the image's own entrypoint.
if [ "$db" = embedded ]; then
  mysql_cmd="$(yq -r '.services.mysql.command[0]' "$out")"
  grep -qF 'refusing to start' <<<"$mysql_cmd" || note "the embedded MySQL's wrapper refuses no password"
  grep -qF 'exec docker-entrypoint.sh mysqld --character-set-server=utf8mb4 --collation-server=utf8mb4_unicode_ci --max-connections=1000' <<<"$mysql_cmd" \
    || note "the embedded MySQL's wrapper does not exec the image entrypoint with utf8mb4 and 1000 connections"
fi
expect_env DB_TYPE mysql
expect_env DOC_ENGINE elasticsearch

# 3. Exposure.
labels="$(yq -r '.services.ragflow.deploy.labels // [] | .[]' "$out")"
ports="$(yq -r '.services.ragflow.ports // [] | length' "$out")"
case "$case" in
  embedded|external) mode=published ;;
  none) mode=none ;;
  *) mode=traefik ;;
esac
case "$mode" in
  traefik)
    for l in traefik.enable=true traefik.swarm.network=traefik-public traefik.constraint-label=traefik-public \
             traefik.http.services.ci.loadbalancer.server.port=80; do
      grep -qxF "$l" <<<"$labels" || note "traefik: missing label $l"
    done
    [ "$ports" = 0 ] || note "traefik: a port is published"
    on_net traefik-public || note "traefik: RAGFlow is not on exposure.network"
    ;;
  published)
    [ "$(yq -r '.services.ragflow.ports[0].target' "$out")/$(yq -r '.services.ragflow.ports[0].published' "$out")" = 80/18412 ] \
      || note "published: port 80 is not published as 18412"
    grep -q '^traefik\.' <<<"$labels" && note "published: Traefik labels rendered"
    on_net traefik-public && note "published: RAGFlow joins exposure.network"
    ;;
  none)
    [ "$ports" = 0 ] || note "none: a port is published"
    grep -q '^traefik\.' <<<"$labels" && note "none: Traefik labels rendered"
    on_net traefik-public || note "none: RAGFlow is not on exposure.network for an operator's proxy"
    ;;
esac

# 4. Persistence. RAGFlow keeps no state: no volume and no pin, in every fixture.
[ "$(yq -r '.services.ragflow.volumes // [] | length' "$out")" = 0 ] || note "RAGFlow mounts a volume"
[ "$(yq -r '.services.ragflow.deploy.placement.constraints // [] | length' "$out")" = 0 ] || note "RAGFlow is pinned"
pin='node.labels.ragflow-data == true'
for svc in mysql elasticsearch rustfs kvrocks nats; do
  has_svc "$svc" || continue
  vols="$(yq -r ".services.\"$svc\".volumes // [] | .[]" "$out")"
  cons="$(yq -r ".services.\"$svc\".deploy.placement.constraints // [] | .[]" "$out")"
  case "$case" in
    ephemeral)
      [ -z "$vols" ] || note "ephemeral: $svc mounts a volume"
      [ -z "$cons" ] || note "ephemeral: $svc keeps a placement constraint without a volume"
      ;;
    bind-mount)
      grep -q '^/srv/ragflow/' <<<"$vols" || note "bind-mount: $svc does not mount its host path"
      grep -qxF "$pin" <<<"$cons" || note "bind-mount: $svc is not pinned to the data node"
      ;;
    none)
      grep -q '^ragflow-' <<<"$vols" || note "none: $svc has no named volume"
      [ -z "$cons" ] || note "none: nodeLabel \"\" must render no pin on $svc"
      ;;
    *)
      grep -q '^ragflow-' <<<"$vols" || note "$svc has no named volume"
      grep -qxF "$pin" <<<"$cons" || note "$svc is not pinned to the data node"
      ;;
  esac
done
want=""
case "$case" in
  ephemeral|bind-mount|external) ;;
  *)
    for svc in elasticsearch kvrocks mysql nats rustfs; do
      has_svc "$svc" && want="$want${want:+,}ragflow-$svc"
    done
    ;;
esac
[ "$(yq -r '.volumes // {} | keys | join(",")' "$out")" = "$want" ] \
  || note "named volumes declared: '$(yq -r '.volumes // {} | keys | join(",")' "$out")', want '$want' (one per embedded backend)"

# 5. RAGFlow-only settings.
if [ "$case" = extra-networks ]; then
  for n in ollama_ollama sources-net; do
    on_net "$n" || note "extraNetworks: RAGFlow does not join $n"
    [ "$(yq -r ".networks.\"$n\".external // false" "$out")" = true ] || note "extraNetworks: $n is not external"
    for svc in mysql elasticsearch kvrocks nats; do
      yq -r ".services.\"$svc\".networks | keys | .[]" "$out" | grep -xF "$n" >/dev/null && note "extraNetworks: $svc joins $n"
    done
  done
  [ "$(yq -r '.networks | has("rustfs-net")' "$out")" = false ] || note "storage.network \"\" still renders an overlay"
  expect_env ALLOW_ANY_HOST 1
  expect_env ENABLE_REGISTER 1
  expect_env RAGFLOW_MINIO_SECURE true
  expect_env MAX_CONTENT_LENGTH 268435456
else
  expect_env ALLOW_ANY_HOST '<unset>'
  expect_env ENABLE_REGISTER 0
fi

# 6. Metrics. A service's networks are a list or, with aliases, a map.
nets_of() { yq -r ".services.\"$1\".networks | ((select(tag == \"!!map\") | keys | .[]), (select(tag == \"!!seq\") | .[]))" "$out"; }
metric_svcs="$(yq -r '.services | keys | .[] | select(test("-exporter(-user)?$") or . == "metrics")' "$out")"
case "$case" in
  embedded|extra-networks) metrics=on ;;
  *) metrics=off ;;
esac
if [ "$metrics" = off ]; then
  [ -z "$metric_svcs" ] || note "metrics off: rendered $(tr '\n' ' ' <<<"$metric_svcs")"
  [ "$(yq -r '.networks | has("monitoring")' "$out")" = false ] || note "metrics off: the monitoring overlay is declared"
  if has_svc mysql; then
    grep -F -- '--init-file' <<<"$(yq -r '.services.mysql.command[0]' "$out")" >/dev/null && note "metrics off: MySQL runs an init file"
  fi
  if has_svc rustfs; then
    [ "$(yq -r '.services.rustfs.environment.RUSTFS_OBS_ENDPOINT // "<unset>"' "$out")" = "<unset>" ] || note "metrics off: RustFS pushes OTLP"
  fi
else
  # Only the collector joins the metrics overlay, and Prometheus reads every deploy label of a
  # service that opts in, so it carries the two discovery labels and nothing else.
  for svc in $(yq -r '.services | keys | .[]' "$out"); do
    if grep -qxF monitoring <<<"$(nets_of "$svc")"; then
      [ "$svc" = metrics ] || note "metrics: $svc joins the monitoring overlay; only the collector may"
    fi
  done
  [ "$(yq -r '.services.metrics.deploy.labels | sort | join(",")' "$out")" = "prometheus.io/port=8889,prometheus.io/scrape=true" ] \
    || note "metrics: the collector's labels are not exactly the two discovery labels"
  [ "$(yq -r '.services.metrics.ports // [] | length' "$out")" = 0 ] || note "metrics: the collector publishes a port"
  [ "$(yq -r '.services.metrics.networks.internal.aliases | join(",")' "$out")" = ci-metrics ] \
    || note "metrics: the collector lacks its alias ci-metrics on the internal overlay"
  [ "$(yq -r '.networks.monitoring.external // false' "$out")" = true ] || note "metrics: the monitoring overlay is not external"
  # Exporters: internal overlay only, no labels, no port, no environment (credentials are read
  # by their wrappers). Every `$` in a wrapper is doubled, or compose would resolve it.
  for svc in $metric_svcs; do
    [ "$svc" = metrics ] && continue
    [ "$(nets_of "$svc" | tr '\n' ',')" = "internal," ] || note "metrics: $svc is not on the internal overlay alone"
    [ "$(yq -r ".services.\"$svc\".deploy.labels // [] | length" "$out")" = 0 ] || note "metrics: $svc carries deploy labels"
    [ "$(yq -r ".services.\"$svc\".ports // [] | length" "$out")" = 0 ] || note "metrics: $svc publishes a port"
    [ "$(yq -r ".services.\"$svc\".environment // {} | length" "$out")" = 0 ] || note "metrics: $svc has an environment: map"
    # shellcheck disable=SC2016 # a literal $ in the pattern
    if grep -E '(^|[^$])\$([^$]|$)' <<<"$(yq -r ".services.\"$svc\".command // [] | join(\" \")" "$out")" >/dev/null; then
      note "metrics: $svc's command has a single \$, which compose would resolve"
    fi
  done
  cfg="$(yq -r '.services.metrics.environment.COLLECTOR_CONFIG' "$out")"
  [ "$(yq -r '[.service.pipelines[] | .processors[0]] | unique | join(",")' <<<"$cfg")" = memory_limiter ] \
    || note "metrics: memory_limiter is not first in every pipeline"
  [ "$(yq -r '.processors.memory_limiter | .check_interval + " " + (.limit_mib | tostring) + " " + (.spike_limit_mib | tostring)' <<<"$cfg")" = "1s 200 50" ] \
    || note "metrics: the memory_limiter is not 1s/200/50"
  [ "$(yq -r '.exporters.prometheus.endpoint' <<<"$cfg")" = 0.0.0.0:8889 ] || note "metrics: the collector does not serve on 8889"
  jobs="$(yq -r '.receivers.prometheus.config.scrape_configs[] | .job_name + "=" + (.static_configs[0].targets | join(","))' <<<"$cfg" | sort | tr '\n' ' ')"
  if [ "$case" = embedded ]; then
    [ "$jobs" = "elasticsearch=tasks.ci_elasticsearch-exporter:9114 kvrocks=tasks.ci_kvrocks-exporter:9121 mysql=tasks.ci_mysql-exporter:9104 nats=tasks.ci_nats-exporter:7777 " ] \
      || note "metrics: scrape jobs are '$jobs'"
    # Pushes run in a pipeline of their own that keeps only RustFS's families and stamps them
    # RustFS, so none can pose as an exporter's series (the OTLP receiver listens on the metrics
    # overlay too).
    [ "$(yq -r '.service.pipelines | to_entries | .[] | .key + "=" + (.value.receivers | join(",")) + "/" + (.value.processors | join(","))' <<<"$cfg" | sort | tr '\n' ' ')" \
        = "metrics/otlp=otlp/memory_limiter,filter/rustfs,resource/rustfs metrics/scrape=prometheus/memory_limiter " ] \
      || note "metrics: the scrape and OTLP pipelines are not separate, or the OTLP one does not stamp its data"
    [ "$(yq -r '.processors["resource/rustfs"].attributes[0] | .key + "=" + .value + "/" + .action' <<<"$cfg")" = "service.name=RustFS/upsert" ] \
      || note "metrics: pushed data is not stamped service.name RustFS"
    [ "$(yq -r '.processors["filter/rustfs"].metric_conditions | join(",")' <<<"$cfg")" = 'not IsMatch(metric.name, "^rustfs")' ] \
      || note "metrics: pushed data is not limited to RustFS's metric families"
    [ "$(yq -r '.services.rustfs.environment.RUSTFS_OBS_ENDPOINT' "$out")" = http://ci-metrics:4318 ] || note "metrics: RustFS does not push to the collector's alias"
    mysql_cmd="$(yq -r '.services.mysql.command[0]' "$out")"
    grep -F -- '--init-file=/tmp/ragflow-exporter.sql' <<<"$mysql_cmd" >/dev/null || note "metrics: MySQL runs no init file"
    grep -F 'GRANT PROCESS, REPLICATION CLIENT ON *.* TO' <<<"$mysql_cmd" >/dev/null || note "metrics: the exporter user is not granted exactly PROCESS, REPLICATION CLIENT"
    grep -qxF ragflow_mysql_exporter_password <<<"$(yq -r '.services.mysql.secrets[]' "$out")" || note "metrics: MySQL does not mount the exporter's secret"
    [ "$(yq -r '.services["elasticsearch-exporter-user"].deploy.restart_policy.condition' "$out")" = on-failure ] \
      || note "metrics: the Elasticsearch user one-shot does not restart on failure only"
    for s in ragflow_mysql_exporter_password ragflow_es_exporter_password; do
      [ "$(yq -r ".secrets.\"$s\".external // false" "$out")" = true ] || note "metrics: $s is not an external secret"
    done
  else
    # extra-networks: the store is external, so no push and no RustFS settings.
    [ "$(yq -r '.service.pipelines | keys | join(",")' <<<"$cfg")" = metrics/scrape ] || note "metrics: an OTLP pipeline without an embedded RustFS"
    [ "$(yq -r '.receivers | has("otlp")' <<<"$cfg")" = false ] || note "metrics: an OTLP receiver is configured without an embedded RustFS"
  fi
fi

# 7. The refusals, rendered from this chart with SWARMCLI (test-charts.sh sets it). A guard that
#    stopped firing would otherwise go unnoticed: no fixture renders the values it refuses.
if [ "$case" = "default" ]; then
  chart="$(cd "$(dirname "$0")/.." && pwd)"
  errf="$(mktemp)"
  refused() {
    local want="$1"; shift
    if "${SWARMCLI:?render-check needs SWARMCLI to test the refusals}" charts template ci "$chart" "$@" >/dev/null 2>"$errf"; then
      note "rendered with $* — it must be refused"
    elif ! grep -F "$want" "$errf" >/dev/null; then
      note "$* failed, but not with \"$want\": $(tr '\n' ' ' <"$errf" | cut -c1-300)"
    fi
  }
  for b in database elasticsearch storage kvrocks nats; do
    refused "$b.embedded.volumeName is a Docker named-volume name" --set "$b.embedded.volumeName=/srv/x"
  done
  refused 'database.host ("") must be' --set database.mode=external --set database.host=
  refused 'kvrocks.host ("redis:6379") must be' --set kvrocks.mode=external --set kvrocks.host=redis:6379
  refused 'nats.host ("") must be' --set nats.mode=external
  refused 'elasticsearch.url ("elasticsearch:9200") must be' --set elasticsearch.mode=external --set elasticsearch.url=elasticsearch:9200
  refused 'storage.endpoint ("http://s3:9000") must be' --set storage.mode=external --set storage.endpoint=http://s3:9000
  refused "value must be one of 'embedded', 'external'" --set database.mode=postgres
  refused 'an external overlay is named "internal"' --set 'extraNetworks[0]=internal'
  refused 'an external overlay is named "internal"' --set database.mode=external --set database.network=internal
  refused 'metrics.network ("traefik-public") is also one of' --set metrics.enabled=true --set metrics.network=traefik-public
  refused 'metrics.network ("internal") is also one of' --set metrics.enabled=true --set metrics.network=internal
  refused 'metrics.mysql.username ("ragflow") must differ' --set metrics.enabled=true --set metrics.mysql.username=ragflow
  refused 'metrics.elasticsearch.username ("elastic") is a built-in' --set metrics.enabled=true --set metrics.elasticsearch.username=elastic
  refused 'metrics.enabled has nothing to export' -f "$chart/ci/external-values.yaml" --set metrics.enabled=true
  refused 'metrics.mysql.secretName must differ' --set metrics.enabled=true --set metrics.mysql.secretName=ragflow_db_password
  refused 'metrics.elasticsearch.secretName must differ' --set metrics.enabled=true --set metrics.elasticsearch.secretName=ragflow_elastic_password
  rm -f "$errf"
fi

exit "$fail"
