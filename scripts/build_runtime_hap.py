#!/usr/bin/env python3
"""Build a standalone runtime app HAP (one bundle per channel).

The runtime app owns the engine: libgodot.so is linked into its `entry` module
and loaded by the system linker, so no CFI-shadow/custom-loader workarounds are
needed. Channels differ only in bundle name, payload and versionCode:

    py -3 -I scripts/build_runtime_hap.py --channel aot
    py -3 -I scripts/build_runtime_hap.py --channel coreclr

For `coreclr` the staged `build/hsl/dotnet/` directory is copied verbatim into
`entry/libs/arm64-v8a/` (managed assemblies *and* the already DT_NEEDED-patched
natives) and every shared object in that directory is re-checked for
`libc.musl-aarch64.so.1` / RPATH before hvigor runs. Nothing is ever copied from
`build/hsl/runtime/native/` on top of it - that copy is what silently restored
the musl soname.

Output: build/hsl/runtime-app/<channel>/hsl-runtime-<channel>-unsigned.hap
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402
import _hslbin as binlib  # noqa: E402

PROJECT = env.HSL / "runtime-host"
OUT = env.HSL_BUILD / "runtime-app"
RAWFILE = PROJECT / "entry" / "src" / "main" / "resources" / "rawfile"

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

# Every native .NET library the coreclr channel loads. They are NOT copied from
# the payload/runtime dirs: the only source is the staged build/hsl/dotnet
# directory, whose `*.so*` all went through the DT_NEEDED rewrite in
# stage_dotnet.py. Copying the unpatched originals over them is exactly the bug
# that made every libcoreclr dlopen fail.
DOTNET_LIBS = [
    "libhostfxr.so", "libhostpolicy.so", "libcoreclr.so", "libclrjit.so",
    "libclrgc.so", "libclrgcexp.so", "libmscordaccore.so", "libmscordbi.so",
    "libSystem.Native.so", "libSystem.IO.Compression.Native.so",
    "libSystem.Net.Security.Native.so",
    "libSystem.Security.Cryptography.Native.OpenSsl.so",
    # The crypto shim dlopens these by soname; without an OpenSSL 3 pair it
    # aborts with "No usable version of libssl was found".
    "libcrypto.so.3", "libssl.so.3",
    "libSystem.Globalization.Native.so",
    # MonoMod/Harmony exception helper, extracted from 0Harmony.dll by stage_dotnet.
    "libmm_exhelper.so",
    "libstdc++.so.6", "libgcc_s.so.1",
]
# libcoreclrtraceptprovider.so is deliberately not shipped: it needs
# liblttng-ust.so.0, which has no Bionic port, and only the diagnostics server
# loads it (DOTNET_EnableDiagnostics=0).
DOTNET_SKIP = {"libcoreclrtraceptprovider.so"}

# Per-channel branding. The hvigor project is shared by every channel, so
# prepare() rewrites the display strings and icons in place before each build
# (exactly like app.json5 below). Icon sources live in runtime-host/channel-assets/
# and are produced by channel-assets/generate.py.
CHANNEL_BRANDING = {
    "aot": ("HSL 运行时 AOT", "HSL 稳定版游戏运行时（NativeAOT）"),
    "coreclr": ("HSL 运行时 CoreCLR", "HSL 测试版游戏运行时（CoreCLR / DLL Mod）"),
    "beta": ("HSL 运行时 Beta", "HSL 预发布游戏运行时（Beta）"),
}

CHANNELS = {
    # channel: (bundle suffix, ships the managed .NET payload)
    "aot": ("aot", False),
    # Every .NET native goes into the HAP libs directory: OHOS only lets an app
    # dlopen from its own libs dir (or system dirs), never from its data dir.
    "coreclr": ("coreclr", True),
    "beta": ("beta", True),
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
    """Copy unless the destination already has identical *content*.

    The DT_NEEDED rewrite in stage_dotnet.py edits `.dynstr` in place, so a
    patched and an unpatched library have exactly the same size - comparing
    `st_size` alone silently keeps the stale copy in the HAP.
    """
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_file() and dst.stat().st_size == src.stat().st_size:
        if sha256_file(dst) == sha256_file(src):
            return
    shutil.copyfile(src, dst)


def update_strings(path: Path, values: dict[str, str]) -> None:
    """Set `values` on the matching entries of an OHOS string.json (in place)."""
    if not path.is_file():
        sys.exit(f"!! {path} missing")
    doc = json.loads(path.read_text(encoding="utf-8"))
    entries = doc.get("string", [])
    for entry in entries:
        name = entry.get("name")
        if name in values:
            entry["value"] = values[name]
    # newline="" keeps LF (`.gitattributes`: *.json text eol=lf) on Windows too.
    text: str = json.dumps(doc, ensure_ascii=False, indent=2) + chr(10)
    path.write_text(text, encoding="utf-8", newline="")


def apply_channel_branding(channel: str) -> None:
    """Give the channel its own app name, description and icons.

    Without this both runtime HAPs install as "HSL" with the Launcher icon, which
    is indistinguishable on the desktop, in the taskbar, in HoKit and in the app
    manager. Icons are the pre-generated per-channel PNGs so the packaged bytes
    are stable and inspectable.
    """
    name, desc = CHANNEL_BRANDING[channel]
    src = PROJECT / "channel-assets" / channel
    targets = (
        (PROJECT / "AppScope" / "resources" / "base" / "media", ("app_icon.png",)),
        (PROJECT / "entry" / "src" / "main" / "resources" / "base" / "media",
         ("app_icon.png", "startIcon.png")),
    )
    for dst_dir, files in targets:
        for fname in files:
            icon = src / fname
            if not icon.is_file():
                sys.exit(f"!! {icon} missing -- run runtime-host/channel-assets/generate.py")
            copy_if_different(icon, dst_dir / fname)
    update_strings(PROJECT / "AppScope" / "resources" / "base" / "element" / "string.json",
                   {"app_name": name})
    update_strings(PROJECT / "entry" / "src" / "main" / "resources" / "base" / "element" / "string.json",
                   {"app_name": name, "module_desc": desc})
    print(f"  branding    {name}  ({desc})")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def verify_native_payload(libs: Path) -> None:
    """Last gate before hvigor: no HAP lib may still need musl or a stray RPATH."""
    problems: list[str] = []
    for so in binlib.so_files(libs):
        bad, notes = binlib.elf_gate_file(so)
        problems += bad
        for note in notes:
            print(f"  -- {note}")
    if problems:
        sys.exit("!! unshippable native libs:\n   " + "\n   ".join(problems))


def bump(channel: str) -> int:
    f = env.HSL_BUILD / "versions-runtime.json"
    data = json.loads(f.read_text(encoding="utf-8")) if f.is_file() else {}
    top = [1_000_000] + [int(v) for v in data.values()]
    data[channel] = max(top) + 1
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(json.dumps(data, indent=2), encoding="utf-8")
    return data[channel]


def prepare(channel: str, version_code: int) -> None:
    suffix, _wants_dotnet = CHANNELS[channel]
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

    # Distinct label + icon per channel: the desktop/taskbar/app-manager entry
    # must not look like the Launcher, and AOT/CoreCLR must differ from each other.
    apply_channel_branding(channel)

    # Engine libs live in the module's libs directory. Only ENGINE_LIBS here:
    # the .NET natives come from build/hsl/dotnet in stage_dotnet_payload(), so
    # nothing can overwrite their DT_NEEDED rewrite with an unpatched original.
    libs = PROJECT / "entry" / "libs" / "arm64-v8a"
    if libs.is_dir():
        shutil.rmtree(libs)
    libs.mkdir(parents=True)
    total = 0
    for name in ENGINE_LIBS:
        src = env.PAYLOAD / name
        if not src.is_file():
            src = env.RUNTIME / "native" / name
        if not src.is_file():
            print(f"  !! missing {name}")
            continue
        copy_if_different(src, libs / name)
        total += src.stat().st_size
    print(f"  libs: {len(list(libs.iterdir()))} files, {total / 1e6:.1f} MB")


def purge_stale_rawfile() -> None:
    """Drop the payload leftovers older builds unpacked into rawfile/.

    The coreclr payload ships in libs/ now (hsl_extract_dotnet() is gone), so a
    stale resources/rawfile/dotnet tree or its `dotnet.version` marker would
    only bloat the HAP and confuse the next reader.
    """
    raw = RAWFILE / "dotnet"
    if raw.is_dir():
        shutil.rmtree(raw)
        print(f"  removed stale {raw.relative_to(PROJECT)}")
    marker = RAWFILE / "dotnet.version"
    if marker.is_file():
        marker.unlink()
        print(f"  removed stale {marker.relative_to(PROJECT)}")


def stage_dotnet_payload(channel: str, libs: Path) -> None:
    """Ship the whole self-contained .NET layout in the HAP libs directory.

    OHOS only lets an app dlopen from its own libs dir, and hostfxr expects the
    runtime next to the app assembly, so managed dlls and native libs must share
    that directory. `build/hsl/dotnet` is the single source of truth: its .so
    files already carry the DT_NEEDED rewrite, so nothing else may be copied
    over them here.
    """
    purge_stale_rawfile()
    _suffix, wants_dotnet = CHANNELS[channel]
    if not wants_dotnet:
        return
    src = env.HSL_BUILD / "dotnet"
    if not src.is_dir():
        sys.exit("!! build/hsl/dotnet missing; run scripts/stage_dotnet.py first")
    total = count = 0
    for f in sorted(src.iterdir()):
        if not f.is_file() or f.name in DOTNET_SKIP:
            continue
        copy_if_different(f, libs / f.name)
        total += f.stat().st_size
        count += 1
    print(f"  dotnet payload: {count} files, {total / 1e6:.1f} MB -> libs/arm64")

    missing = [n for n in DOTNET_LIBS if not (libs / n).is_file()]
    if missing:
        sys.exit("!! staged dotnet payload lacks " + ", ".join(missing)
                 + "; re-run scripts/stage_dotnet.py")


def build(store_dir: Path | None, mode: str = "debug") -> Path:
    hvigor = PROJECT / "node_modules" / "@ohos" / "hvigor" / "bin" / "hvigor.js"
    if not hvigor.is_file():
        sys.exit("!! node_modules missing; set HSL_HOST_TEMPLATE to an existing project")
    cmd = [env.NODE, hvigor, "assembleHap", "-p", "product=default", "-p", f"buildMode={mode}", "--no-daemon"]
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
    ap.add_argument("--release", action="store_true",
                    help="build in release mode (debug:false) for 发布证书 signing")
    ap.add_argument("--out-dir", type=Path, default=None,
                    help="override the output directory (default build/runtime-app)")
    args = ap.parse_args()

    code = bump(args.channel)
    prepare(args.channel, code)
    libs = PROJECT / "entry" / "libs" / "arm64-v8a"
    stage_dotnet_payload(args.channel, libs)
    verify_native_payload(libs)
    hap = build(args.store_dir, "release" if args.release else "debug")
    target_dir = (args.out_dir or OUT) / args.channel
    target_dir.mkdir(parents=True, exist_ok=True)
    suffix = "-release" if args.release else ""
    dst = target_dir / f"hsl-runtime-{args.channel}{suffix}-unsigned.hap"
    shutil.copyfile(hap, dst)
    print(f"  {dst} ({dst.stat().st_size / 1e6:.1f} MB)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
