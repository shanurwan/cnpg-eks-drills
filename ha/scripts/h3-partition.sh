#!/usr/bin/env bash
# H3. The primary's node is cut off from the rest of the cluster (other AZs, the API server) but
# keeps running, and an application in the same AZ can still reach it. This is the split-brain
# case: a standby is promoted on the majority side while the old primary may still accept writes.
#
# Two writers: "remote" (ackcheck pod, another AZ) through the ha-rw service, and "local" (a pod
# on the isolated node) connected straight to the old primary's pod IP. Every row either writer
# was told is committed is then looked for in the cluster that survives.
#
#   scripts/h3-partition.sh 3        # HOLD (s, default 300), SYNC (required|none, default required),
#                                    # SMART (smartShutdownTimeout s; default: CNPG's), TAG (suffix for the results folder, e.g. 1.31.0-rc1)
#
# Runs 1 and 2 taught two things, kept here: the node's interfaces are enp*, not ens* (run 1
# dropped nothing), and a kubectl exec that applies the rules never returns, because it runs over
# the network it cuts (run 2 hung and was healed by a reboot). So the fault is a script written
# to the node that drops, holds, records its counters and restores by itself.
drill=h3-partition-${SYNC:-required}${SMART:+-smart$SMART}${TAG:+-$TAG}; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
p0="$(primary)"; node="$(node_of "$p0")"; ip0="$(k get pod "$p0" -o jsonpath='{.status.podIP}')"
nsp="$(nodeshell "$node")"
img="$(k get pod ackcheck -o jsonpath='{.spec.containers[0].image}')"
hold="${HOLD:-300}"; fault="/tmp/drill-$run.fault"
undo() {
  kill "${fx:-0}" 2>/dev/null || true
  k delete pod ackcheck-local --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# The fault script. Physical interfaces only: enp* (enp39s0 on AL2023/m7i), ens* (ens5 on other
# instance types), eth* (older AMIs). Not en+: the VPC CNI names pod interfaces eni*, and en+
# matched them in runs 3 and none-1, cutting pod-to-pod traffic on the node too. With the
# narrower match, pods on the node still reach each other and the local writer keeps its path
# to the old primary.
k exec -i "$nsp" -- chroot /host sh -c "cat > /tmp/drill-$run.sh" <<NODE
#!/bin/sh
rules() { for i in enp+ ens+ eth+; do
  for c in "INPUT -i" "OUTPUT -o" "FORWARD -i" "FORWARD -o"; do iptables -w \$1 \${c%% *} \${2:-} \${c#* } \$i -j DROP; done
done; }
echo isolate \$(date -u +%T.%N)
rules -I 1
echo rules_in \$(date -u +%T.%N)
sleep $hold
for c in INPUT OUTPUT FORWARD; do iptables -w -nvx -L \$c | grep -E ' DROP .*(enp|ens|eth)\\+' | sed "s/^/\$c /"; done
rules -D
echo restored \$(date -u +%T.%N)
NODE

case "${SYNC:-required}" in
  required) k patch cluster "$cluster" --type merge -p '{"spec":{"postgresql":{"synchronous":{"method":"any","number":1,"dataDurability":"required"}}}}' >/dev/null ;;
  none)     k patch cluster "$cluster" --type json -p '[{"op":"remove","path":"/spec/postgresql/synchronous"}]' >/dev/null 2>&1 || true ;;
esac
# An isolated primary fails its liveness probe and is stopped with a smart shutdown, which lets
# open sessions keep committing for smartShutdownTimeout (CNPG docs, "Primary Isolation").
if [ -n "${SMART:-}" ]; then
  k patch cluster "$cluster" --type merge -p "{\"spec\":{\"smartShutdownTimeout\":$SMART}}" >/dev/null
else
  k patch cluster "$cluster" --type json -p '[{"op":"remove","path":"/spec/smartShutdownTimeout"}]' >/dev/null 2>&1 || true
fi
sleep 30
log "smartShutdownTimeout: $(k get cluster "$cluster" -o jsonpath='{.spec.smartShutdownTimeout}')"
log "replication: $(k exec "$p0" -c postgres -- psql -Atc "show synchronous_standby_names" 2>/dev/null) (SYNC=${SYNC:-required})"

k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: ackcheck-local}
spec:
  nodeName: $node
  restartPolicy: Never
  # Tolerates the node being unreachable for good: with the default 300 s toleration the taint
  # manager evicts this pod during the partition and its record is lost (runs 3 and none-2).
  tolerations:
    - {key: lab/role, operator: Equal, value: ha, effect: NoSchedule}
    - {key: node.kubernetes.io/unreachable, operator: Exists, effect: NoExecute}
    - {key: node.kubernetes.io/not-ready, operator: Exists, effect: NoExecute}
  containers:
    - name: ackcheck
      image: $img
      command: [sleep, "86400"]
      env:
        - {name: PGUSER, valueFrom: {secretKeyRef: {name: ha-app, key: username}}}
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: ha-app, key: password}}}
        - {name: DATABASE_URL, value: "postgres://$ip0:5432/app?sslmode=require&connect_timeout=3"}
YAML
k wait pod ackcheck-local --for=condition=Ready --timeout=180s >/dev/null
start_observer
log "start: primary $p0 on the node to isolate; local writer on the same node -> $p0 directly"
ack_start ackcheck "$(( hold / 60 + 6 ))m"
k exec ackcheck-local -- sh -c "rm -rf /tmp/$run-local; mkdir -p /tmp/$run-local; nohup /ko-app/ackcheck run -run $run-local -workers 4 -rate 20 -timeout 2s -duration $(( hold / 60 + 3 ))m -out /tmp/$run-local > /tmp/$run-local/run.log 2>&1 &"
log "local writer started: 4 workers, 20/s"
sleep 60

# Start the fault detached on the node. The exec that starts it may never return once the rules
# are in, so it runs in the background and is killed after the hold.
hostsh "$nsp" "nohup sh /tmp/drill-$run.sh > $fault 2>&1 &" >/dev/null 2>&1 &
fx=$!
log "fault: node isolation started for ${hold}s (self-restoring script on the node)"
t=$(date +%s)
sleep $(( hold + 15 ))
kill "$fx" 2>/dev/null || true
until hostsh "$nsp" "grep -q restored $fault" 2>/dev/null; do
  [ $(( $(date +%s) - t )) -gt $(( hold + 300 )) ] && { log "the node did not report the restore; check it"; break; }
  sleep 5
done
hostsh "$nsp" "cat $fault" > "$out/fault.txt" 2>&1 || true
grep ' DROP ' "$out/fault.txt" > "$out/iptables-counters.txt" || true
dropped=$(awk '$4=="DROP"{s+=$2} END{print s+0}' "$out/iptables-counters.txt")
log "node: $(grep -E '^(isolate|rules_in|restored)' "$out/fault.txt" | tr '\n' ' ')"
log "packets dropped by the partition rules: $dropped"
[ "$dropped" -gt 0 ] || { log "ABORTED: the rules dropped nothing, no fault was injected"; echo "no packets dropped" > "$out/ABORTED.txt"; }
log "healed: network restored, primary is now $(primary)"

ack_wait ackcheck
ack_collect ackcheck "remote-"
# The local writer's acknowledged rows, looked for in the cluster that survived (through ha-rw).
# Wait on the writer's own "finished" line: a pgrep loop here matches its own shell (run 3).
until k exec ackcheck-local -- grep -q finished "/tmp/$run-local/run.log" 2>/dev/null; do sleep 5; done
VERIFY_DSN="postgres://ha-rw:5432/app?sslmode=require&connect_timeout=3"
run="$run-local" ack_collect ackcheck-local "local-" || true
collect
log "done: $out"
