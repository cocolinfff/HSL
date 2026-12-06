#!/usr/bin/env python3
"""Attribute the cost of the slowest percentile, not the average frame.

Steady-state gameplay is fine on this port (avg ~15 ms, >33 ms ~7%). What players
actually notice is the handful of frames where a card animation or a VFX first
plays. Averages hide exactly those, so this reads the engine tracer log and asks
a different question:

    of the 1% slowest frames, where did the time go?

For the selected tail it reports, per frame and in aggregate:

  dt / cpu / work     wall time vs thread CPU time vs the engine's own work; the
                      gap is time we spent NOT executing our own code (waiting
                      on the driver, a lock, the scheduler, I/O)
  sections            §-sums as printed by the tracer (nested: proc contains
                      draw, tail contains vsyncwait)
  wait=               time blocked in pipeline_hash_map get_pipeline()
  pso=C               canvas pipelines created in that frame
  markers             *PARTCOMPILE, +PSO, +TEX, +LOAD, *INSTANTIATE, *PROPSET

Usage
-----
    py -3 scripts/perf_tail.py build/test-runs/ac-base.perf.log
    py -3 scripts/perf_tail.py LOG --percentile 1 --top 12
    py -3 scripts/perf_tail.py LOG --frames 1200..3600   # one measured window
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

SPIKE = re.compile(r"^SPIKE f=(\d+) dt=([0-9.]+) (.*)$")
WIN = re.compile(r"^WINDOW f=\d+\.\.(\d+) n=(\d+)")
SEC = re.compile(r"^§([a-z_]+) ([0-9.]+)ms")
MARK = re.compile(r"^([*+])([A-Za-z_]+) ?(.*?) ?([0-9]+(?:\.[0-9]+)?)m?s$")
KV = re.compile(r"(\w+)=([-0-9.]+)")

TAIL_MARKERS = ("PARTCOMPILE", "PSO", "TEX", "LOAD", "INSTANTIATE", "PROPSET",
                "CONV", "PSC_PIPE", "PSC_SETCODE")


def parse(path: Path, lo: int, hi: int) -> tuple[list[dict], int]:
    frames, cur, total = [], None, 0
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        m = WIN.match(line)
        if m:
            total = max(total, int(m.group(1)))
            continue
        m = SPIKE.match(line)
        if m:
            f, dt, rest = int(m.group(1)), float(m.group(2)), m.group(3)
            kv = {k: float(v) for k, v in KV.findall(rest)}
            cur = {
                "f": f, "dt": dt, "cpu": kv.get("cpu", 0.0),
                "work": kv.get("work", 0.0),
                "wait": kv.get("wait", 0.0),
                "sh": kv.get("sh", 0.0),
                "sec": {}, "marks": {},
            }
            if lo <= f <= hi:
                frames.append(cur)
            else:
                cur = None
            continue
        if cur is None:
            continue
        m = SEC.match(line)
        if m:
            cur["sec"][m.group(1)] = float(m.group(2))
            continue
        m = MARK.match(line)
        if m:
            tag, val = m.group(2), float(m.group(4))
            if tag in TAIL_MARKERS:
                cur["marks"].setdefault(tag, [0, 0.0])
                cur["marks"][tag][0] += 1
                cur["marks"][tag][1] += val
    return frames, total


def fmt(v: float) -> str:
    return f"{v:.1f}"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("log", type=Path)
    ap.add_argument("--percentile", type=float, default=1.0)
    ap.add_argument("--top", type=int, default=12)
    ap.add_argument("--frames", default="", help="LO..HI frame range filter")
    ap.add_argument("--marker-top", type=int, default=0,
                    help="also list the N worst frames per marker kind")
    args = ap.parse_args()

    lo, hi = 0, 10 ** 9
    if args.frames:
        a, _, b = args.frames.partition("..")
        lo, hi = int(a or 0), int(b or 10 ** 9)

    frames, total = parse(args.log, lo, hi)
    if not frames:
        print("no SPIKE lines in range", file=sys.stderr)
        return 2
    # Only frames above the tracer threshold are logged; with a 24 ms threshold
    # and avg ~15 ms every frame in the slowest 1% is present.
    pop = total or max(f["f"] for f in frames)
    n_tail = max(1, int(round(pop * args.percentile / 100.0)))
    tail = sorted(frames, key=lambda f: -f["dt"])[:n_tail]

    dt_sum = sum(f["dt"] for f in tail)
    cpu_sum = sum(f["cpu"] for f in tail)
    print(f"{args.log.name}: {pop} frames, {len(frames)} spikes in range "
          f"(>={min(f['dt'] for f in frames):.0f} ms), "
          f"tail = slowest {args.percentile:g}% = {n_tail} frames")
    print(f"  tail total dt {dt_sum/1000:.2f} s over {n_tail} frames "
          f"(max {tail[0]['dt']:.0f} ms), cpu {cpu_sum/1000:.2f} s "
          f"= {100*cpu_sum/dt_sum:.0f}% of tail wall time")
    blocked = dt_sum - cpu_sum
    print(f"  NOT our CPU: {blocked/1000:.2f} s = {100*blocked/dt_sum:.0f}% "
          f"-- waits/stalls, not computation")

    print("\n  per-frame attribution of the tail")
    print(f"    {'frame':>6} {'dt':>7} {'cpu':>7} {'work':>7} {'wait':>7} {'pso':>4} "
          f"{'dominant sections':<44} markers")
    for f in tail[:args.top]:
        secs = sorted(f["sec"].items(), key=lambda kv: -kv[1])
        top_sec = " ".join(f"{k}={v:.0f}" for k, v in secs[:3] if v >= 1)
        pso = int(f["marks"].get("PSO", [0, 0])[0])
        mk = " ".join(f"{k}x{v[0]}" for k, v in
                      sorted(f["marks"].items(), key=lambda kv: -kv[1][1])[:3])
        print(f"    {f['f']:>6} {fmt(f['dt']):>7} {fmt(f['cpu']):>7} "
              f"{fmt(f['work']):>7} {fmt(f['wait']):>7} {pso:>4} {top_sec:<44} {mk}")

    keys = set()
    for f in tail:
        keys.update(f["sec"])
    print(f"\n  section totals inside the tail (ms, share of {dt_sum/1000:.2f} s; "
          f"sections nest, do not add)")
    for k in sorted(keys, key=lambda k: -sum(f["sec"].get(k, 0.0) for f in tail)):
        tot = sum(f["sec"].get(k, 0.0) for f in tail)
        hit = sum(1 for f in tail if f["sec"].get(k, 0.0) >= 1.0)
        if tot < 1:
            continue
        print(f"    {k:<14} {tot:>9.1f} ms  {100*tot/dt_sum:>5.1f}%  frames={hit}")

    print("\n  pipeline / asset work inside the tail")
    print(f"    get_pipeline wait : {sum(f['wait'] for f in tail):>9.1f} ms  "
          f"{100*sum(f['wait'] for f in tail)/dt_sum:>5.1f}%  "
          f"frames={sum(1 for f in tail if f['wait'] >= 1)}")
    print(f"    shader variant wait: {sum(f['sh'] for f in tail):>8.1f} ms  "
          f"frames={sum(1 for f in tail if f['sh'] >= 1)}")
    for tag in TAIL_MARKERS:
        cnt = sum(f["marks"].get(tag, [0, 0])[0] for f in tail)
        ms = sum(f["marks"].get(tag, [0, 0])[1] for f in tail)
        if cnt:
            frames_with = sum(1 for f in tail if tag in f["marks"])
            print(f"    {tag:<14} : n={cnt:<6} {ms:>9.1f} ms  frames={frames_with}")

    print("\n  verdict")
    share_wait = 100 * sum(f["wait"] for f in tail) / dt_sum
    cpu_bound = sum(1 for f in tail if f["cpu"] >= 0.8 * f["dt"])
    print(f"    CPU-bound frames (cpu >= 0.8 dt): {cpu_bound}/{n_tail}")
    if share_wait >= 25:
        print(f"    dominant: waiting for pipeline compilation "
              f"({share_wait:.0f}% of tail wall time)")
    elif cpu_bound > n_tail / 2:
        print("    dominant: our own CPU work (see section totals)")
    else:
        print("    dominant: stalls outside our code (see NOT our CPU share)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
