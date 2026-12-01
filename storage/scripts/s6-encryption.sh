#!/usr/bin/env bash
# S6. Encryption at rest with a customer managed KMS key.
#   A. Move an unencrypted Postgres volume to one encrypted with the key: snapshot, then
#      restore into a StorageClass that names the key. Time, and rows and checksum compared.
#   B. Audit: every PV in the cluster, whether its EBS volume is encrypted and with which key.
#   C. The key is disabled while Postgres runs on it (a security team action, a mistaken key
#      policy change, an expired grant). Do writes stop? What happens when the pod moves to
#      another node, and when a new volume is asked for? How long after the key is enabled
#      again does it recover?
#
#   scripts/s6-encryption.sh 1     # needs the fill table from S1/S2. KEY_OFF_RUNNING (s, default 300),
#                                  # KEY_OFF_MOVED (s, default 600)
drill=s6-encryption; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
key="$(tf kms_key_arn)"
enc=pg-enc; size="$(k get pvc "$pvc" -o jsonpath='{.status.capacity.storage}')"
sed "s#KMS_KEY_ARN#$key#" "$here/manifests/storageclass-kms.yaml" | kubectl apply -f - >/dev/null
kubectl apply -f "$here/manifests/snapshot.yaml" >/dev/null
undo() {
  aws kms enable-key --key-id "$key" 2>/dev/null || true
  kubectl uncordon "${cordoned:-none}" >/dev/null 2>&1 || true
  k delete pod probe-new-volume --ignore-not-found --wait=false >/dev/null 2>&1 || true
  k delete pvc probe-new-volume --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
start_observer

# ---- A. unencrypted -> encrypted ---------------------------------------------------------------
log "A: source volume: $(ebs_encryption "$pvc")"
src="$(PSQL_TIMEOUT=1800 psql_pg "select count(*) || ' ' || md5(string_agg(md5(pad), '' order by ctid)) from fill")"
log "A: source fill table: $src"
t=$(date +%s)
snapshot_pvc "snap-e$n" "$pvc"
restore_cluster "$enc" "snap-e$n" gp3-kms "$size"
wait_cluster_ready "$enc" 3600
log "A: encrypted copy ready $(( $(date +%s) - t )) s after the snapshot was asked for"
log "A: copy volume: $(ebs_encryption "$enc-1")"
dst="$(PSQL_TIMEOUT=1800 psql_pg "select count(*) || ' ' || md5(string_agg(md5(pad), '' order by ctid)) from fill" "$enc-1")"
[ "$dst" = "$src" ] && log "A: validation: rows and checksum match ($dst)" || log "A: validation FAILED: copy has $dst"

# ---- B. audit ----------------------------------------------------------------------------------
{
  echo "# namespace/pvc | storage class | encrypted | kms key"
  kubectl get pvc -A -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name} {.spec.storageClassName}{"\n"}{end}' |
  while read -r pns pname sc; do
    echo "$pns/$pname | $sc | $(ns=$pns ebs_encryption "$pname" | sed 's/ / | /')"
  done
} > "$out/audit.txt"
log "B: audit written: $(grep -c ' | False | ' "$out/audit.txt") unencrypted, $(grep -c ' | True | ' "$out/audit.txt") encrypted"

# ---- C. key disabled ---------------------------------------------------------------------------
sed "s/name: writer/name: writer-enc/; s/value: pg-rw/value: $enc-rw/; s/name: pg-app/name: $enc-app/g; s/cnpg.io\/cluster: pg/cnpg.io\/cluster: $enc/" \
  "$root/manifests/writer.yaml" | kubectl apply -f - >/dev/null
k wait pod writer-enc --for=condition=Ready --timeout=300s >/dev/null
sleep 30
enc_ok_since() { k logs writer-enc --since=90s 2>/dev/null | awk -v s="$1" '$1>s' | tail -5 | awk '$2=="ok"{c++} END{exit c==5?0:1}'; }
aws kms disable-key --key-id "$key"
t_off=$(date +%s)
log "C: fault: key disabled ($(aws kms describe-key --key-id "$key" --query KeyMetadata.KeyState --output text))"
sleep "${KEY_OFF_RUNNING:-300}"
enc_ok_since $(( (t_off + 60) * 1000 )) && log "C: writes on the running instance still OK ${KEY_OFF_RUNNING:-300} s after the key was disabled" \
  || log "C: writes on the running instance FAILING ${KEY_OFF_RUNNING:-300} s after the key was disabled"

# A new volume with the key disabled.
k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: probe-new-volume}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: gp3-kms
  resources: {requests: {storage: 1Gi}}
---
apiVersion: v1
kind: Pod
metadata: {name: probe-new-volume}
spec:
  containers: [{name: c, image: busybox:1.36, command: [sleep, "3600"], volumeMounts: [{name: v, mountPath: /v}]}]
  volumes: [{name: v, persistentVolumeClaim: {claimName: probe-new-volume}}]
YAML
log "C: asked for a new volume on the disabled key"

# The pod moves: cordon its node and delete it, so the volume must detach and attach elsewhere.
cordoned="$(k get pod "$enc-1" -o jsonpath='{.spec.nodeName}')"
kubectl cordon "$cordoned" >/dev/null
k delete pod "$enc-1" --wait=false >/dev/null
log "C: $enc-1 deleted with its node cordoned, so it must start on the other node"
sleep "${KEY_OFF_MOVED:-600}"
log "C: after ${KEY_OFF_MOVED:-600} s: pod $(k get pod "$enc-1" -o jsonpath='{.spec.nodeName} {.status.phase}' 2>/dev/null), ready=$(k get pod "$enc-1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
log "C: new volume probe: pvc=$(k get pvc probe-new-volume -o jsonpath='{.status.phase}') pod=$(k get pod probe-new-volume -o jsonpath='{.status.phase}')"
k describe pod "$enc-1" | sed -n '/^Events:/,$p' | scrub > "$out/pod-events-key-off.txt" || true
k describe pvc probe-new-volume | sed -n '/^Events:/,$p' | scrub > "$out/new-volume-events-key-off.txt" || true

aws kms enable-key --key-id "$key"
t_on=$(date +%s)
log "C: key enabled again"
POD="$enc-1"
until [ "$(k get pod "$enc-1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; do
  [ $(( $(date +%s) - t_on )) -gt 1200 ] && { log "C: $enc-1 NOT Ready 1200 s after the key was enabled"; break; }
  sleep 3
done
log "C: $enc-1 Ready $(( $(date +%s) - t_on )) s after the key was enabled"
t=$(date +%s)
until enc_ok_since $(( t_on * 1000 )); do
  [ $(( $(date +%s) - t )) -gt 900 ] && { log "C: writes NOT OK 900 s later"; break; }
  sleep 3
done
log "C: writes OK $(( $(date +%s) - t_on )) s after the key was enabled"
k wait pod probe-new-volume --for=condition=Ready --timeout=600s >/dev/null 2>&1 && log "C: new volume probe Ready $(( $(date +%s) - t_on )) s after the key was enabled" || log "C: new volume probe NOT Ready"
k logs writer-enc > "$out/writer-enc.txt" 2>&1 || true
dst="$(PSQL_TIMEOUT=1800 psql_pg "select count(*) || ' ' || md5(string_agg(md5(pad), '' order by ctid)) from fill" "$enc-1")"
[ "$dst" = "$src" ] && log "C: validation: rows and checksum still match after the outage" || log "C: validation FAILED: $dst"
undo
collect
log "done: $out"
