#!/usr/bin/env bash
# S1. The Postgres volume fills up. What does each layer report while it is full, and how long
# after an online grow (Cluster storage.size, which resizes the PVC) do writes work again?
#
#   scripts/s1-disk-full.sh 1        # HOLD_FULL (s, default 120), TARGET (default +1Gi), WATCH (s, default 900)
drill=s1-disk-full; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
start_observer
size="$(k get pvc "$pvc" -o jsonpath='{.status.capacity.storage}')"
target="${TARGET:-$(( $(gib "$size") + 1 ))Gi}"
log "start: volume $size, filling"
fill
log "full: holding ${HOLD_FULL:-120}s"
sleep "${HOLD_FULL:-120}"
grow "$target"
t=$(date +%s)
wait_capacity "$target" "${WATCH:-900}" || true
wait_writes_ok "${WATCH:-900}" || true
log "writes OK $(( $(date +%s) - t )) s after the grow"
sleep 60
collect
log "done: $out"
