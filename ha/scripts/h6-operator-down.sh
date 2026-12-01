#!/usr/bin/env bash
# H6. The CNPG operator is not running (its node was lost, a bad upgrade, a crash loop) when the
# primary goes away. Failover is the operator's job. How long are writes down, and does
# anything recover without it?
#
#   scripts/h6-operator-down.sh 1    # HOLD (s with the operator down after the fault, default 300)
drill=h6-operator-down; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
undo() { kubectl -n cnpg-system scale deploy/cnpg-controller-manager --replicas=1 >/dev/null 2>&1 || true; }
start_observer
p0="$(primary)"
log "start: primary $p0; operator replicas $(kubectl -n cnpg-system get deploy cnpg-controller-manager -o jsonpath='{.spec.replicas}')"
ack_start ackcheck "$(( ${HOLD:-300} / 60 + 6 ))m"
sleep 60
kubectl -n cnpg-system scale deploy/cnpg-controller-manager --replicas=0 >/dev/null
kubectl -n cnpg-system wait --for=delete pod -l app.kubernetes.io/name=cloudnative-pg --timeout=120s >/dev/null 2>&1 || true
log "operator stopped"
k delete pod "$p0" --grace-period=0 --force >/dev/null 2>&1
log "fault: $p0 force-deleted with the operator down"
sleep "${HOLD:-300}"
log "after ${HOLD:-300}s without the operator: primary $(primary), pods $(k get pods -l cnpg.io/cluster=$cluster --no-headers 2>/dev/null | awk '{print $1":"$3}' | tr '\n' ' ')"
undo
log "operator started again"
t=$(date +%s)
until [ "$(k get cluster "$cluster" -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ] && [ "$(primary)" != "" ]; do
  [ $(( $(date +%s) - t )) -gt 900 ] && { log "NOT healthy 900 s after the operator came back"; break; }
  sleep 2
done
log "healthy $(( $(date +%s) - t )) s after the operator came back, primary $(primary)"
ack_wait ackcheck
ack_collect ackcheck ""
collect
log "done: $out"
