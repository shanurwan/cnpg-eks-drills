// Replay of one drill from site/data/<id>.json. Everything drawn comes from the drill's own files.
(async function () {
  const id = new URLSearchParams(location.search).get("d") || "h3-async";
  const d = await (await fetch(`data/${id}.json`)).json();
  const $ = (s) => document.querySelector(s);
  $("#title").textContent = d.title;
  document.title = d.title;
  $("#src").href = `https://github.com/shanurwan/cnpg-eks-drills/tree/main/${d.results}`;
  $("#src").textContent = d.results;
  const cap = window.CAPTIONS && window.CAPTIONS[id];
  if (cap) $("#caption").innerHTML = cap;

  // time range: from 30 s before the first event to the last sample
  const ts = [].concat(d.writes.map((w) => w[0]), d.states.map((s) => s[0]), d.timeline.map((e) => e[0]));
  const t0 = Math.floor(Math.min(...ts)), t1 = Math.ceil(Math.max(...ts));
  const W = 1000, PAD = 96;
  const x = (t) => PAD + ((t - t0) / (t1 - t0)) * (W - PAD - 10);
  const fmt = (t) => new Date(t * 1000).toISOString().slice(11, 19) + " UTC";
  const svg = $("#fig");
  const NS = "http://www.w3.org/2000/svg";
  const el = (tag, attrs, parent = svg) => {
    const e = document.createElementNS(NS, tag);
    for (const k in attrs) e.setAttribute(k, attrs[k]);
    parent.appendChild(e);
    return e;
  };
  let y = 10;

  // ---- panel 1: instances per AZ (HA) or storage state ----
  let drawState = () => {};
  if (d.kind === "ha") {
    const pods = Object.keys(d.az).sort();
    el("text", { x: 0, y: y + 12, class: "lab" }).textContent = "Instances";
    const boxW = (W - PAD) / 3 - 14;
    const g = {};
    pods.forEach((p, i) => {
      const bx = PAD + i * (boxW + 14);
      el("rect", { x: bx, y: y, width: boxW, height: 64, rx: 6, class: "az" });
      el("text", { x: bx + 10, y: y + 18 }).textContent = d.az[p];
      g[p] = {
        c: el("circle", { cx: bx + 30, cy: y + 42, r: 13, class: "inst" }),
        t: el("text", { x: bx + 52, y: y + 46, class: "lab" }),
      };
    });
    drawState = (s) => {
      pods.forEach((p) => {
        const st = s ? s[3][p] : null;
        const primary = s && s[1] === p;
        const ready = st && st[0];
        if (!s) {
          g[p].c.setAttribute("fill", "none"); g[p].c.setAttribute("stroke", "var(--rule)");
          g[p].t.textContent = `${p}  (no sample yet)`;
          return;
        }
        g[p].c.setAttribute("fill", !st ? "none" : primary ? "var(--accent)" : "var(--panel)");
        g[p].c.setAttribute("stroke", ready ? "var(--accent)" : "var(--fail)");
        g[p].t.textContent = `${p}  ${primary ? "primary" : st ? st[1] || "?" : "not running"}${st && !ready ? "  (not ready)" : ""}`;
      });
    };
    y += 84;
  } else {
    el("text", { x: 0, y: y + 12, class: "lab" }).textContent = "Volume";
    const H = 70, maxMiB = Math.max(...d.states.map((s) => (s[3] || 0) + (s[4] || 0)), 1);
    const yy = (v) => y + H - (v / maxMiB) * H;
    el("line", { x1: PAD, x2: W - 10, y1: y + H, y2: y + H, stroke: "var(--rule)" });
    let used = "", cap = "";
    d.states.forEach((s) => {
      if (s[3] == null) return;
      used += `${used ? "L" : "M"}${x(s[0]).toFixed(1)},${yy(s[3]).toFixed(1)}`;
      cap += `${cap ? "L" : "M"}${x(s[0]).toFixed(1)},${yy(s[3] + s[4]).toFixed(1)}`;
    });
    el("path", { d: cap, fill: "none", stroke: "var(--accent)", "stroke-width": 2 });
    el("path", { d: used, fill: "none", stroke: "var(--amb)", "stroke-width": 2 });
    el("text", { x: PAD + 4, y: y + 10 }).textContent = "blue: usable size   orange: used   (MiB, df in the Postgres pod)";
    const info = el("text", { x: W - 10, y: y + 10, "text-anchor": "end", class: "lab" });
    drawState = (s) => { info.textContent = s ? `PVC request ${s[1]}, capacity ${s[2]}, ${s[6]}` : ""; };
    y += H + 22;
  }

  // ---- panel 2: writes per second ----
  const lane = (series, label, note) => {
    const H = 64, mx = Math.max(...series.map((w) => w[1] + w[2] + w[3]), 1);
    el("text", { x: 0, y: y + 12, class: "lab" }).textContent = label;
    if (note) el("text", { x: PAD + 4, y: y + 10 }).textContent = note;
    const bw = Math.max(1, (W - PAD) / (t1 - t0) - 0.2);
    series.forEach(([t, ok, fail, amb]) => {
      let base = y + H;
      [[ok, "var(--ok)"], [amb, "var(--amb)"], [fail, "var(--fail)"]].forEach(([v, c]) => {
        if (!v) return;
        const h = (v / mx) * (H - 14);
        el("rect", { x: x(t), y: base - h, width: bw, height: h, fill: c });
        base -= h;
      });
    });
    el("line", { x1: PAD, x2: W - 10, y1: y + H, y2: y + H, stroke: "var(--rule)" });
    y += H + 18;
  };
  lane(d.writes, "Writes", d.kind === "ha" ? "per second through the -rw Service: green acknowledged, red failed, amber ambiguous"
                                          : "heartbeat writer, one insert per second: green OK, red failed");
  if (d.local_writes) {
    const top = y;
    lane(d.local_writes, "Local client", "on the primary's node, straight to the primary's pod IP");
    // shade the stretch where the isolated primary acknowledged writes that were later lost
    const lv = d.local_verify;
    if (lv && lv.lost_acked > 0) {
      const part = d.timeline.find((e) => /fault: node isolation/.test(e[1]));
      const lostOk = d.local_writes.filter((w) => part && w[0] >= part[0] - 1 && w[1] > 0);
      if (lostOk.length) {
        const a = lostOk[0][0], b = lostOk[lostOk.length - 1][0] + 1;
        el("rect", { x: x(a), y: top, width: x(b) - x(a), height: 64, fill: "var(--lost)", opacity: 0.12 });
        el("text", { x: x(a) + 4, y: top + 26, class: "lab", fill: "var(--lost)" }).textContent =
          `${lv.lost_acked.toLocaleString()} acknowledged, then lost`;
      }
    }
  }

  // ---- axis and event ticks ----
  for (let t = Math.ceil(t0 / 60) * 60; t <= t1; t += 60 * Math.max(1, Math.round((t1 - t0) / 600))) {
    el("line", { x1: x(t), x2: x(t), y1: y - 6, y2: y, stroke: "var(--rule)" });
    el("text", { x: x(t), y: y + 12, "text-anchor": "middle" }).textContent = new Date(t * 1000).toISOString().slice(11, 16);
  }
  d.timeline.forEach((e) => el("line", { x1: x(e[0]), x2: x(e[0]), y1: 0, y2: y - 8, stroke: "var(--ink2)", "stroke-dasharray": "2 3", opacity: 0.35 }));
  const cursor = el("line", { x1: 0, x2: 0, y1: 0, y2: y, stroke: "var(--ink)", "stroke-width": 1.5 });
  svg.setAttribute("viewBox", `0 0 ${W} ${y + 18}`);

  // ---- events list ----
  const list = $("#events");
  const rows = d.timeline.map((e) => {
    const r = document.createElement("div");
    r.innerHTML = `<span>${fmt(e[0]).slice(0, 8)}</span>`;
    r.appendChild(document.createTextNode(e[1]));
    r.onclick = () => set(e[0]);
    list.appendChild(r);
    return r;
  });

  // ---- KPIs ----
  const v = d.remote_verify || d.verify;
  const k = $("#kpis");
  const kpi = (val, lab) => { const div = document.createElement("div"); div.innerHTML = `<b>${val}</b>${lab}`; k.appendChild(div); };
  if (v) {
    kpi(v.acked.toLocaleString(), "writes acknowledged (-rw)");
    kpi(v.lost_acked.toLocaleString(), "of them lost");
    if (v.outages && v.outages.length) kpi(v.outages.map((o) => o.seconds.toFixed(1) + " s").join(", "), "write outage");
  }
  if (d.local_verify) kpi(d.local_verify.lost_acked.toLocaleString(), "acknowledged to the local client, then lost");
  if (!v && d.kind === "storage") {
    const fails = d.writes.reduce((a, w) => a + w[2], 0), oks = d.writes.reduce((a, w) => a + w[1], 0);
    kpi(oks.toLocaleString(), "heartbeats OK"); kpi(fails.toLocaleString(), "heartbeats failed");
  }

  // ---- scrubber ----
  const range = $("#t");
  range.min = t0; range.max = t1; range.step = 1;
  let playing = null;
  function set(t) {
    t = Math.max(t0, Math.min(t1, t));
    range.value = t;
    cursor.setAttribute("x1", x(t)); cursor.setAttribute("x2", x(t));
    $("#clock").textContent = fmt(t);
    let s = null;
    for (const st of d.states) { if (st[0] <= t) s = st; else break; }
    drawState(s);
    rows.forEach((r, i) => {
      r.className = d.timeline[i][0] <= t ? "past" : "";
    });
    const cur = rows.filter((r) => r.className === "past").pop();
    rows.forEach((r) => r.classList.toggle("now", r === cur));
  }
  range.oninput = () => set(+range.value);
  $("#play").onclick = () => {
    if (playing) { clearInterval(playing); playing = null; $("#play").textContent = "Play"; return; }
    if (+range.value >= t1) set(t0);
    $("#play").textContent = "Pause";
    const speed = +$("#speed").value;
    playing = setInterval(() => {
      const nt = +range.value + speed / 10;
      set(nt);
      if (nt >= t1) { clearInterval(playing); playing = null; $("#play").textContent = "Play"; }
    }, 100);
  };
  document.addEventListener("keydown", (e) => {
    if (e.key === "ArrowRight") set(+range.value + 5);
    if (e.key === "ArrowLeft") set(+range.value - 5);
    if (e.key === " ") { e.preventDefault(); $("#play").click(); }
  });
  set(t0);
})();
