#!/usr/bin/env bash
# S7. After a grow, an EBS volume with data stays in the "optimizing" state for a while. The
# EBS CSI driver refuses a new change during optimizing ("in OPTIMIZING state, cannot currently
# modify"). Does EBS itself refuse it? Two identical volumes with data:
#   probe-a: grown twice through Kubernetes (PVC), the second grow while the first is optimizing
#   probe-b: grown twice with the EC2 API directly, the second call while the first is optimizing
# For each: how long the second grow waits, and what error, if any, comes back.
#
#   scripts/s7-optimizing.sh 1       # SIZE (default 20), DATA_GB (default 12)
drill=s7-optimizing; n="${1:?run number}"
PVC=probe-a POD=none source "$(dirname "$0")/lib.sh"
size="${SIZE:-20}"; data="${DATA_GB:-12}"
undo() { k delete pod probe-a probe-b --ignore-not-found --wait=false >/dev/null 2>&1; k delete pvc probe-a probe-b --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap undo EXIT
for p in probe-a probe-b; do
  k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $p}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: gp3-expand
  resources: {requests: {storage: ${size}Gi}}
---
apiVersion: v1
kind: Pod
metadata: {name: $p}
spec:
  containers:
    - name: c
      image: busybox:1.36
      command: [sh, -c, "dd if=/dev/urandom of=/v/data bs=1M count=$(( data * 1024 )) conv=fsync 2>&1 | tail -1; echo written; sleep 86400"]
      volumeMounts: [{name: v, mountPath: /v}]
  volumes: [{name: v, persistentVolumeClaim: {claimName: $p}}]
YAML
done
log "probes: ${size} GiB gp3 each, writing ${data} GiB of random data"
for p in probe-a probe-b; do
  until k logs "$p" 2>/dev/null | grep -q written; do sleep 10; done
done
log "probes: data written"
va="$(volume_of probe-a)"; vb="$(volume_of probe-b)"
mod() { aws ec2 describe-volumes-modifications --volume-ids "$1" --query 'VolumesModifications[0].[ModificationState,Progress,TargetSize]' --output text 2>/dev/null | tr '\t' ' '; }
( echo "# epoch | probe-a modification | probe-a pvc spec/status | probe-b modification"
  while :; do
    echo "$(date +%s) | $(mod "$va") | $(k get pvc probe-a -o jsonpath='{.spec.resources.requests.storage}/{.status.capacity.storage}') | $(mod "$vb")"
    sleep 5
  done ) > "$out/probes.txt" 2>&1 &
obs=$!
trap 'kill $obs 2>/dev/null || true; undo' EXIT

# First grow on both.
k patch pvc probe-a --type merge -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"$(( size + 1 ))Gi\"}}}}" >/dev/null
aws ec2 modify-volume --volume-id "$vb" --size $(( size + 1 )) >/dev/null
log "grow 1: probe-a PVC and probe-b EC2 to $(( size + 1 )) GiB"
until mod "$va" | grep -q '^optimizing' && mod "$vb" | grep -q '^optimizing'; do
  mod "$va" | grep -q '^completed' && mod "$vb" | grep -q '^completed' && { log "both completed without an optimizing phase"; break; }
  sleep 3
done
log "grow 1: probe-a $(mod "$va"), probe-b $(mod "$vb")"

# Second grow while optimizing.
t=$(date +%s)
k patch pvc probe-a --type merge -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"$(( size + 2 ))Gi\"}}}}" >/dev/null
log "grow 2: probe-a PVC to $(( size + 2 )) GiB while $(mod "$va")"
if r=$(aws ec2 modify-volume --volume-id "$vb" --size $(( size + 2 )) --query VolumeModification.ModificationState --output text 2>&1); then
  log "grow 2: probe-b EC2 ModifyVolume while optimizing: ACCEPTED ($r)"
else
  log "grow 2: probe-b EC2 ModifyVolume while optimizing: REJECTED: $(echo "$r" | tr '\n' ' ' | scrub)"
fi
until [ "$(k get pvc probe-a -o jsonpath='{.status.capacity.storage}')" = "$(( size + 2 ))Gi" ]; do
  [ $(( $(date +%s) - t )) -gt 14400 ] && { log "probe-a NOT grown 4 h later"; break; }
  sleep 5
done
log "grow 2: probe-a PVC capacity $(k get pvc probe-a -o jsonpath='{.status.capacity.storage}') $(( $(date +%s) - t )) s after it was asked for"
until mod "$vb" | grep -q '^completed'; do sleep 10; done
log "probe-b: last change completed $(( $(date +%s) - t )) s after grow 2"
k describe pvc probe-a | sed -n '/^Events:/,$p' | scrub > "$out/probe-a-events.txt" || true
kubectl -n kube-system logs deploy/ebs-csi-controller -c ebs-plugin --since-time="$(date -u -d "@$t_start" +%FT%TZ)" 2>/dev/null \
  | grep -iE 'optimiz|modif|resize|expand' | scrub | tail -300 > "$out/csi-ebs-plugin.txt" || true
log "done: $out"
