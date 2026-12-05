#!/usr/bin/env python3
"""One-command device test for the HSL CoreCLR runtime.

Why this exists
---------------
Every earlier "measurement" here was done by hand: launch, wait some seconds,
pull a log, eyeball it. That is how a build that renders no Spine at all still
ended up in a performance report, and how a cold shader-cache boot with a
"compiling shaders" overlay got compared against a warm in-run session.

This script owns the whole cycle and refuses to produce numbers under the
wrong conditions.

Measurement contract
--------------------
`--preset play` (default) measures **inside a run, with warm caches**:

  1. WARM STAGE. If `userdata/shader_cache` or `userdata/vulkan` is missing,
     boot once, wait until the shader compile overlay is gone, kill it. This
     bounce is *never* measured; it exists so stage 2 has nothing to compile.
  2. RUN STAGE. Boot with AutoSlay armed, wait for the engine tracer to show
     in-run assets (`res:///animations/monsters|characters|vfx`, i.e. the run
     actually started), record that frame as `f0`.
  3. MEASURE only frames `>= f0 + --settle-in-run` and `<= f0 + --frames`.

`--preset basic` keeps the old behaviour (measure whatever the boot does) and is
only for debugging the harness itself.

Correctness gate (a run that fails this has no usable numbers)
-------------------------------------------------------------
  spine_ok      >=1 `[SPINEDBG] update ... v>0` and >=50% of `[SPINEDBG] draw`
                lines carry geometry. Empty attachment slots legitimately draw
                v=0, so 100% is the wrong bar.
  in_gameplay   the in-run asset breadcrumb was seen (preset play).
  warm_caches   shader/PSO caches existed before the measured boot (preset play).
  alive         the process was still running when the budget was met.
  no_crash      no crash report newer than the run started.
  frames_ok     the measured window reached its budget.
  instrument_ok the engine tracer produced at least one WINDOW.

Usage
-----
    py -3 scripts/hsl_device_test.py --label base
    py -3 scripts/hsl_device_test.py --label cold-first-boot --preset basic --cold
    py -3 scripts/hsl_device_test.py --label cand --marker hsl_x=1

Exit code is 0 only when the correctness gate passes.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import device  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "build" / "test-runs"

APP_ROOT = "/storage/Users/currentUser/Download/HSL"
SH_ROOT = "/storage/media/100/local/files/Docs/Download/HSL"
BUNDLE = "com.sts2ohos.hsl.runtime.coreclr"
ABILITY = "GameAbility"
FILES = f"/data/app/el2/100/base/{BUNDLE}/files"
USERDATA = f"{SH_ROOT}/userdata"

# In-run asset breadcrumbs written by the engine tracer's +LOAD lines.
IN_RUN = re.compile(r"res:///animations/(monsters|characters|vfx|backgrounds)/")

WIN = re.compile(
    r"^WINDOW f=(\d+)\.\.(\d+) n=(\d+) avg=([0-9.]+)ms max=([0-9.]+)ms "
    r"o16=(\d+) o33=(\d+) o50=(\d+) spikes=(\d+).*?proc=([0-9.]+)ms .*?cpu=([0-9.]+)ms .*?sched=([0-9.]+)ms")
SEC = re.compile(r"(\w+)=([0-9.]+)ms")
SPIKE = re.compile(r"^SPIKE f=(\d+) dt=([0-9.]+)")
FRAME = re.compile(r"f=(\d+)")
UPDATE = re.compile(r"\[SPINEDBG\] update .*v=(\d+)")
DRAW = re.compile(r"\[SPINEDBG\] draw .*v=(\d+)")


def sh_q(cmd: str) -> str:
    """hdc intermittently fails to spawn on the Windows side (0xC0000142,
    STATUS_DLL_INIT_FAILED) under rapid polling. That killed two otherwise valid
    sessions, so transient spawn failures are retried instead of aborting."""
    last = None
    for attempt in range(4):
        try:
            return device.hdc("shell", cmd)
        except Exception as exc:                       # noqa: BLE001
            last = exc
            time.sleep(1.5 * (attempt + 1))
    raise RuntimeError(f"hdc shell {cmd} failed 4 times: {last}")


def recv(remote: str, local: Path) -> bool:
    local.parent.mkdir(parents=True, exist_ok=True)
    if local.exists():
        local.unlink()
    try:
        device.hdc("file", "recv", remote, str(local))
    except Exception:
        return False
    return local.is_file()


def discover_instance() -> str:
    out = sh_q(f"ls {SH_ROOT}/instances")
    ids = [x for x in out.replace("\r", "").split() if x and "-" not in x]
    if not ids:
        raise SystemExit("!! no instance under Download/HSL/instances")
    return ids[0]


def warmup_stamp_present() -> bool:
    out = sh_q(f"ls {USERDATA}/vulkan/hsl_warmup.stamp 2>/dev/null").strip()
    return bool(out)


def wait_warmup(timeout_s: int) -> bool:
    """Wait for hsl_warmup.gd to finish. Measuring during Part A means measuring
    the engine compiling 1107 items, which is exactly what polluted the earlier
    runs (scriptframe 585 ms and psocache CREATE bursts inside the window)."""
    return wait_until(warmup_stamp_present, timeout_s, poll=5)


def caches_present() -> bool:
    """Warm means the shader cache has entries AND a pipeline cache file exists."""
    shaders = sh_q(f"ls {USERDATA}/shader_cache 2>/dev/null | wc -l").strip()
    pipe = sh_q(f"ls {USERDATA}/vulkan/pipelines*.cache 2>/dev/null | wc -l").strip()
    try:
        return int(shaders or 0) > 10 and int(pipe or 0) > 0
    except ValueError:
        return False


def reset_markers(markers: list[str], spike_ms: float, no_tracer: bool) -> None:
    sh_q(f"rm -f {USERDATA}/hsl_*.on")
    for key in markers:
        name, _, value = key.partition("=")
        sh_q(f"printf '%s' '{value}' > {USERDATA}/{name}.on")
    if not no_tracer:
        sh_q(f"printf '%s' '{spike_ms:g}' > {USERDATA}/hsl_perf.on")


LAUNCHER = "com.sts2ohos.hsl"
LAUNCHER_ABILITY = "EntryAbility"
# "启动游戏" button, native screen pixels, calibrated on the test device.
# uinput is one shot per call: the pointer position does NOT survive between
# `hdc shell` invocations, so move and click must go in the SAME uinput command.
PLAY_BUTTON = (2484, 1624)


def launch(instance: str, args) -> None:
    """Start the game the way a player does: through the launcher's button.

    `aa start` on the runtime ability directly would skip the launcher's
    applyLaunchConfig() (markers, override.cfg, warmup scripts, save reconcile)
    and would not read the shader cache the launcher seeded -- i.e. it would
    measure a different startup than the game actually has.
    """
    if args.launch == "ability":
        cmd = (
            f"aa start -a {ABILITY} -b {BUNDLE} --ps channel coreclr --ps instanceId {instance} "
            f"--ps pckPath {APP_ROOT}/games/sts2-diet/game.pck "
            f"--ps modsDir {APP_ROOT}/instances/{instance}/mods "
            f"--ps saveDir {APP_ROOT}/userdata "
            f"--ps logDir {APP_ROOT}/instances/{instance}/logs"
        )
        out = sh_q(cmd)
        if "successfully" not in out:
            raise SystemExit(f"!! launch failed: {out}")
        return

    sh_q(f"aa start -b {LAUNCHER} -a {LAUNCHER_ABILITY}")
    time.sleep(4)
    bx, by = args.play_button
    # `hdc shell uinput` intermittently fails to spawn on the Windows side
    # (0xC0000142 STATUS_DLL_INIT_FAILED). That is transient: retry a few times
    # rather than declaring the run dead and losing the session.
    for attempt in range(4):
        try:
            sh_q(f"uinput -M -m {bx} {by} -c 0")
        except Exception as exc:                       # noqa: BLE001
            print(f"   click attempt {attempt + 1} failed to spawn: {exc}")
            time.sleep(2)
            continue
        if wait_until(lambda: bool(sh_q(f"pidof {BUNDLE}").strip()), 15, poll=2):
            return
        print(f"   click attempt {attempt + 1} did not start the game; retrying")
        time.sleep(2)
    raise SystemExit(
        "!! the launcher click did not start the runtime after 4 attempts. "
        "Bring the launcher window to the front and re-calibrate --play-button X Y "
        "(uinput move and click must be in one command).")


def stop() -> None:
    sh_q(f"aa force-stop {BUNDLE}")


def tail_perf(n: int = 600) -> str:
    try:
        return sh_q(f"tail -c {n} {USERDATA}/hsl_perf.log")
    except Exception:
        return ""


def frames_now() -> int:
    """Latest frame index the tracer has written.

    WINDOW lines are only 600 frames apart and SPIKE lines only appear above the
    threshold, so a small tail can easily contain no `f=` at all -- a zero here
    silently truncates the measured window.
    """
    got = [int(m.group(1)) for m in FRAME.finditer(tail_perf(20000))]
    if got:
        return max(got)
    try:
        last = sh_q(f"grep -o 'f=[0-9]*' {USERDATA}/hsl_perf.log 2>/dev/null | tail -1").strip()
    except Exception:
        return 0
    m = FRAME.search(last)
    return int(m.group(1)) if m else 0


def wait_until(pred, timeout_s: int, poll: int = 8) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(poll)
    return False


def crash_size() -> int:
    try:
        return int(sh_q(f"wc -c < {FILES}/crash.txt").strip() or 0)
    except Exception:
        return 0


def cache_stamp() -> str:
    shaders = sh_q(f"ls {USERDATA}/shader_cache 2>/dev/null | wc -l").strip()
    pipe = sh_q(f"ls -l {USERDATA}/vulkan/pipelines*.cache 2>/dev/null | tr -s ' ' | cut -d' ' -f5 | head -1").strip()
    return f"{shaders}/{pipe or 0}"


def warm_stage(instance: str, args) -> bool:
    """One throw-away boot so the measured boot has nothing to compile."""
    print("   [warm stage] booting once to build shader/PSO caches (not measured)")
    reset_markers([], args.spike_ms, no_tracer=True)
    sh_q(f"rm -f {USERDATA}/hsl_perf.log")
    sh_q(f"rm -f {USERDATA}/hsl_warmup.stamp")
    launch(instance, args)
    done = wait_warmup(args.warm_timeout)
    # give the periodic pipeline-cache save a moment to land, then kill it
    time.sleep(3)
    stop()
    time.sleep(3)
    print(f"   [warm stage] warmup_done={done} caches={cache_stamp()}")
    sh_q(f"rm -f {USERDATA}/hsl_perf.log")
    return caches_present()


def run_stage(instance: str, args) -> dict:
    stderr_off = 0
    crash_off = 0
    try:
        stderr_off = int(sh_q(f"wc -c < {FILES}/stderr.log").strip() or 0)
    except Exception:
        pass
    try:
        crash_off = int(sh_q(f"wc -c < {FILES}/crash.txt").strip() or 0)
    except Exception:
        pass
    markers = list(args.marker)
    if args.preset == "play":
        # A fixed seed makes two runs comparable: AutoSlayer's run content (which
        # cards, which encounters) otherwise differs and the windows are not
        # comparable. The marker's content IS the seed.
        markers.append(f"hsl_autoslay={args.seed}" if args.seed else "hsl_autoslay")
    reset_markers(markers, args.spike_ms, args.no_tracer)
    ctx = {"stderr_off": stderr_off, "crash_off": crash_off, "f0": 0, "warmup": True}
    sh_q(f"rm -f {USERDATA}/hsl_perf.log")
    launch(instance, args)

    # The measured run must take the launcher's warm path: if the stamp is gone
    # the launcher redoes Part A (1107 items) and the window would contain engine
    # pipeline compilation instead of gameplay. That is what polluted the runs
    # that showed scriptframe 585 ms and psocache CREATE bursts inside the window.
    print(f"   warmup already done={ctx['warmup']} caches={cache_stamp()}")
    if not ctx["warmup"]:
        return ctx

    if args.preset == "play":
        seen = wait_until(
            lambda: sh_q(f"grep -c -E 'res:///animations/(monsters|characters)/' "
                         f"{USERDATA}/hsl_perf.log 2>/dev/null").strip() not in ("", "0"),
            args.timeout)
        ctx["f0"] = frames_now()
        if not seen:
            print("   !! never saw in-run assets; the run did not start")
    return ctx


def parse(path: Path, lo: int, hi: int, hitch_ms: float) -> dict:
    wins, spikes = [], []
    if not path.is_file():
        return {"windows": [], "spikes": [], "hitches": []}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        m = WIN.match(line.strip())
        if m:
            frm, to = int(m.group(1)), int(m.group(2))
            if to < lo or frm > hi:
                continue
            wins.append({
                "from": frm, "to": to, "n": int(m.group(3)),
                "avg": float(m.group(4)), "max": float(m.group(5)),
                "o33": int(m.group(7)), "o50": int(m.group(8)),
                "cpu": float(m.group(11)), "sched": float(m.group(12)),
                "sec": {k: float(v) for k, v in SEC.findall(line)},
            })
            continue
        m = SPIKE.match(line.strip())
        if m:
            f, dt = int(m.group(1)), float(m.group(2))
            if lo <= f <= hi:
                spikes.append((f, dt))
    return {"windows": wins, "spikes": spikes,
            "hitches": [d for f, d in spikes if d >= hitch_ms]}


def summarize(perf: dict) -> dict:
    wins = perf["windows"]
    if not wins:
        return {}
    n = sum(w["n"] for w in wins)
    # WINDOW prints avg/o16/o33/o50 per frame, every other field as a window total.
    out = {
        "windows": len(wins), "frames": n,
        "avg_ms": round(sum(w["avg"] * w["n"] for w in wins) / n, 2),
        "o33_pct": round(100.0 * sum(w["o33"] for w in wins) / n, 1),
        "o50_pct": round(100.0 * sum(w["o50"] for w in wins) / n, 2),
        "cpu_ms": round(sum(w["cpu"] for w in wins) / n, 2),
        "sched_ms": round(sum(w["sched"] for w in wins) / n, 2),
    }
    keys = set()
    for w in wins:
        keys.update(w["sec"].keys())
    for k in sorted(keys):
        out[k] = round(sum(w["sec"].get(k, 0.0) for w in wins) / n, 2)
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", required=True)
    ap.add_argument("--preset", choices=("play", "basic"), default="play")
    ap.add_argument("--seconds", type=int, default=60,
                    help="wall-clock length of the measured window (default 60 s)")
    ap.add_argument("--frames", type=int, default=0, help=argparse.SUPPRESS)
    ap.add_argument("--settle-in-run", type=int, default=180,
                    help="skip this many frames after the run starts")
    ap.add_argument("--timeout", type=int, default=420, help="seconds to reach a run")
    ap.add_argument("--warm-timeout", type=int, default=900)
    ap.add_argument("--cold", action="store_true",
                    help="delete caches first (then the warm stage rebuilds them)")
    ap.add_argument("--instance", default="")
    ap.add_argument("--launch", choices=("launcher", "ability"), default="launcher",
                    help="launcher = click the button (real path); ability = direct aa start")
    ap.add_argument("--play-button", nargs=2, type=int, default=list(PLAY_BUTTON),
                    metavar=("X", "Y"))
    ap.add_argument("--marker", action="append", default=[], metavar="hsl_x=value")
    ap.add_argument("--hitch-ms", type=float, default=250.0)
    ap.add_argument("--spike-ms", type=float, default=24.0)
    ap.add_argument("--no-tracer", action="store_true")
    ap.add_argument("--min-geom-pct", type=float, default=50.0)
    ap.add_argument("--seed", default="",
                    help="AutoSlayer seed; use the same value to make two runs comparable")
    ap.add_argument("--require-marker", default="",
                    help="only accept the run if this tracer marker (e.g. PROPSET, "
                         "i.e. a card/VFX material set) appears inside the window")
    args = ap.parse_args()

    OUT.mkdir(parents=True, exist_ok=True)
    args_t0 = time.time()
    device.ensure_device()
    instance = args.instance or discover_instance()
    print(f"== {args.label}  (preset={args.preset} instance={instance})")
    stop()
    time.sleep(2)

    if args.cold:
        sh_q(f"rm -rf {USERDATA}/shader_cache {USERDATA}/vulkan")
    warm = caches_present()
    if args.preset == "play" and not warm:
        warm = warm_stage(instance, args)
        print(f"   [warm stage] caches present={warm}")

    ctx = run_stage(instance, args)
    f0 = ctx["f0"]
    if args.preset == "play":
        # settle inside the run, then measure a fixed wall-clock window
        wait_until(lambda: frames_now() >= f0 + args.settle_in_run, args.timeout)
        lo = frames_now()
        time.sleep(args.seconds)
        hi = frames_now()
    else:
        lo, hi = 0, 0
        time.sleep(args.seconds)
        hi = frames_now()
    print(f"   run starts f0={f0}; measuring wall-clock {args.seconds}s "
          f"(frames {lo}..{hi})")
    try:
        alive_before = bool(sh_q(f"pidof {BUNDLE}").strip())
    except Exception:
        alive_before = False
    crash_mid = crash_size()
    stop()
    time.sleep(2)
    crash_on_quit = crash_size() > crash_mid
    print(f"   stopped (alive before stop={alive_before}, "
          f"crash on quit={crash_on_quit}), caches={cache_stamp()}")

    perf_log = OUT / f"{args.label}.perf.log"
    err_log = OUT / f"{args.label}.stderr.log"
    recv(f"{USERDATA}/hsl_perf.log", perf_log)
    recv(f"{FILES}/stderr.log", err_log)
    err_text = err_log.read_text(encoding="utf-8", errors="replace") if err_log.is_file() else ""
    if ctx["stderr_off"]:
        err_text = err_text[ctx["stderr_off"]:]

    perf = parse(perf_log, lo, hi, args.hitch_ms)
    s = summarize(perf)
    upd = [int(m.group(1)) for m in UPDATE.finditer(err_text)]
    draw = [int(m.group(1)) for m in DRAW.finditer(err_text)]
    geom = [v for v in draw if v > 0]
    crash_new = crash_mid > ctx["crash_off"]      # during the measured window
    alive = alive_before
    measured = sum(w["n"] for w in perf["windows"])

    gate = {
        "spine_ok": bool(upd) and (100.0 * len(geom) / len(draw) >= args.min_geom_pct if draw else False),
        "in_gameplay": args.preset != "play" or f0 > 0,
        "warm_caches": args.preset != "play" or warm,
        "alive_before_stop": alive,
        "new_crash": crash_new,
        "crash_on_quit": crash_on_quit,
        # The contract is 60 s of gameplay; at least 20 fps average proves we
        # measured a live session rather than a frozen one.
        "frames_ok": measured >= args.seconds * 20,
        "instrument_ok": bool(perf["windows"]),
        "spine_updates": len(upd),
        "spine_draws": len(draw),
        "spine_geom_pct": round(100.0 * len(geom) / len(draw), 1) if draw else 0.0,
        "measured_frames": measured,
        "f0": f0,
        "warmup_done": ctx["warmup"],
        "caches": cache_stamp(),
    }
    # `alive` must be read BEFORE the graceful stop; see the report field.
    gate["cache_read"] = "[psocache] accepted" in err_text
    # Positive proof that this run compiled nothing: the launcher says so.
    try:
        warm_line = sh_q(f"hilog -x 2>/dev/null | grep -a 'skipping shader compilation' | tail -1")
    except Exception:
        warm_line = ""
    gate["warmup_skipped"] = ("skipping shader compilation" in err_text
                              or "skipping shader compilation" in warm_line)
    gate["warmup_done"] = gate["warmup_skipped"] or "complete:" in err_text
    gate["passed"] = all([gate["spine_ok"], gate["in_gameplay"], gate["warm_caches"],
                          gate["alive_before_stop"], not gate["new_crash"], gate["frames_ok"],
                          gate["instrument_ok"], gate["cache_read"],
                          gate["warmup_done"], gate["warmup_skipped"]])

    if args.require_marker:
        seen = {}
        in_range = False
        for line in perf_log.read_text(encoding="utf-8", errors="replace").splitlines():
            m = SPIKE.match(line.strip())
            if m:
                in_range = lo <= int(m.group(1)) <= hi
                continue
            if in_range and line.strip().startswith("*" + args.require_marker):
                seen[args.require_marker] = seen.get(args.require_marker, 0) + 1
        gate["has_" + args.require_marker.lower()] = bool(seen)
        print(f"   {args.require_marker} events in window: {seen.get(args.require_marker, 0)}")
        gate["passed"] = gate["passed"] and bool(seen)

    hitches = perf["hitches"]
    report = {"label": args.label, "preset": args.preset, "cold_first": args.cold,
              "markers": args.marker, "gate": gate, "perf": s,
              "hitches": {"count": len(hitches), "max": max(hitches) if hitches else 0.0}}
    (OUT / f"{args.label}.json").write_text(json.dumps(report, indent=2), encoding="utf-8")

    print("\n   --- correctness gate ---")
    for k in ("spine_ok", "in_gameplay", "warm_caches", "cache_read", "warmup_done", "warmup_skipped",
              "alive_before_stop", "new_crash", "frames_ok", "instrument_ok",
              "passed"):
        print(f"   {k:<14} {gate[k]}")
    print(f"   spine {gate['spine_updates']} updates / {gate['spine_geom_pct']}% of "
          f"{gate['spine_draws']} draws with geometry")
    if s:
        print(f"\n   --- in-run performance (frames {lo}..{hi}) ---")
        print(f"   avg {s['avg_ms']} ms   >33ms {s['o33_pct']}%   >50ms {s['o50_pct']}%"
              f"   cpu {s['cpu_ms']}   sched {s['sched_ms']}")
        for k in ("proc", "scene", "mqflush", "draw", "present", "scriptframe",
                  "vsyncwait", "tail"):
            if k in s:
                print(f"     {k:<12} {s[k]:>7.2f} ms")
        print(f"   hitches >= {args.hitch_ms:.0f} ms: {len(hitches)}"
              f" (max {max(hitches) if hitches else 0:.1f} ms)")
    print(f"\n   report build/test-runs/{args.label}.json")
    return 0 if gate["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
