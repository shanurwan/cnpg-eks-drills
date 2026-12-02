# High availability: three instances across three AZs

CloudNativePG 1.30.2, three PostgreSQL 18.7 instances, one per AZ (ap-southeast-2a/b/c), quorum
synchronous replication (`method: any, number: 1, dataDurability: required`), WAL archived to S3.
Every drill runs [ackcheck](../tools/ackcheck) through the read-write service: 8 writers, each
insert uniquely keyed, every outcome recorded (acknowledged, failed before sending, or ambiguous),
then every acknowledged row looked up again afterwards. "Lost" means acknowledged and then not
there.

## Findings

![split brain](results/charts/split-brain.png)

**A primary that is cut off from the cluster but not from its clients keeps acknowledging writes,
and with asynchronous replication those writes are thrown away.** H3 isolates the primary's node
from the other AZs and the API server for 300 s, while a client on the same node keeps writing to
it directly, by pod IP. That stands for any client that can still reach the old primary: one on the
same node or behind the same partition, or one holding a connection opened before the switch. The
main writer, going through the `-rw` Service from another node, lost **0** in every run.

| Replication | `smartShutdownTimeout` | Acknowledged by the isolated primary | Lost |
|---|---|---|---|
| asynchronous (CNPG's default) | 180 s (default) | 16,892 over 211 s | **16,892** |
| asynchronous | 0 | 2,488 over 31 s | **2,488** |
| synchronous, `dataDurability: required` | 180 s (default) | 0 | **0** |

Why 211 s: CNPG's primary isolation check fails the liveness probe of a primary that can reach
neither the API server nor the other instances (about 31 s here). The kubelet then stops it with a
*smart* shutdown, which refuses new connections but lets open sessions keep committing until
`smartShutdownTimeout` (180 s by default; [CNPG docs](https://cloudnative-pg.io/documentation/current/instance_manager/#primary-isolation)).
31 + 180 = 211. With `smartShutdownTimeout: 0` only the detection time is left. With synchronous
replication the isolated primary cannot acknowledge a commit normally: the commit is written
locally and waits for a standby. A client that gives up waiting (timeout, cancel) can still be told
the commit succeeded, with the warning "the transaction has already committed locally, but might not
have been replicated", and other sessions on that primary can read those rows until it is rewound.
The 0 lost below holds because ackcheck counts a timed-out write as ambiguous, never as
acknowledged; an application that treats that warning as success can still lose writes.

What to do: synchronous replication with `dataDurability: required` for data that must not be
lost. If a cluster has to stay asynchronous, `smartShutdownTimeout: 0` cuts the window by about
6x.

**CloudNativePG 1.31 shortens the window to about 10 s.** 1.31 changes the isolation check to use
the primary `Lease`: a primary that cannot renew it requests a fast shutdown itself instead of
waiting for the liveness probe, and `smartShutdownTimeout` no longer applies to that path
([#11357](https://github.com/cloudnative-pg/cloudnative-pg/pull/11357)). The same drill on
1.31.0-rc1 (PostgreSQL pinned to 18.7, versions in [`results/_versions-1.31.0-rc1.txt`](results/_versions-1.31.0-rc1.txt)):

| Replication | `smartShutdownTimeout` | Acknowledged by the isolated primary | Lost | Outage through -rw |
|---|---|---|---|---|
| asynchronous | 0 (1.31 default) | 744 over 9.3 s ([run 2](results/h3-partition-none-1.31.0-rc1-2)); 864 over 10.7 s ([run 1](results/h3-partition-none-1.31.0-rc1-1), [PARTIAL](results/h3-partition-none-1.31.0-rc1-1/PARTIAL.txt)) | **744**; **864** | 71.1 s, 0 lost |
| asynchronous | 180 (kept by clusters created before 1.31) | 992 over 12.4 s ([run](results/h3-partition-none-smart180-1.31.0-rc1-1)) | **992** | 80.1 s, 0 lost |
| synchronous, `dataDurability: required` | 0 | 0 ([run](results/h3-partition-required-1.31.0-rc1-1)) | **0** | 73.1 s, 0 lost |

The window is the lease timing, not the partition length, so asynchronous replication still loses
about 10 s of acknowledged writes from clients that reach the isolated primary directly. The failover
itself takes as long as on 1.30.2 (71–80 s against 73–78 s): the standby still waits for the lease
to expire. Clients must treat a commit error as "unknown", not "failed": in H5, 6 commits that returned
`canceling the wait for synchronous replication` were committed.

![outages](results/charts/outages.png)

| # | Fault | Write outage | Lost |
|---|---|---|---|
| H1 | primary pod force-deleted | 23.7 s | 0 of 134,540 |
| H2 | primary's instance stopped (`ec2 stop-instances --force`), then terminated by the node group's health check | 25.1 s | 0 of 229,925 |
| H3 | primary's node isolated 300 s, sync | 78.4 s | 0 of 232,672 (+ local writer 0 of 5,108) |
| H4 | planned switchover | 8.8 s | 0 of 116,504 |
| H5 | restart-requiring change (`max_connections` up), `primaryUpdateMethod: restart` / `switchover` | 11.3 s / 6.5 s | 0 of 187,458 / 0 of 189,407 |
| H7 | CNPG-I plugin sidecar image change, restart / switchover | 26.3 s / 11.3 s | 0 of 351,875 |
| U1 | PostgreSQL major upgrade 17 → 18 (`imageName` change, `pg_upgrade`) | 101.8 s; 3 instances healthy at 179 s | 0 of 94,113; 1 M-row table identical |
| H6 | primary lost while the CNPG operator is down (300 s) | **337.7 s** | 0 of 128,884 |

**No operator, no failover.** In H6 the operator (one replica, CloudNativePG's default install) was
stopped and the primary's pod deleted. For the 300 s the operator stayed down, nothing was promoted:
two healthy standbys, no primary, and the Cluster status still naming the deleted pod. Writes came back
7 s after the operator did. An operator outage that coincides with losing the primary (a bad operator
upgrade, the operator's node failing with the primary on it) lasts as long as the operator is gone.
Run the operator with two replicas and a PodDisruptionBudget, and alert on it.

**Planned changes: prefer switchover.** For a change that restarts every instance, switching over to an
already-restarted standby cost 6.5 s against 11.3 s for restarting the primary in place (H5), and 11.3 s
against 26.3 s for a plugin sidecar change (H7). Lowering a parameter that standbys must match or exceed
(`max_connections` 120 → 100) makes CNPG change the primary first, so no switchover happens
([CORRECTION](results/h5-rolling-update-switchover-1/CORRECTION.txt)). A major upgrade is offline:
101.8 s without writes, all three instances ready again 179 s after the change (U1).

H2: the forced stop did not halt the instance at once. Writes were acknowledged for another 2 min,
until the node group's EC2 health check terminated the stopping instance and launched a
replacement (the Auto Scaling activity log is quoted in the [timeline](results/h2-node-stop-1/timeline.txt)).
The outage is measured from the moment writes stopped.

H7 (a plugin upgrade rolls every instance of every cluster that uses it): annotating the Cluster
with `cnpg.io/reconcilePodSpec: disabled` held the rollout. While held, sidecars on v0.15.1 with
the plugin on v0.16.0 still archived WAL (4 s) and completed a backup (35 s). Removing the
annotation rolls that cluster; with `primaryUpdateMethod: switchover` the outage was 11.3 s
instead of 26.3 s. The annotation only skips the PodSpec comparison: a Postgres image change, the
restart annotation, an outdated projected volume or missing PVCs still roll pods
(`internal/controller/cluster_upgrade.go`).

## Failure modes covered

| Failure mode | Drill | Detected by | Result |
|---|---|---|---|
| Primary process or pod lost | H1 | readiness, operator | failover, 23.7 s |
| Primary node lost | H2 | node NotReady, EC2 health check | failover, 25.1 s |
| Network partition of the primary (split brain) | H3 | isolation check (liveness) | sync: 0 lost; async: up to 211 s of acknowledged writes lost |
| Planned switchover | H4 | | 8.8 s |
| Rolling restart for configuration | H5 | | 11.3 s (restart) |
| Plugin upgrade rolling the fleet | H7 | operator log `PodSpec differ` | held by annotation, released per cluster |
| Operator down during a failover | H6 | nothing in CNPG (status stays stale) | no failover until the operator returns: 337.7 s |
| Major version upgrade | U1 | | 101.8 s offline, data identical |

## Validation

- ackcheck re-reads every acknowledged key after each run; the numbers above are its output
  ([verify.json](results/h1-primary-loss-delete-1/verify.json) per run).
- Every partition is checked to have happened: the fault script on the node records the packets
  its rules dropped (`iptables-counters.txt`); a run whose rules dropped nothing is marked aborted.
- Runs that went wrong are kept and marked: H3 run 1 matched the wrong interface names and dropped
  nothing; run 2 hung on its own kubectl exec and was healed by a reboot; runs 3 and none-1 also cut
  pod-to-pod traffic (the pattern `en+` matches the VPC CNI's `eni*` interfaces), so they do not
  answer the split-brain question; none-2 lost the local writer's record to a taint-based
  eviction. Each folder has an `ABORTED.txt`, `PARTIAL.txt` or `CORRECTION.txt`.

## Limits

- One run per configuration (two for asynchronous on 1.31.0-rc1). The split-brain numbers scale
  with the write rate of the client next to the isolated primary (here 4 connections, about 80
  commits/s), which is why the table also gives the window in seconds.
- The writer's `-rate` is per connection. The timelines log it as "N/s total"; the real totals are
  8 × 50 = 400/s for the main writer and 4 × 20 = 80/s for the local one.
- H2's `stop-instances --force` did not halt the instance at once: writes were acknowledged for
  another 2 minutes, until the node group's EC2 health check terminated it (correction in
  [its timeline](results/h2-node-stop-1/timeline.txt)). A node that dies without any shutdown
  was not tested; the H3 partition is the closer case.
- The partition drops all traffic on the node's physical interfaces: other AZs, the API server,
  S3. A partial partition (API server reachable, peers not) was not tested.
- Three instances, quorum of one synchronous standby. Other quorum sizes not tested.

## Run it

```sh
kubectl apply -f ha/manifests/cluster.yaml
ha/scripts/h3-partition.sh 4                 # SYNC=required|none, SMART=<smartShutdownTimeout>
python ha/analysis/plot.py
```
