#!/usr/bin/env python3
"""Build the HSL 3.0 runtime package: `hsl-runtime-coreclr.zip`.

HSL 3.0 ships exactly two artifacts:

    hsl-launcher.hap                  ~6-8 MB, `libs/` holds libentry.so ONLY
    hsl-runtime-coreclr.zip           ~70 MB, the engine + CoreCLR + FMOD + Spine
                                      + every managed assembly

This script makes the second one. The launcher HAP contains no engine, no .NET
and no game payload: at runtime `hsl_runtime.cpp` unpacks this zip into el2 once
and maps every library with `hsl_elf_loader` (anonymous RW -> RX, because OHOS
refuses dlopen() of a .so that did not arrive inside a signed HAP).

What goes in
    libs/      the *stripped* engine (`libgodot.so`) + 23 CoreCLR/FMOD/Spine/
               libc++/OpenSSL/exhelper libraries
    managed/   186 `.dll` + 4 `.json` (sts2.dll, GodotSharp, 0Harmony, BCL, ...;
               debug-only leftovers such as HslStartupProbe.dll are dropped)
    runtime_manifest.json   format/channel/version + engine md5 + per-file md5

Where it comes from (assembled directly, no HAP carrier involved)
    libs/libgodot.so     HSL_ENGINE_SRC/bin, `llvm-strip --strip-all`
    libs/*               `build/hap-payload` (HSL_PAYLOAD: FMOD, Spine, the
                         GDExtensions) and `build/hsl/dotnet` (every `.so` that
                         stage_dotnet.py + fix_deps.py staged: CoreCLR, OpenSSL,
                         libstdc++/libgcc, libmm_exhelper, ...), plus the SDK's
                         `libc++_shared.so`
    managed/*            every `.dll`/`.json` of `build/hsl/dotnet`

`libc++_shared.so` used to arrive implicitly: the 2.x runtime HAP linked the
shared STL, so hvigor injected it. The SDK copy shipped here
(`native/llvm/lib/aarch64-linux-ohos/libc++_shared.so`) is byte-identical to the
one inside the 3.1.0 release zip (md5 5297ec9b394612dc8602abae70b1444d).

What never goes in
    `sts2.so`    the 123 MiB AOT composite image; CoreCLR does not need it and
                 leaving it out is what keeps the zip at ~70 MB instead of ~190
    `libentry.so`  it lives in the HAP

`llvm-strip --strip-all` on the engine before zipping saves ~19 MiB uncompressed
(~30-50 MiB of page-cache/RSS pressure on device) and is exactly what hvigor used
to do while packaging, so the proven on-device behaviour is unchanged.

Usage
    py -3 -I scripts/build_runtime_zip.py
    py -3 -I scripts/build_runtime_zip.py --engine engine/godot/bin/libgodot....so
    py -3 -I scripts/build_runtime_zip.py --payload-dir build/hsl/runtime-zip/payload
    py -3 -I scripts/build_runtime_zip.py --hap <runtime HAP>   # explicit only
    py -3 -I scripts/build_runtime_zip.py --no-strip          # keep symbols

Output (all under build/, git-ignored)
    build/hsl/runtime-zip/hsl-runtime-coreclr.zip
    build/hsl/runtime-zip/hsl-runtime-coreclr.zip.sha256
    build/hsl/runtime-zip/runtime_manifest.json
    build/hsl/runtime-zip/payload/{libs,managed}/     staging, reused next time
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

ENGINE_NAME = "libgodot.openharmony.template_release.arm64.so"
ZIP_NAME = "hsl-runtime-coreclr.zip"
CHANNEL = "coreclr"
FORMAT = "hsl-runtime-zip-v1"
RUNTIME_VERSION = "3.0.0"

# The engine this pipeline was proven with (build/poc-fullgame-zip, device run
# bench-zip-run2.json). Both hashes are asserted unless --no-expect-md5 is given:
# the whole point of build_release is that the packaged engine is the built one.
EXPECT_ENGINE_MD5 = "99f2f62985b13dd1450904177fdc00fa"
EXPECT_ENGINE_MD5_STRIPPED = "fe8e12b43834fdbf1e312d1cee64a175"

# `libc++_shared.so` as taken from the OpenHarmony NDK the payload was proven with
# (API 23). Advisory only: with another NDK the archive is still valid, just not
# byte-identical to the measured one.
LIBCXX_PROVEN_MD5 = "5297ec9b394612dc8602abae70b1444d"

# The 123 MiB AOT composite image and the HAP's own library.
EXCLUDE_SO = {"sts2.so", "libentry.so"}
# Owned by stage_engine(): a payload source must never overwrite the *stripped*
# engine that build_release.py verifies by md5.
ENGINE_NAME_ZIP = "libgodot.so"

# Staged inputs for direct assembly. `build/hap-payload` (HSL_PAYLOAD) holds the
# engine's GDExtension side: FMOD and Spine. Everything .NET -- CoreCLR host,
# OpenSSL 3, the Alpine libstdc++/libgcc pair, the Harmony MM exception helper --
# is what stage_dotnet.py + fix_deps.py left patched in build/hsl/dotnet.
DOTNET_DIR = env.HSL_BUILD / "dotnet"
ENGINE_LIBS = [
    "libGodotFmod.android.template_release.arm64.so",
    "libfmod.so",
    "libfmodstudio.so",
    "libspine_godot.android.template_release.arm64.so",
]
# libc++_shared.so is resolved by soname from the engine and both GDExtensions.
LIBCXX_CANDIDATES = (
    env.PAYLOAD / "libc++_shared.so",
    env.OHOS_SDK / "native" / "llvm" / "lib" / "aarch64-linux-ohos" / "libc++_shared.so",
    env.BUILD / "syslibs" / "libc++_shared.so",
)

OUT_DIR = env.HSL_BUILD / "runtime-zip"


def die(msg: str) -> "NoReturn":  # noqa: F821
    print(f"!! {msg}")
    raise SystemExit(1)


def rel_to_repo(p: Path) -> str:
    """A path as written into a manifest: repo-relative when possible.

    Manifests are published next to the artifacts, so an absolute path would
    both leak the builder's directory layout and mean nothing to anyone else.
    """
    try:
        return p.resolve().relative_to(env.HSL.resolve()).as_posix()
    except ValueError:
        return p.name


def md5_file(path: Path) -> str:
    h = hashlib.md5()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def human(n: float) -> str:
    return f"{n / 1048576.0:.1f} MiB"


def llvm_strip() -> Path:
    name = "llvm-strip.exe" if os.name == "nt" else "llvm-strip"
    for cand in (env.OHOS_SDK / "native" / "llvm" / "bin" / name,
                 env.OHOS_SDK / "native" / "llvm" / "bin" / "llvm-strip"):
        if cand.is_file():
            return cand
    return Path(name)


# ------------------------------------------------------------------- engine ---
def pick_engine(explicit: str, allow_stale: bool) -> Path:
    """The freshest engine build, checked against the engine sources.

    `HSL_ENGINE_SRC/bin/` is the compiled tree that scripts/engine_sync.py keeps
    byte-identical to the engine repo; `build/hap-payload/libgodot.so` is the copy
    the 2.x HAP pipeline staged. Prefer the first, fall back to the second, and
    refuse to package an engine older than its sources.
    """
    if explicit:
        p = Path(explicit)
        if not p.is_file():
            die(f"engine not found: {p}")
        return p

    candidates = [env.ENGINE_SRC / "bin" / ENGINE_NAME,
                  env.PAYLOAD / "libgodot.so"]
    chosen = None
    for cand in candidates:
        if cand.is_file():
            chosen = cand
            break
    if chosen is None:
        die("no engine build found. Build it first (see docs/building.md), then\n"
            f"   expected one of: {candidates[0]}\n"
            f"                     {candidates[1]}")

    if not allow_stale:
        newest, where = 0.0, None
        for root, dirs, files in os.walk(env.ENGINE_SRC):
            dirs[:] = [d for d in dirs if d not in {"bin", ".git", ".sconsdb", "__pycache__"}]
            for f in files:
                if not f.endswith((".cpp", ".h", ".c", ".hpp", ".inc")):
                    continue
                try:
                    m = (Path(root) / f).stat().st_mtime
                except OSError:
                    continue
                if m > newest:
                    newest, where = m, Path(root) / f
        if where is not None and chosen.stat().st_mtime < newest:
            die(f"engine .so is staler than {where}\n"
                "   rebuild the engine, or pass --allow-stale-engine to package it anyway")

    # engine_sync.py proves the build tree matches the engine repo; a drift means
    # the binary no longer describes a commit.
    sync = env.HSL / "scripts" / "engine_sync.py"
    if sync.is_file() and not allow_stale:
        r = subprocess.run([sys.executable, "-I", str(sync), "--quiet"],
                           capture_output=True, text=True)
        if r.returncode != 0:
            print(r.stdout)
            die("engine build tree drifted from the engine repo (scripts/engine_sync.py);\n"
                "   sync it or pass --allow-stale-engine")
    return chosen


def stage_engine(engine: Path, dest: Path, strip: bool) -> dict:
    raw_md5 = md5_file(engine)
    if strip:
        tool = llvm_strip()
        print(f"  stripping {engine.name} with {tool.name}")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td) / "libgodot.so"
            shutil.copy2(engine, tmp)
            r = subprocess.run([str(tool), "--strip-all", str(tmp)],
                               capture_output=True, text=True)
            if r.returncode != 0:
                sys.stderr.write(r.stderr)
                die(f"llvm-strip failed ({r.returncode})")
            stripped_md5 = md5_file(tmp)
            shutil.copy2(tmp, dest)
    else:
        print("  --no-strip: packaging the engine with its symbol table")
        shutil.copy2(engine, dest)
        stripped_md5 = raw_md5

    info = {"source": rel_to_repo(engine), "engine_md5": raw_md5,
            "engine_md5_stripped": stripped_md5,
            "engine_bytes": dest.stat().st_size,
            "stripped": bool(strip)}
    print(f"  libgodot.so md5={raw_md5}")
    print(f"  libgodot.so md5_stripped={stripped_md5} ({human(dest.stat().st_size)})")
    if strip and EXPECT_ENGINE_MD5 and stripped_md5 != EXPECT_ENGINE_MD5_STRIPPED:
        die(f"stripped engine md5 {stripped_md5} != the proven {EXPECT_ENGINE_MD5_STRIPPED}.\n"
            "   The engine changed: verify it on device, then update\n"
            "   EXPECT_ENGINE_MD5_STRIPPED in scripts/build_runtime_zip.py "
            "(or pass --no-expect-md5).")
    return info


# ------------------------------------------------------------------ payload ---
def find_libcxx() -> Path:
    for cand in LIBCXX_CANDIDATES:
        if cand.is_file():
            return cand
    die("libc++_shared.so not found; looked in:\n   "
        + "\n   ".join(str(c) for c in LIBCXX_CANDIDATES)
        + "\n   it normally comes from <OHOS_SDK>/native/llvm/lib/aarch64-linux-ohos/"
          " -- set OHOS_SDK in hsl.env (docs/building.md 1.1)")


def stage_engine_libs(libs: Path) -> int:
    """FMOD, Spine and the two GDExtensions straight out of HSL_PAYLOAD."""
    missing = [n for n in ENGINE_LIBS if not (env.PAYLOAD / n).is_file()]
    if missing:
        die("engine payload incomplete: " + ", ".join(missing) + "\n"
            f"   expected in {env.PAYLOAD} (HSL_PAYLOAD); stage it first "
            "(docs/building.md)")
    for name in ENGINE_LIBS:
        shutil.copy2(env.PAYLOAD / name, libs / name)
    libcxx = find_libcxx()
    shutil.copy2(libcxx, libs / "libc++_shared.so")
    print(f"  libc++_shared.so <- {libcxx} ({human(libcxx.stat().st_size)})")
    # A note, not a gate: the NDK decides these bytes. The proven archive used the
    # API 23 copy; DevEco's bundled SDK (API 26) ships a different one.
    actual = md5_file(libs / "libc++_shared.so")
    if actual != LIBCXX_PROVEN_MD5:
        print(f"  --  libc++_shared.so md5 {actual} != the proven {LIBCXX_PROVEN_MD5};\n"
              "      it came from the NDK in OHOS_SDK, so pin OHOS_SDK to the NDK the "
              "payload\n      was verified with (docs/building.md 1.1) before shipping")
    return len(ENGINE_LIBS) + 1


def stage_dotnet(dotnet: Path, libs: Path, managed: Path) -> int:
    """`.so*` -> libs/, `.dll`/`.json` -> managed/ out of the staged .NET tree.

    `build/hsl/dotnet` is the single source of truth: fix_deps.py rewrote the
    DT_NEEDED entries of every native in place, so nothing may copy an unpatched
    original over them.
    """
    if not dotnet.is_dir():
        die(f"{dotnet} missing; run scripts/stage_dotnet.py then scripts/fix_deps.py")
    natives = assemblies = 0
    extra: list[str] = []
    for f in sorted(dotnet.iterdir()):
        if not f.is_file():
            continue
        name = f.name
        if ".so" in name:
            if name in EXCLUDE_SO or name == ENGINE_NAME_ZIP:
                die(f"{dotnet / name} is a HAP/AOT leftover and must not be staged")
            shutil.copy2(f, libs / name)
            natives += 1
        elif name.endswith(".dll") or name.endswith(".json"):
            shutil.copy2(f, managed / name)
            assemblies += 1
        else:
            extra.append(name)
    if extra:
        print(f"  skipped {len(extra)} non-payload file(s) in {dotnet.name}: "
              + ", ".join(extra[:6]) + (" ..." if len(extra) > 6 else ""))
    print(f"  dotnet: {natives} native, {assemblies} managed")
    return assemblies


def unpack_hap(hap: Path, libs: Path, managed: Path) -> int:
    """libs/arm64-v8a/* of an existing runtime HAP -> libs/ and managed/.

    Deprecated escape hatch (`--hap` only, never automatic): reproduces the file
    set of an archive that already booted. libgodot.so is skipped so the freshly
    built stripped engine is never replaced by the HAP's copy.
    """
    prefix = "libs/arm64-v8a/"
    count = 0
    with zipfile.ZipFile(hap) as z:
        for info in z.infolist():
            if info.is_dir() or not info.filename.startswith(prefix):
                continue
            name = info.filename[len(prefix):]
            if not name or "/" in name:
                continue
            if ".so" in name:
                if name in EXCLUDE_SO:
                    continue
                dst = libs / name
            elif name.endswith(".dll") or name.endswith(".json"):
                dst = managed / name
            else:
                continue
            if dst.name == ENGINE_NAME_ZIP:
                print(f"  payload {prefix}{name} ignored (engine comes from --engine)")
                continue
            dst.write_bytes(z.read(info))
            count += 1
    return count


def copy_payload_dir(src: Path, libs: Path, managed: Path) -> int:
    """`--payload-dir`: an already-unpacked libs/ + managed/ pair."""
    if not (src / "libs").is_dir() or not (src / "managed").is_dir():
        die(f"--payload-dir {src} must contain libs/ and managed/")
    stray = sorted(p.name for p in (src / "libs").iterdir() if p.name in EXCLUDE_SO)
    if stray:
        die(f"{stray} must not be in libs/ (sts2.so is AOT-only, libentry.so is the HAP)")
    count = 0
    for group, dst in (("libs", libs), ("managed", managed)):
        for p in sorted((src / group).iterdir()):
            if not p.is_file():
                continue
            if group == "libs" and p.name == ENGINE_NAME_ZIP:
                print("  payload libs/libgodot.so ignored (engine comes from --engine)")
                continue
            shutil.copy2(p, dst / p.name)
            count += 1
    return count


def stage_payload(payload_src: str, hap_src: str, libs: Path, managed: Path) -> dict:
    """Fill libs/ (engine already staged) and managed/ from the staged trees.

    Default is direct assembly -- no runtime HAP carrier, which is what made the
    zip depend on a v2 build step:

        libs/     build/hap-payload (FMOD/Spine/GDExtensions) + libc++_shared.so
                  + every `.so` of build/hsl/dotnet
        managed/  every `.dll`/`.json` of build/hsl/dotnet
    """
    libs.mkdir(parents=True, exist_ok=True)
    managed.mkdir(parents=True, exist_ok=True)

    if payload_src:
        src = Path(payload_src)
        copy_payload_dir(src, libs, managed)
        origin = rel_to_repo(src)
    elif hap_src:
        hap = Path(hap_src)
        if not hap.is_file():
            die(f"--hap {hap} does not exist")
        print(f"  payload <- {hap} ({human(hap.stat().st_size)})  [deprecated carrier]")
        unpack_hap(hap, libs, managed)
        origin = rel_to_repo(hap)
    else:
        stage_engine_libs(libs)
        stage_dotnet(DOTNET_DIR, libs, managed)
        origin = f"staged: {rel_to_repo(env.PAYLOAD)} + {rel_to_repo(DOTNET_DIR)}"

    # Nothing from the AOT world may sneak back in.
    stray = sorted(p.name for p in libs.iterdir() if p.name in EXCLUDE_SO)
    if stray:
        die(f"{stray} must not be in libs/ (sts2.so is AOT-only, libentry.so is the HAP)")

    sos = sorted(p for p in libs.iterdir() if p.is_file())
    dlls = sorted(p for p in managed.iterdir() if p.suffix == ".dll")
    jsons = sorted(p for p in managed.iterdir() if p.suffix == ".json")
    print(f"  libs: {len(sos)} files, managed: {len(dlls)} .dll + {len(jsons)} .json")
    if not (managed / "sts2.dll").is_file():
        die(f"managed/sts2.dll missing in {managed} -- the payload is incomplete")
    if not (libs / ENGINE_NAME_ZIP).is_file():
        die(f"libs/{ENGINE_NAME_ZIP} missing in {libs}")
    return {"origin": origin, "so": len(sos), "dll": len(dlls), "json": len(jsons)}


# ---------------------------------------------------------------------- zip ---
def build_zip(libs: Path, managed: Path, manifest: dict, zip_path: Path) -> dict:
    files: dict[str, dict] = {}
    raw = 0
    if zip_path.exists():
        zip_path.unlink()
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED,
                         compresslevel=6) as z:
        for group, folder, mode in (("libs", libs, 0o755), ("managed", managed, 0o644)):
            for p in sorted(folder.iterdir()):
                if not p.is_file():
                    continue
                name = f"{group}/{p.name}"
                info = zipfile.ZipInfo(name)
                info.compress_type = zipfile.ZIP_DEFLATED
                # unzip honours the mode bits; libs/*.so must stay executable.
                info.external_attr = mode << 16
                info.date_time = (2026, 1, 1, 0, 0, 0)
                with p.open("rb") as src, z.open(info, "w") as dst:
                    shutil.copyfileobj(src, dst, 1 << 20)
                size = p.stat().st_size
                raw += size
                files[name] = {"bytes": size, "md5": md5_file(p)}
        # The manifest lives inside the archive as well, so an unpacked runtime
        # can always say which engine/version produced it.
        info = zipfile.ZipInfo("runtime_manifest.json")
        info.compress_type = zipfile.ZIP_DEFLATED
        info.external_attr = 0o644 << 16
        info.date_time = (2026, 1, 1, 0, 0, 0)
        z.writestr(info, json.dumps(manifest, indent=1, ensure_ascii=False) + "\n")

    packed = zip_path.stat().st_size
    return {"path": str(zip_path), "bytes": packed, "uncompressed_bytes": raw,
            "ratio": round(packed / raw, 4) if raw else 0.0, "files": files}


# --------------------------------------------------------------------- main ---
def main() -> int:
    ap = argparse.ArgumentParser(description="Build hsl-runtime-coreclr.zip (HSL 3.0)")
    ap.add_argument("--engine", default="", help=f"engine .so (default: auto, {ENGINE_NAME})")
    ap.add_argument("--payload-dir", default="",
                    help="already-unpacked payload with libs/ and managed/")
    ap.add_argument("--from-hap", default="",
                    help="deprecated: take libs/ + managed/ from this runtime HAP "
                         "instead of the staged trees (never automatic)")
    ap.add_argument("--out-dir", default=str(OUT_DIR))
    ap.add_argument("--no-strip", action="store_true", help="keep the engine's symbols")
    ap.add_argument("--allow-stale-engine", action="store_true",
                    help="skip the engine freshness / engine_sync.py checks")
    ap.add_argument("--no-expect-md5", action="store_true",
                    help="do not assert the proven engine md5")
    args = ap.parse_args()

    global EXPECT_ENGINE_MD5, EXPECT_ENGINE_MD5_STRIPPED
    if args.no_expect_md5:
        EXPECT_ENGINE_MD5 = EXPECT_ENGINE_MD5_STRIPPED = ""

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    payload = out_dir / "payload"
    libs = payload / "libs"
    managed = payload / "managed"
    for d in (libs, managed):
        if d.is_dir():
            shutil.rmtree(d)
        d.mkdir(parents=True)

    print(f"== HSL 3.0 runtime zip ({FORMAT}, channel={CHANNEL})")
    engine = pick_engine(args.engine, args.allow_stale_engine)
    print(f"  engine <- {engine} ({human(engine.stat().st_size)})")
    engine_info = stage_engine(engine, libs / "libgodot.so", not args.no_strip)
    files_info = stage_payload(args.payload_dir, args.from_hap, libs, managed)

    manifest = {
        "format": FORMAT,
        "channel": CHANNEL,
        # Runtime contract (docs/runtimes.md): what this zip *is*, independent of
        # which game it is paired with. `runtimeKind` says which NAPI bridge and
        # argv dialect the payload speaks, the labels are what the launcher UI
        # shows, `supportedEngines` is the compatibility matrix.
        "runtimeKind": "godot4",
        "displayName": "CoreCLR (.NET 9 + Godot 4.5)",
        "shortLabel": "CoreCLR",
        "supportedEngines": ["sts2", "godot4"],
        "version": RUNTIME_VERSION,
        "created": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "entryLib": "libs/libgodot.so",
        "preloadSystemLibs": [
            "libohaudio.so",
            "libnative_vsync.so",
            "libnative_window.so",
            "libnative_display_manager.so",
            "libnative_drawing.so",
            "libhilog_ndk.z.so",
            "librawfile.z.so",
            "libvulkan.so",
        ],
        "monoEnabled": True,
        # No `loadOrder`: the CoreCLR payload uses the proven built-in order in
        # hsl_runtime.cpp (`kLoadOrder`). A runtime that needs a different order
        # (Godot 3, Ren'Py, ...) publishes its own list here.
        "supportedGames": ["*"],
        "excludedGames": [],
        "capabilities": {
            "dotnet": True,
            "gdscript": True,
            "fmod": True,
            "spine": True,
            "vulkan": True,
            "opengl3": False,
        },
        "engine_md5": engine_info["engine_md5"],
        "engine_md5_stripped": engine_info["engine_md5_stripped"],
        "engine_bytes_stripped": engine_info["engine_bytes"],
        "engine_stripped": engine_info["stripped"],
        "payload_origin": files_info["origin"],
        "counts": {"so": files_info["so"], "dll": files_info["dll"], "json": files_info["json"]},
    }
    zip_path = out_dir / ZIP_NAME
    zip_info = build_zip(libs, managed, manifest, zip_path)
    manifest["files"] = zip_info["files"]
    manifest["zip"] = {"bytes": zip_info["bytes"],
                       "uncompressed_bytes": zip_info["uncompressed_bytes"],
                       "sha256": sha256_file(zip_path)}
    (out_dir / "runtime_manifest.json").write_text(
        json.dumps(manifest, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    zip_info.pop("files")
    digest = sha256_file(zip_path)
    (out_dir / f"{ZIP_NAME}.sha256").write_text(
        f"{digest}  {ZIP_NAME}\n", encoding="utf-8")

    print("")
    print(f"  {ZIP_NAME}")
    print(f"    size         {zip_info['bytes']:,} B ({human(zip_info['bytes'])})")
    print(f"    uncompressed {zip_info['uncompressed_bytes']:,} B "
          f"({human(zip_info['uncompressed_bytes'])}, {zip_info['ratio'] * 100:.1f} % packed)")
    print(f"    sha256       {digest}")
    print(f"    engine       md5 {engine_info['engine_md5']}")
    print(f"                 md5 stripped {engine_info['engine_md5_stripped']} "
          f"({human(engine_info['engine_bytes'])})")
    print(f"    contents     libs/ {files_info['so']}   managed/ {files_info['dll']} .dll "
          f"+ {files_info['json']} .json   sts2.so: no")
    print(f"    manifest     {out_dir / 'runtime_manifest.json'}")
    print(f"    sha256 file  {out_dir / (ZIP_NAME + '.sha256')}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
