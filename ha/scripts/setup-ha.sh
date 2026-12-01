#!/usr/bin/env bash
# After terraform apply (with ha_nodes = true): the HA cluster and the ackcheck writer only.
#   CNPG_VERSION=1.31.0-rc1 ha/scripts/setup-ha.sh
# Records the versions in ha/results/_versions-<CNPG_VERSION>.txt.
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"; root="$here/.."
cnpg="${CNPG_VERSION:-1.30.2}"
eval "$(cd "$root/terraform" && terraform output -raw kubeconfig_command)" >/dev/null
kubectl apply -f "$root/manifests/storageclass.yaml"
kubectl apply --server-side -f "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$cnpg/cnpg-$cnpg.yaml" >/dev/null
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=5m
kubectl create namespace ha --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$here/manifests/cluster.yaml"
kubectl -n ha wait cluster/ha --for=condition=Ready --timeout=15m

# ackcheck image (ko, no Docker) into the lab's ECR, then the writer pod on a storage node
repo="$(cd "$root/terraform" && terraform output -raw ackcheck_repository)"
ko="$(command -v ko || echo "$(go env GOPATH)/bin/ko")"
aws ecr get-login-password | "$ko" login "${repo%%/*}" --username AWS --password-stdin >/dev/null
img="$(cd "$root/tools/ackcheck" && KO_DOCKER_REPO="$repo" KO_DEFAULTBASEIMAGE=public.ecr.aws/docker/library/busybox:1.36 GOTOOLCHAIN=local \
  "$ko" build . --bare --platform=linux/amd64 --tags "v1-$(date -u +%Y%m%d%H%M%S)" --sbom=none 2>/dev/null)"
ng="$(kubectl get nodes -l '!lab/role' -o jsonpath='{.items[0].metadata.labels.eks\.amazonaws\.com/nodegroup}')"
sed "s#IMAGE#$img#; s#NODEGROUP#$ng#" "$here/manifests/ackcheck.yaml" | kubectl apply -f -
kubectl -n ha wait pod/ackcheck --for=condition=Ready --timeout=5m
{
  echo "date: $(date -u +%F)"
  echo "cloudnative-pg: $cnpg ($(kubectl -n cnpg-system get deploy cnpg-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}'))"
  echo "postgres: $(kubectl -n ha exec ha-1 -c postgres -- postgres --version)"
  echo "cluster defaults: smartShutdownTimeout=$(kubectl -n ha get cluster ha -o jsonpath='{.spec.smartShutdownTimeout}') primaryLease=$(kubectl -n ha get cluster ha -o jsonpath='{.spec.primaryLease}')"
  echo "kubernetes: $(kubectl version -o json | sed -n 's/.*"gitVersion": "\(v[^"]*eks[^"]*\)".*/\1/p' | tail -1)"
} | tee "$here/results/_versions-$cnpg.txt"
