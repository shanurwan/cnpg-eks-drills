#!/usr/bin/env bash
# Build the image with ko (no Docker needed), push it to the lab's ECR repository, and deploy
# the CRD, RBAC and the controller. The image is referenced by digest.
#
#   operator/deploy.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && { pwd -W 2>/dev/null || pwd; })"
cd "$here"
repo="$(cd ../terraform && terraform output -raw volumegrow_repository)"
ko="$(command -v ko || echo "$(go env GOPATH)/bin/ko")"
aws ecr get-login-password | "$ko" login "${repo%%/*}" --username AWS --password-stdin >/dev/null
export KO_DOCKER_REPO="$repo"
# Tags are immutable in the repository, so each build gets a timestamp tag.
image="$("$ko" build ./cmd --bare --platform=linux/amd64 --tags "v0.1.0-$(date -u +%Y%m%d%H%M%S)" --sbom=none)"
kubectl apply -f config/crd/
kubectl apply -f config/rbac.yaml
sed "s#image: IMAGE#image: $image#" config/deployment.yaml | kubectl apply -f -
kubectl -n volumegrow-system rollout status deploy/volumegrow --timeout=5m
echo "deployed ${image##*@}"
