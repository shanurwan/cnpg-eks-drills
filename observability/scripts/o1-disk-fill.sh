#!/usr/bin/env bash
# O1. A fresh one-instance cluster on 2 GiB fills at a steady rate until Postgres refuses writes,
# and stays full for HOLD_FULL s. Which alerts fire, and how long before or after the first refused
# write: the CNPG chart's LowDiskSpaceWarning (>70% for 5m) and Critical (>90% for 5m), and the
# trend alerts in manifests/predictive-disk-rules.yaml.
#
#   observability/scripts/o1-disk-fill.sh 1   # RATE_MB per FILL_EVERY s (default 50 / 30 = 6 GB/h), HOLD_FULL (default 900)
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"; root="$here/.."
n="${1:?run number}"; c="pg-o1r$n"; ns=drill
out="$here/results/o1-disk-fill-$n"; [ -e "$out" ] && { echo "$out exists" >&2; exit 1; }; mkdir -p "$out"
log() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$out/timeline.txt"; }
k() { kubectl -n "$ns" "$@"; }
psql_c() { timeout 300 kubectl -n "$ns" exec "$c-1" -c postgres -- psql -X -d app -Atqc "$1"; }
sed "s/name: pg$/name: $c/" "$root/manifests/cluster.yaml" | kubectl apply -f - >/dev/null
k wait "cluster/$c" --for=condition=Ready --timeout=600s >/dev/null
helm template "$c" cnpg/cluster --version 0.9.0 -n "$ns" --set fullnameOverride="$c" --set cluster.monitoring.enabled=true --set cluster.monitoring.prometheusRule.enabled=true --show-only templates/prometheus-rule.yaml | kubectl apply -f - >/dev/null
helm template "$c" cnpg/cluster --version 0.9.0 -n "$ns" --set fullnameOverride="$c" --set cluster.monitoring.enabled=true --show-only templates/podmonitor-cluster.yaml | kubectl apply -f - >/dev/null
log "start: $c on 2Gi, chart alerts + trend alerts, fill ${RATE_MB:-50} MB every ${FILL_EVERY:-30} s"
sleep 120   # let Prometheus scrape the new instance first
psql_c "create table fill(pad text)" >/dev/null
t0=$(date +%s); full=""
while :; do
  if ! e=$(psql_c "insert into fill select repeat(md5(g::text), 30) from generate_series(1, $(( ${RATE_MB:-50} * 1000 ))) g" 2>&1); then
    if [ -z "$full" ]; then full=$(date -u +%FT%TZ); log "FULL: first refused write: $(echo "$e" | tr '\n' ' ' | cut -c1-160)"; tf=$(date +%s); fi
  fi
  [ -n "$full" ] && [ $(( $(date +%s) - tf )) -ge "${HOLD_FULL:-900}" ] && break
  [ $(( $(date +%s) - t0 )) -gt 5400 ] && { log "not full after 90 min"; break; }
  sleep "${FILL_EVERY:-30}"
done
python "$here/scripts/alerts.py" --fault "${full:-$(date -u +%FT%TZ)}" --from -3600 --to "${HOLD_FULL:-900}" | tee "$out/alerts.txt"
log "alerts relative to the first refused write: see alerts.txt"
k delete cluster "$c" --wait=false >/dev/null; k delete prometheusrule "$c-alert-rules" --ignore-not-found >/dev/null; k delete podmonitor "$c-cluster-podmonitor" --ignore-not-found >/dev/null
log "done: $out"
