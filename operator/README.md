# volumegrow

A Kubernetes controller that grows PVCs before they fill, within the cloud provider's
modification budget. Written for Postgres on EBS (CloudNativePG), from what the
[storage drills](../storage) measured:

- a full disk stops Postgres, and CloudNativePG does not resize a PVC while an instance reports
  no space (S1: 21.8 min of failed writes when the grow came after the disk was full)
- EBS allows 4 modifications per volume per rolling 24 h, grows and IOPS changes together;
  the 5th is refused for up to 24 h (S2)
- after any change EBS refuses the next one until it finishes optimizing the volume: 18 min
  for a 20 GiB volume holding 12 GB (S7)

So a grow has to happen early, be large enough to outlast the optimizing lock at the current
growth rate, and never spend the last modification of the day unless the disk is about to fill.

## Result

The S1 scenario again, with the controller running: a 2 GiB volume filling at about 8 GB/h
(table data plus WAL). The controller grew it 2 → 4 → 11 GiB, using 2 of the 4 modifications.
**0 failed writes of 2,474** ([S8 run 2](../storage/results/s8-volumegrow-2/timeline.txt)).

![S8](../storage/results/charts/s8-volumegrow.png)

Run 1 of the same drill found three bugs, kept in the record
([timeline](../storage/results/s8-volumegrow-1/timeline.txt)), each now covered by a test:

| Bug in run 1 | Cause | Fix |
|---|---|---|
| "Full in 21 min" for a volume that had 76 min | The kubelet refreshes volume stats about once a minute. A rate between two 30 s samples turned each step into a spike | Rate measured over at least 10 min (`TestRateIgnoresKubeletStatSteps`) |
| Asked for 27 GiB, then 100 GiB a minute later, before the first was applied | No notion of a resize in progress | Decision `Pending` while the PVC's request is above its capacity |
| 3 modifications counted where EBS saw 2 | Counted requests, not applied changes | Count a modification when status capacity or the current VolumeAttributesClass changes (`TestReplacedRequestCountsOnce`) |
| One step from 8 GiB to the 100 GiB maximum | An over-estimated rate projected over 24 h | One grow is at most `maxGrowFactor` (3x) the current size |

## How it decides

Every 30 s, for each PVC selected by a `VolumeGrowPolicy`:

1. Usage from the kubelet of the node that mounts it (`/api/v1/nodes/<node>/proxy/stats/summary`),
   capacity counted as used + available (ext4 reserves blocks Postgres cannot use).
2. Modifications applied in the last 24 h, by anyone: changes of the PVC's status capacity or
   current VolumeAttributesClass. A provider refusal with "Wait until <time>" in the PVC's events
   blocks until that time.
3. `plan.Decide` ([internal/plan](internal/plan/plan.go), pure, table-tested):
   - grow when used ≥ `growAtPercent` (80) or full within `leadTime` (2h) at the measured rate
   - the new size is the smallest whole GiB that: is at least `minGrowPercent` (20) larger; brings
     usage to `targetPercent` (60); lasts `minLastAfterGrow` (1h) at the current rate without
     crossing `growAtPercent`; and, when this grow leaves only the reserve, lasts until the oldest
     modification leaves the 24 h window. Capped at `maxGrowFactor` (3x) and `maxSize`.
   - the last `reserve` (1) modification is spent only at `emergencyPercent` (95) or when full
     within half the lead time
4. Grow: raise the PVC's request, then the CNPG Cluster's `spec.storage.size` (never lowered). The
   PVC goes first because CloudNativePG does not resize while an instance reports no space.

Status per volume says what was decided and why, in words:

```
$ kubectl -n drill get volumegrowpolicy pg8r2 -o jsonpath='{.status.volumes[0].reason}'
41.0% used, full in 17m0s, 2 of 4 modifications left
```

Events on the PVC: `Grow`, `GrowBlocked` (once per change of decision), `GrowAtMax`, `GrowFailed`.
Metrics: `volumegrow_used_ratio`, `volumegrow_budget_left`, `volumegrow_growth_bytes_per_hour`,
`volumegrow_grows_total`, and `volumegrow_blocked`, the one to page on: a disk that needs a grow
that cannot happen now.

## Policy

```yaml
apiVersion: storage.cnpg-eks-drills.io/v1alpha1
kind: VolumeGrowPolicy
metadata: {name: pg, namespace: drill}
spec:
  selector: {matchLabels: {cnpg.io/cluster: pg}}
  growAtPercent: 80
  emergencyPercent: 95
  targetPercent: 60
  minGrowPercent: 20
  leadTime: 30m
  minLastAfterGrow: 1h
  maxGrowFactor: 3
  maxSize: 100Gi
  modificationsPer24h: 4
  reserve: 1
  dryRun: false
```

The CRD validates ranges and that `targetPercent < growAtPercent <= emergencyPercent` at
admission (CEL).

## Deploy

Two replicas with leader election, a PodDisruptionBudget, the `restricted` Pod Security level,
read-only root filesystem. RBAC: read PVCs, pods and events; patch PVCs and CNPG Clusters;
`get nodes/proxy` for the stats; nothing else.

```sh
operator/deploy.sh          # builds with ko (no Docker), pushes to the lab's ECR, applies config/
kubectl apply -f operator/config/policy-pg.yaml
```

## Tests

```sh
cd operator && go test ./...
```

`internal/plan`: every rule with exact numbers. `internal/controller`: the reconcile loop against
controller-runtime's fake client, with the CSI resizer played by the test (requests applied or
not), provider refusals as real event text, and stats arriving in kubelet-sized steps.
`internal/usage`: the stats summary parser.

## Limits

- Not tested with more than one PVC per policy in a live run, or with a WAL volume separate from
  the data volume.
- Modifications made before the controller first sees a PVC are unknown to it; the provider's
  "Wait until" refusal is what covers that gap.
- EBS only in practice: the budget (4 per 24 h) and the optimizing lock are EBS behaviour. Other
  CSI drivers have different limits; set `modificationsPer24h` and `minLastAfterGrow` for them.
