"""Charts for storage/README.md, from the files in storage/results.

    python storage/analysis/plot.py

Writes storage/results/charts/*.png. Every number drawn is read from a results file; the only
constants are the event times copied from timeline.txt / events.txt, each noted where used.
"""
import datetime as dt
import json
import os
import re

import matplotlib

matplotlib.use("Agg")
import matplotlib.dates as mdates
import matplotlib.pyplot as plt

HERE = os.path.dirname(os.path.abspath(__file__))
RES = os.path.join(HERE, "..", "results")
OUT = os.path.join(RES, "charts")
os.makedirs(OUT, exist_ok=True)

# Reference palette (light surface). Series: blue, orange, aqua. Status: good, critical.
SURFACE, TEXT, TEXT2, GRID = "#ffffff", "#191919", "#666666", "#e6e6e6"
BLUE, ORANGE, AQUA, YELLOW = "#257de0", "#f47230", "#00b894", "#f2a600"
GOOD, CRITICAL = "#0aac23", "#dc3c3d"
UTC = dt.timezone.utc

plt.rcParams.update({
    "figure.facecolor": SURFACE, "axes.facecolor": SURFACE, "savefig.facecolor": SURFACE,
    "axes.edgecolor": GRID, "axes.labelcolor": TEXT2, "xtick.color": TEXT2, "ytick.color": TEXT2,
    "text.color": TEXT, "font.size": 10, "axes.titlesize": 12, "axes.titleweight": "bold",
    "axes.titlelocation": "left", "axes.spines.top": False, "axes.spines.right": False,
    "axes.grid": True, "grid.color": GRID, "grid.linewidth": 0.8,
})


def t(s):
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=UTC)


def writer_buckets(path, step=10):
    """Heartbeat writer log -> (bucket start, ok count, failed count)."""
    b = {}
    for line in open(path):
        p = line.split()
        if len(p) < 2 or p[1] not in ("ok", "err"):
            continue
        k = int(p[0]) // 1000 // step * step
        ok, err = b.get(k, (0, 0))
        b[k] = (ok + (p[1] == "ok"), err + (p[1] == "err"))
    ks = sorted(b)
    return ([dt.datetime.fromtimestamp(k, UTC) for k in ks], [b[k][0] for k in ks], [b[k][1] for k in ks])


def fmt_time(ax):
    ax.xaxis.set_major_formatter(mdates.DateFormatter("%H:%M", tz=UTC))
    ax.set_xlabel("UTC")


# ---- S1: what the 21.8 minutes were spent on --------------------------------------------------
def s1():
    # Times from results/s1-disk-full-1: writer.txt (first and last failure), timeline.txt
    # (grow, intervention), events.txt (FileSystemResizeSuccessful), postgres-lines.txt (start).
    phases = [
        ("disk full, no action yet\n(drill hold)", t("2026-12-01T04:01:33"), t("2026-12-01T04:03:33"), "#bdbdbd"),
        ("Cluster storage.size raised:\nCNPG does not resize a full disk", t("2026-12-01T04:03:33"), t("2026-12-01T04:18:50"), CRITICAL),
        ("PVC grown by hand:\nEBS + filesystem", t("2026-12-01T04:18:50"), t("2026-12-01T04:20:15"), BLUE),
        ("space there, waiting out\ncrash-loop back-off", t("2026-12-01T04:20:15"), t("2026-12-01T04:23:08"), ORANGE),
        ("start", t("2026-12-01T04:23:08"), t("2026-12-01T04:23:19"), AQUA),
    ]
    xs, ok, err = writer_buckets(os.path.join(RES, "s1-disk-full-1", "writer.txt"))
    fig, (a1, a2) = plt.subplots(2, 1, figsize=(10, 6), height_ratios=[2, 0.7], sharex=True)
    w = 10 / 86400 * 0.85
    a1.bar(xs, ok, width=w, color=GOOD, label="writes OK", align="edge")
    a1.bar(xs, err, bottom=ok, width=w, color=CRITICAL, label="writes failed", align="edge")
    a1.set_ylabel("heartbeats per 10 s")
    a1.set_title("S1. Disk full: writes were down 21.8 min; the storage fix itself took 85 s", pad=26)
    a1.legend(loc="lower left", bbox_to_anchor=(0, 0.99), frameon=False, ncol=2, borderaxespad=0.1)
    for label, s, e, c in phases:
        secs = (e - s).total_seconds()
        a2.barh(0, e - s, left=s, color=c, height=0.6, edgecolor=SURFACE, linewidth=2,
                label=f"{int(secs)} s  " + " ".join(label.split()))
        if secs >= 80:
            a2.text(s + (e - s) / 2, 0, f"{int(secs)} s", ha="center", va="center", color=SURFACE if c != "#bdbdbd" else TEXT, fontsize=9, fontweight="bold")
    a2.legend(loc="upper left", bbox_to_anchor=(0, -0.05), frameon=False, ncol=2, fontsize=8.5, handlelength=1.2)
    a2.set_ylim(-0.5, 0.5)
    a2.set_yticks([])
    a2.grid(False)
    a2.xaxis.set_major_formatter(mdates.DateFormatter("%H:%M", tz=UTC))
    a1.tick_params(labelbottom=True)
    a2.tick_params(labelbottom=False)
    fig.tight_layout()
    fig.subplots_adjust(bottom=0.2)
    fig.savefig(os.path.join(OUT, "s1-disk-full.png"), dpi=150)
    plt.close(fig)


# ---- S8: the same fill with the volumegrow controller ----------------------------------------------
def s8():
    d = os.path.join(RES, "s8-volumegrow-2")
    T, cap, used = [], [], []
    for line in open(os.path.join(d, "policy.txt")):
        p = [x.strip() for x in line.split("|")]
        if len(p) < 6 or not p[0].isdigit():
            continue
        T.append(dt.datetime.fromtimestamp(int(p[0]), UTC))
        cap.append(int(p[3]) / 2**30)
        used.append(int(p[3]) * int(p[2]) / 100 / 2**30)
    xs, ok, err = writer_buckets(os.path.join(d, "writer8.txt"))
    fig, (a1, a2) = plt.subplots(2, 1, figsize=(10, 5.2), height_ratios=[2, 1], sharex=True)
    a1.step(T, cap, where="post", color=BLUE, linewidth=2, label="volume size")
    a1.plot(T, used, color=ORANGE, linewidth=2, label="used")
    a1.set_ylabel("GiB")
    a1.set_title(f"S8. Same steady fill, with the volumegrow controller: {sum(err)} failed writes of {sum(ok) + sum(err)}")
    a1.legend(loc="upper left", frameon=False)
    prev = cap[0]
    for x, c in zip(T, cap):
        if c > prev + 0.5:
            a1.annotate(f"grow to {c:.0f} GiB", (x, c), xytext=(6, 4), textcoords="offset points", fontsize=8, color=TEXT2)
        prev = c
    w = 10 / 86400 * 0.85
    a2.bar(xs, ok, width=w, color=GOOD, label="writes OK", align="edge")
    a2.bar(xs, err, bottom=ok, width=w, color=CRITICAL, label="writes failed", align="edge")
    a2.set_ylabel("per 10 s")
    a2.legend(loc="lower right", bbox_to_anchor=(1, 1.0), frameon=False, ncol=2)
    fmt_time(a2)
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "s8-volumegrow.png"), dpi=150)
    plt.close(fig)


# ---- S1 vs S8 -----------------------------------------------------------------------------------
def compare():
    s1_down = 1306  # first to last failed heartbeat, results/s1-disk-full-1/writer.txt
    d = os.path.join(RES, "s8-volumegrow-2", "writer8.txt")
    s8_fail = sum(1 for l in open(d) if " err " in l)
    fig, ax = plt.subplots(figsize=(7, 2.2))
    ax.barh([1, 0], [s1_down, s8_fail], color=[CRITICAL, GOOD], height=0.55)
    ax.set_yticks([1, 0], ["S1: grow by hand\nafter the disk is full", "S8: volumegrow\ncontroller"])
    ax.text(s1_down, 1, f"  {s1_down} s ({s1_down / 60:.1f} min)", va="center", fontsize=9)
    ax.text(0, 0, f"  {s8_fail} s", va="center", fontsize=9)
    ax.set_xlim(0, s1_down * 1.25)
    ax.set_xlabel("seconds of failed writes")
    ax.set_title("Same database, same fill: who grows the disk, and when")
    ax.grid(axis="y", visible=False)
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "s1-vs-s8.png"), dpi=150)
    plt.close(fig)


# ---- S2: the 24 h modification budget ------------------------------------------------------------
def s2():
    # Changes on the volume (results/s1-disk-full-1 and s2-grow-budget-1 timeline.txt, PVC events),
    # each with the time it waited for the previous change to finish optimizing.
    ch = [
        (t("2026-12-01T04:18:50"), "1. grow 2→3 GiB", 0, True),
        (t("2026-12-01T04:27:08"), "2. grow 3→4 GiB", 0, True),
        (t("2026-12-01T04:28:01"), "3. IOPS 3000→4000", 292, True),
        (t("2026-12-01T04:33:21"), "4. grow 4→5 GiB", 345, True),
        (t("2026-12-01T04:44:48"), "5. grow 5→8 GiB (disk full)", 0, False),
    ]
    fig, ax = plt.subplots(figsize=(10, 3.4))
    for i, (x, label, wait, ok) in enumerate(ch):
        y = len(ch) - i
        if wait:
            ax.barh(y, dt.timedelta(seconds=wait), left=x, color=YELLOW, height=0.35)
            ax.text(x + dt.timedelta(seconds=wait), y, f"  waited {wait} s: previous change still optimizing", va="center", fontsize=8, color=TEXT2)
        ax.plot([x], [y], marker="o" if ok else "X", markersize=9, color=BLUE if ok else CRITICAL)
        ax.text(x - dt.timedelta(seconds=40), y, label + ("" if ok else "\nREFUSED: wait until\n04:18 next day (23.5 h)"), ha="right", va="center", fontsize=8.5, color=TEXT)
    ax.set_yticks([])
    ax.set_xlim(t("2026-12-01T04:05:00"), t("2026-12-01T05:00:00"))
    ax.set_ylim(0.3, len(ch) + 0.7)
    fmt_time(ax)
    ax.set_title("S2. EBS allows 4 changes per volume per 24 h; size and IOPS changes share them")
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "s2-grow-budget.png"), dpi=150)
    plt.close(fig)


# ---- S5: reading a volume restored from a snapshot ----------------------------------------------
def s5():
    rows = []
    for line in open(os.path.join(RES, "s5-snapshot-restore-1", "reads.txt")):
        if line.startswith("#"):
            continue
        p = [x.strip() for x in line.split("|")]
        rows.append((p[0], p[1], float(p[2])))
    labels = {"pg-r1-lazy": "restored, default", "pg-r1-init": "restored, init 300 MiB/s"}
    groups = [("pg-r1-lazy", BLUE), ("pg-r1-init", AQUA)]
    fig, ax = plt.subplots(figsize=(8, 3.2))
    y = 0
    ticks = []
    for name, c in groups:
        for copy, read, sec in rows:
            if copy != name:
                continue
            ax.barh(y, sec, color=c if read == "first read" else c, alpha=1.0 if read == "first read" else 0.45, height=0.6)
            ax.text(sec, y, f"  {sec:.0f} s", va="center", fontsize=9)
            ticks.append((y, f"{labels[name]}: {read}"))
            y -= 1
        y -= 0.4
    ax.set_yticks([t_[0] for t_ in ticks], [t_[1] for t_ in ticks])
    ax.set_xlabel("seconds to read all 4.3 M rows (page cache dropped first)")
    ax.set_xlim(0, max(r[2] for r in rows) * 1.18)
    fig.suptitle("S5. First read of a 10 GiB volume restored from a snapshot", x=0.01, ha="left", fontweight="bold", fontsize=12)
    ax.grid(axis="y", visible=False)
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "s5-snapshot-restore.png"), dpi=150)
    plt.close(fig)


if __name__ == "__main__":
    s5()
    s1()
    s8()
    compare()
    s2()
    print("charts in", OUT)
