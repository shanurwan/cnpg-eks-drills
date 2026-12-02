"""Builds site/data/<id>.json for the replay pages from the files each drill recorded.

    python site/export.py

Nothing is computed that the results folders do not contain: writes come from the writers' own
logs (ackcheck events.jsonl or the heartbeat writer's writer.txt), states from observer.txt,
annotations from timeline.txt. Each replay links back to its results folder.
"""
import datetime as dt
import gzip
import json
import os
import re

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
OUT = os.path.join(ROOT, "site", "data")
FIG = os.path.join(ROOT, "site", "figures")
os.makedirs(OUT, exist_ok=True)
os.makedirs(FIG, exist_ok=True)
AZ = {"ha-1": "ap-southeast-2a", "ha-2": "ap-southeast-2b", "ha-3": "ap-southeast-2c"}


def iso(s):
    return dt.datetime.strptime(s[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=dt.timezone.utc).timestamp() + (
        float("0." + s[20:23]) if len(s) > 20 and s[19] == "." else 0)


def timeline(path):
    out = []
    for line in open(path, encoding="utf-8", errors="replace"):
        m = re.match(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?)Z (.*)", line)
        if m:
            out.append([iso(m.group(1)), m.group(2).strip()[:220]])
    return out


def opener(path):
    """events files over 1 MB are stored gzipped (events.jsonl.gz)."""
    if not os.path.exists(path) and os.path.exists(path + ".gz"):
        path += ".gz"
    return gzip.open(path, "rt") if path.endswith(".gz") else open(path)


def ack_series(path, step=1.0):
    """ackcheck events.jsonl -> {t: [ok, failed, ambiguous]} per second."""
    b = {}
    for line in opener(path):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        k = int(e["t"] / 1e6 // step * step)
        r = b.setdefault(k, [0, 0, 0])
        r[{"ok": 0, "failed": 1, "ambiguous": 2}[e["r"]]] += 1
    return [[k, *v] for k, v in sorted(b.items())]


def heartbeat_series(path):
    b = {}
    for line in open(path):
        p = line.split()
        if len(p) >= 2 and p[1] in ("ok", "err"):
            k = int(p[0]) // 1000
            r = b.setdefault(k, [0, 0, 0])
            r[0 if p[1] == "ok" else 1] += 1
    return [[k, *v] for k, v in sorted(b.items())]


def ha_states(path):
    """observer.txt of the HA drills -> [[t, primary, phase, {pod: [ready, role]}]]."""
    out = []
    for line in open(path):
        if line.startswith("#"):
            continue
        p = [x.strip() for x in line.split("|")]
        if len(p) < 5 or not p[0].isdigit():
            continue
        pods = {}
        for tok in p[4].split():
            f = tok.split(":")
            if len(f) >= 4:
                pods[f[0]] = [f[2] == "True", f[3]]
        out.append([int(p[0]), p[1], p[3], pods])
    return out


def storage_states(path):
    """observer.txt of the storage drills -> [[t, pvc_request, pvc_capacity, used_mib, avail_mib, ready, phase]]."""
    out = []
    for line in open(path):
        if line.startswith("#"):
            continue
        p = [x.strip() for x in line.split("|")]
        if not p or not p[0].isdigit():
            continue
        # two layouts: with the EBS columns (S1 run 1) and without (later runs)
        df = next((x for x in p if re.fullmatch(r"\d+ \d+", x)), "")
        used, avail = (int(v) for v in df.split()) if df else (None, None)
        out.append([int(p[0]), p[1], p[2], used, avail, "True" in p[-2:], p[-1]])
    return out


def write(drill_id, meta, **series):
    meta = dict(meta, **series)
    with open(os.path.join(OUT, drill_id + ".json"), "w") as f:
        json.dump(meta, f, separators=(",", ":"))
    print(drill_id, {k: len(v) for k, v in series.items() if isinstance(v, list)})


R = lambda *p: os.path.join(ROOT, *p)

# ---- HA ----
for rid, title, d, extra in [
    ("h3-async", "Partition of the primary, asynchronous replication (CNPG default)", "h3-partition-none-3", {}),
    ("h3-sync", "Partition of the primary, synchronous replication (dataDurability: required)", "h3-partition-required-4", {}),
    ("h3-async-smart0", "Partition of the primary, asynchronous, smartShutdownTimeout: 0", "h3-partition-none-smart0-1", {}),
    ("h1-pod-delete", "Primary pod force-deleted", "h1-primary-loss-delete-1", {}),
    ("h2-node-stop", "Primary's instance stopped (EC2 force stop)", "h2-node-stop-1", {}),
    ("h4-switchover", "Planned switchover", "h4-switchover-1", {}),
    ("h5-restart", "Rolling restart for a configuration change, primary restarted in place", "h5-rolling-update-restart-1", {}),
    ("h5-switchover", "Rolling restart for a configuration change, switchover", "h5-rolling-update-switchover-2", {}),
    ("h6-operator-down", "Primary lost while the operator is down", "h6-operator-down-1", {}),
    ("u1-major-upgrade", "Major upgrade, PostgreSQL 17 to 18", "u1-major-upgrade-1", {}),
    ("h3-async-131", "Partition of the primary, asynchronous, CloudNativePG 1.31.0-rc1", "h3-partition-none-1.31.0-rc1-2", {}),
    ("h7-plugin", "Plugin sidecar image change (restart, then switchover)", "h7-plugin-sidecar-change-1", {}),
]:
    base = os.path.normpath(R("ha", "results", d))
    if not os.path.isdir(base):
        continue
    ev = "remote-events.jsonl" if any(os.path.exists(os.path.join(base, "remote-events.jsonl" + z)) for z in ("", ".gz")) else "events.jsonl"
    s = {"writes": ack_series(os.path.join(base, ev)), "states": ha_states(os.path.join(base, "observer.txt")),
         "timeline": timeline(os.path.join(base, "timeline.txt"))}
    if any(os.path.exists(os.path.join(base, "local-events.jsonl" + z)) for z in ("", ".gz")):
        s["local_writes"] = ack_series(os.path.join(base, "local-events.jsonl"))
    for f in ("verify.json", "remote-verify.json", "local-verify.json"):
        p = os.path.join(base, f)
        if os.path.exists(p):
            v = json.load(open(p))
            s[f.replace(".json", "").replace("-", "_")] = {k: v.get(k) for k in ("acked", "lost_acked", "ambiguous", "outages")}
    az = AZ if not rid.startswith("u1") else {"upg-1": "ap-southeast-2a", "upg-2": "ap-southeast-2c", "upg-3": "ap-southeast-2b"}
    write(rid, {"id": rid, "kind": "ha", "title": title, "results": os.path.relpath(base, R()).replace(os.sep, "/"), "az": az}, **s)

# ---- storage ----
for rid, title, d, wf in [
    ("s1-disk-full", "Disk full, grown through the Cluster (CNPG 1.30.2)", "s1-disk-full-1", "writer.txt"),
    ("s1-disk-full-pr11466", "Disk full, grown through the Cluster (1.30.2 + PR #11466)", "s1-disk-full-pr11466-1", "writer.txt"),
    ("s8-volumegrow", "Same fill with the volumegrow controller", "s8-volumegrow-2", "writer8.txt"),
    ("s3-drain", "Draining the node of a single-instance cluster", "s3-node-drain-2", "writer.txt"),
    ("s4-stop", "Node stopped (EC2 forced stop)", "s4-node-loss-1", "writer.txt"),
    ("s4-panic", "Node kernel panic", "s4-node-loss-panic-1", "writer.txt"),
]:
    base = R("storage", "results", d)
    if not os.path.isdir(base):
        continue
    write(rid, {"id": rid, "kind": "storage", "title": title, "results": f"storage/results/{d}"},
          writes=heartbeat_series(os.path.join(base, wf)),
          states=storage_states(os.path.join(base, "observer.txt")),
          timeline=timeline(os.path.join(base, "timeline.txt")))

# ---- figures: the charts drawn by */analysis/plot.py, copied so the site is self-contained ----
import shutil
for folder in ("storage", "ha", "backup-restore", "observability", "fleet"):
    src = os.path.join(ROOT, folder, "results", "charts")
    if os.path.isdir(src):
        for f in os.listdir(src):
            if f.endswith(".png"):
                shutil.copy(os.path.join(src, f), os.path.join(FIG, f))
print("figures:", sorted(os.listdir(FIG)))
