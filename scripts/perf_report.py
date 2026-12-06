#!/usr/bin/env python3
"""Module cost breakdown from an engine-side hsl_perf.log.

    py -3 -I scripts/perf_report.py build/x/perfXX.log [--top 8]

Two views, because they answer different questions:

1. steady state (WINDOW lines, every frame of every 600-frame window)
   avg frame time, how often the frame misses 16/33/50 ms, and how many ms each
   engine section used *over the whole window* -- not just over the long frames.

2. distribution (DIST lines, one per 600-frame window)
   the real frame-time / begin-to-begin / CPU-time percentiles. `avg` alone hides
   the tail: a window whose avg is 15 ms can still have dt99 = 130 ms, and that
   tail is what a hitch is made of.

3. first use (SPIKE lines + markers)
   particle compute pipelines, glslang waits, canvas pipeline objects, PROPSET,
   loads and texture uploads, with their worst offenders.

`DIST` (and the optional `PTOP` window top-N line) is parsed tolerantly: every
`key=value` pair on the line is kept, so a tracer that grows new percentiles does
not need a parser change here.
"""
from __future__ import annotations

import re
import sys
from collections import Counter
from pathlib import Path

SPIKE = re.compile(r"^SPIKE f=(\d+) dt=([0-9.]+) work=([0-9.]+)")
WINDOW = re.compile(
    r"^WINDOW f=(\d+)\.\.(\d+) n=(\d+) avg=([0-9.]+)ms "
    r"(?:per=([0-9.]+)ms )?max=([0-9.]+)ms "
    r"o16=(\d+) o33=(\d+) o50=(\d+) spikes=(\d+) "
    r"prt=(\d+)/([0-9.]+)ms shw=(\d+)/([0-9.]+)ms ld=(\d+)/([0-9.]+)ms pso=(\d+) tex=(\d+)B proc=([0-9.]+)ms phys=([0-9.]+)ms(.*)$"
)
WINSEC = re.compile(r"(\w+)=([0-9.]+)ms")
SECTION = re.compile(r"^§([a-z]+) ([0-9.]+)ms")
PROPSET = re.compile(r"^(?:\*|\+)PROPSET ([^\n]*?) ([0-9.]+)ms")
PARTCOMPILE = re.compile(r"^\*PARTCOMPILE ([0-9.]+)")
PSCPIPE = re.compile(r"^\*PSC_PIPE ([0-9.]+)")
PSO = re.compile(
    r"\+PSO hash=(\d+) ver=(-?\d+) var=(\d+) fb=(\d+) vtx=(-?\d+) prim=(\d+) lcd=(\d+) spec=(\d+) ([0-9.]+)ms"
)
SHW = re.compile(r"\+SHADER wait (\d+) variants ([0-9.]+)ms")
LOAD = re.compile(r"\+LOAD ([^\n]*?) ([0-9.]+)ms")
TEXC = re.compile(r"\+TEX create (\d+)x(\d+) fmt=(\d+) (\d+)B ([0-9.]+)ms")
INST = re.compile(r"^\*INSTANTIATE ([^\n]*?) ([0-9.]+)ms")
# `DIST n=600 dt_avg=16.97ms dt50=5.3 dt90=15.9 dt95=27.7 dt99=134.1 dtmax=3913.6
#          per_avg=... per50=... per99=... permax=...
#          cpu_avg=... cpu50=... cpu99=... cpumax=...`
# Emitted by the engine right after the matching WINDOW line (main.cpp), so a
# DIST line belongs to the window above it. Pairs are parsed generically.
DIST = re.compile(r"^DIST n=(\d+)\s+(.+)$")
PTOP = re.compile(r"^PTOP ([0-9.]+)ms ([0-9.]+)ms/f (\w+)$")
KV = re.compile(r"([A-Za-z_][\w.]*)=(-?[0-9]+(?:\.[0-9]+)?)")
# A "max" across windows is a max, not a weighted mean.
MAX_SUFFIX = ("max",)


def kv_metrics(rest: str) -> dict:
    return {k: float(v) for k, v in KV.findall(rest)}


def dist_rows(windows: list[dict]) -> list[dict]:
    return [w for w in windows if w.get("dist")]


def dist_aggregate(rows: list[dict]) -> dict:
    """Frame-weighted mean of each percentile across windows; max stays max."""
    if not rows:
        return {}
    keys = sorted({k for w in rows for k in w["dist"] if k != "n"})
    out: dict = {"windows": len(rows),
                 "n": sum(int(w["dist"].get("n", w["n"])) for w in rows)}
    for k in keys:
        vals = [(w["dist"][k], w["dist"].get("n", w["n"])) for w in rows if k in w["dist"]]
        if not vals:
            continue
        if k.endswith(MAX_SUFFIX):
            out[k] = round(max(v for v, _ in vals), 1)
            continue
        frames = sum(c for _, c in vals)
        out[k] = round(sum(v * c for v, c in vals) / frames, 2) if frames else 0.0
    return out


def steady(windows: list[dict], top_n: int) -> None:
    n = sum(w["n"] for w in windows)
    wall = sum(w["n"] * w["avg"] for w in windows)
    over16 = sum(w["o16"] for w in windows)
    over33 = sum(w["o33"] for w in windows)
    over50 = sum(w["o50"] for w in windows)
    print(f"\n== steady state: {len(windows)} windows, {n} frames, {wall / 1000:.1f} s wall clock")
    print(f"   avg frame {wall / n:.2f} ms | >16 ms {100 * over16 / n:.1f}% | "
          f">33 ms {100 * over33 / n:.1f}% | >50 ms {100 * over50 / n:.1f}%")

    names = sorted({k for w in windows for k in w["sec"]})
    sums = {k: sum(w["sec"].get(k, 0.0) for w in windows) for k in names}
    if names:
        print("\n   section            total ms   % of wall   ms/frame")
        for k in names:
            print(f"   {k:<16} {sums[k]:10.0f}   {100 * sums[k] / (wall or 1):8.1f}%   {sums[k] / n:8.3f}")

    print(f"   {'process':<16} {sum(w['proc'] for w in windows):10.0f}   "
          f"{100 * sum(w['proc'] for w in windows) / (wall or 1):8.1f}%   "
          f"{sum(w['proc'] for w in windows) / n:8.3f}")
    print(f"   {'physics':<16} {sum(w['phys'] for w in windows):10.0f}   "
          f"{100 * sum(w['phys'] for w in windows) / (wall or 1):8.1f}%   "
          f"{sum(w['phys'] for w in windows) / n:8.3f}")
    for label, key in (("particle pipe", "prt"), ("glslang wait", "shw"), ("load", "ld")):
        c = sum(w[key][0] for w in windows)
        ms = sum(w[key][1] for w in windows)
        print(f"   {label:<16} {ms:10.0f}   {100 * ms / (wall or 1):8.2f}%   n={c}")

    pso = sum(w["pso"] for w in windows)
    tex = sum(w["tex"] for w in windows)
    print(f"   canvas PSO new   {pso:10d}   ({100 * pso / (n or 1):.1f}% of frames)   "
          f"textures {tex / 1e6:.1f} MB")


def distribution(windows: list[dict]) -> None:
    rows = dist_rows(windows)
    if not rows:
        return
    agg = dist_aggregate(rows)
    print(f"\n== distribution: {len(rows)} DIST windows, {agg['n']} frames sampled")
    print("   window          n     dt50   dt90   dt95   dt99    dtmax |"
          "   per50  per95  per99 |   cpu50  cpu95  cpu99")
    for w in rows[:60]:
        d = w["dist"]
        n = int(d.get("n", w["n"]))
        print(f"   f={w['from']:>6}..{w['to']:<6} {n:4d} "
              f"{d.get('dt50', 0):8.1f}{d.get('dt90', 0):7.1f}{d.get('dt95', 0):7.1f}"
              f"{d.get('dt99', 0):7.1f}{d.get('dtmax', 0):9.1f} |"
              f"{d.get('per50', 0):8.1f}{d.get('per95', 0):7.1f}{d.get('per99', 0):7.1f} |"
              f"{d.get('cpu50', 0):8.1f}{d.get('cpu95', 0):7.1f}{d.get('cpu99', 0):7.1f}")
    if len(rows) > 60:
        print(f"   ... {len(rows) - 60} more windows")
    print(f"   {'aggregate':<14} {agg['n']:4d} "
          f"{agg.get('dt50', 0):8.1f}{agg.get('dt90', 0):7.1f}{agg.get('dt95', 0):7.1f}"
          f"{agg.get('dt99', 0):7.1f}{agg.get('dtmax', 0):9.1f} |"
          f"{agg.get('per50', 0):8.1f}{agg.get('per95', 0):7.1f}{agg.get('per99', 0):7.1f} |"
          f"{agg.get('cpu50', 0):8.1f}{agg.get('cpu95', 0):7.1f}{agg.get('cpu99', 0):7.1f}")
    print("   (dt = frame wall clock, per = begin-to-begin period, cpu = main-thread CPU;"
          " aggregate is frame-weighted)")
    ptop = [w for w in rows if w.get("ptop")]
    if ptop:
        keys = sorted({k for w in ptop for k in w["ptop"]})
        print("\n   PTOP (window top entries, frame-weighted per-frame cost)")
        for k in keys:
            vals = [(w["ptop"][k], (w.get("dist") or {}).get("n", w["n"]))
                    for w in ptop if k in w["ptop"]]
            nf = sum(c for _, c in vals)
            mean = sum(v * c for v, c in vals) / nf if nf else 0.0
            print(f"   {k:<24} mean {mean:8.2f}  max {max(v for v, _ in vals):8.2f}")


def first_use(rows: dict[str, list], top_n: int) -> None:
    def top(label: str, items: list, fmt) -> None:
        if not items:
            return
        print(f"\ntop {top_n} {label}")
        for it in sorted(items, reverse=True)[:top_n]:
            print("   " + fmt(it))

    psc = rows["psc"]
    shw = rows["shw"]
    pso = rows["pso"]
    props = rows["propset"]
    print(f"\n== first use (only frames above the spike threshold)")
    print(f"   particle pipelines {len(psc):5d}  sum {sum(psc):8.0f} ms  max {max(psc, default=0):7.1f}")
    print(f"   glslang waits      {len(shw):5d}  sum {sum(x[0] for x in shw):8.0f} ms  "
          f"max {max((x[0] for x in shw), default=0):7.1f}")
    print(f"   canvas PSOs        {len(pso):5d}  sum {sum(x[0] for x in pso):8.0f} ms  "
          f"max {max((x[0] for x in pso), default=0):7.1f}")
    print(f"   PROPSET            {len(props):5d}  sum {sum(x[0] for x in props):8.0f} ms  "
          f"max {max((x[0] for x in props), default=0):7.1f}")
    print(f"   glslang per材質    {len(rows['partcompile']):5d}  "
          f"sum {sum(rows['partcompile']):8.0f} ms  max {max(rows['partcompile'], default=0):7.1f}")

    top("particle pipelines (ms)", psc, lambda r: f"{r:9.1f}")
    top("glslang waits", shw, lambda r: f"{r[0]:9.1f} ms  variants={r[1]}")
    top("canvas PSOs", pso, lambda r: f"{r[0]:9.1f} ms  {r[1]}")
    top("PROPSET", props, lambda r: f"{r[0]:9.1f} ms  {r[1]}")
    top("instantiate", rows["inst"], lambda r: f"{r[0]:9.1f} ms  {r[1].replace('res://scenes/', '')}")
    top("loads", rows["loads"], lambda r: f"{r[0]:9.1f} ms  {r[1].replace('res://', '')}")
    top("textures (MB)", [(b / 1e6, w, ms) for ms, b, w in rows["tex"]],
        lambda r: f"{r[0]:7.2f} MB  {r[1]}x{r[1]}  {r[2]:.1f} ms")


def main() -> int:
    if len(sys.argv) < 2:
        return sys.stderr.write("usage: perf_report.py <hsl_perf.log> [--top N]\n") or 2
    log = Path(sys.argv[1])
    top_n = int(sys.argv[sys.argv.index("--top") + 1]) if "--top" in sys.argv else 8
    if not log.is_file():
        return sys.stderr.write(f"!! {log} missing\n") or 2

    windows: list[dict] = []
    rows: dict[str, list] = {k: [] for k in (
        "psc", "shw", "pso", "propset", "partcompile", "loads", "tex", "inst")}
    frames = 0
    dts: list[float] = []

    for line in log.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()

        m = WINDOW.match(line)
        if m:
            # `per` is optional (older tracers jump avg->max); the trailing group
            # starts at `cpu=`, so cpu/sched/sexec/spc must be cut off as header.
            tail_src = m.group(21).split("spc=", 1)[1] if "spc=" in m.group(21) else m.group(21)
            windows.append({
                "from": int(m.group(1)), "to": int(m.group(2)),
                "n": int(m.group(3)), "avg": float(m.group(4)),
                "per": float(m.group(5)) if m.group(5) else None,
                "max": float(m.group(6)),
                "o16": int(m.group(7)), "o33": int(m.group(8)), "o50": int(m.group(9)),
                "prt": (int(m.group(11)), float(m.group(12))),
                "shw": (int(m.group(13)), float(m.group(14))),
                "ld": (int(m.group(15)), float(m.group(16))),
                "pso": int(m.group(17)), "tex": int(m.group(18)),
                "proc": float(m.group(19)), "phys": float(m.group(20)),
                "sec": {k: float(v) for k, v in WINSEC.findall(tail_src)},
                "dist": None, "ptop": None,
            })
            continue

        m = DIST.match(line)
        if m and windows:
            windows[-1]["dist"] = {"n": float(m.group(1)), **kv_metrics(m.group(2))}
            continue
        m = PTOP.match(line)
        if m and windows:
            w = windows[-1]
            if w["ptop"] is None:
                w["ptop"] = {}
            w["ptop"][m.group(3)] = float(m.group(2))
            continue

        m = SPIKE.match(line)
        if m:
            frames += 1
            dts.append(float(m.group(2)))
            continue
        m = PSO.match(line)
        if m:
            rows["pso"].append((float(m.group(9)),
                                f"hash={m.group(1)} ver={m.group(2)} vtx={m.group(5)} lcd={m.group(7)}"))
            continue
        m = SHW.match(line)
        if m:
            rows["shw"].append((float(m.group(2)), int(m.group(1))))
            continue
        m = PROPSET.match(line)
        if m:
            rows["propset"].append((float(m.group(2)), m.group(1)))
            continue
        m = PSCPIPE.match(line)
        if m:
            rows["psc"].append(float(m.group(1)))
            continue
        m = PARTCOMPILE.match(line)
        if m:
            rows["partcompile"].append(float(m.group(1)))
            continue
        m = LOAD.match(line)
        if m:
            rows["loads"].append((float(m.group(2)), m.group(1)))
            continue
        m = TEXC.match(line)
        if m:
            rows["tex"].append((float(m.group(5)), int(m.group(4)), int(m.group(1))))
            continue
        m = INST.match(line)
        if m:
            rows["inst"].append((float(m.group(2)), m.group(1)))
            continue

    if not windows and not frames:
        return sys.stderr.write("!! nothing parsed: tracer off or threshold never crossed\n") or 1

    if windows:
        steady(windows, top_n)
        distribution(windows)
    if frames:
        dts.sort()
        print(f"\n== spike frames: {frames}, median {dts[len(dts) // 2]:.1f} ms, "
              f"p95 {dts[int(len(dts) * 0.95)]:.1f} ms, max {dts[-1]:.1f} ms")
        first_use(rows, top_n)
    print()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
