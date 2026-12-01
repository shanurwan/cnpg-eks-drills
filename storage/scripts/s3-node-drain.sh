#!/usr/bin/env bash
# S3. The node that runs Postgres is drained, as in every node group upgrade or node rotation.
# First a plain drain, which is what an upgrade does. Then the drain CNPG recommends for a
# single instance (spec.enablePDB: false; the operator warns that the older node maintenance
# window is superseded by it), which lets the pod move and the EBS volume follow it.
# How long are writes down, and how is that time split between pod stop, detach, attach and
# Postgres start?
#
#   scripts/s3-node-drain.sh 1       # DRAIN_TIMEOUT (s, default 180)
drill=s3-node-drain; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
writer_elsewhere
node="$(k get pod "$pod" -o jsonpath='{.spec.nodeName}')"
undo() {
  kubectl uncordon "$node" >/dev/null 2>&1 || true
  k patch cluster "$cluster" --type merge -p '{"spec":{"enablePDB":true}}' >/dev/null 2>&1 || true
}
start_observer
k get pdb > "$out/pdb-before.txt" 2>&1 || true
log "start: $pod on $node"
log "drain 1: plain kubectl drain, timeout ${DRAIN_TIMEOUT:-180}s"
if kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout="${DRAIN_TIMEOUT:-180}s" > "$out/drain-1.txt" 2>&1; then
  log "drain 1: completed"
else
  log "drain 1: did NOT complete: $(grep -iE 'evict|disruption|budget|error' "$out/drain-1.txt" | sort | uniq -c | head -3 | tr -s ' ' | tr '\n' ';')"
fi
if [ "$(k get pod "$pod" -o jsonpath='{.spec.nodeName}')" = "$node" ]; then
  k patch cluster "$cluster" --type merge -p '{"spec":{"enablePDB":false}}' >/dev/null
  log "enablePDB: false (the primary's PodDisruptionBudget removed for the drain)"
  sleep 10
  k get pdb > "$out/pdb-during.txt" 2>&1 || true
  t=$(date +%s)
  log "drain 2"
  kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=600s > "$out/drain-2.txt" 2>&1 && log "drain 2: completed ($(( $(date +%s) - t )) s)" || log "drain 2: did NOT complete"
fi
wait_pod_ready 900 || true
wait_writes_ok 900 || true
kubectl get volumeattachments -o wide > "$out/volumeattachments.txt" 2>&1 || true
undo
sleep 30
collect
log "done: $out"
