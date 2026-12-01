#!/usr/bin/env bash
# Shared by the drill scripts. Source it after setting: drill (name), n (run number).
#
# Each drill writes results/<drill>-<n>/:
#   timeline.txt   what the script did and saw, with UTC timestamps
#   observer.txt   every 5 s: PVC (spec, status, allocated, resize status, conditions), the EBS
#                  volume (size, latest modification), df in the Postgres pod, pod node and
#                  readiness, CNPG phase
#   writer.txt     the heartbeat writer: one insert per second, what an application sees
#   events.txt, pvc-after.yaml, cluster-after.yaml, postgres-lines.txt, csi-*.txt, ...
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && { pwd -W 2>/dev/null || pwd; })"   # storage/
root="$(cd "$here/.." && { pwd -W 2>/dev/null || pwd; })"                              # repo root
ns=drill; cluster="${CLUSTER:-pg}"; pod="${POD:-${cluster}-1}"; pvc="${PVC:-${cluster}-1}"
run="$drill-$n"; out="$here/results/$run"
[ -e "$out" ] && { echo "$out exists" >&2; exit 1; }
mkdir -p "$out"
k() { kubectl -n "$ns" "$@"; }
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
psql_pg() { timeout "${PSQL_TIMEOUT:-120}" kubectl -n "$ns" exec "${2:-$pod}" -c postgres -- psql -X -d app -Atqc "$1"; }
gib() { echo "${1%Gi}"; }
tf() { (cd "$root/terraform" && terraform output -raw "$1"); }
scrub() { sed -E 's/vol-[0-9a-f]{8,}/<ebs-volume>/g; s/snap-[0-9a-f]{8,}/<ebs-snapshot>/g; s/i-[0-9a-f]{8,}/<instance>/g; s/arn:aws:kms:[^" ]*/<kms-key-arn>/g; s/\b[0-9]{12}\b/<account>/g'; }
volume_of() { kubectl get pv "$(k get pvc "$1" -o jsonpath='{.spec.volumeName}')" -o jsonpath='{.spec.csi.volumeHandle}'; }
t_start=$(date +%s)

# ---- observer -------------------------------------------------------------------------------
# Two loops, so the slow AWS API calls do not stretch the Kubernetes sampling interval.
observe_k8s() {
  echo "# epoch | pvc spec | pvc status | allocated | resize status | pvc conditions | df used/avail MiB | pod node | pod ready | cnpg phase"
  while :; do
    {
      p="$(k get pvc "$pvc" -o jsonpath='{.spec.resources.requests.storage} | {.status.capacity.storage} | {.status.allocatedResources.storage} | {.status.allocatedResourceStatuses.storage} | {range .status.conditions[*]}{.type}={.status} {end}' 2>/dev/null)"
      d="$(timeout 8 kubectl -n "$ns" exec "$pod" -c postgres -- df -BM --output=used,avail /var/lib/postgresql/data 2>/dev/null | tail -1 | tr -s ' ' | sed 's/M//g')"
      r="$(k get pod "$pod" -o jsonpath='{.spec.nodeName} | {.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
      c="$(k get cluster "$cluster" -o jsonpath='{.status.phase}' 2>/dev/null)"
      echo "$(date +%s) | $p | ${d:-?} | ${r:-? | ?} | ${c:-?}"
    } || true
    sleep 3
  done
}
observe_aws() {
  local vol
  echo "# epoch | ebs size state attachment | ebs modification (state progress target)"
  while :; do
    {
      vol="$(volume_of "$pvc" 2>/dev/null)"
      e="$(aws ec2 describe-volumes --volume-ids "$vol" --query 'Volumes[0].[Size,State,Attachments[0].State]' --output text 2>/dev/null | tr '\t' ' ')"
      m="$(aws ec2 describe-volumes-modifications --volume-ids "$vol" --query 'VolumesModifications[0].[ModificationState,Progress,TargetSize]' --output text 2>/dev/null | tr '\t' ' ')"
      echo "$(date +%s) | ${e:-?} | ${m:-none}"
    } || true
    sleep 5
  done
}
start_observer() {
  observe_k8s > "$out/observer.txt" 2>&1 &
  obs=$!
  observe_aws > "$out/ebs.txt" 2>&1 &
  obs="$obs $!"
  trap 'kill $obs 2>/dev/null || true; type undo >/dev/null 2>&1 && undo || true' EXIT
}

# ---- actions and waits --------------------------------------------------------------------------
grow() { # $1 size; patches the CNPG Cluster, which resizes the PVC
  k patch cluster "$cluster" --type merge -p "{\"spec\":{\"storage\":{\"size\":\"$1\"}}}" >/dev/null
  log "grow: Cluster storage.size set to $1"
}
grow_pvc() { # $1 size; the CNPG-documented way on a full disk: the PVC first, then the Cluster
  k patch pvc "$pvc" --type merge -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"$1\"}}}}" >/dev/null
  k patch cluster "$cluster" --type merge -p "{\"spec\":{\"storage\":{\"size\":\"$1\"}}}" >/dev/null
  log "grow: PVC $pvc and Cluster storage.size set to $1"
}
wait_capacity() { # $1 size, $2 timeout s; until the PVC status shows the new size
  local t=$(date +%s)
  while [ "$(k get pvc "$pvc" -o jsonpath='{.status.capacity.storage}')" != "$1" ]; do
    [ $(( $(date +%s) - t )) -gt "$2" ] && { log "PVC capacity NOT $1 after $2 s"; return 1; }
    sleep 2
  done
  log "PVC capacity is $1 ($(( $(date +%s) - t )) s after waiting started)"
}
fill() { # ~100 MB per insert until Postgres refuses
  psql_pg "create table if not exists fill(pad text)" >/dev/null 2>&1 || true
  local i=0 e
  while :; do
    i=$((i+1))
    if ! e=$(psql_pg "insert into fill select repeat(md5(g::text), 30) from generate_series(1, 100000) g" 2>&1); then
      log "fill: insert $i refused: $(echo "$e" | tr '\n' ' ' | cut -c1-240)"; return 0
    fi
    [ $((i % 5)) = 0 ] && log "fill: $i inserts done"
  done
}
writes_ok_since() { # $1 epoch ms; true if the last 5 heartbeats after it are all ok
  k logs writer --since=90s 2>/dev/null | awk -v s="$1" '$1>s' | tail -5 | awk '$2=="ok"{c++} END{exit c==5?0:1}'
}
wait_writes_ok() { # $1 timeout s
  local t=$(date +%s)
  while ! writes_ok_since $(( t * 1000 )); do
    [ $(( $(date +%s) - t )) -gt "$1" ] && { log "writes NOT OK after $1 s"; return 1; }
    sleep 3
  done
  log "writes OK again ($(( $(date +%s) - t )) s after waiting started)"
}
wait_pod_ready() { # $1 timeout s
  local t=$(date +%s)
  until [ "$(k get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; do
    [ $(( $(date +%s) - t )) -gt "$1" ] && { log "pod NOT Ready after $1 s"; return 1; }
    sleep 2
  done
  log "pod Ready on $(k get pod "$pod" -o jsonpath='{.spec.nodeName}') ($(( $(date +%s) - t )) s after waiting started)"
}

writer_elsewhere() { # the drills that take the Postgres node away need the writer on the other node
  local a b; a="$(k get pod writer -o jsonpath='{.spec.nodeName}')"; b="$(k get pod "$pod" -o jsonpath='{.spec.nodeName}')"
  [ -n "$a" ] && [ "$a" != "$b" ] || { echo "writer is on the Postgres node ($b); recreate it" >&2; exit 1; }
}

collect() {
  local since; since="$(date -u -d "@$t_start" +%FT%TZ)"
  k get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
  kubectl get events -A --field-selector involvedObject.kind=Node --sort-by=.lastTimestamp > "$out/node-events.txt" 2>&1 || true
  k get pvc -o yaml | scrub > "$out/pvc-after.yaml" 2>&1 || true
  k get cluster -o yaml > "$out/cluster-after.yaml" 2>&1 || true
  k logs writer --since-time="$since" > "$out/writer.txt" 2>&1 || true
  k logs "$pod" -c postgres --since-time="$since" 2>/dev/null \
    | grep -iE 'no space|could not|PANIC|FATAL|shut|start|ready|resize|recovery' | tail -400 | scrub > "$out/postgres-lines.txt" || true
  for c in ebs-plugin csi-resizer csi-attacher csi-provisioner csi-snapshotter; do
    kubectl -n kube-system logs deploy/ebs-csi-controller -c "$c" --since-time="$since" 2>/dev/null \
      | grep -iE 'resize|expand|modif|error|exceeded|attach|detach|snapshot|kms|denied|disabled' | tail -400 | scrub > "$out/csi-$c.txt" || true
  done
  kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since-time="$since" 2>/dev/null \
    | grep -iE 'resize|storage|pvc|space|maintenance|fenc|snapshot' | tail -300 > "$out/cnpg-operator-lines.txt" || true
  local vol; vol="$(volume_of "$pvc" 2>/dev/null || true)"
  [ -n "$vol" ] && aws ec2 describe-volumes-modifications --volume-ids "$vol" --output json 2>/dev/null | scrub > "$out/modifications.json" || true
  log "collected"
}

# A privileged pod on a node, for dropping the page cache. Removed by the caller.
drop_caches() { # $1 node
  local p="dropcache-$(date +%s)"
  kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $p}
spec:
  nodeName: $1
  restartPolicy: Never
  hostPID: true
  containers:
    - name: c
      image: busybox:1.36
      securityContext: {privileged: true}
      command: [sh, -c, "sync; echo 3 > /proc/sys/vm/drop_caches; echo dropped"]
YAML
  kubectl -n "$ns" wait pod "$p" --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s >/dev/null
  kubectl -n "$ns" delete pod "$p" --wait=false >/dev/null
}
timed_scan() { # $1 pod; prints seconds for a full read of the fill table, and the row count
  local s e r
  s=$(date +%s%3N)
  r="$(PSQL_TIMEOUT=1800 psql_pg "set max_parallel_workers_per_gather=0; select count(*) || ' ' || md5(string_agg(md5(pad), '' order by ctid)) from fill" "$1")"
  e=$(date +%s%3N)
  echo "$(( (e - s) / 1000 )).$(( (e - s) % 1000 / 100 )) $r"
}
wait_cluster_ready() { # $1 cluster, $2 timeout s
  local t=$(date +%s)
  kubectl -n "$ns" wait "cluster/$1" --for=condition=Ready --timeout="${2}s" >/dev/null 2>&1 \
    && log "cluster $1 Ready ($(( $(date +%s) - t )) s)" || { log "cluster $1 NOT Ready after $2 s"; return 1; }
}
snapshot_pvc() { # $1 snapshot name, $2 pvc; crash-consistent CSI snapshot; waits until ready
  local t=$(date +%s)
  k apply -f - >/dev/null <<YAML
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: {name: $1}
spec:
  volumeSnapshotClassName: ebs
  source: {persistentVolumeClaimName: $2}
YAML
  until [ "$(k get volumesnapshot "$1" -o jsonpath='{.status.readyToUse}' 2>/dev/null)" = true ]; do
    [ $(( $(date +%s) - t )) -gt 3600 ] && { log "snapshot $1 NOT ready after 3600 s"; return 1; }
    sleep 5
  done
  log "snapshot $1 of $2 ready ($(( $(date +%s) - t )) s, size $(k get volumesnapshot "$1" -o jsonpath='{.status.restoreSize}'))"
}
restore_cluster() { # $1 name, $2 snapshot, $3 storage class, $4 size
  k apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: $1}
spec:
  instances: 1
  storage: {storageClass: $3, size: $4}
  bootstrap:
    recovery:
      volumeSnapshots:
        storage: {name: $2, kind: VolumeSnapshot, apiGroup: snapshot.storage.k8s.io}
YAML
  log "restore: cluster $1 from snapshot $2 on $3 ($4)"
}
ebs_encryption() { # $1 pvc; prints: encrypted kms-key-alias-or-none
  local v kid alias
  v="$(volume_of "$1")"
  read -r enc kid < <(aws ec2 describe-volumes --volume-ids "$v" --query 'Volumes[0].[Encrypted,KmsKeyId]' --output text | tr -d '\r')  # the Windows AWS CLI ends lines with \r
  alias="none"
  [ "$kid" != None ] && alias="$(aws kms list-aliases --key-id "$kid" --query 'Aliases[0].AliasName' --output text 2>/dev/null)"
  echo "$enc $alias"
}
