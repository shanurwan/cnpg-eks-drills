#!/usr/bin/env bash
# H4. Planned switchover to a standby, as before node maintenance or an upgrade: write downtime
# and acknowledged writes lost. Done the way the cnpg kubectl plugin does it, by setting
# status.targetPrimary.
#
#   scripts/h4-switchover.sh 1       # WRITE_FOR (default 5m)
drill=h4-switchover; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
start_observer
p0="$(primary)"
to="$(k get pods -l cnpg.io/cluster=$cluster,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')"
log "start: primary $p0, switching over to $to"
ack_start ackcheck "${WRITE_FOR:-5m}"
sleep 90
k patch cluster "$cluster" --subresource=status --type merge -p "{\"status\":{\"targetPrimary\":\"$to\",\"phase\":\"Switchover in progress\",\"phaseReason\":\"drill\"}}" >/dev/null
log "switchover requested"
t=$(date +%s)
until [ "$(primary)" = "$to" ] && [ "$(k get cluster "$cluster" -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ]; do
  [ $(( $(date +%s) - t )) -gt 600 ] && { log "switchover NOT done 600 s later"; break; }
  sleep 1
done
log "primary is $(primary), healthy $(( $(date +%s) - t )) s after the request"
ack_wait ackcheck
ack_collect ackcheck ""
collect
log "done: $out"
