# cnpg-eks-drills

What happens to PostgreSQL on Amazon EKS when the usual things go wrong, measured with
CloudNativePG. The HA and backup drills run a writer that records each acknowledged write,
and afterwards every acknowledged write is looked up again; the storage drills use a 1/s heartbeat
writer instead (see each folder's README for what was verified).

**Site with interactive replays: <https://shanurwan.github.io/cnpg-eks-drills/site/>**

## Results

| | Finding | Numbers |
|---|---|---|
| HA | A partitioned primary with asynchronous replication (CNPG's default) keeps acknowledging writes from clients that can still reach it directly (here a client on the same node; the writer through the `-rw` Service lost 0 in every run) | **211 s** of acknowledged writes lost (16,892); 2,488 with `smartShutdownTimeout: 0`; **0** with `dataDurability: required` |
| HA | Losing the primary while the CNPG operator is down: no failover until the operator returns | 337.7 s outage (vs 23.7 s with the operator up) |
| HA | Failover, switchover, rolling changes, major upgrade | 23.7 s pod loss, 25.1 s node loss, 8.8 s switchover, 6.5–11.3 s rolling change, 101.8 s major upgrade; 0 acknowledged writes lost |
| Storage | EBS allows 4 modifications per volume per 24 h, size and IOPS changes together; the grow a full disk needed was refused | refused until 23.5 h after the first change (AWS's own "wait until" time); recovered via snapshot to a new volume in 354 s |
| Storage | On a full disk, raising `storage.size` does nothing in CNPG 1.30.2 | 21.8 min of failed writes; **80 s** with [PR #11466](https://github.com/cloudnative-pg/cloudnative-pg/pull/11466) |
| Storage | A grow controller that respects the EBS budget, in Go ([operator/](operator)) | same fill: 0 failed writes of 2,474 |
| Storage | First read of a volume restored from a snapshot | 814 s; 154 s with `volumeInitializationRate` |
| Storage | KMS key disabled | running database unaffected; moved pods and new volumes stuck, errors do not mention KMS |
| Backup | Whole cluster lost, restored from S3 | writable in 87 s; acknowledged writes from the last ~73 s (not yet archived) lost |
| Backup | Point-in-time recovery to before a `DELETE` | all 50,410 writes acknowledged more than 1 s before T present, none committed more than 1 s after T |
| Alerts | Full disk: the disk alerts resolved while the disk was still full (the kubelet stopped reporting the volume), the page was "cluster offline" after 6 min; the chart's critical alert never fired (on this small, fast-filling volume it was above 90% for less than its 5 min `for`) | trend alerts fired 5–7 min before the disk filled |
| Alerts | WAL archiving broken for 10 min: no CNPG chart alert | only the docs-sample rule fired (105 s); 864 MiB of WAL piled up |
| Fleet | 24 single-instance clusters on two nodes, one node drained | 19 of 24 clusters down: the other node hit its 29-pod limit before the 31-volume limit |

## Layout

| Folder | What |
|---|---|
| [terraform/](terraform) | EKS 1.35 (3 AZs), EBS CSI driver, snapshot controller, KMS keys, S3 backup bucket with IRSA, ECR, budget alarm |
| [storage/](storage) | S1–S8: disk full, modification budget, drain, node loss, snapshot restore, encryption, optimizing lock, grow controller |
| [ha/](ha) | H1–H7, U1: pod/node loss, partition (split brain), switchover, rolling changes, operator down, plugin upgrades, major upgrade |
| [backup-restore/](backup-restore) | B1–B4: full loss, point-in-time recovery, archive outage, compliance evidence |
| [observability/](observability) | which alerts fire, and when, for the same faults |
| [fleet/](fleet) | F1: density and drains with many small clusters |
| [operator/](operator) | volumegrow: Go controller, CRD `VolumeGrowPolicy`, tests |
| [tools/ackcheck](tools/ackcheck) | the writer that records and verifies every acknowledged write |
| [site/](site) | the replay site (static, built from the results) |

Each drill folder has a README with its findings, failure modes, validation and limits; each run's
raw data is under `results/<drill>-<run>/`. Runs that did not test what they meant to are kept and
marked (`ABORTED.txt`, `PARTIAL.txt`, `CORRECTION.txt`).

## Run it

```sh
cd terraform && cp terraform.tfvars.example terraform.tfvars   # region, profile, your IP, alert email
terraform apply                                               # ~20 min
cd .. && scripts/setup.sh                                     # StorageClass, CloudNativePG, Postgres, writer
storage/scripts/s1-disk-full.sh 1                             # every script documents its parameters
python site/export.py                                         # rebuild the replay data and figures
terraform destroy
```

Cost: the whole set ran in about a day on up to six m7i-flex.large nodes plus the EKS control plane;
roughly $10 at on-demand list prices (an estimate; the account's free-plan credits covered it).
Destroy the lab after use: the budget alarm in terraform/ is a backstop, not a limit.

## Tested with

EKS 1.35 (v1.35.9), Amazon Linux 2023 nodes, EBS CSI driver v1.68.1 (EKS add-on), external-resizer
v2.3.0, CloudNativePG 1.30.2, PostgreSQL 18.7 (and 17.12 → 18.7), barman-cloud plugin v0.16.0,
kube-prometheus-stack 94.3.0, cloudnative-pg `cluster` chart v0.9.0 (alert rules), ap-southeast-2,
December 2026.

## Limits

One run per configuration unless stated; times depend on data size, volume size and instance type.
One region and one storage type (gp3). Lab scale: three instances per HA cluster, 24 clusters in the
fleet drill.
