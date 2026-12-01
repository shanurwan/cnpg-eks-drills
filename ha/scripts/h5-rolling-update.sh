#!/usr/bin/env bash
# H5. A configuration change that needs a restart (max_connections) rolls through the cluster:
# standbys first, then the primary. CNPG restarts the primary in place by default
# (primaryUpdateMethod: restart); with METHOD=switchover it promotes a standby first.
# Write downtime and acknowledged writes lost for each method.
#
#   scripts/h5-rolling-update.sh 1   # METHOD (restart|switchover, default restart), WRITE_FOR (default 8m)
# The change alternates 100 <-> 120. Compare runs that move in the same direction: lowering it
# makes CNPG change the primary first (standbys must have at least the primary's value).
drill=h5-rolling-update-${METHOD:-restart}; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
cur="$(k get cluster "$cluster" -o jsonpath='{.spec.postgresql.parameters.max_connections}')"
next=$(( ${cur:-100} == 100 ? 120 : 100 ))
k patch cluster "$cluster" --type merge -p "{\"spec\":{\"primaryUpdateMethod\":\"${METHOD:-restart}\"}}" >/dev/null
sleep 10
start_observer
log "start: primary $(primary), max_connections ${cur:-100} -> $next, primaryUpdateMethod ${METHOD:-restart}"
ack_start ackcheck "${WRITE_FOR:-8m}"
sleep 60
k patch cluster "$cluster" --type merge -p "{\"spec\":{\"postgresql\":{\"parameters\":{\"max_connections\":\"$next\"}}}}" >/dev/null
log "change applied"
t=$(date +%s)
# Wait for the rollout to start (run 1 read "healthy" before CNPG had begun), then to finish.
until [ "$(k get cluster "$cluster" -o jsonpath='{.status.phase}')" != "Cluster in healthy state" ]; do
  [ $(( $(date +%s) - t )) -gt 180 ] && { log "rollout did NOT start within 180 s"; break; }
  sleep 1
done
log "rollout started $(( $(date +%s) - t )) s after the change: $(k get cluster "$cluster" -o jsonpath='{.status.phase}')"
until [ "$(k get cluster "$cluster" -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ]; do
  [ $(( $(date +%s) - t )) -gt 900 ] && { log "NOT healthy 900 s later"; break; }
  sleep 2
done
log "rollout done $(( $(date +%s) - t )) s after the change, primary $(primary)"
ack_wait ackcheck
ack_collect ackcheck ""
collect
log "done: $out"
