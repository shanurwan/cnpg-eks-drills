# Fleet: many small clusters on few nodes

One Postgres cluster per tenant means many small single-instance clusters packed onto shared
nodes. F1 puts 24 of them (1 GiB gp3 each) on the two storage nodes (m7i-flex.large) and drains one
node, as a node group upgrade or a node replacement does.

## Findings ([f1-density-drain-1](results/f1-density-drain-1/FINDINGS.txt))

| Step | Result |
|---|---|
| Create 24 clusters | 24 of 24 Ready in **111 s** |
| Placement | all 24 on the emptier node: **25 of 31** EBS attachments used, pods at the **VPC CNI limit of 29**. On this instance type the pod limit is reached before the EBS attachment limit |
| Plain drain of that node | blocked for its whole 120 s timeout by **24 PodDisruptionBudgets**, 575 eviction refusals |
| Drain with every fleet PDB removed (`enablePDB: false`) | the instances were evicted, but the other node had room for 5 more pods: **19 of 24 clusters had no running instance** (`Too many pods`). The drain itself then hung on an unrelated one-instance cluster outside the fleet that still had its PDB |
| Capacity back (node uncordoned, standing in for a replacement node) | all 24 Ready again within about **60 s** |

How long the 19 clusters were down is set by when capacity returns. Here that was a manual step, so
no outage duration is claimed.

**What it means.** On a dense pool, draining or losing a node without spare capacity takes most
tenants offline. Surge capacity first (EKS managed node group upgrades add nodes before draining;
manual drains and node failures do not), size pools with headroom for the largest node, and expect
every single-instance cluster's PDB, inside or outside the fleet, to hold a drain. With VPC CNI
prefix delegation (more pods per node) the EBS attachment limit (31 here, as the EBS CSI driver reports
it for this instance type) becomes the next ceiling.

**A related drift seen in the same cluster.** The EKS add-ons (EBS CSI controller, snapshot controller,
CoreDNS) ask for their two replicas on different nodes only as a preference. After the drills' drains
and node replacements, both replicas of each ran on the same node, and Kubernetes did not move them
back. One node failure at that point stops volume attach/detach and DNS for the whole cluster until
they reschedule. Check replica placement after node maintenance, or use a descheduler.

## Run it

```sh
N=24 fleet/scripts/f1-density-drain.sh 1
kubectl delete namespace fleet
```
