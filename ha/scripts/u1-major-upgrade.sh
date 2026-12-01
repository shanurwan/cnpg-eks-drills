#!/usr/bin/env bash
# U1. PostgreSQL major upgrade, 17 -> 18, the CloudNativePG way: change spec.imageName on a running
# cluster and let the operator run pg_upgrade. Three instances across three AZs, synchronous
# replication, ackcheck writing through the -rw service the whole time.
#
# How long are writes refused? Are the standbys upgraded or rebuilt, and how long until the
# cluster has three instances again? Is every acknowledged write still there afterwards?
#
#   ha/scripts/u1-major-upgrade.sh 1      # FROM (default 17.12-system-trixie), TO (default 18.7-system-trixie)
drill=u1-major-upgrade; n="${1:?run number}"
cluster=upg
source "$(dirname "$0")/lib.sh"
cluster=upg   # lib.sh sets cluster=ha
from="ghcr.io/cloudnative-pg/postgresql:${FROM:-17.12-system-trixie}"
to="ghcr.io/cloudnative-pg/postgresql:${TO:-18.7-system-trixie}"
undo() { :; }

k apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: $cluster}
spec:
  instances: 3
  imageName: $from
  storage: {storageClass: gp3-expand, size: 5Gi}
  postgresql:
    synchronous: {method: any, number: 1, dataDurability: required}
  affinity:
    enablePodAntiAffinity: true
    podAntiAffinityType: required
    topologyKey: topology.kubernetes.io/zone
    nodeSelector: {lab/role: ha}
    tolerations: [{key: lab/role, operator: Equal, value: ha, effect: NoSchedule}]
  bootstrap:
    initdb: {database: app, owner: app}
YAML
k wait "cluster/$cluster" --for=condition=Ready --timeout=900s >/dev/null
log "start: $cluster, 3 instances on $(k exec "$cluster-1" -c postgres -- postgres --version)"
# Some data so pg_upgrade has something to carry: ~1 GB.
k exec "$cluster-1" -c postgres -- psql -X -d app -Atqc "create table bulk as select g, repeat(md5(g::text), 30) pad from generate_series(1, 1000000) g" >/dev/null
src="$(k exec "$cluster-1" -c postgres -- psql -X -d app -Atqc "select count(*) || ' ' || md5(string_agg(md5(pad), '' order by g)) from bulk")"
log "bulk table: $src"

start_observer
# ackcheck through this cluster's -rw service.
pw="$(k get secret "$cluster-app" -o jsonpath='{.data.password}' | base64 -d)"
dsn="postgres://app:$pw@$cluster-rw:5432/app?sslmode=require&connect_timeout=3"
k exec ackcheck -- sh -c "rm -rf /tmp/$run; mkdir -p /tmp/$run; nohup /ko-app/ackcheck run -dsn '$dsn' -run $run -workers 8 -rate 50 -timeout 2s -duration 40m -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
log "writer started (8 workers through $cluster-rw)"
sleep 90

k patch cluster "$cluster" --type merge -p "{\"spec\":{\"imageName\":\"$to\"}}" >/dev/null
log "upgrade: imageName -> $to"
t=$(date +%s)
until [ "$(k get cluster "$cluster" -o jsonpath='{.status.phase}')" != "Cluster in healthy state" ]; do
  [ $(( $(date +%s) - t )) -gt 180 ] && { log "upgrade did NOT start within 180 s"; break; }; sleep 1
done
log "upgrade started ($(k get cluster "$cluster" -o jsonpath='{.status.phase}'))"
until [ "$(k get cluster "$cluster" -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ] \
   && [ "$(k get pods -l cnpg.io/cluster=$cluster,cnpg.io/podRole=instance -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}')" = "True True True" ]; do
  [ $(( $(date +%s) - t )) -gt 3600 ] && { log "NOT healthy with 3 instances 3600 s after the change"; break; }; sleep 3
done
log "healthy with 3 ready instances $(( $(date +%s) - t )) s after the change, on $(k exec "$(k get cluster "$cluster" -o jsonpath='{.status.currentPrimary}')" -c postgres -- postgres --version)"
sleep 60
ack_stop ackcheck
ack_wait ackcheck
VERIFY_DSN="$dsn"
ack_collect ackcheck ""
sed -i "s#$pw#<password>#g" "$out"/verify.* "$out/timeline.txt" 2>/dev/null || true
p="$(k get cluster "$cluster" -o jsonpath='{.status.currentPrimary}')"
dst="$(k exec "$p" -c postgres -- psql -X -d app -Atqc "select count(*) || ' ' || md5(string_agg(md5(pad), '' order by g)) from bulk")"
[ "$dst" = "$src" ] && log "validation: bulk table identical after the upgrade ($dst)" || log "validation FAILED: bulk table $dst"
k get pods -l cnpg.io/cluster="$cluster" -o wide > "$out/pods-after.txt" 2>&1 || true
k get jobs -l cnpg.io/cluster="$cluster" -o wide > "$out/jobs.txt" 2>&1 || true
collect
log "done: $out"
