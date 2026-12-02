#!/usr/bin/env bash
# Shared by the HA drills. Source it after setting: drill (name), n (run number).
#
# Each drill writes results/<drill>-<n>/:
#   timeline.txt   what the script did and saw, UTC
#   observer.txt   every 2 s: current and target primary, phase, each instance's node, readiness, role
#   <run>.events.jsonl, verify.json   ackcheck: every write and its outcome, then a re-read of
#                  every acknowledged row (lost = acknowledged but missing)
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && { pwd -W 2>/dev/null || pwd; })"   # ha/
root="$(cd "$here/.." && { pwd -W 2>/dev/null || pwd; })"
ns=ha; cluster=ha
run="$drill-$n"; out="${RESULTS:-$here/results}/$run"
[ -e "$out" ] && { echo "$out exists" >&2; exit 1; }
mkdir -p "$out"
k() { kubectl -n "$ns" "$@"; }
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
tf() { (cd "$root/terraform" && terraform output -raw "$1"); }
primary() { k get cluster "$cluster" -o jsonpath='{.status.currentPrimary}'; }
node_of() { k get pod "$1" -o jsonpath='{.spec.nodeName}'; }
instance_of() { local i; i="$(kubectl get node "$1" -o jsonpath='{.spec.providerID}')"; echo "${i##*/}"; }
t_start=$(date +%s)

observe() {
  echo "# epoch | current primary | target primary | phase | instance:node-az:ready:role ..."
  while :; do
    {
      c="$(k get cluster "$cluster" -o jsonpath='{.status.currentPrimary} | {.status.targetPrimary} | {.status.phase}' 2>/dev/null)"
      p="$(k get pods -l cnpg.io/cluster="$cluster" -o jsonpath='{range .items[*]}{.metadata.name}:{.spec.nodeName}:{.status.conditions[?(@.type=="Ready")].status}:{.metadata.labels.cnpg\.io/instanceRole}{" "}{end}' 2>/dev/null | sed -E 's/ip-[0-9-]+\.[a-z0-9-]+\.compute\.internal/node/g')"
      echo "$(date +%s) | $c | $p"
    } || true
    sleep 2
  done
}
start_observer() {
  observe > "$out/observer.txt" 2>&1 &
  obs=$!
  trap 'kill $obs 2>/dev/null || true; type undo >/dev/null 2>&1 && undo || true' EXIT
}

# ---- ackcheck ------------------------------------------------------------------------------------
# $1 pod, $2 duration (e.g. 10m), $3 extra flags. Runs in the background inside the pod.
ack_start() {
  k exec "$1" -- sh -c "rm -rf /tmp/$run; mkdir -p /tmp/$run; nohup /ko-app/ackcheck run -run $run -workers ${WORKERS:-8} -rate ${RATE:-50} -timeout 2s -duration $2 -out /tmp/$run ${3:-} > /tmp/$run/run.log 2>&1 &"
  log "writer started in $1: ${WORKERS:-8} workers, ${RATE:-50}/s per worker, $2 ${3:-}"
}
ack_stop() { # $1 pod; SIGINT makes ackcheck flush its record and exit. pidof matches the process
  # name, so it cannot match the shell running it (pkill -f did, and killed that shell).
  k exec "$1" -- sh -c 'kill -INT $(pidof ackcheck) 2>/dev/null; true' >/dev/null 2>&1 || true
}
ack_wait() { # $1 pod
  while k exec "$1" -- sh -c "pgrep -f 'ackcheck run -run $run ' >/dev/null"; do sleep 5; done
}
ack_collect() { # $1 pod, $2 file prefix; verify through ha-rw, then copy the evidence out
  k exec "$1" -- /ko-app/ackcheck verify -run "$run" -out "/tmp/$run" ${VERIFY_DSN:+-dsn "$VERIFY_DSN"} > "$out/${2}verify.json" 2> "$out/${2}verify.err" || log "verify failed in $1"
  k exec "$1" -- cat "/tmp/$run/$run.events.jsonl" > "$out/${2}events.jsonl" 2>/dev/null || true
  k exec "$1" -- cat "/tmp/$run/run.log" > "$out/${2}run.log" 2>/dev/null || true
  log "verify ($1): $(tr -d '\n' < "$out/${2}verify.json" | head -c 400)"
}

# ---- node shell (privileged, host namespaces) for network faults ----------------------------------
nodeshell() {
  local node="$1" name="nodeshell-$(echo "$1" | cut -d. -f1)"
  if ! k get pod "$name" >/dev/null 2>&1; then
    k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $name, labels: {app: nodeshell}}
spec:
  nodeName: $node
  hostPID: true
  hostNetwork: true
  restartPolicy: Never
  tolerations: [{operator: Exists}]
  containers:
    - name: sh
      image: public.ecr.aws/docker/library/busybox:1.36
      command: [sleep, "86400"]
      securityContext: {privileged: true}
      volumeMounts: [{name: host, mountPath: /host}]
  volumes: [{name: host, hostPath: {path: /}}]
YAML
    k wait pod/"$name" --for=condition=Ready --timeout=3m >/dev/null
  fi
  echo "$name"
}
hostsh() { k exec "$1" -- chroot /host sh -c "$2"; }

collect() {
  local since; since="$(date -u -d "@$t_start" +%FT%TZ)"
  k get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
  k get cluster "$cluster" -o yaml > "$out/cluster-after.yaml" 2>&1 || true
  for p in $(k get pods -l cnpg.io/cluster="$cluster" -o name 2>/dev/null); do
    k logs "$p" -c postgres --since-time="$since" 2>/dev/null \
      | grep -iE 'promot|demot|failover|switchover|fenc|isolat|shutdown|start|ready|timeline|synchronous|standby|primary' \
      | tail -300 > "$out/postgres-${p#pod/}.txt" || true
  done
  kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since-time="$since" 2>/dev/null \
    | grep -iE 'failover|switchover|promot|primary|fenc|isolat|unreachable|not ready' | tail -400 > "$out/cnpg-operator-lines.txt" || true
  log "collected"
}
