#!/usr/bin/env bash
# B3. WAL archiving to S3 breaks under write load (an IAM change, a bucket policy, an expired
# credential), then is fixed. An explicit Deny on s3:PutObject is added to the backup role for
# OUTAGE seconds, then removed.
#
# When does the first archive attempt fail, and what reports it (the Cluster's
# ContinuousArchiving condition, pg_stat_archiver, events)? How much WAL piles up on the
# primary's volume? How long after the fix is the backlog archived?
#
#   scripts/b3-archive-outage.sh 1   # OUTAGE (s, default 600)
drill=b3-archive-outage; n="${1:?run number}"
RESULTS="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })/results"
source "$(dirname "$0")/../../ha/scripts/lib.sh"
role="$(tf backup_role_arn)"; role="${role##*/}"; bucket="$(tf backup_bucket)"
policy=drill-deny-archive
undo() { aws iam delete-role-policy --role-name "$role" --policy-name "$policy" >/dev/null 2>&1 || true; }
start_observer
pq() { k exec "$(primary)" -c postgres -- psql -X -Atc "$1" 2>/dev/null || echo "?"; }
archiver() {
  echo "# epoch | archived last-archived failed last-failed ready-files pg_wal-MiB | ContinuousArchiving reason"
  while :; do
    a="$(pq "select archived_count, coalesce(last_archived_wal,'-'), failed_count, coalesce(last_failed_wal,'-'), (select count(*) from pg_ls_archive_statusdir() where name like '%.ready'), (select sum(size)/1048576 from pg_ls_waldir()) from pg_stat_archiver" | tr '|' ' ')"
    c="$(k get cluster "$cluster" -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status} {.status.conditions[?(@.type=="ContinuousArchiving")].reason}')"
    echo "$(date +%s) | $a | $c"
    sleep 10
  done
}
archiver > "$out/archiver.txt" 2>&1 &
obs="$obs $!"
WORKERS=8 RATE=200 ack_start ackcheck "$(( ${OUTAGE:-600} / 60 + 8 ))m"
sleep 120
deny='{"Version":"2012-10-17","Statement":[{"Sid":"DrillDenyArchive","Effect":"Deny","Action":"s3:PutObject","Resource":"arn:aws:s3:::BUCKET/*"}]}'
aws iam put-role-policy --role-name "$role" --policy-name "$policy" --policy-document "${deny/BUCKET/$bucket}"
echo "$deny" > "$out/deny-policy.json"
log "fault: Deny s3:PutObject on the backup role for ${OUTAGE:-600}s"
t=$(date +%s); seen=""
while [ $(( $(date +%s) - t )) -lt "${OUTAGE:-600}" ]; do
  c="$(k get cluster "$cluster" -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}')"
  if [ -z "$seen" ] && [ "$c" = False ]; then seen=1; log "ContinuousArchiving=False $(( $(date +%s) - t )) s after the fault"; fi
  sleep 5
done
[ -z "$seen" ] && log "ContinuousArchiving stayed True for the whole ${OUTAGE:-600} s outage"
undo
log "fixed: Deny removed"
t=$(date +%s)
while :; do
  r="$(pq "select count(*) from pg_ls_archive_statusdir() where name like '%.ready'")"
  if [ "$r" = 0 ]; then log "backlog archived $(( $(date +%s) - t )) s after the fix"; break; fi
  if [ $(( $(date +%s) - t )) -gt 1800 ]; then log "backlog NOT archived 1800 s after the fix ($r .ready)"; break; fi
  sleep 10
done
ack_wait ackcheck
ack_collect ackcheck ""
k logs "$(primary)" -c plugin-barman-cloud --since-time="$(date -u -d "@$t_start" +%FT%TZ)" 2>/dev/null \
  | grep -iE 'error|denied|403|fail' | tail -100 | sed -E 's/[0-9]{12}/<account>/g' > "$out/plugin-errors.txt" || true
collect
log "done: $out"
