#!/usr/bin/env bash
#
# Deploy every chart against its ci/*-values.yaml fixtures to a LIVE local
# Docker Swarm, assert the services converge, run an optional per-chart smoke
# check, then always tear the release back down. This is the real end-to-end
# loop that complements the data-only scripts/test-charts.sh (== CI).
#
# It needs a running Swarm and pulls/starts real containers, so it is heavier than
# test-charts.sh. The e2e.yml workflow runs it on a throwaway single-node swarm
# (E2E_SWARM_INIT=1) for the charts that ship CI-provisionable setup; the full local
# `make e2e` sweep across every chart stays local. See docs/e2e-testing.md.
#
# Per chart, per fixture:
#   0. setup     -> run charts/<chart>/ci/e2e-setup.sh if present (optional) — provision
#                   external prerequisites swarmcli won't (secrets, node labels, a backend)
#   1. install   -> swarmcli charts install <release> <chart> --wait (deploy AND converge),
#                   with the extra arguments charts/<chart>/ci/e2e-args.sh prints, one per line
#   2. smoke     -> run charts/<chart>/ci/e2e-check.sh if present (optional)
#   3. teardown  -> swarmcli uninstall --purge-volumes + ci/e2e-teardown.sh (always)
#
# Convergence is swarmcli's `--wait`, not a hand-rolled `docker stack ps` poll.
# This script used to avoid it because `--wait` counted tasks by *desired* state,
# which Swarm satisfies the instant a service is created — so it returned while
# tasks were still Pending/pulling. That was fixed in Eldara-Tech/swarmcli#473,
# and a completed one-shot service stopped hanging it in #443, so the poll was
# reimplementing a working feature and testing nothing.
#
# NOTE this needs swarmcli >= v1.13.0. CI is fine either way (PR workflows build
# `main`, nightly runs the latest release), but `make e2e` against an older
# locally installed binary will not converge one-shot services.
#
# Usage: SWARMCLI=/path/to/swarmcli scripts/e2e-test.sh [chart ...]
#   Defaults to all charts under charts/*.
#   Env: E2E_TIMEOUT     convergence budget per release, simple duration like
#                        3m / 90s / 1h (default 3m)
#        E2E_SWARM_INIT  set to 1 to `docker swarm init` if no swarm is active
#        E2E_CASES       space/comma-separated fixture case names to run (default: all)
#        E2E_FULL_WINDOW space/comma-separated cases that sit out the chart's whole
#                        healthcheck.monitor; the others get 30s (default: all sit it out)
#
# A chart may mark render-only fixtures (value combinations meant for scripts/test-charts.sh
# but not deployable in a normal environment — e.g. a GPU reservation that needs special
# hardware) by listing their case names, one per line, in charts/<chart>/ci/e2e-render-only.
# Those cases are skipped by the default all-fixtures sweep and only run when named
# explicitly in E2E_CASES (so someone with the hardware can still exercise them).
#
# Note: swarmcli auto-creates external attachable overlays (e.g. traefik-public)
# at install time per a chart's requirements.yaml. Uninstall leaves those shared
# networks in place (they are harmless); see docs/e2e-testing.md for cleanup.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SWARMCLI="${SWARMCLI:-swarmcli}"
TIMEOUT="${E2E_TIMEOUT:-3m}"

# Optional per-chart fixture-case filter. E2E_CASES is a comma/space-separated list of
# case names (the <case> in ci/<case>-values.yaml). Set => only those fixtures run;
# unset/empty => every fixture runs (the `make e2e` default). CI passes a curated subset
# per chart (dropping fixtures that need a host plugin or a second DB engine).
CASES="${E2E_CASES:-}"; CASES="${CASES//,/ }"

# `--wait` returns once every task is healthy AND older than its service's update_config.monitor,
# 90s to 8m depending on the chart, so most of a fixture's time went by on a stack that was
# already up. With E2E_FULL_WINDOW set, only the cases it names sit that out; every other one
# gets SHORT_WINDOW. All that skips is a task that turns healthy and dies later in the window,
# so one case per chart keeps it on a PR and nightly.yml, which leaves this unset, all of them.
FULL_WINDOW="${E2E_FULL_WINDOW:-}"; FULL_WINDOW="${FULL_WINDOW//,/ }"
SHORT_WINDOW=30s

# The value paths of a chart's monitor windows, one per line: every `monitor` directly under a
# `healthcheck` in its values.yaml (healthcheck.monitor, kibana.healthcheck.monitor).
monitor_values() {  # $1 values.yaml
  awk 'match($0, /^ *[A-Za-z0-9_]+:/) {
    d = 0; s = $0
    while (substr(s, 1, 2) == "  ") { d++; s = substr(s, 3) }
    sub(/:.*/, "", s); key[d] = s
    if (s == "monitor" && d > 0 && key[d-1] == "healthcheck") {
      p = key[0]; for (i = 1; i <= d; i++) p = p "." key[i]
      print p
    }
  }' "$1"
}

# Every `docker` call here and in the ci/e2e-*.sh hooks goes through this wrapper. It
# changes two commands that can fail a run without the chart being at fault:
#   service logs — can hang for good after a service's task was replaced (moby#41733), which
#                  held a job until its 75-minute cap. Bounded here; on a hang the logs come
#                  from the service's containers instead, all of which are on this one node,
#                  with the "<task>@<node> |" prefix that some checks read, unless --raw.
#   network rm   — returns before an overlay is gone from the node: it lingers until its last
#                  container has stopped. The next fixture's `network create` is refused
#                  meanwhile, and its services attach to the dead ID ("network … not found").
#                  So wait until the name is free.
docker() {
  case "${1:-} ${2:-}" in
    "service logs") _docker_service_logs "$@" ;;
    "network rm") _docker_network_rm "$@" ;;
    *) command docker "$@" ;;
  esac || return   # so a hook's ERR trap gives the hook's line, not one in here
}

_docker_service_logs() {
  command -v timeout >/dev/null 2>&1 || { command docker "$@"; return; }
  local svc="${*: -1}" tmp rc=0 a args=() value="" c raw="" trunc=1 task
  tmp="$(mktemp -d)"
  # A caller that merged the two streams gets them merged in order, any other one apart.
  if [ /dev/fd/1 -ef /dev/fd/2 ]; then ln -s out "$tmp/err"; fi
  timeout "${E2E_LOGS_TIMEOUT:-60}" docker "$@" >>"$tmp/out" 2>>"$tmp/err" || rc=$?
  if [ "$rc" -eq 124 ]; then
    rc=0
    : >"$tmp/out"; : >"$tmp/err"
    for a in "${@:3:$#-3}"; do
      case "$value$a" in                       # `docker logs` has none of the first four
        --raw) raw=1 ;;
        --no-trunc) trunc="" ;;
        --no-resolve|--no-task-ids) ;;
        --since|--tail|-n) args+=("$a"); value="value of $a: " ;;
        *) args+=("$a"); value="" ;;
      esac
    done
    for c in $(command docker ps -aq --filter "label=com.docker.swarm.service.name=$svc" | tac); do
      : >"$tmp/c.out"; if [ -L "$tmp/err" ]; then ln -sf c.out "$tmp/c.err"; else : >"$tmp/c.err"; fi
      command docker logs ${args[@]+"${args[@]}"} "$c" >>"$tmp/c.out" 2>>"$tmp/c.err" || rc=$?
      task=""
      if [ -z "$raw" ]; then                   # <service>.<slot>.<task id>, the id cut to 12
        task="$(command docker inspect -f '{{index .Config.Labels "com.docker.swarm.task.name"}}' "$c")"
        [ -z "$trunc" ] || task="${task%.*}.$(printf '%.12s' "${task##*.}")"
        task="$task@$(command docker info -f '{{.Name}}')    | "
      fi
      awk -v p="$task" '{ print p $0 }' "$tmp/c.out" >>"$tmp/out"
      [ -L "$tmp/err" ] || awk -v p="$task" '{ print p $0 }' "$tmp/c.err" >>"$tmp/err"
    done
    echo "   note: docker service logs $svc hung; read its containers' logs instead" >>"$tmp/err"
  fi
  cat "$tmp/out"
  [ -L "$tmp/err" ] || cat "$tmp/err" >&2
  rm -rf "$tmp"
  return "$rc"
}

_docker_network_rm() {
  command docker "$@" || return
  local net i
  for net in "${@:3}"; do
    for i in $(seq 1 120); do
      command docker network inspect "$net" >/dev/null 2>&1 || break
      [ "$i" -lt 120 ] || echo "   note: network $net is still on this node 2 minutes after its removal" >&2
      sleep 1
    done
  done
}
export -f docker _docker_service_logs _docker_network_rm

# Tear a fixture down: remove the release stack, then run the chart's optional
# ci/e2e-teardown.sh to clean up whatever ci/e2e-setup.sh provisioned OUTSIDE the
# stack (external secrets, node labels, a backend service/overlay). Best-effort so a
# partial setup still gets cleaned. Stack first, so the hook can then free its network.
teardown_case() {  # $1 release  $2 chart-dir  $3 case
  "$SWARMCLI" charts uninstall "$1" --purge-volumes >/dev/null 2>&1 || true
  if [ -x "$2/ci/e2e-teardown.sh" ]; then
    "$2/ci/e2e-teardown.sh" "$1" "$2" "$3" >/dev/null 2>&1 || true
  fi
}

# --- preflight: a live swarm manager is required -----------------------------
state="$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || true)"
if [ "$state" != "active" ]; then
  if [ "${E2E_SWARM_INIT:-}" = "1" ]; then
    echo "No active swarm; E2E_SWARM_INIT=1 -> docker swarm init"
    docker swarm init >/dev/null
  else
    echo "ERROR: this host is not a Docker Swarm manager (Swarm: ${state:-unknown})."
    echo "       Run 'docker swarm init' first (a single node is enough), or set"
    echo "       E2E_SWARM_INIT=1 to let this script initialise a throwaway swarm."
    exit 2
  fi
fi

charts=("$@")
if [ "${#charts[@]}" -eq 0 ]; then
  for d in charts/*/; do charts+=("$(basename "$d")"); done
fi

fail=0

for chart in "${charts[@]}"; do
  dir="charts/$chart"
  if [ ! -d "$dir" ]; then
    echo "ERROR: $dir not found"
    fail=1
    continue
  fi

  fixtures=()
  while IFS= read -r f; do fixtures+=("$f"); done \
    < <(find "$dir/ci" -maxdepth 1 -name '*-values.yaml' 2>/dev/null | sort)
  if [ "${#fixtures[@]}" -eq 0 ]; then
    echo "ERROR: $chart has no ci/*-values.yaml fixture (add at least ci/default-values.yaml)"
    fail=1
    continue
  fi

  # Every hook below is invoked behind `[ -x ]`, so one committed without its execute
  # bit is not run and nothing says so. For e2e-check.sh that is the worst shape a
  # check can take: the fixture converges, no smoke test runs, and the case reports OK.
  # A hook that is present is meant to run, so refuse instead of skipping it.
  for hook in e2e-setup.sh e2e-args.sh e2e-check.sh e2e-teardown.sh; do
    if [ -f "$dir/ci/$hook" ] && [ ! -x "$dir/ci/$hook" ]; then
      echo "ERROR: $chart ci/$hook is not executable and would be silently skipped — chmod +x it"
      fail=1
      continue 2
    fi
  done

  # Refuse an E2E_FULL_WINDOW that cannot do what it says: a case that does not run would leave
  # the chart without one full window, and a chart without the value would not get any faster.
  monitors=()
  if [ -n "$FULL_WINDOW" ]; then
    while IFS= read -r p; do [ -z "$p" ] || monitors+=("$p"); done < <(monitor_values "$dir/values.yaml")
    if [ "${#monitors[@]}" -eq 0 ]; then
      echo "ERROR: $chart — E2E_FULL_WINDOW is set, but values.yaml has no healthcheck.monitor to shorten"
      fail=1
      continue
    fi
    for c in $FULL_WINDOW; do
      if [ ! -f "$dir/ci/$c-values.yaml" ] || { [ -n "$CASES" ] && [[ " $CASES " != *" $c "* ]]; }; then
        echo "ERROR: $chart — E2E_FULL_WINDOW names '$c', which is not one of the cases to run"
        fail=1
        continue 2
      fi
    done
  fi

  matched=0
  for vf in "${fixtures[@]}"; do
    case="$(basename "$vf" -values.yaml)"

    # Fixture-case filter: skip cases not named in E2E_CASES (when it is set). Placed
    # before the release/echo lines so a filtered-out case produces no output at all.
    if [ -n "$CASES" ] && [[ " $CASES " != *" $case "* ]]; then
      continue
    fi

    # Render-only fixtures (charts/<chart>/ci/e2e-render-only) are skipped by the default
    # all-fixtures sweep — they render/validate in test-charts.sh but cannot converge here
    # (e.g. a GPU reservation needing hardware this runner lacks). Still run if E2E_CASES
    # names them explicitly.
    if [ -z "$CASES" ] && [ -f "$dir/ci/e2e-render-only" ] && grep -qxF "$case" "$dir/ci/e2e-render-only"; then
      echo "── $chart [$case]  render-only — skipped in e2e (runs in test-charts.sh)"
      continue
    fi
    matched=$(( matched + 1 ))

    release="$(printf 'e2e-%s-%s' "$chart" "$case" \
      | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-')"
    echo "── $chart [$case]  (release: $release)"

    # Pre-clean any leftover from a previous crashed run (stack + external setup).
    teardown_case "$release" "$dir" "$case"

    # Optional per-chart setup: provision external prerequisites this fixture needs
    # that swarmcli does NOT create (external secrets, node labels, a co-located
    # backend service/overlay) — swarmcli's requirements pre-flight fails the install
    # otherwise. Runs before install; a non-zero exit fails the case.
    if [ -x "$dir/ci/e2e-setup.sh" ]; then
      echo "   setup: ci/e2e-setup.sh"
      if ! "$dir/ci/e2e-setup.sh" "$release" "$dir" "$case"; then
        echo "   FAIL: setup hook"
        teardown_case "$release" "$dir" "$case"
        fail=1
        continue
      fi
    fi

    # Deploy AND converge in one step. A non-zero exit is either a rejected
    # install (bad manifest, failed pre-flight) or a rollout that never settled;
    # swarmcli's own message distinguishes them, so it is printed either way.
    ok=1
    args=()
    if [ -n "$FULL_WINDOW" ] && [[ " $FULL_WINDOW " != *" $case "* ]]; then
      for p in "${monitors[@]}"; do args+=(--set "$p=$SHORT_WINDOW"); done
      echo "   window: $SHORT_WINDOW (${monitors[*]})"
    fi
    if [ -x "$dir/ci/e2e-args.sh" ]; then
      if ! extra="$("$dir/ci/e2e-args.sh" "$release" "$dir" "$case")"; then
        echo "   FAIL: args hook"
        teardown_case "$release" "$dir" "$case"
        fail=1
        continue
      fi
      while IFS= read -r arg; do [ -z "$arg" ] || args+=("$arg"); done <<<"$extra"
    fi
    if ! out="$("$SWARMCLI" charts install "$release" "./$dir" -f "$vf" ${args[@]+"${args[@]}"} \
      --wait --timeout "$TIMEOUT" 2>&1)"; then
      ok=0
      echo "   FAIL: install did not succeed within $TIMEOUT"
      printf '%s\n' "$out" | sed 's/^/      /'
      docker stack ps "$release" --no-trunc 2>/dev/null | sed 's/^/      /' || true
      # Dump each service's recent logs so a non-converging task (crash loop, failed
      # first-boot init, bad config) is diagnosable straight from the CI output.
      for svc in $(docker stack services "$release" --format '{{.Name}}' 2>/dev/null); do
        echo "      --- docker service logs $svc (tail 120) ---"
        docker service logs --tail 120 "$svc" 2>&1 | sed 's/^/      /' || true
      done
    fi

    # Optional per-chart smoke check (gets the case name so it can assert
    # fixture-specific behaviour, e.g. the backend fixture's backend reachability).
    if [ "$ok" -eq 1 ] && [ -x "$dir/ci/e2e-check.sh" ]; then
      echo "   smoke: ci/e2e-check.sh"
      if ! "$dir/ci/e2e-check.sh" "$release" "$dir" "$case"; then
        echo "   FAIL: smoke check"
        ok=0
      fi
    fi

    # Always tear the release down (stack + external setup) before recording the verdict.
    teardown_case "$release" "$dir" "$case"

    if [ "$ok" -eq 1 ]; then
      echo "   OK"
    else
      fail=1
    fi
  done

  # A set E2E_CASES that matched nothing for this chart is almost always a typo in the
  # curated list — fail loudly rather than silently reporting a green "no cases ran".
  if [ -n "$CASES" ] && [ "$matched" -eq 0 ]; then
    echo "ERROR: $chart — E2E_CASES='$E2E_CASES' matched none of its ci/*-values.yaml fixtures"
    fail=1
  fi
done

if [ "$fail" -eq 0 ]; then
  echo "All charts deployed, converged, and tore down cleanly."
else
  echo "E2E FAILURES detected."
  exit 1
fi
