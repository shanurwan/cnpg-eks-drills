#!/usr/bin/env bash
# B2. Point-in-time recovery: a bad migration or a mistaken DELETE at time T, and the database
# is restored to just before T into a new cluster.
#
# Validation, from the writer's own record of every write:
#   - every write acknowledged more than 1 s before T is present
#   - no row committed more than 1 s after T is present
#   - the rows within 1 s of T are reported, not judged (commit time and acknowledgement differ)
# The "mistake" is real: a DELETE of every row at T, which must not be in the restored cluster.
#
#   scripts/b2-pitr.sh 1             # WRITE_FOR (default 4m)
drill=b2-pitr; n="${1:?run number}"
RESULTS="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })/results"
source "$(dirname "$0")/../../ha/scripts/lib.sh"
# Named ha-restore: the backup role trusts only service accounts ha:ha and ha:ha-restore (IRSA).
restored=ha-restore
role="$(tf backup_role_arn)"
undo() { k delete cluster "$restored" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
start_observer
psql_p() { k exec "$(primary)" -c postgres -- psql -X -d app -Atc "$1"; }

ack_start ackcheck "${WRITE_FOR:-4m}"
sleep 120
T="$(psql_p "select to_char(now() at time zone 'utc', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"')")"
psql_p "delete from ackcheck where run = '$run'" > "$out/mistake.txt"
log "mistake at T=$T: deleted $(cat "$out/mistake.txt" | tr -d '\n') rows of this run (DELETE $(psql_p "select count(*) from ackcheck where run = '$run'") left)"
ack_wait ackcheck
psql_p "select pg_switch_wal()" >/dev/null
sleep 30

t_restore=$(date +%s)
k apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: $restored}
spec:
  instances: 1
  storage: {storageClass: gp3-expand, size: 5Gi}
  serviceAccountTemplate:
    metadata:
      annotations: {eks.amazonaws.com/role-arn: "$role"}
  bootstrap:
    recovery:
      source: origin
      recoveryTarget:
        targetTime: "$T"
        exclusive: true
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: {barmanObjectName: s3, serverName: $cluster}
YAML
k wait "cluster/$restored" --for=condition=Ready --timeout=1800s >/dev/null 2>&1 \
  && log "restored to T in $(( $(date +%s) - t_restore )) s" || { log "PITR cluster NOT ready after 1800 s"; collect; exit 1; }

# Compare: the writer's acknowledgements against the restored rows.
k exec ackcheck -- cat "/tmp/$run/$run.events.jsonl" > "$out/events.jsonl"
k exec "$restored-1" -c postgres -- psql -X -d app -Atc \
  "select worker, seq, (extract(epoch from at) * 1000000)::bigint from ackcheck where run = '$run'" > "$out/restored-rows.txt"
"$(command -v python || command -v python3)" - "$out/events.jsonl" "$out/restored-rows.txt" "$T" <<'PY' | tee "$out/pitr-check.txt" | while read -r l; do log "$l"; done
import json, sys, datetime
events, rows, T = sys.argv[1], sys.argv[2], sys.argv[3]
t = int(datetime.datetime.strptime(T, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=datetime.timezone.utc).timestamp() * 1e6)
acked = {}
for line in open(events):
    e = json.loads(line)
    if e["r"] == "ok":
        acked[(e["w"], e["s"])] = e["t"]
present = {}
for line in open(rows):
    if line.strip():
        w, s, at = line.strip().split("|")
        present[(int(w), int(s))] = int(at)
margin = 1_000_000
before = [k for k, v in acked.items() if v < t - margin]
missing = [k for k in before if k not in present]
after = [k for k, v in present.items() if v > t + margin]
near = [k for k, v in acked.items() if abs(v - t) <= margin]
print(f"acknowledged before T-1s: {len(before)}, missing from the restore: {len(missing)}")
print(f"rows committed after T+1s present in the restore: {len(after)}")
print(f"acknowledged within 1 s of T (not judged): {len(near)}, of which present: {sum(1 for k in near if k in present)}")
print("validation: " + ("PASS" if not missing and not after else "FAIL"))
PY
CLUSTER_SAVE="$cluster"; cluster="$restored"; collect; cluster="$CLUSTER_SAVE"
log "done: $out"
