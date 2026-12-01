# Storage: Postgres on EBS through the CSI driver

PostgreSQL (CloudNativePG, one instance) on gp3 volumes provisioned by the EBS CSI driver, on
EKS. Each drill is a thing that happens to every team running databases on EKS: the disk fills,
the volume is grown, the node is drained or lost, a volume is restored from a snapshot, the data
has to be encrypted with the company's key. A heartbeat writer (one insert per second through
the read-write service) records what an application sees the whole time.

Versions: EKS 1.35, EBS CSI driver v1.68.1 (EKS add-on), external-resizer v2.3.0,
CloudNativePG 1.30.2, PostgreSQL 18.7, m7i-flex.large nodes, ap-southeast-2
([versions.txt](../versions.txt)).

## Findings

| # | What happened | What it cost | What to do |
|---|---|---|---|
| S1 | The disk filled. Raising `storage.size` on the Cluster, the obvious fix, did nothing: CNPG does not resize PVCs while an instance reports no space. | **21.8 min** of failed writes, of which the storage operation was **85 s** | Grow before full (S8). On a full disk, patch the PVC first, then the Cluster ([CNPG docs](https://cloudnative-pg.io/documentation/current/instance_manager/#disk-full-failure)) |
| S2 | EBS allows **4 modifications per volume per rolling 24 h**. Size and IOPS/throughput changes (VolumeAttributesClass) share them. The 5th, the grow the full database needed, was refused | Locked out for **23.5 h**. The PVC said `ControllerResizeInProgress` | Make each grow count. Track the budget per volume (S8 does) |
| S2b | Way out of the lockout: snapshot the full volume, restore into a new, larger volume (a new volume has its own budget) | **354 s** to a writable cluster, every acknowledged write present | Have this runbook ready. Clients must move to the new service |
| S7 | After a change, EBS refuses any further change until it finishes "optimizing" (`IncorrectModificationState`). The CSI driver refuses it too, then retries | A second grow on a 20 GiB volume with 12 GB waited **18 min** | Size each grow to last longer than that at the current rate |
| S3 | A plain drain (what a node group upgrade does) is blocked by CNPG's PodDisruptionBudget on a single instance (and in run 1 also by the CoreDNS and EBS CSI controller PDBs). With `enablePDB: false` the pod moves | **38 s** of failed writes, 15 s of it pulling the 274 MB Postgres image on the new node | Pre-pull the Postgres image on every node. Plan single-instance drains |
| S5 | A volume restored from a snapshot is read from S3 block by block the first time | First full read **814 s** vs **154 s** with `volumeInitializationRate: 300` in the StorageClass | Use provisioned initialization for restores you will serve traffic from |
| S1+PR | The same drill with the operator built from 1.30.2 + [PR #11466](https://github.com/cloudnative-pg/cloudnative-pg/pull/11466), which reconciles PVC sizes before the disk-full guard | Writable **80 s** after the Cluster change, no manual step | Review and merge #11466 ([result posted](https://github.com/cloudnative-pg/cloudnative-pg/pull/11466)) |
| S4 | The Postgres node stops (EC2 forced stop) or crashes (kernel panic), no drain | Stop: **80 s** (Amazon Linux 2023 ran the kubelet's graceful node shutdown, so the volume was released). Panic: **50 s** (the node rebooted itself and the pod restarted on it) | A node that hangs or is partitioned without rebooting keeps the volume: power it off before using the out-of-service taint |
| S6 | Encryption with a customer KMS key: migrate, audit, disable the key | Unencrypted → encrypted by snapshot + restore in **542 s**, rows and checksum identical. Key disabled: the running database kept writing; a pod that moved could not attach (`CustomerKeyHasBeenRevoked`) and a new volume stayed Pending with errors that never mention KMS. **4.5 min** to recover after the key was enabled | Audit every volume's encryption (B4 found 8 of 9 unencrypted); treat key state as a dependency of every restart |
| S8 | The volumegrow controller ([operator/](../operator)) grows before full, PVC first, sized for the budget and the optimizing lock | **0 failed writes of 2,474**, 2 of 4 modifications used | |

![S1](results/charts/s1-disk-full.png)

S1 in detail ([timeline](results/s1-disk-full-1/timeline.txt)): the disk filled at 04:01:33 and
Postgres crashed into a restart loop. At 04:03:33 the Cluster's `storage.size` went from 2Gi to
3Gi. Fifteen minutes later the PVC still asked for 2Gi, and CNPG's phase was
`Not enough disk space`. That is by design: the reconcile loop stops at
`ensureNoFailoverOnFullDisk` (`internal/controller/cluster_controller.go`) before it reaches the
PVCs, so the failover is not triggered on a full disk. CNPG's documentation says to expand the
PVC first. Doing that at 04:18:50 got the filesystem resized by 04:20:15. Postgres then waited
another 173 s for its crash-loop back-off before it started. The storage work took 85 s of a
1,306 s outage.

![S2](results/charts/s2-grow-budget.png)

S2 in detail ([timeline](results/s2-grow-budget-1/timeline.txt)): the volume had been grown once
in S1. Two more grows and one IOPS change used the budget. Each change after the first waited for
the previous one to finish optimizing: the IOPS change 292 s, the next grow 345 s, with the driver
returning `volume ... in OPTIMIZING state, cannot currently modify` as an `Internal` error and the
resizer retrying. Then the disk filled. The grow that mattered was refused:

```
api error VolumeModificationRateExceeded: You've reached the maximum modification rate per
volume limit. Wait until 2026-12-02T04:18:53.539Z before you can issue the next modification
request for this volume.
```

The same limit, without Kubernetes in the way ([raw-ebs-2](results/raw-ebs-2/timeline.txt)):
four grows of an unattached volume in 25 s, the fifth refused for 24 h.

![S1 vs S8](results/charts/s1-vs-s8.png)

![S8](results/charts/s8-volumegrow.png)

![S5](results/charts/s5-snapshot-restore.png)

S6 in detail ([timeline](results/s6-encryption-2/timeline.txt)): with the key disabled, an encrypted
volume that is already attached keeps working; nothing alerts. Moving the pod (node cordoned, pod
deleted) failed to attach: `CustomerKeyHasBeenRevoked: The encrypted volume was unable to access the KMS
key`. A new PVC on the same key never got a volume: EC2 accepts `CreateVolume`, the volume then
disappears, and the driver reports `timed out waiting for volume to create ... InvalidVolume.NotFound`,
then `AlreadyExists: parameters on this idempotent request are inconsistent` on the retry. KMS is not
mentioned. That is the behaviour described in
[aws-ebs-csi-driver#3010](https://github.com/kubernetes-sigs/aws-ebs-csi-driver/issues/3010)
(missing KMS permissions); a disabled key gives the same errors.

S5 note: the source for the snapshot (pg-new1) was itself restored from a snapshot in S2b, so its
own "cold" read (154 s) is that of a volume that had been mostly read already. The comparison
that matters is between the two restored copies, made from the same snapshot.

## Failure modes covered

| Failure mode | Drill | Detected by | Recovery measured |
|---|---|---|---|
| Disk full | S1 | Postgres errors, CNPG phase `Not enough disk space` | yes, 1,306 s by hand, 0 s with S8 |
| Modification budget exhausted | S2, raw-ebs | Only the PVC events (`VolumeResizeFailed`, `VolumeModificationRateExceeded`); the PVC status says in progress | yes, S2b 354 s |
| Change refused while optimizing | S2, S7 | PVC events, `Internal` error, retried | waits measured: 292 s, 345 s, 1,099 s |
| Drain of the Postgres node | S3 | drain error (PDB) | yes, 38 s |
| Node lost without a drain | S4 | node NotReady | stop 80 s, kernel panic 50 s, both without intervention |
| Restore served cold | S5 | query latency | yes, initialization removes it |
| Encryption with a customer key; key disabled | S6 | attach errors on a moved pod (`CustomerKeyHasBeenRevoked`); a new volume only shows `InvalidVolume.NotFound` and `AlreadyExists` | 275 s after the key was enabled |

## Validation

- Every write the heartbeat writer was told succeeded is checked against the database afterwards
  (S2b: the newest committed heartbeat is the last acknowledged one; S5: every restored copy has
  the same 4.3 M rows and the same checksum of every row as the source).
- Every fault is checked to have happened: S2's refusal is AWS's own error text; S7 calls the EC2
  API directly next to the Kubernetes path.
- Results that went wrong are kept and marked, not deleted: S8 run 1 found three bugs in the
  controller ([timeline](results/s8-volumegrow-1/timeline.txt)); S3 run 1 was blocked by the test
  writer's own anti-affinity ([timeline](results/s3-node-drain-1/timeline.txt)); S5's first
  validation line was a bug in the check, corrected in place.

## Limits

- One run per drill unless stated. Times depend on volume size, data size and instance type.
- gp3 only. io2 and st1 have different modification and initialization behaviour.
- The 4-per-24-h limit is per volume, as AWS announced in January 2026. Whether accounts can have
  it raised was not tested.
- Pricing of provisioned volume initialization was not measured; see the EBS pricing page before
  making it the default.

## Run it

```sh
cd terraform && terraform apply          # EKS, EBS CSI, snapshot controller, KMS key, budget alarm
scripts/setup.sh                         # StorageClass, CloudNativePG, Postgres, writer
storage/scripts/s1-disk-full.sh 1        # each script documents its parameters at the top
```

Each run writes `storage/results/<drill>-<n>/`: `timeline.txt` (what was done and seen),
`observer.txt` and `ebs.txt` (PVC, volume and pod state every few seconds), `writer.txt`, events
and the CSI driver's log lines. `python storage/analysis/plot.py` redraws the charts.
