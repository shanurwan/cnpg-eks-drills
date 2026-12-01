#!/usr/bin/env bash
# S2. EBS allows 4 modifications per volume in a rolling 24 h. Size grows and performance
# changes (VolumeAttributesClass: IOPS, throughput) draw on the same budget. Small grows and
# one performance change use it up, the disk then fills, and the grow that is needed is asked for.
# The volume has already had one grow in S1, so S1 + these 3 steps = 4.
#
#   scripts/s2-grow-budget.sh 1      # STEPS (default "grow:4Gi vac:gp3-4000 grow:5Gi"),
#                                    # NEED (default 8Gi), HOLD_FULL (default 60), WATCH (s, default 1200)
drill=s2-grow-budget; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
start_observer
for s in ${STEPS:-grow:4Gi vac:gp3-4000 grow:5Gi}; do
  case "$s" in
  grow:*)
    grow "${s#grow:}"
    wait_capacity "${s#grow:}" 900 || true ;;
  vac:*)
    k patch pvc "$pvc" --type merge -p "{\"spec\":{\"volumeAttributesClassName\":\"${s#vac:}\"}}" >/dev/null
    log "performance change: PVC volumeAttributesClassName set to ${s#vac:}"
    t=$(date +%s)
    until [ "$(k get pvc "$pvc" -o jsonpath='{.status.currentVolumeAttributesClassName}')" = "${s#vac:}" ]; do
      [ $(( $(date +%s) - t )) -gt 900 ] && { log "VAC NOT applied after 900 s"; break; }
      sleep 3
    done
    log "PVC currentVolumeAttributesClassName=$(k get pvc "$pvc" -o jsonpath='{.status.currentVolumeAttributesClassName}') ($(( $(date +%s) - t )) s)" ;;
  esac
  sleep 20
done
log "steps done, filling"
fill
log "full: holding ${HOLD_FULL:-60}s"
sleep "${HOLD_FULL:-60}"
grow_pvc "${NEED:-8Gi}"   # S1: on a full disk a Cluster-only grow never reaches the PVC
wait_capacity "${NEED:-8Gi}" "${WATCH:-1200}" || true
wait_writes_ok 30 || true
collect
log "done: $out"
