#!/usr/bin/env python3
"""Build the Phase-0 probe HAP (CoreCLR + Harmony on device).

    py -3 -I HSL/scripts/build_probe.py [--skip-managed] [--skip-native]

Output: build/hsl/probe/hap/entry-default-unsigned.hap
Sign it with HoKit (bundled debug profile is bundle-bound) before installing,
see HSL/README.md.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

PROJECT = env.HSL / "loader" / "probe"
HAP = PROJECT / "entry" / "build" / "default" / "outputs" / "default" / "entry-default-unsigned.hap"
OUT = env.PROBE_OUT


def run(cmd: list, cwd: Path | None = None, env_extra: dict | None = None) -> None:
    print("  $ " + " ".join(str(c) for c in cmd))
    e = None
    if env_extra:
        e = dict(os.environ)
        e.update(env_extra)
    r = subprocess.run([str(c) for c in cmd], cwd=str(cwd) if cwd else None, env=e)
    if r.returncode != 0:
        sys.exit(f"!! command failed ({r.returncode})")


def copy_if_different(src: Path, dst: Path) -> None:
    if dst.is_file() and dst.stat().st_size == src.stat().st_size:
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)


def build_managed() -> Path:
    steam = env.STS2_DIR / "data_sts2_windows_x86_64"
    libs = PROJECT / "managed" / "libs"
    libs.mkdir(parents=True, exist_ok=True)
    for name in ("0Harmony.dll", "MonoMod.Backports.dll", "MonoMod.ILHelpers.dll"):
        src = steam / name
        if not src.is_file():
            sys.exit(f"!! {src} missing (set STS2_DIR in hsl.env, docs/building.md 1)")
        copy_if_different(src, libs / name)

    out = OUT / "managed"
    if out.is_dir():
        shutil.rmtree(out)
    run(["dotnet", "build", PROJECT / "managed" / "HslProbe.csproj",
         "-c", "Release", "-o", out, "--nologo", "-v", "quiet"])
    dll = out / "HslProbe.dll"
    if not dll.is_file():
        sys.exit("!! HslProbe.dll not produced")
    print(f"  managed: {dll} ({dll.stat().st_size/1024:.0f} KB)")
    return out


# A probe needs CoreCLR + what HslProbe/0Harmony actually touch, not all 171
# framework assemblies. Shipping the full BCL was 67 MB of stored HAP entries.
MANAGED = [
    # core runtime
    "System.Private.CoreLib.dll", "mscorlib.dll", "netstandard.dll",
    "System.dll", "System.Core.dll",
    "System.Runtime.dll", "System.Runtime.Extensions.dll",
    "System.Runtime.InteropServices.dll",
    "System.Runtime.InteropServices.RuntimeInformation.dll",
    "System.Runtime.CompilerServices.Unsafe.dll", "System.Runtime.Loader.dll",
    "System.ValueTuple.dll",
    # collections / linq / memory
    "System.Collections.dll", "System.Collections.Concurrent.dll",
    "System.Collections.NonGeneric.dll", "System.Collections.Specialized.dll",
    "System.Linq.dll", "System.Linq.Expressions.dll", "System.Linq.Queryable.dll",
    "System.Linq.Parallel.dll", "System.Memory.dll", "System.Buffers.dll",
    "System.Numerics.Vectors.dll", "System.ObjectModel.dll",
    "System.Dynamic.Runtime.dll",
    # reflection (Harmony / PatchAll)
    "System.Reflection.dll", "System.Reflection.Primitives.dll",
    "System.Reflection.Extensions.dll", "System.Reflection.Metadata.dll",
    "System.Reflection.TypeExtensions.dll", "System.Reflection.Emit.dll",
    "System.Reflection.Emit.ILGeneration.dll",
    "System.Reflection.Emit.Lightweight.dll",
    # text / console / diagnostics
    "System.Console.dll", "System.Text.Encoding.dll",
    "System.Text.Encoding.Extensions.dll", "System.Text.RegularExpressions.dll",
    "System.Diagnostics.Debug.dll", "System.Diagnostics.StackTrace.dll",
    "System.Diagnostics.Tracing.dll", "System.Private.Uri.dll",
    "System.ComponentModel.dll", "System.ComponentModel.Primitives.dll",
    "System.ComponentModel.TypeConverter.dll",
    "System.Runtime.Serialization.Primitives.dll",
    # threading
    "System.Threading.dll", "System.Threading.Thread.dll",
    "System.Threading.ThreadPool.dll", "System.Threading.Tasks.dll",
    "System.Threading.Tasks.Extensions.dll", "System.Threading.Timer.dll",
    "System.Threading.Channels.dll", "System.Threading.Overlapped.dll",
    # Harmony runtime deps
    "0Harmony.dll", "MonoMod.Backports.dll", "MonoMod.ILHelpers.dll",
]


def gzip_file(src: Path, dst: Path) -> None:
    import gzip
    with src.open("rb") as r, gzip.open(dst, "wb", compresslevel=9) as w:
        shutil.copyfileobj(r, w)


def stage_managed_payload(managed_out: Path) -> None:
    raw = PROJECT / "entry" / "src" / "main" / "resources" / "rawfile" / "dotnet"
    if raw.is_dir():
        shutil.rmtree(raw)
    raw.mkdir(parents=True)

    sources = {}
    for dll in (env.RUNTIME / "managed").glob("*.dll"):
        sources[dll.name] = dll
    for dll in managed_out.glob("*.dll"):
        sources[dll.name] = dll
    for name in ("0Harmony.dll", "MonoMod.Backports.dll", "MonoMod.ILHelpers.dll"):
        p = PROJECT / "managed" / "libs" / name
        if p.is_file():
            sources[name] = p

    n = 0
    missing = []
    total_raw = 0
    for name in MANAGED:
        src = sources.get(name)
        if src is None:
            missing.append(name)
            continue
        gzip_file(src, raw / (name + ".gz"))
        total_raw += src.stat().st_size
        n += 1
    size = sum(f.stat().st_size for f in raw.iterdir())
    print(f"  rawfile/dotnet: {n} gz files, {total_raw/1e6:.1f} MB raw -> {size/1e6:.1f} MB stored")
    if missing:
        print("  missing managed inputs: " + ", ".join(missing))


def stage_libs() -> None:
    libs = PROJECT / "entry" / "libs" / "arm64-v8a"
    if libs.is_dir():
        shutil.rmtree(libs)
    libs.mkdir(parents=True)

    native = env.RUNTIME / "native"
    # hostfxr/hostpolicy, standalone GC and the DAC/dbi/trace providers are not
    # used by a direct coreclr_initialize; dropping them saves ~9 MB.
    NATIVE = ["libcoreclr.so", "libclrjit.so", "libSystem.Native.so",
              "libSystem.Globalization.Native.so",
              "libSystem.Security.Cryptography.Native.OpenSsl.so",
              "libSystem.IO.Compression.Native.so"]
    for name in NATIVE:
        src = native / name
        if src.is_file():
            copy_if_different(src, libs / name)
    # Loader test payloads: a real GDExtension-shaped library and a tiny TLS
    # probe, so the runtime-pack path can be exercised without shipping 220 MB.
    extra = [
        (env.PAYLOAD / "libspine_godot.android.template_release.arm64.so",
         "libspine_godot.android.template_release.arm64.so"),
        (env.HSL / "loader" / "probe" / "prebuilt" / "libtlsprobe.so", "libtlsprobe.so"),
        (env.BUILD / "syslibs" / "libc++_shared.so", "libc++_shared.so"),
        # Engine image: only needed to prove the loader can map it; skipped when
        # the payload has not been staged (keep the probe small by default).
        (env.PAYLOAD / "libgodot.so", "libgodot.so"),
    ]
    for src, name in extra:
        if src.is_file():
            copy_if_different(src, libs / name)

    for so in (env.HSL_BUILD / "shim").glob("*.so*"):
        if so.is_file() and so.suffix in (".so", ".1", ".6"):
            copy_if_different(so, libs / so.name)
    musl = env.HSL_BUILD / "shim" / "musl"
    for name in ("libstdc++.so.6", "libgcc_s.so.1"):
        src = musl / name
        if not src.is_file():
            sys.exit(f"!! {src} missing -- run HSL/scripts/build_shims.py")
        copy_if_different(src, libs / name)
    total = sum(f.stat().st_size for f in libs.iterdir())
    print(f"  libs/arm64-v8a: {len(list(libs.iterdir()))} files, {total/1e6:.1f} MB")


def prepare_project() -> None:
    poc = env.ROOT / "host-template"
    alt = env.HOST_TEMPLATE
    if alt and not (poc / "build-profile.json5").is_file():
        poc = alt
        print(f"  host template: {poc}")
    for name in ("package.json", ".npmrc", "hvigorfile.ts", "build-profile.json5"):
        if (poc / name).is_file():
            copy_if_different(poc / name, PROJECT / name)
    copy_if_different(poc / "hvigor" / "hvigor-config.json5", PROJECT / "hvigor" / "hvigor-config.json5")
    env.write_local_properties(PROJECT)

    nm_src, nm_dst = poc / "node_modules", PROJECT / "node_modules"
    marker = Path("@ohos/hvigor/src/base/boot/hooks/exit.js")
    if nm_src.is_dir() and not (nm_dst / marker).is_file():
        if nm_dst.exists():
            shutil.rmtree(nm_dst)
        shutil.copytree(nm_src, nm_dst)
        print("  node_modules reused from poc/host")

    # ArkTS type package for libhslprobe.so.
    types = PROJECT / "entry" / "src" / "main" / "cpp" / "types" / "libhslprobe"
    dst = PROJECT / "entry" / "oh_modules" / "libhslprobe.so"
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(types, dst)

    ver = env.bump_versions("probe")
    app = PROJECT / "AppScope" / "app.json5"
    s = app.read_text(encoding="utf-8")
    s = re.sub(r'"bundleName": "[^"]*"', f'"bundleName": "{env.BUNDLE_PROBE}"', s)
    s = re.sub(r'"versionCode": \d+', f'"versionCode": {ver["probe"]}', s)
    s = re.sub(r'"versionName": "[^"]*"', f'"versionName": "7.0.{ver["probe"] - env.VERSION_CODE}-hslprobe"', s)
    app.write_text(s, encoding="utf-8")
    print(f"  bundle={env.BUNDLE_PROBE} versionCode={ver['probe']}")


def build_hap() -> None:
    hvigor = PROJECT / "node_modules" / "@ohos" / "hvigor" / "bin" / "hvigor.js"
    if not hvigor.is_file():
        sys.exit(f"!! {hvigor} missing")
    run([env.NODE, hvigor, "assembleHap", "-p", "product=default", "-p", "buildMode=debug", "--no-daemon"],
        cwd=PROJECT,
        env_extra={
            "DEVECO_SDK_HOME": str(env.deveco_sdk_home()),
            "OHOS_BASE_SDK_HOME": str(env.OHOS_SDK.parent),
            "PATH": str(env.HOST_JDK) + ";" + os.environ.get("PATH", ""),
        })
    if not HAP.is_file():
        sys.exit(f"!! {HAP} not produced")
    OUT.mkdir(parents=True, exist_ok=True)
    final = OUT / "hsl-probe-unsigned.hap"
    shutil.copyfile(HAP, final)
    print(f"\n  {final} ({final.stat().st_size/1e6:.1f} MB)")


def main() -> int:
    args = sys.argv[1:]
    if "--skip-native" not in args:
        run([sys.executable, "-I", env.HSL / "scripts" / "build_shims.py"])
    managed = build_managed()
    stage_managed_payload(managed)
    stage_libs()
    prepare_project()
    build_hap()
    return 0


if __name__ == "__main__":
    sys.exit(main())
