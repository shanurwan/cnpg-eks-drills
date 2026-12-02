# Backup and restore: WAL archiving to S3, restores you can trust

The HA cluster (three instances, synchronous replication) archives WAL and takes base backups to
S3 through the barman-cloud plugin v0.16.0. Credentials come from IRSA, the bucket is versioned,
blocks public access and is encrypted with its own KMS key. Each drill writes with ackcheck and then
looks up every acknowledged write in the restored cluster.

## Findings

| # | Drill | Result |
|---|---|---|
| B1 | Whole cluster lost while writing, restored from S3 | Writable **87 s** after the restore was asked for. **29,279 of 95,911** acknowledged writes missing: every one acknowledged after 09:35:57, the last ~73 s, still in WAL not yet archived (the newest archived segment was 82 s old) |
| B1 | Same, WAL switched and archived just before the loss (a planned move) | Writable in 90 s, **0 of 95,984** lost |
| B2 | Point-in-time recovery to just before a `DELETE` of every row | Restored in 85 s. All 50,410 writes acknowledged before T present, 0 rows committed after T present, 798 within ±1 s of T reported, not judged |
| B3 | WAL archiving denied (IAM `Deny s3:PutObject`) for 10 min under ~1,600 commits/s | Applications unaffected: 0 of 1,712,560 lost. Cluster condition `ContinuousArchiving=False` after 21 s. **WAL on the primary grew to 864 MiB.** Backlog archived 77 s after the fix |

**The RPO of losing a whole cluster is the archive lag at that moment.** With the defaults, WAL is
archived when a 16 MB segment fills or `archive_timeout` (5 min) passes. At this write rate that was
more than a minute of acknowledged writes. Measure `now() - pg_stat_archiver.last_archived_time` and
alert on it; lower `archive_timeout` if minutes of loss are not acceptable for a region-level event.

**An archive outage is silent to applications and to the CNPG Helm chart's alerts.** Of the alert
rules deployed (the chart's 19, CNPG's documentation sample, kube-prometheus-stack's defaults), only
the documentation sample's `LastFailedArchiveTime` fired, 105 s after the first failure
([alerts.txt](results/b3-archive-outage-1/alerts.txt)). Meanwhile the WAL it cannot ship stays on the
primary's volume: 864 MiB in 10 min here, a disk-full outage if the archive stays broken long enough.

## Failure modes covered

| Failure mode | Drill | Detected by | Recovery measured |
|---|---|---|---|
| Loss of the whole cluster | B1 | n/a (the cluster is gone) | 87–90 s to writable; RPO = archive lag |
| Bad change, needs point-in-time recovery | B2 | n/a | 85 s; every write acknowledged more than 1 s before T present, none committed more than 1 s after |
| Archive storage unreachable | B3 | `ContinuousArchiving` condition (21 s), docs-sample alert (105 s); not by the chart's alerts | backlog 77 s after the fix |
| Restore cluster's service account not trusted by the backup role | B1 run 1 | restore job logs (`Refreshing temporary credentials failed`) | fixed by naming; see [ABORTED.txt](results/b1-restore-now-1/ABORTED.txt) |

## Validation

- Every acknowledged write of each run is looked up in the restored cluster (ackcheck `verify`);
  B2 also checks that nothing committed after T came back, from the time each row records (`now()`, the transaction's start); 798 writes within 1 s of T are
  not judged, 406 of them present.
- The B3 fault is an explicit IAM policy, read back after it was applied; the plugin's own error
  lines are in [plugin-errors.txt](results/b3-archive-outage-1/plugin-errors.txt).

## Limits

- One run per drill; restore times are for a few GB and grow with data size and WAL to replay.
- Same region and bucket; cross-region copies were not tested.
- Backups taken from a standby (`target: prefer-standby`) on a database with no writes cannot be
  restored until the primary switches WAL: that is
  [plugin-barman-cloud#652](https://github.com/cloudnative-pg/plugin-barman-cloud/issues/652), not
  repeated here.

## Run it

```sh
backup-restore/manifests/enable-archiving.sh     # ObjectStore, IRSA annotation, plugin, daily backup
MODE=now backup-restore/scripts/b1-restore.sh 2
backup-restore/scripts/b2-pitr.sh 1
backup-restore/scripts/b3-archive-outage.sh 1    # OUTAGE seconds
```
