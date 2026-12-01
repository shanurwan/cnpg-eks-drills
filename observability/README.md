# Observability: do the alerts fire, and when?

kube-prometheus-stack (Prometheus, Alertmanager, kube-state-metrics, kubelet metrics; rules
evaluated every 15 s) with three sets of alert rules:

- the CloudNativePG Helm chart's 19 cluster rules (`cluster` chart v0.9.0, rendered per cluster:
  [cnpg-alerts-ha.yaml](manifests/cnpg-alerts-ha.yaml))
- CloudNativePG's documentation sample rules ([cnpg-docs-sample-rules.yaml](manifests/cnpg-docs-sample-rules.yaml))
- two trend rules for volume space ([predictive-disk-rules.yaml](manifests/predictive-disk-rules.yaml))

Drills are scored from Prometheus' own `ALERTS` series: for each alert, when it went pending and
when it fired, in seconds from the fault ([alerts.py](scripts/alerts.py)).

## Findings

![disk alerts](results/charts/o1-disk-alerts.png)

**A full disk is reported as "cluster offline", 6 minutes late, and the disk alerts resolve
themselves.** A fresh 2 GiB volume filled at about 6 GB/h ([o1-disk-fill-1](results/o1-disk-fill-1/FINDINGS.txt)):

| Alert | Relative to the first refused write |
|---|---|
| trend: full within 1 h (`predict_linear`, 15 min window) | fired **−420 s** |
| trend: full within 15 min | fired **−300 s** |
| chart `CNPGClusterLowDiskSpaceWarning` (>70% for 5m) | fired −60 s |
| chart `CNPGClusterLowDiskSpaceCritical` (>90% for 5m) | pending −45 s, **never fired** |
| chart `CNPGClusterOffline` | fired +360 s |
| chart `CNPGInstanceMetricsAbsent` | fired +660 s |

Every disk alert stopped firing 75 s after the disk filled, while it was still full: once Postgres
crash-looped, the kubelet stopped reporting `kubelet_volume_stats_*` for that PVC (last sample +54 s,
0 bytes available). The rules' input disappeared, so they resolved. What is left is a generic
"offline" page six minutes in.

What to do: alert on the trend (minutes of warning instead of seconds), and evaluate level rules over
a window that outlives the series, e.g. `max_over_time((1 - available/capacity)[15m:]) > 0.9`.

**A broken WAL archive is caught only by the documentation sample, not by the chart.** With S3 writes
denied to the backup role ([B3](../backup-restore/README.md)): the Cluster condition
`ContinuousArchiving` went False after 21 s; the docs sample's `LastFailedArchiveTime` fired after
105 s; none of the chart's 19 rules fired. Applications saw nothing, while 864 MiB of unshipped WAL
built up on the primary in 10 minutes.

## Limits

- Alert timings have a 15 s resolution (evaluation interval) and depend on each rule's `for:`.
- One run each. The disk result depends on the fill rate: slower fills give the level rules more time.
- Alertmanager routing and paging were not exercised; scoring is on Prometheus' alert state.
