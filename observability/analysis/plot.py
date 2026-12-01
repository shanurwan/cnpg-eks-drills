"""Charts for observability/README.md from observability/results.

    python observability/analysis/plot.py
"""
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

HERE = os.path.dirname(os.path.abspath(__file__))
RES = os.path.join(HERE, "..", "results")
OUT = os.path.join(RES, "charts")
os.makedirs(OUT, exist_ok=True)
SURFACE, TEXT, TEXT2, GRID = "#ffffff", "#191919", "#666666", "#e6e6e6"
BLUE, GOOD, CRITICAL, AMBER = "#257de0", "#0aac23", "#dc3c3d", "#f2a600"
plt.rcParams.update({"figure.facecolor": SURFACE, "axes.facecolor": SURFACE, "savefig.facecolor": SURFACE,
                     "axes.edgecolor": GRID, "axes.labelcolor": TEXT2, "xtick.color": TEXT2, "ytick.color": TEXT2,
                     "text.color": TEXT, "font.size": 10, "axes.spines.top": False, "axes.spines.right": False,
                     "axes.grid": True, "grid.color": GRID})


def read_alerts(path):
    rows = {}
    for line in open(path):
        if line.startswith("#") or "|" not in line:
            continue
        p = [x.strip() for x in line.split("|")]
        name, ns = p[0], p[1]
        f = lambda v: None if v == "-" else int(v)
        rows[(name, ns, p[3])] = (f(p[4]), f(p[5]), f(p[6]), f(p[7]) if len(p) > 7 else None)
    return rows


def o1():
    a = read_alerts(os.path.join(RES, "o1-disk-fill-1", "alerts.txt"))
    show = [
        ("trend: full within 1 h", ("PostgresVolumeFullWithin1h", "drill", "warning")),
        ("trend: full within 15 min", ("PostgresVolumeFullWithin15m", "drill", "critical")),
        ("chart: LowDiskSpaceWarning (>70% for 5m)", ("CNPGClusterLowDiskSpaceWarning", "drill", "warning")),
        ("chart: LowDiskSpaceCritical (>90% for 5m)", ("CNPGClusterLowDiskSpaceCritical", "drill", "critical")),
        ("chart: ClusterOffline", ("CNPGClusterOffline", "drill", "critical")),
        ("chart: InstanceMetricsAbsent", ("CNPGInstanceMetricsAbsent", "drill", "critical")),
    ]
    fig, ax = plt.subplots(figsize=(9.5, 3.6))
    for i, (label, key) in enumerate(show):
        y = len(show) - i
        pend, fire, until, pend_last = a.get(key, (None, None, None, None))
        if pend is not None:
            ax.plot([pend, fire if fire is not None else (pend_last if pend_last is not None else pend)], [y, y], color=AMBER, linewidth=3, solid_capstyle="butt")
        if fire is not None:
            ax.plot([fire, until if until is not None else 900], [y, y], color=CRITICAL if "critical" in key[2] else BLUE, linewidth=7, solid_capstyle="butt")
            ax.text(fire, y + 0.28, f"{fire:+d} s", fontsize=8, ha="left", color=TEXT2)
        else:
            ax.text((pend or 0) + 10, y + 0.28, "never fired", fontsize=8, color=CRITICAL)
    ax.axvline(0, color=TEXT, linewidth=1)
    ax.text(5, len(show) + 0.75, "first refused write (disk full)", fontsize=8.5)
    ax.axvline(54, color=TEXT2, linewidth=0.8, linestyle="--")
    ax.text(58, 0.35, "volume metrics stop (Postgres crash-looping)", fontsize=8, color=TEXT2)
    ax.set_yticks(range(len(show), 0, -1), [s[0] for s in show], fontsize=8.5)
    ax.set_xlim(-700, 950)
    ax.set_ylim(0.2, len(show) + 1.1)
    ax.set_xlabel("seconds relative to the disk filling (amber: pending, bar: firing)")
    fig.suptitle("A 2 GiB volume filling at ~6 GB/h: when each alert fires", x=0.01, ha="left", fontweight="bold", fontsize=12)
    ax.grid(axis="y", visible=False)
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "o1-disk-alerts.png"), dpi=150)
    plt.close(fig)


if __name__ == "__main__":
    o1()
    print("charts in", OUT)
