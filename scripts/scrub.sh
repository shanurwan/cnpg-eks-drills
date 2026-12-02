#!/usr/bin/env bash
# Removes identifiers of the AWS account the drills ran in from everything that would be
# committed: account ID, ECR registry host, KMS key ARNs, EC2 instance/volume/snapshot IDs,
# public IPs of the operator's workstation, local paths of the checkout. Then fails if any of them is still found.
#
#   scripts/scrub.sh            # rewrite in place, then check
#   scripts/scrub.sh --check    # check only
set -euo pipefail
cd "$(dirname "$0")/.."
acct="$(cd terraform && terraform output -raw kms_key_arn 2>/dev/null | cut -d: -f5)"
[ -n "$acct" ] || { echo "cannot read the account ID from terraform output" >&2; exit 1; }
ips="$(sed -n 's/.*admin_cidrs *= *\[\(.*\)\].*/\1/p' terraform/terraform.tfvars 2>/dev/null | tr -d '" ' | tr ',' '\n' | cut -d/ -f1)"
# Text files only: images and the gzipped writer records are binary (the latter hold no account data;
# they are checked with zgrep below).
files() { git ls-files -co --exclude-standard | grep -vE '\.(png|jpg|gz)$' ; }

if [ "${1:-}" != --check ]; then
  files | while read -r f; do
    [ -f "$f" ] || continue
    sed -i -E \
      -e "s#arn:aws:kms:[a-z0-9-]+:$acct:key/[0-9a-f-]+#<kms-key-arn>#g" \
      -e "s#$acct\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com#<ecr>#g" \
      -e "s#arn:aws:iam::$acct:#arn:aws:iam::<account>:#g" \
      -e "s#\b$acct\b#<account>#g" \
      -e 's#\bi-[0-9a-f]{17}\b#<instance>#g' \
      -e 's#\bvol-[0-9a-f]{17}\b#<ebs-volume>#g' \
      -e 's#\bsnap-[0-9a-f]{17}\b#<ebs-snapshot>#g' \
      -e 's#(/[a-z]|[A-Za-z]:)/Users/[^"]*/project/[a-z0-9-]+/##g' \
      "$f"
    for ip in $ips; do sed -i "s#${ip//./\\.}#<admin-ip>#g" "$f"; done
  done
fi

bad=0
check() { local hits; hits="$(files | xargs grep -nE "$1" 2>/dev/null | head -5 || true)"; [ -z "$hits" ] || { echo "FOUND $2:"; echo "$hits"; bad=1; }; }
check "\b$acct\b" "account ID"
check '\bi-[0-9a-f]{17}\b' "instance ID"
check '\bvol-[0-9a-f]{17}\b' "volume ID"
check 'arn:aws:kms:[a-z0-9-]+:[0-9]{12}:' "KMS ARN"
check '@gmail\.com|@yahoo\.' "email address"
check '[A-Za-z]:/Users/|/c/Users/' "local path"
for ip in $ips; do check "${ip//./\\.}" "admin IP"; done
[ "$bad" = 0 ] && echo "scrub check: clean" || { echo "scrub check: FAILED" >&2; exit 1; }
for f in $(git ls-files -co --exclude-standard | grep '\.gz$'); do
  zgrep -qE "\b$acct\b|\bi-[0-9a-f]{17}\b|\bvol-[0-9a-f]{17}\b" "$f" && { echo "FOUND in $f (gzipped): scrub it before committing" >&2; exit 1; }
done
echo "gzipped records: clean"
