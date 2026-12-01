#!/usr/bin/env bash
# B4. Evidence for an auditor, read from AWS and the cluster rather than from configuration
# files: backup objects are encrypted with the expected KMS key, the bucket blocks public access
# and keeps versions, the key rotates, the backup role reaches only its prefix, every database
# volume is listed with its encryption state, and a restore was tested (B1/B2).
#
#   scripts/b4-compliance.sh 1
drill=b4-compliance; n="${1:?run number}"
RESULTS="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })/results"
source "$(dirname "$0")/../../ha/scripts/lib.sh"
bucket="$(tf backup_bucket)"; role="$(tf backup_role_arn)"; role="${role##*/}"
pass=0; fail=0
check() { # $1 description, $2 number of problems (0 = pass), $3 evidence
  if [ "$2" = 0 ]; then pass=$((pass+1)); r=PASS; else fail=$((fail+1)); r=FAIL; fi
  echo "$r | $1 | $3" >> "$out/checks.txt"
}
echo "# result | check | evidence" > "$out/checks.txt"

objs="$(aws s3api list-objects-v2 --bucket "$bucket" --prefix ha/ --query 'Contents[].Key' --output text | tr '\t' '\n' | grep -v '^None$' || true)"
total=$(printf '%s\n' "$objs" | grep -c . || true)
sample="$(printf '%s\n' "$objs" | shuf -n 25 2>/dev/null || printf '%s\n' "$objs" | head -25)"
key="$(aws s3api get-bucket-encryption --bucket "$bucket" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.KMSMasterKeyID' --output text)"
bad=0; n_s=0
for o in $sample; do
  n_s=$((n_s+1))
  e="$(aws s3api head-object --bucket "$bucket" --key "$o" --query '[ServerSideEncryption,SSEKMSKeyId]' --output text)"
  [ "$(echo "$e" | cut -f1)" = "aws:kms" ] && [ "$(echo "$e" | cut -f2)" = "$key" ] || bad=$((bad+1))
done
check "backup objects encrypted with the backup KMS key" "$bad" "$n_s of $total objects sampled, $bad not encrypted with that key"

v="$(aws s3api get-bucket-versioning --bucket "$bucket" --query Status --output text)"
[ "$v" = Enabled ]; check "bucket versioning on (a deleted or overwritten backup can be recovered)" "$?" "Status=$v"

pab="$(aws s3api get-public-access-block --bucket "$bucket" --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' --output text | tr '\t' ' ')"
[ "$pab" = "True True True True" ]; check "public access blocked" "$?" "$pab"

rot="$(aws kms get-key-rotation-status --key-id "$key" --query KeyRotationEnabled --output text)"
[ "$rot" = True ]; check "backup KMS key rotation on" "$?" "KeyRotationEnabled=$rot"

pol="$(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[0].PolicyArn' --output text)"
ver="$(aws iam get-policy --policy-arn "$pol" --query Policy.DefaultVersionId --output text)"
aws iam get-policy-version --policy-arn "$pol" --version-id "$ver" --query PolicyVersion.Document --output json \
  | sed -E 's/[0-9]{12}/<account>/g; s#arn:aws:kms:[^"]*#<kms-key-arn>#g' > "$out/backup-role-policy.json"
wild=$(grep -cE '"\*"|s3:\*|:\*"' "$out/backup-role-policy.json" || true)
check "backup role scoped to one bucket prefix and one key, no wildcard actions or resources" "$wild" "backup-role-policy.json"

echo "# namespace/pvc | encrypted | kms key" > "$out/volumes.txt"
unenc=0
for nsx in ha drill; do
  for p in $(kubectl -n "$nsx" get pvc -o jsonpath='{.items[*].metadata.name}'); do
    v="$(kubectl get pv "$(kubectl -n "$nsx" get pvc "$p" -o jsonpath='{.spec.volumeName}')" -o jsonpath='{.spec.csi.volumeHandle}')"
    read -r enc kid < <(aws ec2 describe-volumes --volume-ids "$v" --query 'Volumes[0].[Encrypted,KmsKeyId]' --output text | tr -d '\r')  # the Windows AWS CLI ends lines with \r
    [ "$enc" = True ] || unenc=$((unenc+1))
    alias=none
    [ "$kid" != None ] && alias="$(aws kms list-aliases --key-id "$kid" --query 'Aliases[0].AliasName' --output text)"
    echo "$nsx/$p | $enc | $alias" >> "$out/volumes.txt"
  done
done
check "database volumes encrypted at rest" "$unenc" "$unenc unencrypted (volumes.txt)"

last="$(ls -d "$RESULTS"/b1-restore-* "$RESULTS"/b2-pitr-* 2>/dev/null | tail -1)"
ok=1; [ -n "$last" ] && grep -qhE '"lost_acked": 0|validation: PASS' "$last"/* 2>/dev/null && ok=0
check "a restore was tested and verified (B1/B2)" "$ok" "${last##*/}"
log "checks: $pass passed, $fail failed (checks.txt)"
log "done: $out"
