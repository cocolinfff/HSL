#!/usr/bin/env python3
"""Build, sign and PROVE provenance for every HAP in one command.

Why this exists
---------------
`build_runtime_hap.py` takes `libgodot.so` from the staged payload directory
(`HSL_PAYLOAD`, default `build/hap-payload`), but nothing ever put a freshly
built engine there. So a default-env build silently packaged whatever engine
happened to be staged weeks earlier -- and because hvigor strips the library
while packaging (`llvm-strip --strip-all`), the md5 inside the HAP matched no
file on disk, so nobody noticed.

That is how a "plan A" runtime HAP was signed, installed, measured and compared
against itself: both runs were the old engine, and the numbers were identical
for the most trivial of reasons.

This script makes that impossible:

  1. the engine build tree must be byte-identical to the engine repo, and both
     worktrees clean (override with --allow-dirty for experiments);
  2. the engine `.so` must be newer than every engine source file, otherwise it
     is stale and the build stops;
  3. the `.so` is staged into the payload and its md5 is printed;
  4. HAPs are built and signed;
  5. every built HAP is opened, its `libs/**/libgodot.so` is extracted, and its
     md5 is compared against `--strip-all` of the staged `.so` (hvigor's own
     transformation). A mismatch is a hard failure.
  6. a manifest records commits, versions and every hash involved.

Usage
-----
    py -3 -I scripts/build_release.py                      # coreclr runtime + launcher
    py -3 -I scripts/build_release.py --skip-sign          # unsigned
    py -3 -I scripts/build_release.py --channel aot        # AOT runtime instead
    py -3 -I scripts/build_release.py --label 20261206-a   # manifest name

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
import tempfile
import time
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

ENGINE_SO = "libgodot.openharmony.template_release.arm64.so"
ENGINE_REPO = Path(r"D:/py/godot-hsl-ohos")
HAP_ENGINE_MEMBER = "libs/arm64-v8a/libgodot.so"
SOURCE_SUFFIX = (".cpp", ".h", ".c", ".hpp", ".inc", ".py", ".gdextension")
SKIP_DIRS = {"bin", ".git", ".sconsdb", "__pycache__"}


def die(msg: str) -> "NoReturn":  # noqa: F821
    print(f"!! {msg}")
    raise SystemExit(1)


def md5_file(path: Path) -> str:
    h = hashlib.md5()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def md5_bytes(data: bytes) -> str:
    return hashlib.md5(data).hexdigest()


def sh(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    print("$ " + " ".join(cmd))
    return subprocess.run(cmd, check=True, **kw)


def git(repo: Path, *args: str) -> str:
    if not (repo / ".git").exists():
        return ""
    out = subprocess.run(["git", "-C", str(repo), *args],
                         capture_output=True, text=True)
    return out.stdout.strip() if out.returncode == 0 else ""


# Files the build itself rewrites (versionCode/versionName). They are generated
# state, not work in progress, so a dirty copy must not block a release build and
# a finished build must leave the tree clean again.
GENERATED = ("launcher/AppScope/app.json5", "runtime-host/AppScope/app.json5")


def restore_generated() -> None:
    for rel in GENERATED:
        if (env.HSL / rel).is_file():
            subprocess.run(["git", "-C", str(env.HSL), "checkout", "--", rel],
                           capture_output=True)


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
        restore_generated()
        paths = dirty_paths(repo)
        dirty = bool(paths)
        info[name] = {
            "path": str(repo),
            "branch": git(repo, "rev-parse", "--abbrev-ref", "HEAD"),
            "head": git(repo, "rev-parse", "HEAD"),
            "dirty": bool(dirty),
        }
        if dirty and not allow_dirty:
            listing = " ".join(paths[:5])
            die(f"{name} worktree is dirty ({repo}): {listing} "
                "-- commit it or pass --allow-dirty")

    check = subprocess.run([sys.executable, "-I", str(env.HSL / "scripts" / "engine_sync.py"), "--quiet"],
                           capture_output=True, text=True)
    if check.returncode != 0:
        print(check.stdout)
        die("engine build tree is not byte-identical to the engine repo "
            "(see scripts/engine_sync.py)")
    return info


def newest_source(engine_src: Path) -> tuple[float, Path]:
    newest, where = 0.0, engine_src
    for root, dirs, files in os.walk(engine_src):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for f in files:
            if not f.endswith(SOURCE_SUFFIX):
                continue
            p = Path(root) / f
            try:
                m = p.stat().st_mtime
            except OSError:
                continue
            if m > newest:
                newest, where = m, p
    return newest, where


def stage_engine() -> dict:
    src = env.ENGINE_SRC / "bin" / ENGINE_SO
    if not src.is_file():
        die(f"engine not built: {src}\n"
            f"   build it in {env.ENGINE_SRC} first (see docs/building.md)")

    newest, where = newest_source(env.ENGINE_SRC)
    if newest and src.stat().st_mtime < newest:
        die(f"engine .so is stale: {src.name} is older than {where}\n"
            "   rebuild the engine before packaging, otherwise the HAP ships the "
            "previous engine")

    dst = env.PAYLOAD / "libgodot.so"
    env.PAYLOAD.mkdir(parents=True, exist_ok=True)
    src_md5 = md5_file(src)
    if dst.is_file() and md5_file(dst) == src_md5:
        print(f"  payload already current: {dst} ({src_md5[:12]})")
    else:
        print(f"  staging {src} -> {dst}")
        shutil.copy2(src, dst)
        print(f"  payload libgodot.so md5={src_md5}")

    others = {}
    for p in sorted(env.PAYLOAD.glob("*.so")):
        if p.name != "libgodot.so":
            others[p.name] = md5_file(p)
    return {"engine_so": str(src), "engine_md5": src_md5,
            "payload": str(dst), "payload_others": others}


def stripped_md5(so: Path) -> str:
    """hvigor strips native libraries while packaging; reproduce it exactly."""
    tool = env.OHOS_SDK / "native" / "llvm" / "bin" / ("llvm-strip.exe" if os.name == "nt" else "llvm-strip")
    if not tool.is_file():
        return ""
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td) / so.name
        shutil.copy2(so, tmp)
        subprocess.run([str(tool), "--strip-all", str(tmp)], check=True,
                       capture_output=True)
        return md5_file(tmp)


def hap_engine_md5(hap: Path) -> str:
    with zipfile.ZipFile(hap) as z:
        names = [n for n in z.namelist() if n.endswith("libgodot.so")]
        if not names:
            return ""
        return md5_bytes(z.read(names[0]))


def hap_version(hap: Path) -> dict:
    out = {}
    try:
        with zipfile.ZipFile(hap) as z:
            if "module.json" not in z.namelist():
                return out
            mod = json.loads(z.read("module.json"))
            app = mod.get("app", {})
            out["versionCode"] = app.get("versionCode")
            out["versionName"] = app.get("versionName")
            out["bundleName"] = app.get("bundleName")
    except Exception:
        pass
    return out


def sign(hap: Path, bundle: str) -> Path:
    pwd = os.environ.get("HOKIT_P12_PWD", "")
    if not pwd:
        die("HOKIT_P12_PWD is not set; cannot sign (use --skip-sign to skip)")
    profile = env.HSL_BUILD.parent / "hokit-provision" / f"{bundle}.p7b"
    cmd = [sys.executable, "-I", str(env.HSL / "scripts" / "sign_hap_hokit.py"),
           "--hap", str(hap), "--bundle", bundle]
    if profile.is_file():
        cmd += ["--profile", str(profile)]
    sh(cmd, env={**os.environ, "HOKIT_P12_PWD": pwd})
    return hap.with_name(hap.stem + "-hokit-signed.hap")


def verify(hap: Path, engine_md5: str) -> dict:
    want = stripped_md5(env.PAYLOAD / "libgodot.so")
    got = hap_engine_md5(hap)
    entry = {"hap": str(hap), "size": hap.stat().st_size,
             "engine_md5_stripped": got, "engine_in_hap": got == want,
             "source_engine_md5": engine_md5}
    entry.update(hap_version(hap))
    if got and not entry["engine_in_hap"]:
        die(f"{hap.name} contains engine {got[:12]}, expected {want[:12]} -- "
            "the packaged engine is not the one just built")
    return entry


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--channel", choices=("coreclr", "aot"), default="coreclr")
    ap.add_argument("--label", default="")
    ap.add_argument("--skip-sign", action="store_true")
    ap.add_argument("--skip-engine-stage", action="store_true")
    ap.add_argument("--allow-dirty", action="store_true")
    args = ap.parse_args()
    label = args.label or time.strftime("%Y%m%d-%H%M%S")

    print(f"== build_release {label} (channel={args.channel})")
    repos = check_repos(args.allow_dirty)
    engine = {} if args.skip_engine_stage else stage_engine()
    if args.skip_engine_stage:
        print("  engine staging skipped on request")

    runtime_hap = None
    sh([sys.executable, "-I", str(env.HSL / "scripts" / "build_runtime_hap.py"),
        "--channel", args.channel])
    candidates = sorted((env.HSL_BUILD / "runtime-app" / args.channel).glob("*-unsigned.hap"))
    if not candidates:
        die("runtime HAP build produced nothing")
    runtime_hap = candidates[-1]

    sh([sys.executable, "-I", str(env.HSL / "scripts" / "build_launcher.py"),
        "--with-devhost", "--packed-engine"])
    launcher_dir = env.LAUNCHER_OUT
    launcher_candidates = sorted(launcher_dir.glob("hsl-shell-unsigned.hap"))
    if not launcher_candidates:
        die(f"launcher HAP build produced nothing in {launcher_dir}")
    launcher_hap = launcher_candidates[-1]

    bundles = {runtime_hap: f"com.sts2ohos.hsl.runtime.{args.channel}",
               launcher_hap: "com.sts2ohos.hsl"}
    results = []
    for hap, bundle in bundles.items():
        signed = hap
        if not args.skip_sign:
            signed = sign(hap, bundle)
        results.append(verify(signed, engine.get("engine_md5", "")))
        if signed != hap:
            results.append(verify(hap, engine.get("engine_md5", "")))

    restore_generated()
    out_dir = env.HSL_BUILD.parent / "release" / label
    out_dir.mkdir(parents=True, exist_ok=True)
    manifest = {"label": label, "channel": args.channel,
                "created": time.strftime("%Y-%m-%dT%H:%M:%S"),
                "repos": repos, "engine": engine, "haps": results}
    (out_dir / "manifest.json").write_text(
        json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    print("\n== verified")
    for r in results:
        print("  %-58s %s" % (Path(r["hap"]).name,
                              "engine OK" if r["engine_in_hap"] else "no engine"))
    print(f"  manifest: {out_dir / 'manifest.json'}")
    print(f"  engine:   {engine.get('engine_md5', 'n/a')[:12]}  "
          f"hsl {repos['hsl']['head'][:8]}  engine {repos['engine']['head'][:8]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
