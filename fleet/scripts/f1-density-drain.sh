#!/usr/bin/env bash
# F1. Many small Postgres clusters on few nodes, as on a platform that runs one cluster per tenant.
# N one-instance clusters (1 GiB gp3 each) on the two storage nodes, then one node is drained, as
# in every node group upgrade.
#
#   1. How long until N clusters are Ready, and how is the EBS attach budget per node used
#      (CSINode allocatable vs volumes attached)?
#   2. A plain drain: how many PodDisruptionBudgets block it?
#   3. With every cluster's PDB removed (enablePDB: false), the drain completes: can the one
#      remaining node take every instance (pods per node, EBS attachments per node), and how long
#      until every cluster is Ready again?
#
# On m7i-flex.large the VPC CNI allows 29 pods per node and the EBS CSI driver reports 31
# attachable volumes, so the pod limit is reached first. The drains evict only Postgres instance
# pods (--pod-selector), so the drills' own writer pods stay where they are.
#
#   fleet/scripts/f1-density-drain.sh 1      # N (default 24)
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"
n="${1:?run number}"; N="${N:-24}"; ns=fleet
out="$here/results/f1-density-drain-$n"; [ -e "$out" ] && { echo "$out exists" >&2; exit 1; }; mkdir -p "$out"
log() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$out/timeline.txt"; }
k() { kubectl -n "$ns" "$@"; }
storage_nodes() { kubectl get nodes -l '!lab/role' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'; }
attach_view() { # node: allocatable volumes (CSINode) / EBS attached (VolumeAttachments)
  for nd in $(storage_nodes); do
    a="$(kubectl get csinode "$nd" -o jsonpath='{.spec.drivers[?(@.name=="ebs.csi.aws.com")].allocatable.count}')"
    u="$(kubectl get volumeattachments -o jsonpath="{range .items[?(@.spec.nodeName==\"$nd\")]}{.status.attached}{\"\\n\"}{end}" | grep -c true || true)"
    echo "$nd allocatable=$a attached=$u"
  done
}
ready_count() { k get clusters -o jsonpath='{range .items[*]}{.status.readyInstances}{"\n"}{end}' | grep -c '^1$' || true; }
undo() { for nd in $(storage_nodes); do kubectl uncordon "$nd" >/dev/null 2>&1 || true; done; }
trap 'kill $obs 2>/dev/null || true; undo' EXIT

kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
( echo "# epoch | clusters ready | pods pending | per node: allocatable/attached"
  while :; do
    echo "$(date +%s) | $(ready_count) | $(k get pods --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l) | $(attach_view | awk '{print $2"/"$3}' | tr '\n' ' ')"
    sleep 5
  done ) > "$out/observer.txt" 2>&1 &
obs=$!
log "before: $(attach_view | tr '\n' ';')"

# ---- 1. N clusters -------------------------------------------------------------------------------
t=$(date +%s)
for i in $(seq -w 1 "$N"); do
  cat <<YAML
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: t$i, namespace: $ns}
spec:
  instances: 1
  storage: {storageClass: gp3-expand, size: 1Gi}
  resources: {requests: {cpu: 10m, memory: 64Mi}}
  bootstrap: {initdb: {database: app, owner: app}}
YAML
done | kubectl apply -f - >/dev/null
log "$N clusters applied"
until [ "$(ready_count)" -ge "$N" ]; do
  [ $(( $(date +%s) - t )) -gt 1800 ] && { log "only $(ready_count) of $N Ready after 1800 s"; break; }; sleep 5
done
log "$(ready_count) of $N clusters Ready $(( $(date +%s) - t )) s after apply; $(attach_view | tr '\n' ';')"
k get pods -o wide --no-headers | awk '{print $1, $7}' > "$out/placement-before.txt"

# ---- 2. plain drain -----------------------------------------------------------------------------
node="$(storage_nodes | head -1)"
on_node=$(awk -v n="$node" '$2==n' "$out/placement-before.txt" | grep -c . || true)
log "drain 1: plain drain of $node (runs $on_node fleet pods), timeout 120 s"
kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --pod-selector=cnpg.io/podRole=instance --timeout=120s > "$out/drain-1.txt" 2>&1 \
  && log "drain 1: completed" \
  || log "drain 1: did NOT complete: $(grep -c 'violate the pod.s disruption budget' "$out/drain-1.txt") eviction refusals; PDBs in the fleet: $(k get pdb --no-headers | wc -l)"

# ---- 3. drain without PDBs -----------------------------------------------------------------------
for i in $(seq -w 1 "$N"); do k patch cluster "t$i" --type merge -p '{"spec":{"enablePDB":false}}' >/dev/null; done
sleep 15
log "enablePDB=false on all $N clusters; PDBs left: $(k get pdb --no-headers 2>/dev/null | wc -l)"
t=$(date +%s)
kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --pod-selector=cnpg.io/podRole=instance --timeout=900s > "$out/drain-2.txt" 2>&1 \
  && log "drain 2: completed in $(( $(date +%s) - t )) s" || log "drain 2: did NOT complete in 900 s"
until [ "$(ready_count)" -ge "$N" ]; do
  [ $(( $(date +%s) - t )) -gt 1800 ] && break; sleep 5
done
log "$(ready_count) of $N clusters Ready $(( $(date +%s) - t )) s after the drain started; pending pods: $(k get pods --field-selector=status.phase=Pending --no-headers | wc -l); $(attach_view | tr '\n' ';')"
k get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
grep -iE "attach|max volume|exceed|Too many pods|FailedScheduling" "$out/events.txt" | awk '{$1=$1};1' | sort | uniq -c | sort -rn | head -20 > "$out/scheduling-and-attach-events.txt" || true
k get pods -o wide --no-headers | awk '{print $1, $3, $7}' > "$out/placement-after.txt"
log "done: $out (cleanup: kubectl delete namespace $ns)"
