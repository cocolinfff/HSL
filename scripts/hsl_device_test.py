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
  warmup_skipped the measured boot took the warm path. Evidence, strongest
                first: `userdata/hsl_warmup.log` (`warm skip ...` / `cold start
                ...`, written by hsl_warmup.gd itself; `gate.warmup_evidence =
                "note"`), then `stdout.log`, then an unchanged
                `userdata/vulkan/hsl_warmup.stamp` ("stamp"). GDScript `print()`
                reaches NEITHER log file on this device, which is why warm runs
                used to be reported as `warmup_done=false`.
  alive         the process was still running when the budget was met.
  no_crash      no crash report newer than the run started.
  frames_ok     the measured window reached its budget.
  instrument_ok the engine tracer produced at least one WINDOW.

Measurement contract, `schema: 2`
--------------------------------
`build/test-runs/<label>.json` carries, besides the gate and the window means:

  "schema": 2        this layout
  "engine"           what the numbers describe: engine commit + dirty flag, build
                     tree drift (`scripts/engine_sync.py`), `libgodot.so` md5
                     (device if hdc can read it, else the newest
                     `build/release/*/manifest.json`) and the installed runtime
                     versionCode (`bm dump`). Every probe degrades to null; a
                     missing device or manifest never aborts a finished run.
  "perf.dist"        the tracer's `DIST` line (dt/per/cpu percentiles per 600-frame
                     window, frame-weighted aggregate): `avg` hides the tail.
  "overrides"        the exact `override.cfg` keys this run injected, because a
                     number without its settings is not reproducible.
  "dotnet_env"      the exact `DOTNET_*`/`COMPlus_*` values this run injected via
                     `userdata/hsl_dotnet.env` (same reason: an A/B number is only
                     meaningful with the runtime knobs that produced it).

Usage
-----
    py -3 scripts/hsl_device_test.py --label base
    py -3 scripts/hsl_device_test.py --label cold-first-boot --preset basic --cold
    py -3 scripts/hsl_device_test.py --label cand --marker hsl_x=1
    py -3 scripts/hsl_device_test.py --label coalesce --override hsl/redraw_coalesce_mode=1
    py -3 scripts/hsl_device_test.py --label gc-bg --dotnet-env DOTNET_gcConcurrent=1

Exit code is 0 only when the correctness gate passes.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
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
# hdc sees the shared Download tree through the media path, the app through
# /storage/Users/... -- never mix them up (docs/ohos-quirks.md).
PACK_GLOB = f"{SH_ROOT}/games/*"

# In-run asset breadcrumbs written by the engine tracer's +LOAD lines.
IN_RUN = re.compile(r"res:///animations/(monsters|characters|vfx|backgrounds)/")

# `WINDOW f=1..600 n=600 avg=14.88ms per=27.37ms max=2688.9ms o16=64 o33=30 o50=25
#         spikes=37 prt=40/252.9ms ... proc=8562.5ms phys=108.3ms cpu=7644.4ms
#         sched=0.0ms sexec=0.0ms spc=0  sync=0.6ms  draw=1293.7ms ...`
# `per` (begin-to-begin period) sits between avg and max in the coalescing/VSYNC
# tracer and is optional: an older tracer jumps straight from avg to max, and a
# regex that hard-codes one of the two silently parses zero windows.
WIN = re.compile(
    r"^WINDOW f=(\d+)\.\.(\d+) n=(\d+) avg=([0-9.]+)ms "
    r"(?:per=([0-9.]+)ms )?max=([0-9.]+)ms "
    r"o16=(\d+) o33=(\d+) o50=(\d+) spikes=(\d+).*?"
    r"proc=([0-9.]+)ms .*?cpu=([0-9.]+)ms .*?sched=([0-9.]+)ms")
# `DIST n=600 dt_avg=16.97ms dt50=5.3 dt90=15.9 dt95=27.7 dt99=134.1 dtmax=3913.6
#          per_avg=... per50=... per99=... permax=...
#          cpu_avg=... cpu50=... cpu99=... cpumax=...`
# printed right after the matching WINDOW line. Pairs are parsed generically so a
# tracer that grows new percentiles needs no change here; `PTOP` (planned window
# top-N line) takes the same shape.
DIST = re.compile(r"^DIST n=(\d+)\s+(.+)$")
# `CPUS f=600 n=600 c2=1 c3=1 c4=303 c5=3 c7=156 c8=52 c10=12 c12=62 c13=10`
# Per-window CPU samples (which core ran the main thread): the scheduling half of
# a hitches question -- a frame stuck on a little core is not the same bug as a
# frame that never got scheduled at all.
CPUS = re.compile(r"^CPUS f=(\d+) n=(\d+)((?:\s+c\d+=\d+)+)")
CPUS_PAIR = re.compile(r"c(\d+)=(\d+)")
# Clusters on this SoC: 0-3 little (A510), 4-11 mid, 12-13 prime.
CLUSTERS = ((0, 3), (4, 11), (12, 13))
# `PTOP 2540.2ms 2540.18ms/f pt_grp_nodes` -- one line per entry, up to top-N
# after each window, so the block belongs to the WINDOW (via its DIST) above it.
PTOP = re.compile(r"^PTOP ([0-9.]+)ms ([0-9.]+)ms/f (\w+)$")
# `MQTOP 257.8ms n=31212 SpineMesh2D::` -- the material-queue top entries for the
# window above. A static main menu repeats one signature every window, real
# gameplay does not, which is what makes it a cheap "is this a game?" probe.
MQTOP = re.compile(r"^MQTOP ([0-9.]+)ms n=(\d+) (\S+)$")
# `ld=1266/2292.6ms` inside the WINDOW header: in-run resource loads.
LD = re.compile(r"\bld=(\d+)/([0-9.]+)ms")
KV = re.compile(r"([A-Za-z_][\w.]*)=(-?[0-9]+(?:\.[0-9]+)?)")
SEC = re.compile(r"(\w+)=([0-9.]+)ms")
SPIKE = re.compile(r"^SPIKE f=(\d+) dt=([0-9.]+)")
FRAME = re.compile(r"f=(\d+)")
UPDATE = re.compile(r"\[SPINEDBG\] update .*v=(\d+)")
DRAW = re.compile(r"\[SPINEDBG\] draw .*v=(\d+)")
MD5 = re.compile(r"\b([0-9a-f]{32})\b")
# hsl_warmup.gd appends one line here per boot: "warm skip ..." / "cold start ..."
# / "complete ...". It is the only channel that survives: GDScript print() does
# not reach stdout.log or stderr.log on this build and hilog has nothing either.
NOTE = f"{USERDATA}/hsl_warmup.log"


def kv_metrics(rest: str) -> dict[str, float]:
    return {k: float(v) for k, v in KV.findall(rest)}


def dist_aggregate(windows: list[dict]) -> dict:
    """Frame-weighted percentiles across the measured windows.

    A percentile of percentiles is an estimate, not an exact number: it is what
    the windows say, weighted by their frame count. `*max` stays a max.
    """
    rows = [w for w in windows if w.get("dist")]
    if not rows:
        return {}
    keys = sorted({k for w in rows for k in w["dist"] if k != "n"})
    out: dict = {"windows": len(rows),
                 "frames": sum(int(w["dist"].get("n", w["n"])) for w in rows)}
    for k in keys:
        vals = [(w["dist"][k], w["dist"].get("n", w["n"])) for w in rows if k in w["dist"]]
        if not vals:
            continue
        if k.endswith("max"):
            out[k] = round(max(v for v, _ in vals), 1)
            continue
        frames = sum(c for _, c in vals)
        out[k] = round(sum(v * c for v, c in vals) / frames, 2) if frames else 0.0
    return out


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


def sh_once(cmd: str) -> str | None:
    """One un-retried `hdc shell` for *optional* probes.

    `sh_q` retries because a transient spawn failure must not lose a session, but
    identity/override probes are allowed to fail: retrying four times with sleeps
    would add ~9 s to a run just because `stat` or `bm` is missing.
    """
    try:
        return device.hdc("shell", cmd)
    except Exception:                              # noqa: BLE001
        return None


def file_size(remote: str) -> int:
    digits = re.sub(r"\D", "", sh_once(f"wc -c < {remote} 2>/dev/null") or "")
    return int(digits) if digits else 0


def log_ident(remote: str) -> str:
    """Inode of a log file, "" when unreadable.

    crash_guard.cpp renames the previous run's log to `<name>.prev` and creates a
    fresh file before the engine starts, so the inode changes exactly when "this
    boot's output" starts at byte 0. Without that, a captured byte offset belongs
    to a file that no longer exists and slicing the new file at it would silently
    throw away the beginning of the measured boot. (Inode only -- the size is not
    part of the identity, an append must not look like a rotation.)
    """
    return (sh_once(f"stat -c '%i' {remote} 2>/dev/null") or "").strip()


def grep_delta(remote: str, ident_before: str, off: int, pattern: str,
               limit: int = 60) -> str | None:
    """Matching lines this boot appended to `remote`.

    Device-side on purpose: stdout.log is the game's own stdout and grows into
    the tens of MB, so only the matches cross hdc. None means "this file could
    not be read at all", which callers must treat as "no evidence", not "clean".
    """
    now = log_ident(remote)
    if not now:
        return None
    if now != ident_before:
        off = 0                     # rotated: this boot's log starts at zero
    return sh_once(f"tail -c +{off + 1} {remote} 2>/dev/null | grep -a -e '{pattern}' "
                   f"| tail -{limit}")


def read_delta(remote: str, ident_before: str, off: int) -> str | None:
    """The bytes this boot appended to a SMALL text file.

    Same rotation rule as grep_delta, but no grep: hsl_warmup.log is capped at
    64 KB, so pulling the delta and filtering in Python is simpler and keeps the
    order of the lines (the last warm/cold line is the interesting one).
    """
    now = log_ident(remote)
    if not now:
        return None
    if now != ident_before:
        off = 0
    return sh_once(f"tail -c +{off + 1} {remote} 2>/dev/null")


def stamp_state() -> str:
    """`<bytes> <mtime>` of the warm-cache stamp, "" when there is none.

    hsl_warmup.gd writes it once, at the end of Part A; a warm boot does not
    touch it. That makes an unchanged stamp proof that the boot skipped Part A.
    """
    return (sh_once(f"stat -c '%s %Y' {USERDATA}/vulkan/hsl_warmup.stamp 2>/dev/null") or "").strip()


def pso_cache_state() -> str:
    """`<name>:<bytes>:<mtime>` per pipeline cache, "" when there is none.

    The engine saves the Vulkan pipeline cache at most once per 20 s and only
    when it grew (rendering_device.cpp `_update_pipeline_cache`). A change here
    is therefore the only honest signal that the newest PSOs reached the disk.
    """
    out = sh_once(f"stat -c '%n:%s:%Y' {USERDATA}/vulkan/pipelines*.cache 2>/dev/null") or ""
    parts = [p.strip() for p in out.replace("\r", "").splitlines() if ".cache" in p]
    return " | ".join(sorted(parts))


def md5_local(path: Path) -> str | None:
    """Chunked: libgodot.so is ~250 MB, no need to hold it in memory."""
    try:
        h = hashlib.md5()
        with path.open("rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        return h.hexdigest()
    except Exception:                              # noqa: BLE001
        return None


def _git(repo: Path, *args: str) -> str:
    try:
        p = subprocess.run(["git", "-C", str(repo), *args], capture_output=True,
                           text=True, encoding="utf-8", errors="replace")
        return (p.stdout or "").strip() if p.returncode == 0 else ""
    except Exception:                              # noqa: BLE001
        return ""


def newest_manifest() -> dict:
    """The newest `build/release/*/manifest.json`, i.e. what was packaged.

    The device cannot be asked which libgodot.so it runs (the HAP's libs live in
    an app-private path), so the release manifest is the record of the binary
    that went into the installed HAP. The report says which source it used.
    """
    best: tuple[float, dict] = (0.0, {})
    for p in (ROOT / "build" / "release").glob("*/manifest.json"):
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
            ts = p.stat().st_mtime
        except Exception:                          # noqa: BLE001
            continue
        if ts > best[0]:
            data["_path"] = str(p.relative_to(ROOT))
            best = (ts, data)
    return best[1]


SYNC_CACHE = OUT / ".engine_sync.json"


def engine_in_sync(repo: Path, ttl: int) -> tuple[bool | None, str]:
    """Does the compiled engine tree still match the engine repository?

    `engine_sync.py` walks both trees (~30 s here) and its answer only changes
    when one of them does, so the result is cached for `ttl` seconds keyed by
    HEAD + working-tree state. `--engine-sync-ttl 0` forces a fresh check.
    """
    key = f"{_git(repo, 'rev-parse', 'HEAD')}|{_git(repo, 'status', '--porcelain')}"
    now = time.time()
    if ttl > 0 and SYNC_CACHE.is_file():
        try:
            cached = json.loads(SYNC_CACHE.read_text(encoding="utf-8"))
            if cached.get("key") == key and now - float(cached.get("ts", 0)) < ttl:
                return cached.get("in_sync"), str(cached.get("detail", "")) + " (cached)"
        except Exception:                          # noqa: BLE001
            pass
    script = ROOT / "scripts" / "engine_sync.py"
    if not script.is_file():
        return None, "scripts/engine_sync.py missing"
    try:
        p = subprocess.run([sys.executable, str(script), "--quiet"], capture_output=True,
                           text=True, encoding="utf-8", errors="replace", timeout=240)
    except Exception as exc:                       # noqa: BLE001
        return None, f"engine_sync failed: {exc}"
    lines = [x for x in (p.stdout or "").strip().splitlines() if x.strip()]
    detail = lines[-1] if lines else ""
    in_sync = True if p.returncode == 0 else (False if p.returncode == 1 else None)
    # `--quiet` reports tree drift only (missing/differing/untracked). A dirty
    # engine *repository* also makes it exit 1 with all three counts at zero,
    # which reads like a bug unless it is spelled out.
    if in_sync is False and "0 missing, 0 differing, 0 untracked" in detail:
        detail += " -- the engine repo working tree is dirty"
    try:
        SYNC_CACHE.parent.mkdir(parents=True, exist_ok=True)
        SYNC_CACHE.write_text(json.dumps({"key": key, "ts": now, "in_sync": in_sync,
                                          "detail": detail}), encoding="utf-8")
    except Exception:                              # noqa: BLE001
        pass
    return in_sync, detail


def device_lib_md5() -> tuple[str | None, str | None]:
    """`libgodot.so` as installed, when hdc happens to be able to read it.

    Often it cannot (app-private path), which is why the release manifest is the
    fallback. A mismatch between the two is still reported: that is the case
    where a stale HAP is installed.
    """
    for path in (f"/data/app/el1/bundle/public/{BUNDLE}/libs/arm64/libgodot.so",
                 f"/data/app/el1/bundle/public/{BUNDLE}/libs/libgodot.so"):
        m = MD5.search(sh_once(f"md5sum {path} 2>/dev/null") or "")
        if m:
            return m.group(1), path
    return None, None


def runtime_version() -> tuple[int | None, str | None]:
    """`(versionCode, versionName)` of the installed runtime, from `bm dump`.

    The dump carries a `versionCode: 0` for every module block and the real one
    for the application block, so the largest non-zero value is the bundle's --
    grepping for the first match (which is what this used to do) reliably found
    a zero.
    """
    out = sh_once(f"bm dump -n {BUNDLE} 2>/dev/null") or ""
    codes = [int(c) for c in re.findall(r'"versionCode"\s*:\s*(\d+)', out) if int(c) > 0]
    names = [n for n in re.findall(r'"versionName"\s*:\s*"([^"]*)"', out) if n]
    return (max(codes) if codes else None), (names[-1] if names else None)


def engine_identity(ttl: int) -> dict:
    """Provenance for the numbers. Every field is best-effort and nullable.

    A run that already happened must not be thrown away because `git`, `bm` or a
    manifest was unavailable -- it is only marked with what could be established.
    """
    ident: dict = {}
    try:
        sys.path.insert(0, str(ROOT / "scripts"))
        import engine_sync as sync                  # noqa: PLC0415
        repo = Path(sync.DEFAULT_REPO)
    except Exception:                              # noqa: BLE001
        repo = Path(os.environ.get("HSL_ENGINE_REPO", str(ROOT / "engine" / "godot")))
    if (repo / ".git").exists():
        ident["repo"] = str(repo)
        ident["commit"] = _git(repo, "rev-parse", "--short", "HEAD") or None
        ident["commit_full"] = _git(repo, "rev-parse", "HEAD") or None
        ident["branch"] = _git(repo, "rev-parse", "--abbrev-ref", "HEAD") or None
        ident["dirty"] = bool(_git(repo, "status", "--porcelain"))
        ident["src_in_sync"], ident["src_sync_detail"] = engine_in_sync(repo, ttl)
    else:
        ident["repo"] = str(repo)
        ident["src_in_sync"] = None
        ident["src_sync_detail"] = "engine repository not found"

    manifest = newest_manifest()
    if manifest:
        eng = manifest.get("engine") or {}
        ident["release_manifest"] = manifest.get("_path")
        ident["lib_md5_release"] = eng.get("engine_md5")
        rel_head = ((manifest.get("repos") or {}).get("engine") or {}).get("head")
        if not ident.get("commit_full"):
            ident["commit_full"] = rel_head
            ident["commit"] = rel_head[:7] if rel_head else None
        for hap in manifest.get("haps") or []:
            if hap.get("bundleName") == BUNDLE and hap.get("engine_in_hap"):
                ident["runtime_version_code_release"] = hap.get("versionCode")
                ident["runtime_version_name_release"] = hap.get("versionName")
                break

    ident["lib_md5_device"], ident["lib_md5_device_path"] = device_lib_md5()
    payload = ROOT / "build" / "hap-payload" / "libgodot.so"
    ident["lib_md5_payload"] = md5_local(payload) if payload.is_file() else None
    for key, source in (("lib_md5_device", "device"),
                        ("lib_md5_release", "release-manifest"),
                        ("lib_md5_payload", "build-payload")):
        if ident.get(key):
            ident["lib_md5"] = ident[key]
            ident["lib_md5_source"] = source
            break
    else:
        ident["lib_md5"] = None
        ident["lib_md5_source"] = None
    if ident.get("lib_md5_device") and ident.get("lib_md5_release"):
        ident["lib_md5_match"] = ident["lib_md5_device"] == ident["lib_md5_release"]

    ident["runtime_bundle"] = BUNDLE
    code, name = runtime_version()
    if code is not None:
        ident["runtime_version_code"] = code
        ident["runtime_version_name"] = name
        ident["runtime_version_source"] = "bm dump"
    else:
        ident["runtime_version_code"] = ident.get("runtime_version_code_release")
        ident["runtime_version_name"] = ident.get("runtime_version_name_release")
        ident["runtime_version_source"] = "release-manifest"
    rel_code = ident.get("runtime_version_code_release")
    if code is not None and rel_code is not None:
        # False here means the HAP on the device is NOT the one the newest release
        # manifest describes -- the numbers then belong to an older binary.
        ident["runtime_version_matches_release"] = code == rel_code
    return ident


# --------------------------------------------------------------- override.cfg
#
# `override.cfg` next to the .pck is the only settings channel that reaches the
# engine without a rebuild (the launcher patches it too, Store.ets
# ensurePckOverrideCfg), so `[section] key=value` there wins over project.godot.
# That covers the engine's `hsl/*` settings and anything else a ProjectSettings
# global would read. It does NOT cover CoreCLR env vars (DOTNET_*): those are
# read by hostpolicy at process start from the native host's environment
# (crash_guard.cpp / napi_init.cpp), and no launcher parameter carries them --
# `--dotnet-env` / `hsl_dotnet.env` below is that channel.
# `;` is the ONLY comment character ProjectSettings accepts. VariantParser's
# parse_tag_assign_eof() skips `;` to end-of-line but treats `#` as the start of an
# assignment name: the line, and everything after it in the file, is then silently
# swallowed (no error, ERR_FILE_EOF at the `=` that never comes). This harness
# used `#` markers once and every arm of a six-run A/B silently ran with the
# previous settings -- so: semicolons here, and no `#` anywhere in a staged file.
OVERRIDE_MARK = "; >>> hsl_device_test overrides >>>"
OVERRIDE_END = "; <<< hsl_device_test overrides <<<"


def override_cfgs() -> list[str]:
    out = sh_once(f"ls {PACK_GLOB}/override.cfg 2>/dev/null") or ""
    return [p for p in out.replace("\r", "").split() if p.endswith("override.cfg")]


def cfg_value(value: str) -> str:
    """Godot's ConfigFile syntax: bare numbers and bools, quoted everything else."""
    if re.fullmatch(r"-?[0-9]+(\.[0-9]+)?|true|false", value):
        return value
    return '"' + value.replace('"', "") + '"'


def apply_overrides(pairs: list[str], label: str) -> dict:
    """PATCH `<pck dir>/override.cfg` with one marked block, restoring later.

    One variable per run, so the block is written fresh (never merged into the
    previous run's keys) and the original bytes are put back in `finally`.
    """
    paths = override_cfgs()
    if not paths:
        raise SystemExit("!! --override needs a game.pck directory that already has "
                         f"an override.cfg (looked at {PACK_GLOB}/override.cfg). "
                         "Start the game once through the launcher so it creates one.")
    sections: dict[str, list[str]] = {}
    applied: dict[str, str] = {}
    for pair in pairs:
        key, sep, value = pair.partition("=")
        key, value = key.strip(), value.strip()
        if not sep or not key or not value:
            raise SystemExit(f"!! --override {pair!r}: expected KEY=VALUE (e.g. hsl/foo=1)")
        section, _, leaf = key.partition("/")
        if not leaf:
            raise SystemExit(f"!! --override {key}: use the full Godot path, e.g. hsl/{key}=1"
                             " (override.cfg needs a [section] and a key)")
        sections.setdefault(section, []).append(f"{leaf}={cfg_value(value)}")
        applied[key] = value
    block = [OVERRIDE_MARK]
    for section, lines in sections.items():
        block.append(f"[{section}]")
        block.extend(lines)
    block.append(OVERRIDE_END)
    for line in block:
        if "#" in line:
            raise SystemExit(f"!! override.cfg line {line!r} contains '#', which "
                             "silently truncates the parse; use ';' for comments")
    restore: list[list[str]] = []
    staged_md5: dict[str, str] = {}
    for i, remote in enumerate(paths):
        bak = OUT / f"{label}.override.{i}.bak"
        if not recv(remote, bak):
            print(f"   (cannot read {remote}; override skipped)")
            continue
        # A plain overwrite keeps owner/mode, but do not rely on it: the pack dir
        # belongs to the launcher, and an override.cfg it cannot rewrite would
        # break every later launch.
        mode = (sh_once(f"stat -c '%a' {remote}") or "").strip() or "644"
        original = bak.read_text(encoding="utf-8", errors="replace")
        staged = OUT / f"{label}.override.{i}.cfg"
        staged.write_text(original.rstrip("\n") + "\n\n" + "\n".join(block) + "\n",
                          encoding="utf-8", newline="\n")
        if "#" in staged.read_text(encoding="utf-8"):
            raise SystemExit(f"!! {staged.name} would ship a '#' comment; the engine "
                             "only understands ';', and a '#' silently drops every key below it")
        want_md5 = hashlib.md5(staged.read_bytes()).hexdigest()
        try:
            device.hdc("file", "send", str(staged), remote)
        except Exception as exc:                   # noqa: BLE001
            print(f"   !! override.cfg send failed for {remote}: {exc}")
            continue
        sh_once(f"chmod {mode} {remote}")
        restore.append([remote, str(bak), mode])
        staged_md5[remote] = want_md5
        print(f"   override.cfg patched: {remote} (md5 {want_md5[:8]})")
    return {"applied": applied, "files": [r for r, _, _ in restore],
            "restore": restore, "md5": staged_md5}


def override_intact(state: dict) -> dict:
    """Is the file the engine is about to read still byte-identical to ours?

    The launcher rewrites that file (ensurePckOverrideCfg) and a rewrite that
    drops the block makes every arm of an A/B run the same binary settings -- the
    first hitch-hunt matrix did exactly that and looked perfectly healthy: six
    runs, six gates passed, one real bug. Checked while the game boots, not
    afterwards, and by hash so a re-encoded line ending is not missed either.
    """
    files = state.get("files") or []
    want = state.get("md5") or {}
    out: dict = {"files": len(files), "intact": bool(files), "per_file": {}}
    for remote in files:
        try:
            got = (sh_once(f"md5sum {remote} 2>/dev/null") or "").split()
        except Exception:                          # noqa: BLE001
            got = []
        real = got[0] if got else ""
        same = bool(real) and real == want.get(remote)
        out["per_file"][remote] = {"want": want.get(remote), "got": real, "same": same}
        if not same:
            out["intact"] = False
    return out


def override_evidence(applied: dict, intact: dict, err_text: str) -> dict:
    """What the run can prove about `override.cfg` having taken effect.

    Two kinds of proof, strongest first:
      observed  the engine logs a line naming the value (`hsl/vsync_expected_fps`
                -> `[hsl] VSYNC set_expected_fps=N`, `hsl/game_perf_kit` ->
                `[hsl] GAMEPERF ...`). A key with a readable echo MUST echo.
      intact    the file still carried the block when the engine booted. The
                remaining keys (`hsl/redraw_coalesce_mode`, ...) have no log line,
                so this is the only available proof for them.
    """
    observed: dict = {}
    for key, needle in (("hsl/vsync_expected_fps",
                         f"[hsl] VSYNC set_expected_fps={applied.get('hsl/vsync_expected_fps')}"),
                        ("hsl/game_perf_kit", "[hsl] GAMEPERF ")):
        if key in applied:
            observed[key] = needle in err_text
    return {"applied": applied, "cfg_intact": intact.get("intact"),
            "cfg_grep": intact.get("per_file"), "observed": observed}


def restore_overrides(state: dict) -> None:
    for remote, bak, mode in state.get("restore") or []:
        try:
            device.hdc("file", "send", bak, remote)
            sh_once(f"chmod {mode} {remote}")
            print(f"   override.cfg restored: {remote}")
        except Exception as exc:                   # noqa: BLE001
            print(f"   !! override.cfg restore failed for {remote}: {exc}"
                  f" (original kept at {bak})")


# ------------------------------------------------------------ hsl_dotnet.env
#
# CoreCLR's own env vars (DOTNET_*/COMPlus_*) are read by hostpolicy straight
# from the native host's environment at process start, so override.cfg cannot
# reach them and no launcher parameter carries them. The runtime host reads one
# optional file instead: `<userdata>/hsl_dotnet.env`, one KEY=VALUE per line,
# applied in napi_init.cpp right before CoreCLR initialises -- after its own
# defaults and after crash_guard.cpp's GC caps, so a test can flip
# (DOTNET_gcConcurrent=1) or drop (DOTNET_TieredCompilation=0) any of them
# without rebuilding the HAP. That is what makes a runtime A/B a single variable.
#
# It lives NEXT TO the hsl_*.on markers: the launcher's saveDir, i.e. the same
# `--ps saveDir` directory every other switch in this script writes to.
DOTNET_ENV = f"{USERDATA}/hsl_dotnet.env"
DOTNET_PREFIXES = ("DOTNET_", "COMPlus_")


def apply_dotnet_env(pairs: list[str], label: str) -> dict:
    """Write `userdata/hsl_dotnet.env` for this run, restored in `finally`.

    Repeatable, but the point is one variable per run. Only DOTNET_*/COMPlus_*
    are accepted, matching the filter in napi_init.cpp: the file must not be
    able to rewrite PATH (or an engine knob) behind the harness' back.
    """
    applied: dict[str, str] = {}
    lines: list[str] = []
    for pair in pairs:
        key, sep, value = pair.partition("=")
        key, value = key.strip(), value.strip()
        if not sep or not key:
            raise SystemExit(f"!! --dotnet-env {pair!r}: expected KEY=VALUE "
                             "(e.g. DOTNET_gcConcurrent=1)")
        if not key.startswith(DOTNET_PREFIXES):
            raise SystemExit(f"!! --dotnet-env {key}: only DOTNET_*/COMPlus_* are "
                             "applied (napi_init.cpp rejects the rest), e.g. "
                             "--dotnet-env DOTNET_TieredPGO=0")
        if key in applied and applied[key] != value:
            raise SystemExit(f"!! --dotnet-env {key}: given twice with different values")
        applied[key] = value
        lines.append(f"{key}={value}")
    bak = OUT / f"{label}.dotnet-env.bak"
    # Whatever is there belongs to an earlier run (or was put there by hand):
    # the file is always rewritten, never merged, and the original is put back.
    existed = recv(DOTNET_ENV, bak)
    staged = OUT / f"{label}.dotnet-env"
    staged.write_text("# hsl_device_test --dotnet-env; removed when the run ends\n"
                      + "\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    try:
        device.hdc("file", "send", str(staged), DOTNET_ENV)
    except Exception as exc:                       # noqa: BLE001
        raise SystemExit(f"!! cannot write {DOTNET_ENV}: {exc}")
    # hdc writes as the shell user, the app only has to READ it.
    sh_once(f"chmod 644 {DOTNET_ENV}")
    print(f"   hsl_dotnet.env written: {DOTNET_ENV}  ({', '.join(lines)})")
    return {"applied": applied, "existed": existed, "backup": str(bak)}


def restore_dotnet_env(state: dict) -> None:
    """Delete the file this run wrote, or put back the one it found."""
    try:
        if state.get("existed") and Path(state["backup"]).is_file():
            device.hdc("file", "send", state["backup"], DOTNET_ENV)
            sh_once(f"chmod 644 {DOTNET_ENV}")
            print(f"   hsl_dotnet.env restored: {DOTNET_ENV}")
        else:
            sh_once(f"rm -f {DOTNET_ENV}")
            print(f"   hsl_dotnet.env removed: {DOTNET_ENV}")
    except Exception as exc:                       # noqa: BLE001
        print(f"   !! hsl_dotnet.env NOT cleaned up ({exc}): a later run would"
              f" inherit these knobs, delete {DOTNET_ENV} by hand")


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


def warm_stage(instance: str, args) -> tuple[bool, dict]:
    """One throw-away boot so the measured boot has nothing to compile.

    The kill used to come 3 s after the stamp, i.e. possibly BEFORE the engine's
    periodic pipeline-cache save landed. A measured run could then be "warm" by
    the stamp while still creating PSOs inside the window (`[psocache] CREATE
    ...` at the end of planA-real.stderr.log is exactly that).

    hsl_warmup.gd's pre-flight pass now polls the cache file and quits as soon as
    the save advances it, so the process leaving IS the "cache is complete"
    signal. The launcher-click path has no such pass (the game keeps running), so
    there we wait for the next save ourselves, bounded by `--flush-timeout`.
    """
    print("   [warm stage] booting once to build shader/PSO caches (not measured)")
    reset_markers([], args.spike_ms, no_tracer=True)
    sh_q(f"rm -f {USERDATA}/hsl_perf.log")
    sh_q(f"rm -f {USERDATA}/hsl_warmup.stamp")
    pso_before = pso_cache_state()
    launch(instance, args)
    done = wait_warmup(args.warm_timeout)
    # A pre-flight pass quits by itself right after stamping (it stamps AFTER the
    # flush), so a short grace separates it from the inline path, where the game
    # keeps running and the process has to be stopped by us.
    exited = wait_until(lambda: not sh_q(f"pidof {BUNDLE}").strip(), 8, poll=1)
    if exited:
        flushed = pso_cache_state() != pso_before
    else:
        stamp_sig = pso_cache_state()
        flushed = wait_until(lambda: pso_cache_state() != stamp_sig,
                             args.flush_timeout, poll=2)
        stop()
    time.sleep(3)
    print(f"   [warm stage] warmup_done={done} pso_flushed={flushed} "
          f"exited_by_itself={exited} caches={cache_stamp()}")
    sh_q(f"rm -f {USERDATA}/hsl_perf.log")
    return caches_present(), {"warmup_done": done, "pso_flushed": flushed}


def run_stage(instance: str, args, warm: bool) -> dict:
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
    ctx = {"crash_off": crash_off, "f0": 0,
           "warmup": warm,
           # Warm-cache evidence has to describe the MEASURED boot only, so the
           # offsets and file states are captured right before the launch.
           "stdout_off": file_size(f"{FILES}/stdout.log"),
           "stdout_ident": log_ident(f"{FILES}/stdout.log"),
           "stderr_off": stderr_off,
           "stderr_ident": log_ident(f"{FILES}/stderr.log"),
           "note_off": file_size(NOTE),
           "note_ident": log_ident(NOTE),
           "stamp_before": stamp_state(),
           "pso_before": pso_cache_state()}
    sh_q(f"rm -f {USERDATA}/hsl_perf.log")
    launch(instance, args)
    # The game is booting now: this is the moment the file has to be correct.
    cfg = override_intact(getattr(args, "_override_state", None) or {})
    ctx["override_intact"] = cfg
    if (getattr(args, "_override_state", None) or {}).get("files") and not cfg["intact"]:
        print("   !! override.cfg changed under us during boot (launcher rewrite?)")

    # The measured run must take the launcher's warm path: if the caches or the
    # stamp are gone the launcher redoes Part A (1107 items) and the window would
    # contain engine pipeline compilation instead of gameplay. That is what
    # polluted the runs that showed scriptframe 585 ms and psocache CREATE bursts
    # inside the window.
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
    """Windows (with their DIST/PTOP line), spikes and hitches inside `lo..hi`.

    DIST carries no frame numbers, so it is attached to the WINDOW line printed
    immediately before it and kept or dropped with that window.
    """
    wins, spikes = [], []
    keep = False
    if not path.is_file():
        return {"windows": [], "spikes": [], "hitches": []}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        m = WIN.match(line)
        if m:
            frm, to = int(m.group(1)), int(m.group(2))
            keep = not (to < lo or frm > hi)
            # Everything after `spc=<n>` is a `name=1.23ms` section; the header
            # before it also looks like one (avg=/per=/max=), so it is cut off.
            sec_src = line.split("spc=", 1)[1] if "spc=" in line else line
            if keep:
                wins.append({
                    "from": frm, "to": to, "n": int(m.group(3)),
                    "avg": float(m.group(4)),
                    "per": float(m.group(5)) if m.group(5) else None,
                    "max": float(m.group(6)),
                    "o16": int(m.group(7)), "o33": int(m.group(8)),
                    "o50": int(m.group(9)),
                    "cpu": float(m.group(12)), "sched": float(m.group(13)),
                    "sec": {k: float(v) for k, v in SEC.findall(sec_src)},
                    "ld": (int(m2.group(1)), float(m2.group(2)))
                          if (m2 := LD.search(line)) else (0, 0.0),
                    "dist": None, "ptop": None, "cpus": None, "mqtop": None,
                })
            continue
        m = DIST.match(line)
        if m:
            if keep and wins:
                wins[-1]["dist"] = {"n": float(m.group(1)), **kv_metrics(m.group(2))}
            continue
        m = CPUS.match(line)
        if m:
            if keep and wins:
                wins[-1]["cpus"] = {int(c): int(v) for c, v in CPUS_PAIR.findall(m.group(3))}
            continue
        m = PTOP.match(line)
        if m:
            if keep and wins:
                w = wins[-1]
                if w["ptop"] is None:
                    w["ptop"] = {}
                # per-frame cost is what compares across windows; the window
                # total is kept too because it is the raw tracer number.
                w["ptop"][m.group(3)] = {"total": float(m.group(1)),
                                       "per_frame": float(m.group(2))}
            continue
        m = MQTOP.match(line)
        if m:
            if keep and wins:
                if wins[-1]["mqtop"] is None:
                    wins[-1]["mqtop"] = []
                wins[-1]["mqtop"].append(f"{m.group(3)}:{m.group(2)}")
            continue
        m = SPIKE.match(line)
        if m:
            f, dt = int(m.group(1)), float(m.group(2))
            if lo <= f <= hi:
                spikes.append((f, dt))
    return {"windows": wins, "spikes": spikes,
            "hitches": [d for f, d in spikes if d >= hitch_ms]}


def cluster_shares(wins: list[dict]) -> dict:
    """Share of main-thread CPU samples per core cluster, over the window set."""
    tot: dict[int, int] = {}
    for w in wins:
        for c, v in (w.get("cpus") or {}).items():
            tot[c] = tot.get(c, 0) + v
    n = sum(tot.values())
    if not n:
        return {}
    out = {f"c{lo}-{hi}": round(100.0 * sum(v for c, v in tot.items() if lo <= c <= hi) / n, 1)
           for lo, hi in CLUSTERS}
    out["samples"] = n
    out["cores"] = {f"c{c}": round(100.0 * v / n, 1) for c, v in sorted(tot.items())}
    return out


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
    dist = dist_aggregate(wins)
    if dist:
        out["dist"] = dist
        # Hoisted so a table does not need to know the dist layout.
        for k in ("dt50", "dt95", "dt99", "dtmax", "per_avg", "per99",
                  "cpu50", "cpu99"):
            if k in dist:
                out[k] = dist[k]
    ptop: dict = {}
    for w in wins:
        for k, v in (w.get("ptop") or {}).items():
            ptop.setdefault(k, []).append(v["per_frame"])
    if ptop:
        out["ptop"] = {k: {"mean": round(sum(v) / len(v), 2), "max": round(max(v), 2)}
                       for k, v in ptop.items()}
    cpus = cluster_shares(wins)
    if cpus:
        out["cpus"] = cpus
    out["ld_frames"] = sum(w["ld"][0] for w in wins)
    out["ld_ms"] = round(sum(w["ld"][1] for w in wins), 1)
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
    # Mean `scriptframe` above this is the cheap proof that the game is actually
    # being played (a main-menu repaint sits at 0.00-0.02 ms). See gameplay_ok.
    ap.add_argument("--min-scriptframe", type=float, default=0.5)
    ap.add_argument("--spike-ms", type=float, default=24.0)
    ap.add_argument("--no-tracer", action="store_true")
    ap.add_argument("--min-geom-pct", type=float, default=50.0)
    ap.add_argument("--seed", default="",
                    help="AutoSlayer seed; use the same value to make two runs comparable")
    ap.add_argument("--require-marker", default="",
                    help="only accept the run if this tracer marker (e.g. PROPSET, "
                         "i.e. a card/VFX material set) appears inside the window")
    ap.add_argument("--override", action="append", default=[], metavar="KEY=VAL",
                    help="patch <pck dir>/override.cfg for this run, repeatable "
                         "(e.g. --override hsl/redraw_coalesce_mode=1). The original "
                         "file is restored when the run ends")
    ap.add_argument("--keep-overrides", action="store_true",
                    help="leave the --override keys in override.cfg instead of restoring")
    ap.add_argument("--dotnet-env", action="append", default=[], metavar="KEY=VAL",
                    help="write <userdata>/hsl_dotnet.env for this run, repeatable: "
                         "DOTNET_*/COMPlus_* only (e.g. --dotnet-env DOTNET_gcConcurrent=1). "
                         "napi_init.cpp applies it right before CoreCLR starts, so a "
                         "runtime env A/B needs no runtime zip rebuild. The file is "
                         "removed (or restored) when the run ends")
    ap.add_argument("--flush-timeout", type=int, default=40,
                    help="seconds to wait for the pipeline-cache save that follows the "
                         "warm-up stamp (default 40)")
    ap.add_argument("--engine-sync-ttl", type=int, default=900,
                    help="reuse the engine_sync result for this many seconds, 0 = always "
                         "run it (it walks both trees, ~30 s)")
    ap.add_argument("--no-identity", action="store_true",
                    help="skip the engine/runtime identity block")
    args = ap.parse_args()

    OUT.mkdir(parents=True, exist_ok=True)
    args_t0 = time.time()
    device.ensure_device()
    instance = args.instance or discover_instance()
    print(f"== {args.label}  (preset={args.preset} instance={instance})")
    stop()
    time.sleep(2)

    # Settings next, with the runtime already stopped: `override.cfg` is read by
    # the launcher and by the engine at boot, and the original file is restored
    # in `finally` even if the run dies halfway.
    overrides = apply_overrides(args.override, args.label) if args.override else {}
    dotnet = apply_dotnet_env(args.dotnet_env, args.label) if args.dotnet_env else {}
    args._override_state = overrides
    args._overrides_applied = (overrides or {}).get("applied", {})
    try:
        return run(args, instance, overrides, warm_note={}, dotnet=dotnet)
    finally:
        if dotnet:
            restore_dotnet_env(dotnet)
        if overrides and not args.keep_overrides:
            restore_overrides(overrides)
        elif overrides:
            print(f"   override.cfg kept (--keep-overrides): "
                  f"{', '.join(overrides.get('applied', {}))}")


def run(args, instance: str, overrides: dict, warm_note: dict,
        dotnet: dict | None = None) -> int:
    """The measured cycle. Split out so `main` can restore override.cfg and
    hsl_dotnet.env around it."""
    if args.cold:
        sh_q(f"rm -rf {USERDATA}/shader_cache {USERDATA}/vulkan")
    warm = caches_present()
    if args.preset == "play" and not warm:
        warm, warm_note = warm_stage(instance, args)
        print(f"   [warm stage] caches present={warm}")

    ctx = run_stage(instance, args, warm)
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
    # Only cut the previous run's bytes when the file was NOT rotated (see
    # log_ident): otherwise the pulled file already starts at this boot.
    if ctx["stderr_off"] and log_ident(f"{FILES}/stderr.log") == ctx["stderr_ident"]:
        err_text = err_text[ctx["stderr_off"]:]
    # Proof that hsl_dotnet.env was consumed by THIS boot's host: it logs one
    # line per accepted key. A launcher HAP older than the feature ignores the
    # file silently, which would quietly turn an A/B into two identical runs.
    env_seen = dict(re.findall(r"\[hsl\] DOTNET env override: (\S+?)=(\S+)", err_text))
    if dotnet:
        missing = [k for k in (dotnet.get("applied") or {}) if k not in env_seen]
        if missing:
            print(f"   !! hsl_dotnet.env NOT applied by the host: {', '.join(missing)}"
                  "  (the installed launcher HAP predates hsl_dotnet.env?)")
        else:
            print(f"   hsl_dotnet.env applied by the host: {', '.join(env_seen)}")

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
        "caches": cache_stamp(),
    }
    # `alive` must be read BEFORE the graceful stop; see the report field.
    gate["cache_read"] = "[psocache] accepted" in err_text

    # --- warm-cache evidence -------------------------------------------------
    # Three sources, strongest first. `[HslWarmup]` lines are GDScript output and
    # print() reaches neither log file on this build, which is why `warmup_done`
    # was false on runs whose caches were demonstrably warm (planA-real, base).
    note = read_delta(NOTE, ctx["note_ident"], ctx["note_off"]) or ""
    warm_grep = grep_delta(f"{FILES}/stdout.log", ctx["stdout_ident"],
                           ctx["stdout_off"], "HslWarmup") or ""
    skipped, done, evidence, why = False, False, "none", ""
    if "cold start" in note:
        # A cold pass is a different measurement: Part A compiling inside the
        # window is what the contract forbids. Checked FIRST so a stale "warm"
        # line can never outvote it.
        skipped, evidence = False, "note"
        done = "complete" in note
    elif "warm skip" in note:
        skipped, done, evidence = True, True, "note"
    elif "[HslWarmup] cold start:" in warm_grep:
        skipped, evidence = False, "stdout"
        done = "[HslWarmup] complete:" in warm_grep
    elif "cache warm, skipping shader compilation" in warm_grep:
        skipped, done, evidence = True, True, "stdout"
    elif warm_grep.strip():
        evidence = "stdout"
    elif ctx["stamp_before"] and stamp_state() == ctx["stamp_before"]:
        # Last resort: hsl_warmup.gd writes the stamp once, at the end of Part A,
        # and a warm boot never touches it (it also rewrites it when it decides
        # to recompile). An unchanged stamp therefore cannot mean "cold".
        skipped, done, evidence = True, True, "stamp"
    for line in note.splitlines():
        if any(k in line for k in ("warm skip", "cold start", "warmup-only", "complete")):
            why = line.strip()
    gate["warmup_skipped"] = skipped
    gate["warmup_done"] = done
    gate["warmup_evidence"] = evidence
    gate["warmup_note"] = why or None
    gate["pso_cache_advanced"] = bool(ctx["pso_before"]) and pso_cache_state() != ctx["pso_before"]
    gate["warm_stage"] = warm_note

    # --- override.cfg evidence -------------------------------------------------
    applied = getattr(args, "_overrides_applied", {}) or {}
    ovr = override_evidence(applied, ctx.get("override_intact") or {}, err_text)
    gate["override"] = ovr
    gate["override_ok"] = bool(not applied or
                               (ovr["cfg_intact"] and all(ovr["observed"].values())))

    # --- real-gameplay evidence ------------------------------------------------
    # A run that never got past the main menu still produces a full set of
    # WINDOW/DIST lines: it just repaints a static menu at 120 Hz (scriptframe
    # ~0.0 ms, mqflush ~0.5 ms, MQTOP identical every window). That is not a
    # benchmark, so it is gated here instead of being noticed in review.
    autoslay_lines = [ln for ln in err_text.splitlines() if "[HslAutoSlay]" in ln]
    autoslay_started = any("starting AutoSlayer" in ln for ln in autoslay_lines)
    sf = s.get("scriptframe") if s else None
    sigs = {tuple(w.get("mqtop") or ()) for w in perf["windows"] if w.get("mqtop")}
    classes = {c.split(":")[0] for w in perf["windows"] for c in (w.get("mqtop") or [])}
    gate["autoslay_started"] = autoslay_started
    gate["autoslay_note"] = autoslay_lines[-1].strip() if autoslay_lines else None
    gate["scriptframe_ms"] = round(sf, 2) if isinstance(sf, (int, float)) else None
    gate["mqtop_variants"] = len(sigs)
    gate["mqtop_classes"] = sorted(classes)
    # AutoSlay's own `Log.Info` does not reach stdout.log/stderr.log on this build
    # (checked: the mod demonstrably plays, the line is simply absent), so the
    # gate uses the tracer instead: a main-menu repaint sits at scriptframe
    # 0.00-0.02 ms and repeats one MQTOP signature, gameplay sits at 1.5-2.5 ms
    # and churns the queue (map Line2D paths, particles, changing Spine counts).
    gate["gameplay_ok"] = bool(gate["mqtop_variants"] >= 2
                               and (sf or 0.0) >= args.min_scriptframe)

    gate["passed"] = all([gate["spine_ok"], gate["in_gameplay"], gate["warm_caches"],
                          gate["alive_before_stop"], not gate["new_crash"], gate["frames_ok"],
                          gate["instrument_ok"], gate["cache_read"],
                          gate["warmup_done"], gate["warmup_skipped"],
                          gate["gameplay_ok"], gate["override_ok"]])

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
    report = {"schema": 2,
              "label": args.label, "preset": args.preset, "cold_first": args.cold,
              "created": time.strftime("%Y-%m-%dT%H:%M:%S"),
              "markers": args.marker,
              "overrides": (overrides or {}).get("applied", {}),
              "dotnet_env": (dotnet or {}).get("applied", {}),
              "gate": gate, "perf": s,
              "hitches": {"count": len(hitches), "max": max(hitches) if hitches else 0.0}}
    if not args.no_identity:
        print("   collecting engine/runtime identity (git, engine_sync, manifest, bm dump)")
        report["engine"] = engine_identity(args.engine_sync_ttl)
        report["hsl"] = {"commit": _git(ROOT, "rev-parse", "--short", "HEAD") or None,
                         "dirty": bool(_git(ROOT, "status", "--porcelain"))}
    (OUT / f"{args.label}.json").write_text(json.dumps(report, indent=2), encoding="utf-8")

    print("\n   --- correctness gate ---")
    for k in ("spine_ok", "in_gameplay", "warm_caches", "cache_read", "warmup_done",
              "warmup_skipped", "alive_before_stop", "new_crash", "frames_ok",
              "instrument_ok", "gameplay_ok", "override_ok", "passed"):
        print(f"   {k:<14} {gate[k]}")
    if applied:
        print(f"   override.cfg: intact={ovr['cfg_intact']}"
              f"  applied={', '.join(f'{k}={v}' for k, v in applied.items())}"
              + (f"  observed={ovr['observed']}" if ovr["observed"] else ""))
        if not gate["override_ok"]:
            print("   !! override.cfg did NOT take effect for this run -- the arm"
                  " was not the one requested; its numbers are invalid")
    print(f"   gameplay: autoslay_log={gate['autoslay_started']}"
          f"  scriptframe {gate['scriptframe_ms']} ms"
          f"  mqtop variants {gate['mqtop_variants']}"
          f"  ld {s.get('ld_frames', 0) if s else 0} frames/{s.get('ld_ms', 0) if s else 0} ms")
    print(f"   mqtop classes: {', '.join(gate['mqtop_classes'][:12])}")
    if not gate["gameplay_ok"]:
        print("   !! NOT a gameplay run: AutoSlay never played (main-menu repaint)"
              "  -- the numbers below are not a benchmark")
    print(f"   warm-cache evidence: {gate['warmup_evidence']}"
          f"  pso cache advanced: {gate['pso_cache_advanced']}")
    if gate.get("warmup_note"):
        print(f"   warmup note: {gate['warmup_note']}")
    print(f"   spine {gate['spine_updates']} updates / {gate['spine_geom_pct']}% of "
          f"{gate['spine_draws']} draws with geometry")
    ident = report.get("engine") or {}
    if ident:
        print(f"\n   --- identity ---")
        print(f"   engine  {ident.get('commit') or '?'}"
              f"{' (dirty)' if ident.get('dirty') else ''}"
              f"  in sync={ident.get('src_in_sync')}")
        print(f"   libgodot.so md5 {ident.get('lib_md5') or '?'} ({ident.get('lib_md5_source')})"
              + (f"  device matches release={ident.get('lib_md5_match')}"
                 if ident.get("lib_md5_match") is not None else ""))
        print(f"   runtime versionCode {ident.get('runtime_version_code') or '?'}"
              f" ({ident.get('runtime_version_source') or 'unknown'})"
              + ("  !! device HAP is OLDER/DIFFERENT than the release manifest"
                 if ident.get("runtime_version_matches_release") is False else ""))
    if s:
        print(f"\n   --- in-run performance (frames {lo}..{hi}) ---")
        print(f"   avg {s['avg_ms']} ms   >33ms {s['o33_pct']}%   >50ms {s['o50_pct']}%"
              f"   cpu {s['cpu_ms']}   sched {s['sched_ms']}")
        for k in ("proc", "scene", "mqflush", "draw", "present", "scriptframe",
                  "vsyncwait", "tail"):
            if k in s:
                print(f"     {k:<12} {s[k]:>7.2f} ms")
        d = s.get("dist") or {}
        if d:
            print(f"   distribution ({d.get('windows')} windows, {d.get('frames')} frames)"
                  f"   dt50 {d.get('dt50', 0):.1f}  dt95 {d.get('dt95', 0):.1f}"
                  f"  dt99 {d.get('dt99', 0):.1f}  dtmax {d.get('dtmax', 0):.1f}"
                  f"  cpu95 {d.get('cpu95', 0):.1f}  per99 {d.get('per99', 0):.1f}")
        print(f"   hitches >= {args.hitch_ms:.0f} ms: {len(hitches)}"
              f" (max {max(hitches) if hitches else 0:.1f} ms)")
    print(f"\n   report build/test-runs/{args.label}.json")
    return 0 if gate["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
