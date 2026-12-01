#!/usr/bin/env bash
# What EBS itself allows, with no Kubernetes in the way. One unattached gp3 volume is grown
# again and again. Each grow is tried as early as possible:
#   - while the previous change is still "modifying"
#   - as soon as it is "optimizing"
#   - after it is "completed"
# The output shows the state transitions, how long each one took, and each error returned by
# ModifyVolume, including what happens on the fifth change in 24 hours.
#
#   scripts/raw-ebs-modify.sh 1          # SIZE (default 10 GiB), AZ (default <region>a), GROWS (default 5)
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"
n="${1:?run number}"
out="$here/results/raw-ebs-$n"
[ -e "$out" ] && { echo "$out exists" >&2; exit 1; }
mkdir -p "$out"
: "${AWS_REGION:?}"
size="${SIZE:-10}"; az="${AZ:-${AWS_REGION}a}"; grows="${GROWS:-5}"
log() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$out/timeline.txt"; }
t0=$(date +%s)
el() { echo "+$(( $(date +%s) - t0 ))s"; }

vol=$(aws ec2 create-volume --availability-zone "$az" --size "$size" --volume-type gp3 \
  --tag-specifications "ResourceType=volume,Tags=[{Key=Project,Value=storage-drill},{Key=Run,Value=raw-ebs-$n}]" \
  --query VolumeId --output text)
trap 'aws ec2 delete-volume --volume-id "$vol" >/dev/null 2>&1 && log "deleted volume" || log "DELETE FAILED, remove the volume by hand"' EXIT
echo "volume_type=gp3 size=${size}GiB az=$az" > "$out/run.txt"
aws ec2 wait volume-available --volume-ids "$vol"
log "$(el) created ${size}GiB gp3, available"

state() { aws ec2 describe-volumes-modifications --volume-ids "$vol" \
  --query 'VolumesModifications[0].[ModificationState,Progress,TargetSize]' --output text 2>/dev/null || echo none; }
try_grow() { # $1 target size, $2 label
  local r
  log "$(el) before grow to ${1}GiB, latest change: $(state | tr '\t' ' ')"
  if r=$(aws ec2 modify-volume --volume-id "$vol" --size "$1" --query 'VolumeModification.ModificationState' --output text 2>&1); then
    log "$(el) grow to ${1}GiB ($2): ACCEPTED, state=$r"; return 0
  else
    log "$(el) grow to ${1}GiB ($2): REJECTED: $(echo "$r" | tr '\n' ' ')"; return 1
  fi
}
wait_state() { # $1 regex; polls every 2 s and records each transition
  local last="" s
  while :; do
    s="$(state)"
    [ "$s" != "$last" ] && { log "$(el) state: $s"; last="$s"; }
    echo "$s" | grep -qE "$1" && return 0
    sleep 2
  done
}

cur=$size; accepted=0
for i in $(seq 1 "$grows"); do
  cur=$(( cur + 1 ))
  if [ "$accepted" -gt 0 ]; then
    # Grow as early as possible after the previous change: during modifying, then optimizing.
    try_grow "$cur" "#$i right after the previous grow" && { accepted=$((accepted+1)); continue; } || true
    wait_state '^optimizing|^completed'
    try_grow "$cur" "#$i once the previous is optimizing or completed" && { accepted=$((accepted+1)); continue; } || true
    wait_state '^completed'
    if ! try_grow "$cur" "#$i after previous completed"; then
      log "$(el) stop: grow #$i rejected even after completion"; break
    fi
  else
    try_grow "$cur" "#$i first" || exit 1
  fi
  accepted=$((accepted+1))
done
wait_state '^completed|^failed'
aws ec2 describe-volumes-modifications --volume-ids "$vol" --output json > "$out/modifications.json"
log "$(el) done, accepted=$accepted"
