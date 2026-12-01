#!/usr/bin/env bash
# B1. The whole cluster is lost (region event, deleted namespace, all three volumes) and is
# restored from S3: the latest base backup plus archived WAL, into a new cluster.
#   MODE=now       restore what is in S3 at the moment of loss, while writes were still flowing.
#                  Acknowledged writes in WAL not yet archived are the RPO of a full loss.
#   MODE=switched  the current WAL segment is switched and archived first (a clean shutdown or
#                  a planned migration): nothing acknowledged may be missing.
# Every acknowledged row is looked for in the restored cluster. RTO is measured from the
# restore request to the restored cluster accepting writes.
#
#   scripts/b1-restore.sh 1          # MODE (now|switched, default now), WRITE_FOR (default 4m)
drill=b1-restore-${MODE:-now}; n="${1:?run number}"
RESULTS="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })/results"
source "$(dirname "$0")/../../ha/scripts/lib.sh"
# Named ha-restore: the backup role trusts only service accounts ha:ha and ha:ha-restore (IRSA).
restored=ha-restore
bucket="$(tf backup_bucket)"; role="$(tf backup_role_arn)"
undo() { k delete cluster "$restored" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
start_observer

# A fresh base backup, then writes on top of it that only the WAL archive holds.
k apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: base-$run}
spec:
  cluster: {name: $cluster}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
  target: prefer-standby
YAML
t=$(date +%s)
until [ "$(k get backup "base-$run" -o jsonpath='{.status.phase}')" = completed ]; do
  [ "$(k get backup "base-$run" -o jsonpath='{.status.phase}')" = failed ] && { log "base backup FAILED: $(k get backup "base-$run" -o jsonpath='{.status.error}')"; exit 1; }
  [ $(( $(date +%s) - t )) -gt 1800 ] && { log "base backup NOT done after 1800 s"; exit 1; }
  sleep 5
done
log "base backup completed in $(( $(date +%s) - t )) s"
ack_start ackcheck "${WRITE_FOR:-4m}"
ack_wait ackcheck
if [ "${MODE:-now}" = switched ]; then
  k exec "$(primary)" -c postgres -- psql -Atc "select pg_switch_wal()" >/dev/null
  sleep 30
  log "WAL switched and archived before the loss"
fi
lag="$(k exec "$(primary)" -c postgres -- psql -Atc "select coalesce(extract(epoch from now() - last_archived_time)::int, -1) || ' s since the last archived WAL, ' || pg_walfile_name(pg_current_wal_lsn()) || ' current, ' || coalesce(last_archived_wal, 'none') || ' last archived' from pg_stat_archiver")"
log "loss: the cluster is treated as gone now ($lag)"

# Restore into a new cluster from the object store.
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
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: {barmanObjectName: s3, serverName: $cluster}
YAML
k wait "cluster/$restored" --for=condition=Ready --timeout=1800s >/dev/null 2>&1 \
  && log "restored cluster ready $(( $(date +%s) - t_restore )) s after the restore was asked for (RTO)" \
  || { log "restored cluster NOT ready after 1800 s"; collect; exit 1; }
psql_r() { k exec "$restored-1" -c postgres -- psql -X -d app -Atc "$1"; }
psql_r "insert into ackcheck(run, worker, seq) values ('$run-after', 0, 0)" >/dev/null && log "restored cluster accepts writes"

# Every acknowledged write, looked for in the restored cluster.
# CNPG sets the restored app user's password from the new cluster's own secret.
pw="$(k get secret "$restored-app" -o jsonpath='{.data.password}' | base64 -d)"
VERIFY_DSN="postgres://app:$pw@$restored-rw:5432/app?sslmode=require&connect_timeout=3"
ack_collect ackcheck ""
sed -i "s#$pw#<password>#g" "$out/timeline.txt" "$out/verify.json" "$out/verify.err" 2>/dev/null || true
k get backup "base-$run" -o yaml > "$out/backup.yaml" 2>&1 || true
CLUSTER_SAVE="$cluster"; cluster="$restored"; collect; cluster="$CLUSTER_SAVE"
log "done: $out"
