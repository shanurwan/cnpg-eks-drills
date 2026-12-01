#!/usr/bin/env bash
# S8. S1 again, with the volumegrow controller (operator/) watching. A fresh one-instance cluster
# on a 2 GiB volume fills at a steady rate under the heartbeat writer. The controller is expected
# to grow the volume before it is full, PVC first then the Cluster, sized to last within the EBS
# budget. Success: no failed heartbeat, and every grow and the budget left visible in the
# policy's status.
#
#   scripts/s8-volumegrow.sh 1       # RATE_MB (MB per FILL_EVERY s, default 100), FILL_EVERY (s, default 15),
#                                    # FILL_FOR (s, default 1800)
drill=s8-volumegrow; n="${1:?run number}"
c="pg8r${1:?run number}"   # a new cluster, so a new volume with a fresh EBS budget
CLUSTER=$c POD=$c-1 PVC=$c-1 source "$(dirname "$0")/lib.sh"
undo() { k delete pod writer8 --ignore-not-found --wait=false >/dev/null 2>&1 || true; }

k apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: $cluster}
spec:
  instances: 1
  storage: {storageClass: gp3-expand, size: 2Gi}
  postgresql:
    parameters: {max_wal_size: 256MB, min_wal_size: 80MB}
  bootstrap:
    initdb: {database: app, owner: app}
YAML
k wait "cluster/$cluster" --for=condition=Ready --timeout=600s >/dev/null
sed "s/name: writer/name: writer8/; s/value: pg-rw/value: $cluster-rw/; s/name: pg-app/name: $cluster-app/g; s/cnpg.io\/cluster: pg/cnpg.io\/cluster: $cluster/" \
  "$root/manifests/writer.yaml" | kubectl apply -f - >/dev/null
k wait pod writer8 --for=condition=Ready --timeout=300s >/dev/null
sed "s/name: pg$/name: $cluster/; s/cnpg.io\/cluster: pg/cnpg.io\/cluster: $cluster/" "$root/operator/config/policy-pg.yaml" | kubectl apply -f - >/dev/null
log "start: $cluster on 2Gi, writer8, VolumeGrowPolicy $cluster (grow at 80%, lead time 30m, reserve 1)"
start_observer
( echo "# epoch | decision | used% | capacity | growth/h | budget left | modifications | reason"
  while :; do
    k get volumegrowpolicy "$cluster" -o jsonpath='{range .status.volumes[*]}{.decision} | {.usedPercent} | {.capacity} | {.growthPerHour} | {.budgetLeft} | {.modifications} | {.reason}{"\n"}{end}' 2>/dev/null | sed "s/^/$(date +%s) | /"
    sleep 10
  done ) > "$out/policy.txt" 2>&1 &
obs="$obs $!"
sleep 60

# Steady growth: RATE_MB every FILL_EVERY seconds.
rows=$(( ${RATE_MB:-100} * 1000 ))   # ~1 KB per row
psql_pg "create table if not exists fill(pad text)" >/dev/null
t=$(date +%s); i=0
while [ $(( $(date +%s) - t )) -lt "${FILL_FOR:-1800}" ]; do
  i=$((i+1))
  if ! e=$(psql_pg "insert into fill select repeat(md5(g::text), 30) from generate_series(1, $rows) g" 2>&1); then
    log "fill: insert $i refused: $(echo "$e" | tr '\n' ' ' | cut -c1-200)"
  fi
  sleep "${FILL_EVERY:-15}"
done
log "fill stopped after $i inserts"
sleep 60
k logs writer8 > "$out/writer8.txt" 2>&1 || true
errs=$(awk '$2=="err"' "$out/writer8.txt" | wc -l); oks=$(awk '$2=="ok"' "$out/writer8.txt" | wc -l)
log "writer: $oks ok, $errs failed"
k get volumegrowpolicy "$cluster" -o yaml > "$out/policy-after.yaml"
k get events --field-selector involvedObject.name="$pvc" --sort-by=.lastTimestamp > "$out/pvc-events.txt" 2>&1 || true
[ "$errs" = 0 ] && log "validation: PASS, no failed write while the volume grew from 2Gi to $(k get pvc "$pvc" -o jsonpath='{.status.capacity.storage}')" \
  || log "validation: FAIL, $errs failed writes"
collect
log "done: $out"
