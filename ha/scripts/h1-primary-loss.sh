#!/usr/bin/env bash
# H1. The primary goes away without warning, under write load.
#   MODE=crash   every process in the primary's postgres container is killed (kill -9 -1), as in
#                an OOM kill or a crash: the container restarts in place
#   MODE=delete  the primary pod is force-deleted, as in an eviction gone wrong or a lost pod
# How long are writes refused, does a standby take over, and is any acknowledged write lost?
#
#   scripts/h1-primary-loss.sh 1      # MODE (crash|delete, default delete), WRITE_FOR (default 6m)
drill=h1-primary-loss-${MODE:-delete}; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
start_observer
p0="$(primary)"
log "start: primary $p0 on $(node_of "$p0")"
ack_start ackcheck "${WRITE_FOR:-6m}"
sleep 90
case "${MODE:-delete}" in
  crash)  k exec "$p0" -c postgres -- sh -c 'kill -9 -1' >/dev/null 2>&1 || true; log "fault: kill -9 of every process in $p0's postgres container" ;;
  delete) k delete pod "$p0" --grace-period=0 --force >/dev/null 2>&1; log "fault: $p0 force-deleted" ;;
esac
t=$(date +%s)
until [ "$(k get cluster "$cluster" -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ] && [ "$(k get pods -l cnpg.io/cluster=$cluster -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}')" = "True True True" ]; do
  [ $(( $(date +%s) - t )) -gt 900 ] && { log "NOT healthy 900 s after the fault"; break; }
  sleep 2
done
log "healthy again $(( $(date +%s) - t )) s after the fault, primary $(primary)"
ack_wait ackcheck
ack_collect ackcheck ""
collect
log "done: $out"
