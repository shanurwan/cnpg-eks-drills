#!/usr/bin/env bash
# S4. The node that runs Postgres stops without a drain (hardware failure, kernel panic, a
# forced stop). The EBS volume stays attached to the stopped instance. What recovers it, and
# when: Kubernetes on its own, the node group replacing the instance, or an operator applying
# the out-of-service taint?
#
#   scripts/s4-node-loss.sh 1        # HOLD (s to watch with no intervention, default 1200),
#                                    # OOS=1 to apply the out-of-service taint after HOLD,
#                                    # FAULT=stop (EC2 forced stop, default) | panic (kernel crash)
#
# FAULT=stop turned out to be a clean shutdown on Amazon Linux 2023 EKS nodes: the kubelet's graceful
# node shutdown stops the pods and the volume is detached (run 1). FAULT=panic crashes the kernel through
# /proc/sysrq-trigger from a privileged pod on the node: no graceful shutdown, as in a hardware fault.
drill=s4-node-loss${FAULT:+-$FAULT}; n="${1:?run number}"
source "$(dirname "$0")/lib.sh"
writer_elsewhere
node="$(k get pod "$pod" -o jsonpath='{.spec.nodeName}')"
inst="$(kubectl get node "$node" -o jsonpath='{.spec.providerID}')"; inst="${inst##*/}"
undo() {
  kubectl taint node "$node" node.kubernetes.io/out-of-service- >/dev/null 2>&1 || true
  s="$(aws ec2 describe-instances --instance-ids "$inst" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || true)"
  [ "$s" = stopped ] && aws ec2 start-instances --instance-ids "$inst" >/dev/null 2>&1 && log "undo: started the stopped instance" || true
}
start_observer
( while :; do
    echo "$(date +%s) node=$(kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo gone) instance=$(aws ec2 describe-instances --instance-ids "$inst" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null) pod=$(k get pod "$pod" -o jsonpath='{.spec.nodeName} {.status.phase} {.metadata.deletionTimestamp}' 2>/dev/null) va=$(kubectl get volumeattachments -o jsonpath='{range .items[*]}{.spec.nodeName}:{.status.attached} {end}' 2>/dev/null)"
    sleep 10
  done ) > "$out/nodes.txt" 2>&1 &
obs2=$!
trap 'kill $obs $obs2 2>/dev/null || true; undo' EXIT
log "start: $pod on $node (<instance>)"
if [ "${FAULT:-stop}" = panic ]; then
  k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: crash-$n}
spec:
  nodeName: $node
  hostPID: true
  restartPolicy: Never
  tolerations: [{operator: Exists}]
  containers:
    - name: c
      image: public.ecr.aws/docker/library/busybox:1.36
      command: [sleep, "3600"]
      securityContext: {privileged: true}
YAML
  k wait pod "crash-$n" --for=condition=Ready --timeout=120s >/dev/null
  # The exec never returns: the node is gone. Run it in the background and move on.
  k exec "crash-$n" -- sh -c 'echo 1 > /proc/sys/kernel/sysrq; echo c > /proc/sysrq-trigger' >/dev/null 2>&1 &
  sleep 2
  log "fault: kernel panic triggered on the node (sysrq c)"
else
  aws ec2 stop-instances --force --instance-ids "$inst" >/dev/null
  log "fault: instance force-stopped"
fi
t=$(date +%s)
if wait_writes_ok "${HOLD:-1200}"; then
  log "recovered with no intervention, $(( $(date +%s) - t )) s after the stop"
elif [ "${OOS:-1}" = 1 ] && kubectl get node "$node" >/dev/null 2>&1; then
  kubectl taint node "$node" node.kubernetes.io/out-of-service=nodeshutdown:NoExecute --overwrite >/dev/null
  log "intervention: out-of-service taint on $node"
  t2=$(date +%s)
  wait_pod_ready 900 || true
  wait_writes_ok 900 && log "writes OK $(( $(date +%s) - t2 )) s after the taint, $(( $(date +%s) - t )) s after the stop" || true
fi
kubectl get volumeattachments -o wide > "$out/volumeattachments.txt" 2>&1 || true
k describe pod "$pod" 2>/dev/null | sed -n '/^Events:/,$p' > "$out/pod-events.txt" || true
collect
log "done: $out"
