#!/usr/bin/env bash
# H2. The primary's node stops (forced EC2 stop): the node, the pod and the primary's EBS volume
# all disappear at once, under write load. Failover time and acknowledged writes lost.
#
#   scripts/h2-node-stop.sh 1        # WRITE_FOR (default 10m)
drill=h2-node-stop; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
p0="$(primary)"; node="$(node_of "$p0")"; inst="$(instance_of "$node")"
undo() {
  s="$(aws ec2 describe-instances --instance-ids "$inst" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || true)"
  [ "$s" = stopped ] && aws ec2 start-instances --instance-ids "$inst" >/dev/null 2>&1 && log "undo: started the instance again" || true
}
start_observer
log "start: primary $p0 on $(kubectl get node "$node" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}')"
ack_start ackcheck "${WRITE_FOR:-10m}"
sleep 90
aws ec2 stop-instances --force --instance-ids "$inst" >/dev/null
log "fault: the primary's instance force-stopped"
t=$(date +%s)
until [ -n "$(primary)" ] && [ "$(primary)" != "$p0" ]; do
  [ $(( $(date +%s) - t )) -gt 900 ] && { log "no new primary 900 s after the stop"; break; }
  sleep 2
done
log "new primary $(primary) $(( $(date +%s) - t )) s after the stop"
ack_wait ackcheck
ack_collect ackcheck ""
undo
t=$(date +%s)
until [ "$(k get pods -l cnpg.io/cluster=$cluster -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}')" = "True True True" ]; do
  [ $(( $(date +%s) - t )) -gt 1200 ] && { log "3 instances NOT ready 1200 s after the restart"; break; }
  sleep 5
done
log "3 instances ready $(( $(date +%s) - t )) s after the instance was started again"
collect
log "done: $out"
