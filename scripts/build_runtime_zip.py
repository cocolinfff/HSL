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
    libs/      the *stripped* engine (`libgodot.so`) + 22 CoreCLR/FMOD/Spine/
               C++/OpenSSL/exhelper libraries
    managed/   187 `.dll` + 4 `.json` (sts2.dll, GodotSharp, 0Harmony, BCL, ...)
    runtime_manifest.json   format/channel/version + engine md5 + per-file md5

What never goes in
    `sts2.so`    the 123 MiB AOT composite image; CoreCLR does not need it and
                 leaving it out is what keeps the zip at ~70 MB instead of ~190
    `libentry.so`  it lives in the HAP

`llvm-strip --strip-all` on the engine before zipping saves ~19 MiB uncompressed
(~30-50 MiB of page-cache/RSS pressure on device) and is exactly what hvigor used
to do while packaging, so the proven on-device behaviour is unchanged.

Usage
    py -3 -I scripts/build_runtime_zip.py
    py -3 -I scripts/build_runtime_zip.py --engine D:/py/godot-hsl-ohos/bin/libgodot....so
    py -3 -I scripts/build_runtime_zip.py --payload-dir build/hsl/runtime-zip/payload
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

# The 123 MiB AOT composite image and the HAP's own library.
EXCLUDE_SO = {"sts2.so", "libentry.so"}

# The proven payload carrier: the CoreCLR runtime HAP built by
# scripts/build_runtime_hap.py. It is an *input* here (it is never shipped in
# 3.0); taking the file set from it is what stops the zip from drifting away from
# the combination that actually booted on the device.
RUNTIME_HAP_DIR = env.HSL_BUILD / "runtime-app" / CHANNEL

OUT_DIR = env.HSL_BUILD / "runtime-zip"


def die(msg: str) -> "NoReturn":  # noqa: F821
    print(f"!! {msg}")
    raise SystemExit(1)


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

    info = {"source": str(engine), "engine_md5": raw_md5,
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
def newest_runtime_hap() -> Path | None:
    """The payload carrier. Prefer the unsigned build: the signed copy is the same
    archive plus a signature block, so either answers and unsigned is cheaper."""
    if not RUNTIME_HAP_DIR.is_dir():
        return None
    for pattern in ("hsl-runtime-*-unsigned.hap", "*-unsigned.hap"):
        found = sorted(RUNTIME_HAP_DIR.glob(pattern), key=lambda p: p.stat().st_mtime)
        if found:
            return found[-1]
    signed = sorted(RUNTIME_HAP_DIR.glob("*-signed.hap"), key=lambda p: p.stat().st_mtime)
    return signed[-1] if signed else None


def unpack_hap(hap: Path, libs: Path, managed: Path) -> int:
    """libs/arm64-v8a/* from the runtime HAP -> libs/ (minus sts2.so, libentry.so)
    and managed/ (the .dll/.json that sat next to them)."""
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
            dst.write_bytes(z.read(info))
            count += 1
    return count


def stage_payload(payload_src: str, libs: Path, managed: Path) -> dict:
    libs.mkdir(parents=True, exist_ok=True)
    managed.mkdir(parents=True, exist_ok=True)

    if payload_src:
        src = Path(payload_src)
        if not (src / "libs").is_dir() or not (src / "managed").is_dir():
            die(f"--payload-dir {src} must contain libs/ and managed/")
        for group, dst in (("libs", libs), ("managed", managed)):
            for p in sorted((src / group).iterdir()):
                if p.is_file():
                    shutil.copy2(p, dst / p.name)
        origin = str(src)
    else:
        hap = newest_runtime_hap()
        if hap is None:
            die("no payload source: pass --payload-dir <dir with libs/ and managed/>, or\n"
                f"   build the CoreCLR payload carrier first (expected a HAP in\n"
                f"   {RUNTIME_HAP_DIR})")
        print(f"  payload <- {hap} ({human(hap.stat().st_size)})")
        unpack_hap(hap, libs, managed)
        origin = str(hap)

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
    if not (libs / "libgodot.so").is_file():
        die(f"libs/libgodot.so missing in {libs}")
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
                    help="runtime HAP to take libs/ + managed/ from (default: newest)")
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
    files_info = stage_payload(args.from_hap or args.payload_dir, libs, managed)

    manifest = {
        "format": FORMAT,
        "channel": CHANNEL,
        "version": RUNTIME_VERSION,
        "created": time.strftime("%Y-%m-%dT%H:%M:%S"),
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
