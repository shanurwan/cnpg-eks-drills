"""Charts for ha/README.md, from ackcheck's verify.json files in ha/results.

    python ha/analysis/plot.py

Writes ha/results/charts/*.png. Outage = the longest stretch with no acknowledged write that
ackcheck reports (gap >= 1 s); lost = acknowledged writes missing when re-read afterwards.
"""
import datetime as dt
import json
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

HERE = os.path.dirname(os.path.abspath(__file__))
RES = os.path.join(HERE, "..", "results")
OUT = os.path.join(RES, "charts")
os.makedirs(OUT, exist_ok=True)

SURFACE, TEXT, TEXT2, GRID = "#ffffff", "#191919", "#666666", "#e6e6e6"
BLUE, ORANGE, AQUA = "#257de0", "#f47230", "#00b894"
plt.rcParams.update({
    "figure.facecolor": SURFACE, "axes.facecolor": SURFACE, "savefig.facecolor": SURFACE,
    "axes.edgecolor": GRID, "axes.labelcolor": TEXT2, "xtick.color": TEXT2, "ytick.color": TEXT2,
    "text.color": TEXT, "font.size": 10, "axes.spines.top": False, "axes.spines.right": False,
    "axes.grid": True, "grid.color": GRID,
})

# (label, results dir, verify file, which outage: index into outages, or "sum")
RUNS = [
    ("H1  primary pod force-deleted", "h1-primary-loss-delete-1", "verify.json", 0),
    ("H2  primary node force-stopped", "h2-node-stop-1", "verify.json", 0),
    ("H3  primary node isolated 300 s, sync", "h3-partition-required-4", "remote-verify.json", 0),
    ("H3  primary node isolated 300 s, async", "h3-partition-none-3", "remote-verify.json", 0),
    ("H4  planned switchover", "h4-switchover-1", "verify.json", 0),
    ("H5  restart-requiring change, restart", "h5-rolling-update-restart-1", "verify.json", 0),
    ("H5  same change, switchover", "h5-rolling-update-switchover-2", "verify.json", 0),
    ("H7  plugin sidecar change, restart", "h7-plugin-sidecar-change-1", "verify.json", 0),
    ("H7  same change, switchover", "h7-plugin-sidecar-change-1", "verify.json", 1),
    ("U1  major upgrade 17 -> 18 (pg_upgrade)", "u1-major-upgrade-1", "verify.json", 0),
    ("H6  primary lost with the operator down", "h6-operator-down-1", "verify.json", 0),
]


def load(d, f):
    p = os.path.join(RES, d, f)
    return json.load(open(p)) if os.path.exists(p) else None


def outages():
    rows = []
    for label, d, f, idx in RUNS:
        v = load(d, f)
        if not v:
            continue
        o = v.get("outages") or []
        secs = o[idx]["seconds"] if len(o) > idx else 0.0
        rows.append((label, secs, v["acked"], v["lost_acked"]))
    fig, ax = plt.subplots(figsize=(9, 0.62 * len(rows) + 1.4))
    ys = list(range(len(rows)))[::-1]
    for y, (label, secs, acked, lost) in zip(ys, rows):
        ax.barh(y, secs, color=BLUE, height=0.55)
        ax.text(secs, y, f"  {secs:.1f} s   lost {lost} of {acked:,} acknowledged", va="center", fontsize=8.5)
    ax.set_yticks(ys, [r[0] for r in rows], fontsize=8.5)
    ax.set_xlim(0, max(r[1] for r in rows) * 2.1)
    ax.set_xlabel("seconds with no acknowledged write (ackcheck, 8 writers through the ha-rw service)")
    fig.suptitle("Write outage per fault, 3 instances across 3 AZs", x=0.01, ha="left", fontweight="bold", fontsize=12)
    ax.grid(axis="y", visible=False)
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "outages.png"), dpi=150)
    plt.close(fig)


# ---- H3: the split brain ------------------------------------------------------------------------
def splitbrain():
    runs = [
        ("async replication (default)\nsmartShutdownTimeout 180 s\n(default)", "h3-partition-none-3"),
        ("async replication (default)\nsmartShutdownTimeout 0", "h3-partition-none-smart0-1"),
        ("sync replication\ndataDurability: required\nsmartShutdownTimeout 180 s", "h3-partition-required-4"),
    ]
    labels, lost, acked = [], [], []
    for label, d in runs:
        v = load(d, "local-verify.json")
        if not v:
            continue
        labels.append(label)
        lost.append(v["lost_acked"])
        acked.append(v["acked"])
    fig, ax = plt.subplots(figsize=(8, 3.6))
    xs = range(len(labels))
    ax.bar(xs, lost, color=["#dc3c3d" if x else "#0aac23" for x in lost], width=0.55)
    for x, l, a in zip(xs, lost, acked):
        ax.text(x, l, f"{l:,} lost" if l else "0 lost", ha="center", va="bottom", fontsize=10, fontweight="bold")
    ax.set_xticks(list(xs), labels, fontsize=8.5)
    ax.set_ylabel("acknowledged writes lost")
    ax.set_ylim(0, max(lost) * 1.18 + 1)
    fig.suptitle("Primary cut off for 300 s; a client on the same node keeps writing to it", x=0.01, ha="left", fontweight="bold", fontsize=12)
    ax.grid(axis="x", visible=False)
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "split-brain.png"), dpi=150)
    plt.close(fig)


if __name__ == "__main__":
    splitbrain()
    outages()
    print("charts in", OUT)
