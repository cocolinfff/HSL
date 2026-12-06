#!/usr/bin/env python3
"""Build, sign and PROVE provenance for the two HSL artifacts.

A release ships exactly two files and nothing else:

    hsl-launcher.hap          ~6-8 MB  `libs/` holds libentry.so ONLY
    hsl-runtime-coreclr.zip   ~70 MB   stripped engine + CoreCLR + FMOD + Spine
                                       + 186 managed assemblies

There is no runtime HAP, no AOT channel and no external runtime pack: the zip is
pushed to the device once, `hsl_runtime.cpp` unpacks it into el2 and maps it with
`hsl_elf_loader` (anonymous RW -> RX).

Why this script exists at all (the reason 2.x needed it too): nothing used to
force the packaged engine to be the freshly built one, so a "release" could ship
a weeks-old `libgodot.so` and measure identical numbers twice. Every hash below
is asserted, and the manifest records all of them.

    1. both worktrees clean (override with --allow-dirty), the engine build tree
       byte-identical to the engine repo (scripts/engine_sync.py), the engine .so
       newer than every engine source;
    2. `hsl-runtime-coreclr.zip` is built from that engine, `llvm-strip --strip-all`
       applied, both md5s recorded;
    3. the launcher HAP is built and its `libs/` is inspected: libentry.so only,
       no engine, no `.dll`;
    4. both are signed (HoKit, bundle com.sts2ohos.hsl) unless --skip-sign;
    5. a manifest records repos/commits, engine md5 (raw and stripped), the zip
       sha256, the launcher HAP md5 and its versionCode.

Usage
    py -3 -I scripts/build_release.py                       # zip + launcher HAP
    py -3 -I scripts/build_release.py --skip-sign            # unsigned
    py -3 -I scripts/build_release.py --label 20261207-a
    py -3 -I scripts/build_release.py --release-name "HSL 3.1"
    py -3 -I scripts/build_release.py --skip-runtime-zip     # reuse the last zip
    py -3 -I scripts/build_release.py --no-expect-md5        # engine not yet proven

`HOKIT_P12_PWD` is needed for signing (see scripts/sign_hap_hokit.py).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

ENGINE_REPO = env.ENGINE_REPO
ENGINE_SO = "libgodot.openharmony.template_release.arm64.so"
ZIP_NAME = "hsl-runtime-coreclr.zip"
LAUNCHER_BUNDLE = env.BUNDLE_LAUNCHER
ALLOWED_LIB = "libentry.so"

# Files the build itself rewrites (versionCode/versionName). They are generated
# state, not work in progress: a release build snapshots them first and puts the
# exact bytes back afterwards, so the worktree is clean again and an uncommitted
# edit by someone else is never thrown away.
GENERATED = ("launcher/AppScope/app.json5",)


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


def sh(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    print("$ " + " ".join(str(c) for c in cmd))
    return subprocess.run([str(c) for c in cmd], check=True, **kw)


def git(repo: Path, *args: str) -> str:
    if not (repo / ".git").exists():
        return ""
    out = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    return out.stdout.strip() if out.returncode == 0 else ""


def rel_to_repo(p: Path) -> str:
    """How a path is recorded in a publishable manifest: repo-relative.

    `manifest.json` travels with the artifacts, so an absolute path would leak
    the builder's directory layout and mean nothing to anyone reading it.
    """
    try:
        return Path(p).resolve().relative_to(env.HSL.resolve()).as_posix()
    except ValueError:
        return Path(p).name


def snapshot_generated() -> dict[Path, bytes]:
    return {p: p.read_bytes() for p in (env.HSL / rel for rel in GENERATED) if p.is_file()}


def restore_generated(snap: dict[Path, bytes]) -> None:
    for path, data in snap.items():
        if path.is_file() and path.read_bytes() != data:
            path.write_bytes(data)
            print(f"  restored {path.relative_to(env.HSL).as_posix()}")


def dirty_paths(repo: Path) -> list[str]:
    out = git(repo, "status", "--porcelain")
    paths = []
    for line in out.splitlines():
        name = line[3:].strip().strip('"')
        if name:
            paths.append(name)
    return paths


def check_repos(allow_dirty: bool) -> dict:
    info = {}
    for name, repo in (("hsl", env.HSL), ("engine", ENGINE_REPO)):
        if not (repo / ".git").exists():
            die(f"{name} repo missing: {repo}")
        paths = dirty_paths(repo)
        info[name] = {
            "path": rel_to_repo(repo),
            "branch": git(repo, "rev-parse", "--abbrev-ref", "HEAD"),
            "head": git(repo, "rev-parse", "HEAD"),
            "head_short": git(repo, "rev-parse", "--short", "HEAD"),
            "dirty": bool(paths),
        }
        if paths and not allow_dirty:
            die(f"{name} worktree is dirty ({repo}): {' '.join(paths[:5])} "
                "-- commit it or pass --allow-dirty")
    return info


# ------------------------------------------------------------ runtime zip ----
def build_runtime_zip(skip: bool, expect_md5: bool = True) -> dict:
    out_dir = env.HSL_BUILD / "runtime-zip"
    zip_path = out_dir / ZIP_NAME
    if skip:
        if not zip_path.is_file():
            die(f"--skip-runtime-zip but {zip_path} does not exist")
        print(f"  reusing {zip_path}")
    else:
        cmd = [sys.executable, "-I", str(env.HSL / "scripts" / "build_runtime_zip.py")]
        if not expect_md5:
            cmd.append("--no-expect-md5")
        sh(cmd)
    if not zip_path.is_file():
        die(f"runtime zip not produced: {zip_path}")

    manifest_file = out_dir / "runtime_manifest.json"
    m = {}
    if manifest_file.is_file():
        m = json.loads(manifest_file.read_text(encoding="utf-8"))
    with zipfile.ZipFile(zip_path) as z:
        names = z.namelist()
        libs = [n for n in names if n.startswith("libs/") and not n.endswith("/")]
        dlls = [n for n in names if n.startswith("managed/") and n.endswith(".dll")]
        jsons = [n for n in names if n.startswith("managed/") and n.endswith(".json")]
        stray = [n for n in names if n.rsplit("/", 1)[-1] == "sts2.so"]
        engine_md5 = hashlib.md5(z.read("libs/libgodot.so")).hexdigest()
        raw = sum(i.file_size for i in z.infolist())
    if stray:
        die(f"{ZIP_NAME} contains {stray}: sts2.so is AOT-only and must never ship in 3.0")
    if "managed/sts2.dll" not in names:
        die(f"{ZIP_NAME} has no managed/sts2.dll (incomplete payload)")
    if "runtime_manifest.json" not in names:
        die(f"{ZIP_NAME} has no runtime_manifest.json")
    if engine_md5 != m.get("engine_md5_stripped"):
        die(f"{ZIP_NAME} engine md5 {engine_md5} != the manifest's "
            f"{m.get('engine_md5_stripped')} -- the archive is not the one just built")

    entry = {
        "path": rel_to_repo(zip_path),
        "bytes": zip_path.stat().st_size,
        "uncompressed_bytes": raw,
        "sha256": sha256_file(zip_path),
        "engine_md5": m.get("engine_md5", ""),
        "engine_md5_stripped": engine_md5,
        "counts": {"so": len(libs), "dll": len(dlls), "json": len(jsons)},
        "sts2_so": False,
        "format": m.get("format"),
        "version": m.get("version"),
    }
    print(f"  {zip_path.name}: {entry['bytes'] / 1048576.0:.1f} MiB, "
          f"libs {len(libs)}, managed {len(dlls)} dll + {len(jsons)} json")
    print(f"  sha256 {entry['sha256']}")
    print(f"  engine md5 {entry['engine_md5']} / stripped {engine_md5}")
    return entry


# ------------------------------------------------------------- launcher HAP --
def build_launcher(skip_sign: bool) -> dict:
    cmd = [sys.executable, "-I", str(env.HSL / "scripts" / "build_launcher.py"),
           "--release"]
    if not skip_sign:
        if not os.environ.get("HOKIT_P12_PWD"):
            die("HOKIT_P12_PWD is not set; cannot sign (use --skip-sign to skip)")
        cmd.append("--sign")
    sh(cmd, env={**os.environ})

    unsigned = env.LAUNCHER_OUT / "hsl-launcher-release-unsigned.hap"
    # sign_hap_hokit.py names its output <hap stem>-hokit-signed.hap.
    signed = env.LAUNCHER_OUT / "hsl-launcher-release-unsigned-hokit-signed.hap"
    if not unsigned.is_file():
        die(f"launcher HAP not produced: {unsigned}")

    entry = {"unsigned_hap": rel_to_repo(unsigned),
             "unsigned_md5": md5_file(unsigned),
             "unsigned_bytes": unsigned.stat().st_size}
    chosen = unsigned
    if signed.is_file() and not skip_sign:
        chosen = signed
        entry.update({"hap": rel_to_repo(signed), "md5": md5_file(signed),
                      "bytes": signed.stat().st_size})
    else:
        entry.update({"hap": entry["unsigned_hap"], "md5": entry["unsigned_md5"],
                      "bytes": entry["unsigned_bytes"]})

    with zipfile.ZipFile(chosen) as z:
        names = z.namelist()
        libs = [i for i in z.infolist() if i.filename.startswith("libs/") and not i.is_dir()]
        stray = [i.filename for i in libs if i.filename.rsplit("/", 1)[-1] != ALLOWED_LIB]
        dlls = [n for n in names if n.endswith(".dll")]
        engine = [i.filename for i in libs if "godot" in i.filename]
        mod = json.loads(z.read("module.json")) if "module.json" in names else {}
    if stray:
        die(f"launcher libs/ must hold {ALLOWED_LIB} only, found {stray}")
    if engine:
        die(f"launcher HAP still carries an engine library: {engine}")
    if dlls:
        die(f"launcher HAP carries {len(dlls)} managed assemblies ({dlls[:3]}); "
            "those belong in the runtime zip")
    if not libs:
        die("launcher HAP has an empty libs/: libentry.so was not built")

    app = mod.get("app", {})
    entry.update({
        "libs": [{"name": i.filename, "bytes": i.file_size} for i in libs],
        "bundleName": app.get("bundleName"),
        "versionCode": app.get("versionCode"),
        "versionName": app.get("versionName"),
        "debug": app.get("debug"),
    })
    if entry["bundleName"] and entry["bundleName"] != LAUNCHER_BUNDLE:
        die(f"launcher HAP bundleName {entry['bundleName']} != {LAUNCHER_BUNDLE}")
    lib_names = ", ".join(i["name"] for i in entry["libs"])
    print(f"  {Path(entry['hap']).name}: {entry['bytes'] / 1048576.0:.1f} MB, "
          f"libs=[{lib_names}] versionCode={entry['versionCode']}")
    return entry


# --------------------------------------------------------------------- main --
def main() -> int:
    ap = argparse.ArgumentParser(description="Build + sign + verify an HSL release")
    ap.add_argument("--label", default="",
                    help="artifact directory name, default <UTC timestamp>")
    ap.add_argument("--release-name", default="",
                    help="manifest `release` string, default \"HSL <label>\" "
                         "(or \"HSL 3.1\" when no label is given)")
    ap.add_argument("--skip-sign", action="store_true")
    ap.add_argument("--skip-runtime-zip", action="store_true",
                    help="reuse build/hsl/runtime-zip/hsl-runtime-coreclr.zip")
    ap.add_argument("--skip-launcher", action="store_true")
    ap.add_argument("--allow-dirty", action="store_true")
    ap.add_argument("--no-expect-md5", action="store_true",
                    help="do not assert the author's proven engine md5 in "
                         "build_runtime_zip.py (a new engine has not been measured yet)")
    args = ap.parse_args()
    label = args.label or time.strftime("%Y%m%d-%H%M%S")
    release = args.release_name or (f"HSL {args.label}" if args.label else "HSL 3.1")

    print(f"== {release} release {label}")
    snap = snapshot_generated()
    repos = check_repos(args.allow_dirty)

    print("== runtime zip (engine + CoreCLR + FMOD + Spine + managed)")
    runtime = build_runtime_zip(args.skip_runtime_zip, not args.no_expect_md5)

    launcher = {}
    if args.skip_launcher:
        print("== launcher HAP skipped on request")
    else:
        print(f"== launcher HAP ({LAUNCHER_BUNDLE}, libentry.so only)")
        launcher = build_launcher(args.skip_sign)

    restore_generated(snap)

    out_dir = env.HSL_BUILD.parent / "release" / label
    out_dir.mkdir(parents=True, exist_ok=True)
    shipped = []
    for src in [Path(runtime["path"])] + ([Path(launcher["hap"])] if launcher else []):
        dst = out_dir / src.name
        shutil.copyfile(src, dst)
        shipped.append({"name": dst.name, "bytes": dst.stat().st_size,
                        "md5": md5_file(dst), "sha256": sha256_file(dst)})

    manifest = {
        "release": release,
        "label": label,
        "created": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "artifacts": "single launcher HAP + runtime zip (no runtime HAP, no AOT channel)",
        "bundle": LAUNCHER_BUNDLE,
        "repos": repos,
        "engine_commit": repos.get("engine", {}).get("head", ""),
        "engine_commit_short": repos.get("engine", {}).get("head_short", ""),
        "engine_md5": runtime.get("engine_md5", ""),
        "engine_md5_stripped": runtime.get("engine_md5_stripped", ""),
        "runtime_zip_sha256": runtime.get("sha256", ""),
        "runtime_zip_bytes": runtime.get("bytes", 0),
        "runtime_zip_uncompressed_bytes": runtime.get("uncompressed_bytes", 0),
        "runtime_zip_counts": runtime.get("counts", {}),
        "launcher_hap_md5": launcher.get("md5", ""),
        "launcher_hap_bytes": launcher.get("bytes", 0),
        "launcher_version_code": launcher.get("versionCode"),
        "launcher_version_name": launcher.get("versionName"),
        "launcher_libs": [i["name"] for i in launcher.get("libs", [])],
        "runtime": runtime,
        "launcher": launcher,
        "shipped": shipped,
    }
    (out_dir / "manifest.json").write_text(
        json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    print("\n== verified")
    for s in shipped:
        print(f"  {s['name']:<44} {s['bytes'] / 1048576.0:8.1f} MiB  md5 {s['md5']}")
    print(f"  libs/ in the launcher HAP : {', '.join(manifest['launcher_libs']) or '(none)'}")
    print(f"  sts2.so in the runtime zip: no")
    print(f"  engine md5                : {manifest['engine_md5']}")
    print(f"  engine md5 (stripped)     : {manifest['engine_md5_stripped']}")
    print(f"  runtime zip sha256        : {manifest['runtime_zip_sha256']}")
    print(f"  manifest                  : {out_dir / 'manifest.json'}")
    print(f"  hsl {repos['hsl']['head_short']}  engine {repos['engine']['head_short']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
