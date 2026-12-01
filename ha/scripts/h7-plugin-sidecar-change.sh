#!/usr/bin/env bash
# H7. A CNPG-I plugin's sidecar changes (here the barman-cloud plugin's SIDECAR_IMAGE, as in a
# plugin upgrade). The CNPG operator sees a different PodSpec and rolls every instance of every
# cluster that uses the plugin. One writer runs through all three phases:
#
#   A. reproduce: no annotation; the sidecar image changes (v0.16.0 -> v0.15.1). Do all instances
#      restart, how long are writes down, is anything acknowledged lost?
#   B. hold: the Cluster is annotated cnpg.io/reconcilePodSpec=disabled, then the sidecar changes
#      back (v0.15.1 -> v0.16.0). No instance may restart. Version skew: the running sidecars stay
#      on v0.15.1 while the plugin is v0.16.0. Does WAL archiving still work, does a backup work?
#   C. release: primaryUpdateMethod=switchover, the annotation removed: the rollout happens now,
#      in a window chosen by the operator of the cluster. Write downtime.
#
#   scripts/h7-plugin-sidecar-change.sh 1    # HOLD_B (s to watch for restarts in B, default 300)
drill=h7-plugin-sidecar-change; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
old=ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.15.1
new=ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0
undo() { k annotate cluster "$cluster" cnpg.io/reconcilePodSpec- >/dev/null 2>&1 || true; }
start_observer

pods() { k get pods -l cnpg.io/cluster="$cluster" -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}:{range .spec.initContainers[?(@.name=="plugin-barman-cloud")]}{.image}{end}{" "}{end}' | sed 's#ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:##g'; }
sidecar() { kubectl -n cnpg-system set env deploy/barman-cloud SIDECAR_IMAGE="$1" >/dev/null; kubectl -n cnpg-system rollout status deploy/barman-cloud --timeout=5m >/dev/null; }
all_on() { # $1 tag; true when every instance runs that sidecar and the cluster is healthy
  [ "$(pods | tr ' ' '\n' | grep -c ":$1$")" = 3 ] && [ "$(k get cluster "$cluster" -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ]
}
archive_check() { # $1 label: a WAL switch must be archived within 60 s, and the condition True
  local p w t
  p="$(primary)"
  w="$(k exec "$p" -c postgres -- psql -Atc "select pg_walfile_name(pg_current_wal_lsn())")"
  k exec "$p" -c postgres -- psql -Atc "select pg_switch_wal()" >/dev/null
  t=$(date +%s)
  until [ "$(k exec "$p" -c postgres -- psql -Atc "select last_archived_wal >= '$w' from pg_stat_archiver")" = t ]; do
    [ $(( $(date +%s) - t )) -gt 60 ] && { log "$1: WAL $w NOT archived 60 s after the switch"; return 1; }
    sleep 2
  done
  log "$1: WAL $w archived $(( $(date +%s) - t )) s after the switch; ContinuousArchiving=$(k get cluster "$cluster" -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}')"
}
backup_check() { # $1 label
  local b="$run-$(date +%s)"
  k apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: $b}
spec:
  cluster: {name: $cluster}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
  target: prefer-standby
YAML
  local t=$(date +%s) ph
  while :; do
    ph="$(k get backup "$b" -o jsonpath='{.status.phase}')"
    [ "$ph" = completed ] && { log "$1: backup $b completed in $(( $(date +%s) - t )) s"; return 0; }
    [ "$ph" = failed ] && { log "$1: backup $b FAILED: $(k get backup "$b" -o jsonpath='{.status.error}')"; return 1; }
    [ $(( $(date +%s) - t )) -gt 900 ] && { log "$1: backup $b NOT done in 900 s"; return 1; }
    sleep 5
  done
}

k patch cluster "$cluster" --type merge -p '{"spec":{"primaryUpdateMethod":"restart"}}' >/dev/null
log "start: $(pods); primaryUpdateMethod=restart (the default)"
ack_start ackcheck 45m
sleep 60

# ---- A ----
log "A: sidecar image -> v0.15.1, no annotation"
sidecar "$old"; tA=$(date +%s)
until all_on v0.15.1; do [ $(( $(date +%s) - tA )) -gt 1200 ] && { log "A: NOT all on v0.15.1 after 1200 s"; break; }; sleep 3; done
log "A: all instances restarted onto v0.15.1 in $(( $(date +%s) - tA )) s: $(pods)"
sleep 60

# ---- B ----
k annotate cluster "$cluster" cnpg.io/reconcilePodSpec=disabled --overwrite >/dev/null
before="$(pods)"
log "B: annotated cnpg.io/reconcilePodSpec=disabled; sidecar image -> v0.16.0"
sidecar "$new"; tB=$(date +%s)
sleep "${HOLD_B:-300}"
after="$(pods)"
[ "$before" = "$after" ] && log "B: no instance restarted in ${HOLD_B:-300} s (same pod UIDs, sidecars still v0.15.1)" \
  || log "B: instances CHANGED: before [$before] after [$after]"
archive_check "B (plugin v0.16.0, sidecars v0.15.1)" || true
backup_check "B (plugin v0.16.0, sidecars v0.15.1)" || true

# ---- C ----
k patch cluster "$cluster" --type merge -p '{"spec":{"primaryUpdateMethod":"switchover"}}' >/dev/null
sleep 10
k annotate cluster "$cluster" cnpg.io/reconcilePodSpec- >/dev/null
log "C: primaryUpdateMethod=switchover, annotation removed"
tC=$(date +%s)
until all_on v0.16.0; do [ $(( $(date +%s) - tC )) -gt 1200 ] && { log "C: NOT all on v0.16.0 after 1200 s"; break; }; sleep 3; done
log "C: all instances on v0.16.0 in $(( $(date +%s) - tC )) s: $(pods)"
archive_check "C (all v0.16.0)" || true
# Stop the writer (it flushes its record on SIGINT) and wait for it to exit.
ack_stop ackcheck
ack_wait ackcheck
ack_collect ackcheck ""
echo "A $tA B $tB C $tC" > "$out/phases.txt"
collect
log "done: $out"
