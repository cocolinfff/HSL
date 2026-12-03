#!/usr/bin/env python3
"""Build a standalone runtime app HAP (one bundle per channel).

The runtime app owns the engine: libgodot.so is linked into its `entry` module
and loaded by the system linker, so no CFI-shadow/custom-loader workarounds are
needed. Channels differ only in bundle name, payload and versionCode:

    py -3 -I scripts/build_runtime_hap.py --channel aot
    py -3 -I scripts/build_runtime_hap.py --channel coreclr   # later

Output: build/hsl/runtime/<channel>/hsl-runtime-<channel>-unsigned.hap
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

PROJECT = env.HSL / "runtime-host"
OUT = env.HSL_BUILD / "runtime-app"

# Engine libraries staged into the HAP: they are loaded by the system linker or
# by the engine's own dlopen from the HAP libs directory.
ENGINE_LIBS = [
    "libgodot.so",
    "libGodotFmod.android.template_release.arm64.so",
    "libfmod.so",
    "libfmodstudio.so",
    "libspine_godot.android.template_release.arm64.so",
    "sts2.so",
]

CHANNELS = {
    # channel: (bundle suffix, extra native libs)
    "aot": ("aot", []),
    # Every .NET native goes into the HAP libs directory: OHOS only lets an app
    # dlopen from its own libs dir (or system dirs), never from its data dir.
    "coreclr": ("coreclr", [
        "libhostfxr.so", "libhostpolicy.so", "libcoreclr.so", "libclrjit.so",
        "libclrgc.so", "libclrgcexp.so", "libmscordaccore.so", "libmscordbi.so",
        "libcoreclrtraceptprovider.so",
        "libSystem.Native.so", "libSystem.IO.Compression.Native.so",
        "libSystem.Net.Security.Native.so",
        "libSystem.Security.Cryptography.Native.OpenSsl.so",
        "libSystem.Globalization.Native.so",
        "libstdc++.so.6", "libgcc_s.so.1",
    ]),
    "beta": ("beta", []),
}


def run(cmd: list[str], cwd: Path | None = None, env_extra: dict | None = None) -> None:
    print("  $ " + " ".join(str(c) for c in cmd))
    e = dict(os.environ)
    if env_extra:
        e.update(env_extra)
    r = subprocess.run([str(c) for c in cmd], cwd=str(cwd) if cwd else None, env=e)
    if r.returncode != 0:
        sys.exit(f"!! command failed ({r.returncode})")


def copy_if_different(src: Path, dst: Path) -> None:
    if dst.is_file() and dst.stat().st_size == src.stat().st_size:
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)


def bump(channel: str) -> int:
    f = env.HSL_BUILD / "versions-runtime.json"
    data = json.loads(f.read_text(encoding="utf-8")) if f.is_file() else {}
    top = [1_000_000] + [int(v) for v in data.values()]
    data[channel] = max(top) + 1
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(json.dumps(data, indent=2), encoding="utf-8")
    return data[channel]


def prepare(channel: str, version_code: int) -> None:
    suffix = CHANNELS[channel][0]
    bundle = f"{env.BUNDLE_LAUNCHER}.runtime.{suffix}"

    # hvigor scaffolding from the shared template.
    poc = env.ROOT / "host-template"
    alt = os.environ.get("HSL_HOST_TEMPLATE")
    if alt and not (poc / "build-profile.json5").is_file():
        poc = Path(alt)
        print(f"  host template: {poc}")
    for name in ("package.json", ".npmrc", "local.properties", "hvigorfile.ts"):
        if (poc / name).is_file():
            copy_if_different(poc / name, PROJECT / name)
    if (poc / "hvigor" / "hvigor-config.json5").is_file():
        copy_if_different(poc / "hvigor" / "hvigor-config.json5", PROJECT / "hvigor" / "hvigor-config.json5")

    nm_src, nm_dst = poc / "node_modules", PROJECT / "node_modules"
    marker = Path("@ohos/hvigor/src/base/boot/hooks/exit.js")
    if nm_src.is_dir() and not (nm_dst / marker).is_file():
        if nm_dst.exists():
            shutil.rmtree(nm_dst)
        shutil.copytree(nm_src, nm_dst)
        print("  node_modules reused")

    app = PROJECT / "AppScope" / "app.json5"
    s = app.read_text(encoding="utf-8")
    s = re.sub(r'"bundleName": "[^"]*"', f'"bundleName": "{bundle}"', s)
    s = re.sub(r'"versionCode": \d+', f'"versionCode": {version_code}', s)
    s = re.sub(r'"versionName": "[^"]*"', f'"versionName": "1.0.{version_code - 1_000_000}"', s)
    app.write_text(s, encoding="utf-8")
    print(f"  bundle={bundle} versionCode={version_code}")

    # Engine libs (and the payload) live in the module's libs directory.
    libs = PROJECT / "entry" / "libs" / "arm64-v8a"
    if libs.is_dir():
        shutil.rmtree(libs)
    libs.mkdir(parents=True)
    names = list(ENGINE_LIBS) + CHANNELS[channel][1]
    total = 0
    for name in names:
        src = env.PAYLOAD / name
        if not src.is_file():
            src = env.RUNTIME / "native" / name
        if not src.is_file():
            print(f"  !! missing {name}")
            continue
        copy_if_different(src, libs / name)
        total += src.stat().st_size
    print(f"  libs: {len(list(libs.iterdir()))} files, {total / 1e6:.1f} MB")


def stage_dotnet_payload(channel: str, libs: Path) -> None:
    """Ship the whole self-contained .NET layout in the HAP libs directory.

    OHOS only lets an app dlopen from its own libs dir, and hostfxr expects the
    runtime next to the app assembly, so managed dlls and native libs must share
    that directory.
    """
    raw = PROJECT / "entry" / "src" / "main" / "resources" / "rawfile" / "dotnet"
    if raw.is_dir():
        shutil.rmtree(raw)
    if channel not in ("coreclr", "beta"):
        return
    src = env.HSL_BUILD / "dotnet"
    if not src.is_dir():
        sys.exit("!! build/hsl/dotnet missing; run scripts/stage_dotnet.py first")
    native = env.HSL_BUILD / "runtime" / "native"
    total = 0
    count = 0
    for f in sorted(src.iterdir()):
        if not f.is_file():
            continue
        shutil.copyfile(f, libs / f.name)
        total += f.stat().st_size
        count += 1
    # Native .NET runtime goes to the same directory for the same reason.
    for f in sorted(native.glob("*.so*")):
        dst = libs / f.name
        if dst.is_file():
            continue
        shutil.copyfile(f, dst)
        total += f.stat().st_size
        count += 1
    print(f"  dotnet payload: {count} files, {total / 1e6:.1f} MB -> libs/arm64")


def build(store_dir: Path | None) -> Path:
    hvigor = PROJECT / "node_modules" / "@ohos" / "hvigor" / "bin" / "hvigor.js"
    if not hvigor.is_file():
        sys.exit("!! node_modules missing; set HSL_HOST_TEMPLATE to an existing project")
    cmd = ["node", hvigor, "assembleHap", "-p", "product=default", "-p", "buildMode=debug", "--no-daemon"]
    if store_dir is not None:
        cmd[4:4] = ["-p", f"storeDir={store_dir}"]
    run(cmd, cwd=PROJECT, env_extra={
        "DEVECO_SDK_HOME": str(env.OHOS_SDK.parent),
        "OHOS_BASE_SDK_HOME": str(env.OHOS_SDK.parent),
        "PATH": str(env.HOST_JDK) + ";" + os.environ.get("PATH", ""),
    })
    hap = PROJECT / "entry" / "build" / "default" / "outputs" / "default" / "entry-default-unsigned.hap"
    if not hap.is_file():
        sys.exit("!! runtime HAP not produced")
    return hap


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--channel", default="aot", choices=sorted(CHANNELS))
    ap.add_argument("--store-dir", type=Path, default=None)
    args = ap.parse_args()

    code = bump(args.channel)
    prepare(args.channel, code)
    stage_dotnet_payload(args.channel, PROJECT / "entry" / "libs" / "arm64-v8a")
    hap = build(args.store_dir)
    target_dir = OUT / args.channel
    target_dir.mkdir(parents=True, exist_ok=True)
    dst = target_dir / f"hsl-runtime-{args.channel}-unsigned.hap"
    shutil.copyfile(hap, dst)
    print(f"  {dst} ({dst.stat().st_size / 1e6:.1f} MB)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
