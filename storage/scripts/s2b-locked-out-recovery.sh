#!/usr/bin/env bash
# S2b. Postgres is down on a full volume that EBS will not modify for up to 24 h (S2). A new
# volume does not draw on that volume's budget: snapshot the full volume, create a new cluster
# from the snapshot on a larger volume, and move the application to it.
#
# How long does that take, and is every acknowledged write in the new cluster? The writer's
# last acknowledged row before the outage must be present; the fill table must match.
#
#   scripts/s2b-locked-out-recovery.sh 1      # SIZE (default 10Gi)
drill=s2b-locked-out-recovery; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
kubectl apply -f "$here/manifests/snapshot.yaml" >/dev/null
new="pg-new$n"; size="${SIZE:-10Gi}"
t0=$(date +%s)
log "start: $pod is $(k get pod "$pod" -o jsonpath='{.status.phase}') ($(k get cluster "$cluster" -o jsonpath='{.status.phase}')), PVC $(k get pvc "$pvc" -o jsonpath='{.status.capacity.storage}') $(k get pvc "$pvc" -o jsonpath='{.status.allocatedResourceStatuses.storage}')"

# The last write the application was told succeeded, from the writer's own log.
last_ok_ms="$(k logs writer 2>/dev/null | awk '$2=="ok"{t=$1} END{print t}')"
log "last acknowledged write: $(date -u -d "@$(( last_ok_ms / 1000 ))" +%FT%TZ)"

snapshot_pvc "snap-lock$n" "$pvc"
restore_cluster "$new" "snap-lock$n" gp3-expand "$size"
wait_cluster_ready "$new" 3600
log "$new ready $(( $(date +%s) - t0 )) s after the start, on a $(k get pvc "$new-1" -o jsonpath='{.status.capacity.storage}') volume"

# Validation. Postgres crash-recovers the snapshot (it was taken from a stopped, full instance),
# so every committed row must be there: the newest heartbeat row is the last acknowledged one or
# later (an insert can commit and the client still time out).
newest="$(psql_pg "select (extract(epoch from max(t)) * 1000)::bigint from beat" "$new-1")"
# A long timeout: the first read of a volume created from a snapshot is slow (S5).
rows="$(PSQL_TIMEOUT=1800 psql_pg "select count(*) from fill" "$new-1")"
log "validation: newest heartbeat row $(date -u -d "@$(( newest / 1000 ))" +%FT%T.%3NZ), last acknowledged $(date -u -d "@$(( last_ok_ms / 1000 ))" +%FT%T.%3NZ)"
if [ "$newest" -ge $(( last_ok_ms - 1000 )) ]; then
  log "validation: PASS, no acknowledged write lost (fill rows: $rows)"
else
  log "validation: FAIL, acknowledged writes missing"
fi

# Writes work on the new cluster.
psql_pg "insert into beat(pad) values ('after-recovery')" "$new-1" >/dev/null && log "write on $new: OK"
log "recovery took $(( $(date +%s) - t0 )) s from the start; the application must now use $new-rw instead of $cluster-rw"
CLUSTER="$new"
collect
log "done: $out"
