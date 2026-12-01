#!/usr/bin/env bash
# Turns on WAL archiving and backups for the "ha" cluster: the ObjectStore, the IRSA role on the
# cluster's service account, the plugin on the Cluster, and a daily ScheduledBackup.
set -euo pipefail
here="$(cd "$(dirname "$0")" && { pwd -W 2>/dev/null || pwd; })"
tf() { (cd "$here/../../terraform" && terraform output -raw "$1"); }
sed "s#BUCKET#$(tf backup_bucket)#" "$here/objectstore.yaml" | kubectl apply -f -
kubectl -n ha patch cluster ha --type merge -p "{
  \"spec\": {
    \"serviceAccountTemplate\": {\"metadata\": {\"annotations\": {\"eks.amazonaws.com/role-arn\": \"$(tf backup_role_arn)\"}}},
    \"plugins\": [{\"name\": \"barman-cloud.cloudnative-pg.io\", \"isWALArchiver\": true, \"parameters\": {\"barmanObjectName\": \"s3\"}}]
  }}"
kubectl apply -f "$here/scheduled-backup.yaml"
