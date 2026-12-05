#!/usr/bin/env python3
"""Classify every frame above a wall-time threshold by its dominant cause.

    py -3 -I scripts/perf_hitches.py build/x/perfAZ.log 250 [--top 12]

Reads the engine tracer log (SPIKE lines plus the marker lines that follow them)
and answers "what caused this frame" instead of "which section summed the most":
scriptframe-heavy frames are scene transitions, PROPSET-heavy ones are first-use
particle materials, PSO-heavy ones are first-use canvas pipelines, and so on.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

SPIKE = re.compile(r"^SPIKE f=(\d+) dt=([0-9.]+)")
SEC = re.compile(r"^§([a-z]+) ([0-9.]+)ms")
MARK = re.compile(r"^(?:\*|\+)([A-Z_]+[A-Za-z_]*) ?(.*?) ?([0-9]+(?:\.[0-9]+)?)m?s$")


def classify(r: dict) -> str:
    dt = r["dt"]
    sec = r["sec"]
    props = [v for n, _, v in r["marks"] if n == "PROPSET"]
    pso = [v for n, _, v in r["marks"] if n == "PSO"]
    inst = [v for n, _, v in r["marks"] if n == "INSTANTIATE"]
    # A heavy INSTANTIATE usually *is* the managed work: the game instantiates the
    # VFX/screen inside a continuation, so scriptframe and this overlap. Name it by
    # the thing the player waits for.
    if any(v >= 0.3 * dt for v in inst):
        return "VFX/scene instantiate"
    if sec.get("scriptframe", 0) >= 0.4 * dt:
        return "transition/C# continuations"
    if any(v >= 100 for v in props):
        return "first-use particle material"
    if any(v >= 80 for v in pso):
        return "first-use canvas pipeline"
    if sec.get("scene", 0) >= 0.4 * dt:
        return "scene processing"
    if any(v >= 0.4 * dt for v in inst):
        return "scene instantiate"
    if sec.get("present", 0) >= 0.3 * dt:
        return "present/compositor"
    if sec.get("vsyncwait", 0) >= 0.5 * dt:
        return "vsync wait"
    return "unclassified"


def load(log: Path) -> list[dict]:
    rows: list[dict] = []
    cur = None
    for raw in log.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        m = SPIKE.match(line)
        if m:
            if cur:
                rows.append(cur)
            cur = {"f": int(m.group(1)), "dt": float(m.group(2)), "sec": {}, "marks": []}
            continue
        if cur is None:
            continue
        m = SEC.match(line)
        if m:
            cur["sec"][m.group(1)] = float(m.group(2))
            continue
        m = MARK.match(line)
        if m and len(cur["marks"]) < 32:
            cur["marks"].append((m.group(1), m.group(2).strip(), float(m.group(3))))
    if cur:
        rows.append(cur)
    return rows


def main() -> int:
    if len(sys.argv) < 3:
        return sys.stderr.write("usage: perf_hitches.py <hsl_perf.log> <ms> [--top N]\n") or 2
    log = Path(sys.argv[1])
    th = float(sys.argv[2])
    top_n = int(sys.argv[sys.argv.index("--top") + 1]) if "--top" in sys.argv else 12
    if not log.is_file():
        return sys.stderr.write(f"!! {log} missing\n") or 2

    rows = [r for r in load(log) if r["dt"] >= th]
    tally: dict[str, list[float]] = {}
    for r in rows:
        tally.setdefault(classify(r), []).append(r["dt"])

    print(f"{log.name}: {len(rows)} frames >= {th:.0f} ms")
    for name, vals in sorted(tally.items(), key=lambda kv: -sum(kv[1])):
        print(f"  {name:<32} n={len(vals):3d}  max {max(vals):8.1f} ms  sum {sum(vals):8.0f} ms")

    print(f"\ntop {top_n}")
    for r in sorted(rows, key=lambda r: -r["dt"])[:top_n]:
        secs = " ".join(f"{k}={v:.0f}" for k, v in sorted(r["sec"].items(), key=lambda kv: -kv[1]) if v >= 1)
        print(f"  f={r['f']:<6} {r['dt']:8.1f} ms  {classify(r):<30} [{secs}]")
        for n, ident, v in sorted(r["marks"], key=lambda m: -m[2])[:3]:
            if v >= 1:
                print(f"          {n:<12} {v:8.1f}  {ident[:64]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
