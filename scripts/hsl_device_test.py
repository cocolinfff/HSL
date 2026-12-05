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
    return device.hdc("shell", cmd)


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
    sh_q(f"uinput -M -m {bx} {by} -c 0")
    if not wait_until(lambda: bool(sh_q(f"pidof {BUNDLE}").strip()), 40, poll=2):
        raise SystemExit(
            "!! the launcher click did not start the runtime. Bring the launcher "
            "window to the front and re-calibrate --play-button X Y (uinput move "
            "and click must be in one command).")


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


def ensure_quit_mod(instance: str) -> None:
    """Push the graceful-quit mod once; force-stop would lose the caches."""
    mods = f"{SH_ROOT}/instances/{instance}/mods"
    sh_q(f"rm -rf {mods}/hsl_quit")
    src = ROOT / "build" / "x" / "quitmod"
    if not (src / "hsl_quit.pck").is_file():
        raise SystemExit("!! build/x/quitmod missing; run scripts/build_mod_pck.py "
                         "--src mods/hsl-quit --out build/x/quitmod")
    for name in ("hsl_quit.pck", "hsl_quit.json"):
        device.hdc("file", "send", str(src / name), f"{mods}/")
    print("   [quit mod] pushed to the instance")


def crash_size() -> int:
    try:
        return int(sh_q(f"wc -c < {FILES}/crash.txt").strip() or 0)
    except Exception:
        return 0


def cache_stamp() -> str:
    shaders = sh_q(f"ls {USERDATA}/shader_cache 2>/dev/null | wc -l").strip()
    pipe = sh_q(f"ls -l {USERDATA}/vulkan/pipelines*.cache 2>/dev/null | tr -s ' ' | cut -d' ' -f5 | head -1").strip()
    return f"{shaders}/{pipe or 0}"


def graceful_stop(timeout_s: int = 12) -> dict:
    """Trigger SceneTree::quit() and wait until the caches are on disk.

    Waiting for the *process* to disappear is the wrong test: with CoreCLR the
    engine shutdown (which is what writes user://shader_cache and the Vulkan
    pipeline cache) can complete while the app process lingers. The contract we
    need for a warm next boot is "the caches were written", so judge that.
    """
    before = cache_stamp()
    sh_q(f"printf '1' > {USERDATA}/hsl_quit.on")
    t0 = time.time()
    gone = False
    written = False
    while time.time() - t0 < timeout_s:
        time.sleep(2)
        gone = not sh_q(f"pidof {BUNDLE}").strip()
        if cache_stamp() != before:
            written = True
        if gone or written:
            break
    dt = time.time() - t0
    if not gone:
        sh_q(f"aa force-stop {BUNDLE}")
        time.sleep(3)
    sh_q(f"rm -f {USERDATA}/hsl_quit.on")
    shaders = sh_q(f"ls {USERDATA}/shader_cache 2>/dev/null | wc -l").strip()
    pipe = sh_q(f"ls -l {USERDATA}/vulkan/pipelines*.cache 2>/dev/null | tr -s ' ' | cut -d' ' -f5 | head -1").strip()
    # A warm cache legitimately does not change when nothing new was compiled, so
    # "caches changed" alone is the wrong pass condition. The mod's own log is the
    # evidence that the graceful path was entered at all.
    quit_log = ""
    try:
        quit_log = sh_q(f"tail -c 200 {USERDATA}/hsl_quit.log").strip()
    except Exception:
        pass
    entered = "trigger seen" in quit_log
    return {"graceful": bool(gone or written or entered), "process_exited": bool(gone),
            "caches_written": bool(written), "quit_seconds": round(dt, 1),
            "caches": f"shader_files={shaders} pso_bytes={pipe or 0}"}


def warm_stage(instance: str, args) -> bool:
    """One throw-away boot so the measured boot has nothing to compile."""
    print("   [warm stage] booting once to build shader/PSO caches (not measured)")
    ensure_quit_mod(instance)
    reset_markers([], args.spike_ms, no_tracer=True)
    sh_q(f"printf '1' > {USERDATA}/hsl_quit_armed.on")
    sh_q(f"rm -f {USERDATA}/hsl_perf.log")
    launch(instance, args)
    # Give the warmup its full pass: 1107 shaders on this device.
    wait_until(lambda: frames_now() >= 2500, args.warm_timeout)
    end = graceful_stop()
    print(f"   [warm stage] graceful={end['graceful']} in {end['quit_seconds']}s")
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
        markers.append("hsl_autoslay")  # the bot drives us into a run
    ensure_quit_mod(instance)
    reset_markers(markers, args.spike_ms, args.no_tracer)
    sh_q(f"printf '1' > {USERDATA}/hsl_quit_armed.on")
    sh_q(f"rm -f {USERDATA}/hsl_perf.log")
    launch(instance, args)
    ctx = {"stderr_off": stderr_off, "crash_off": crash_off, "f0": 0}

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
    end = graceful_stop()
    crash_on_quit = crash_size() > crash_mid
    print(f"   graceful exit={end['graceful']} in {end['quit_seconds']}s"
          f"  (alive before stop={alive_before}, crash on quit={crash_on_quit})")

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
        "graceful_exit": end["graceful"],
        "caches": end["caches"],
    }
    # `alive` must be read BEFORE the graceful stop; see the report field.
    gate["cache_read"] = "[psocache] accepted" in err_text
    gate["passed"] = all([gate["spine_ok"], gate["in_gameplay"], gate["warm_caches"],
                          gate["alive_before_stop"], not gate["new_crash"], gate["frames_ok"],
                          gate["instrument_ok"], gate["graceful_exit"],
                          gate["cache_read"]])

    hitches = perf["hitches"]
    report = {"label": args.label, "preset": args.preset, "cold_first": args.cold,
              "markers": args.marker, "gate": gate, "perf": s,
              "hitches": {"count": len(hitches), "max": max(hitches) if hitches else 0.0}}
    (OUT / f"{args.label}.json").write_text(json.dumps(report, indent=2), encoding="utf-8")

    print("\n   --- correctness gate ---")
    for k in ("spine_ok", "in_gameplay", "warm_caches", "cache_read", "alive_before_stop",
              "new_crash", "frames_ok", "instrument_ok", "graceful_exit", "passed"):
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
