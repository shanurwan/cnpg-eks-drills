#!/usr/bin/env bash
# S5. Restore from an EBS snapshot (a CSI VolumeSnapshot): the backup or clone path every team
# uses. A volume created from a snapshot is filled from S3 as blocks are first read, so the
# first full read can be much slower than the source. How much slower, and does a provisioned
# initialization rate (StorageClass volumeInitializationRate) remove that cost?
#
# Each restored copy is checked against the source: same row count, same checksum of every row.
# The page cache is dropped before each timed read, so the reads come from the volume.
#
#   scripts/s5-snapshot-restore.sh 1     # needs the fill table from S1/S2
drill=s5-snapshot-restore; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
kubectl apply -f "$here/manifests/snapshot.yaml" >/dev/null
size="$(k get pvc "$pvc" -o jsonpath='{.status.capacity.storage}')"
undo() { k delete cluster "pg-r$n-lazy" "pg-r$n-init" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
echo "# copy | read | seconds | rows | checksum" > "$out/reads.txt"
read_on() { # $1 label, $2 pod, $3 node
  drop_caches "$3"
  local r sec rows sum; r="$(timed_scan "$2")"; read -r sec rows sum <<< "$r"
  echo "$1 | $4 | $sec | $rows | $sum" >> "$out/reads.txt"
  log "read $1 ($4): $r"
}
psql_pg "checkpoint" >/dev/null
read_on source "$pod" "$(k get pod "$pod" -o jsonpath='{.spec.nodeName}')" "cold cache"
snapshot_pvc "snap-r$n" "$pvc"
for v in lazy:gp3-expand init:gp3-init; do
  name="pg-r$n-${v%%:*}"
  t=$(date +%s)
  restore_cluster "$name" "snap-r$n" "${v#*:}" "$size"
  wait_cluster_ready "$name" 3600 || continue
  log "$name: ready $(( $(date +%s) - t )) s after the restore was asked for"
  node="$(k get pod "$name-1" -o jsonpath='{.spec.nodeName}')"
  read_on "$name" "$name-1" "$node" "first read"
  read_on "$name" "$name-1" "$node" "second read"
done
awk -F'|' 'NR>1{gsub(/ /,"",$4); gsub(/ /,"",$5); print $4"|"$5}' "$out/reads.txt" | sort -u | wc -l | awk '{print ($1==1 ? "validation: every copy has the same rows and checksum as the source" : "validation: FAILED, copies differ")}' | tee -a "$out/timeline.txt"
k get volumesnapshot,volumesnapshotcontent -o wide 2>/dev/null | scrub > "$out/snapshots.txt" || true
undo
collect
log "done: $out"
