#!/usr/bin/env bash
#
# Extra `swarmcli charts install` arguments for the open-webui chart's e2e, one per line.
# scripts/e2e-test.sh runs this after ci/e2e-setup.sh, once per fixture:
#   $1 = release name   $2 = chart directory   $3 = fixture case name
#
# `--wait` returns once a task is healthy and healthcheck.monitor (5m) has passed since it was
# created, so every fixture took five minutes, however soon it was healthy. The fixtures that
# share a job with `default` get a short window; ci/e2e-check.sh still requires every task to
# serve. `default` keeps the chart's own, and so do `scaled` and `upgrade`, which have a job each.
set -euo pipefail

case "$3" in default|scaled|upgrade) exit 0 ;; esac
printf '%s\n' --set healthcheck.monitor=30s
