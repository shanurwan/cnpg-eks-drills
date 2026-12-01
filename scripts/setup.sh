#!/usr/bin/env bash
# After terraform apply: kubeconfig, StorageClass, CloudNativePG, one Postgres instance and the
# heartbeat writer. Records the versions in versions.txt.
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"
cnpg="${CNPG_VERSION:-1.30.2}"
eval "$(cd "$here/terraform" && terraform output -raw kubeconfig_command)" >/dev/null
kubectl apply -f "$here/manifests/storageclass.yaml"
kubectl apply --server-side -f "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$cnpg/cnpg-$cnpg.yaml"
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=5m
kubectl create namespace drill --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$here/manifests/cluster.yaml"
kubectl -n drill wait cluster/pg --for=condition=Ready --timeout=10m
kubectl apply -f "$here/manifests/writer.yaml"
kubectl -n drill wait pod/writer --for=condition=Ready --timeout=5m
{
  echo "date: $(date -u +%F)"
  echo "kubernetes: $(kubectl version -o json | sed -n 's/.*"gitVersion": "\(v[^"]*eks[^"]*\)".*/\1/p' | tail -1)"
  echo "ebs-csi: $(kubectl -n kube-system get deploy ebs-csi-controller -o jsonpath='{range .spec.template.spec.containers[*]}{.name}={.image}{"\n"}{end}' | sed 's/^/  /;s/[0-9]\{12\}\.dkr\.ecr\.[a-z0-9-]*\.amazonaws\.com/<ecr>/')"
  echo "cloudnative-pg: $cnpg"
  echo "postgres: $(kubectl -n drill exec pg-1 -c postgres -- postgres --version)"
  echo "node: $(kubectl get nodes -o jsonpath='{.items[0].metadata.labels.node\.kubernetes\.io/instance-type} {.items[0].status.nodeInfo.osImage} {.items[0].status.nodeInfo.kubeletVersion}')"
} > "$here/versions.txt"
cat "$here/versions.txt"
