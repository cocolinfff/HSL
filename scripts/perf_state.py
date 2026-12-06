"""Print only measured numbers from one or more hsl_perf logs: no interpretation."""
import re
import sys
from pathlib import Path

WIN = re.compile(
    r"^WINDOW f=(\d+)\.\.(\d+) n=(\d+) avg=([0-9.]+)ms max=([0-9.]+)ms "
    r"o16=(\d+) o33=(\d+) o50=(\d+) spikes=(\d+) "
    r"prt=(\d+)/([0-9.]+)ms shw=(\d+)/([0-9.]+)ms ld=(\d+)/([0-9.]+)ms pso=(\d+) tex=(\d+)B "
    r"proc=([0-9.]+)ms phys=([0-9.]+)ms cpu=([0-9.]+)ms sched=([0-9.]+)ms(.*)$"
)
WIN2 = re.compile(  # builds without proc/phys/cpu/sched fields
    r"^WINDOW f=(\d+)\.\.(\d+) n=(\d+) avg=([0-9.]+)ms max=([0-9.]+)ms "
    r"o16=(\d+) o33=(\d+) o50=(\d+) spikes=(\d+) "
    r"prt=(\d+)/([0-9.]+)ms shw=(\d+)/([0-9.]+)ms ld=(\d+)/([0-9.]+)ms pso=(\d+) tex=(\d+)B(.*)$"
)
SEC = re.compile(r"(\w+)=([0-9.]+)ms")
SPIKE = re.compile(r"^SPIKE f=(\d+) dt=([0-9.]+)(?: cpu=([0-9.]+))?")


def analyze(path: Path, th: float) -> None:
    txt = path.read_text(encoding="utf-8", errors="replace").splitlines()
    wins = []
    for line in txt:
        m = WIN.match(line.strip()) or WIN2.match(line.strip())
        if not m:
            continue
        g = m.groups()
        has_cpu = len(g) >= 22
        wins.append({
            "n": int(g[2]), "avg": float(g[3]),
            "o16": int(g[5]), "o33": int(g[6]), "o50": int(g[7]),
            "cpu": float(g[19]) if has_cpu else None,
            "sched": float(g[20]) if has_cpu else None,
            "sec": {k: float(v) for k, v in SEC.findall(g[-1])},
        })

    # frames: sections follow the SPIKE line
    frames, cur = [], None
    for line in txt:
        s = line.strip()
        m = SPIKE.match(s)
        if m:
            if cur:
                frames.append(cur)
            cur = {"f": int(m.group(1)), "dt": float(m.group(2)),
                   "cpu": float(m.group(3)) if m.group(3) else None, "sec": {}, "extra": s}
            continue
        m2 = re.match(r"§([a-z_]+) ([0-9.]+)ms", s)
        if m2 and cur:
            cur["sec"][m2.group(1)] = cur["sec"].get(m2.group(1), 0.0) + float(m2.group(2))

    if cur:
        frames.append(cur)

    print(f"\n=== {path.name}  ({len(wins)} windows)")
    if wins:
        n = sum(w["n"] for w in wins)
        wall = sum(w["n"] * w["avg"] for w in wins)
        print(f"frames={n} wall={wall/1000:.1f}s avg={wall/n:.2f}ms "
              f">16={100*sum(w['o16'] for w in wins)/n:.1f}% "
              f">33={100*sum(w['o33'] for w in wins)/n:.1f}% "
              f">50={100*sum(w['o50'] for w in wins)/n:.1f}%")
        keys = sorted({k for w in wins for k in w["sec"]})
        for k in keys:
            tot = sum(w["sec"].get(k, 0.0) for w in wins)
            print(f"  {k:<14} total={tot:9.1f}ms  per_frame={tot/n:6.2f}ms")
        if wins[0]["cpu"] is not None:
            print(f"  cpu            total={sum(w['cpu'] for w in wins):9.1f}ms  "
                  f"per_frame={sum(w['cpu'] for w in wins)/n:6.2f}ms")
        if wins[0]["sched"] is not None:
            print(f"  sched(runq)    total={sum(w['sched'] for w in wins):9.1f}ms  "
                  f"per_frame={sum(w['sched'] for w in wins)/n:6.2f}ms")
        pso = sum(w["sec"].get("pso", 0.0) for w in wins)
        del pso

    big = [x for x in frames if x["dt"] >= th]
    print(f"frames>= {th:.0f}ms: {len(big)}")
    for x in sorted(big, key=lambda r: -r["dt"])[:10]:
        secs = " ".join(f"{k}={v:.0f}" for k, v in sorted(x["sec"].items(), key=lambda kv: -kv[1])[:6])
        cpu = f"cpu={x['cpu']:.0f}" if x["cpu"] is not None else ""
        print(f"  f={x['f']:<6} dt={x['dt']:8.1f} {cpu:<12} {secs}")


def cpus(path: Path) -> None:
    lines = [l for l in path.read_text(errors="replace").splitlines() if l.startswith("CPUS")]
    if not lines:
        return
    print(f"\n--- {path.name}: CPU samples of the main thread (last window)")
    print("  " + lines[-1][:150])


if __name__ == "__main__":
    th = float(sys.argv[1])
    for arg in sys.argv[2:]:
        p = Path(arg)
        if p.is_file():
            analyze(p, th)
            cpus(p)
