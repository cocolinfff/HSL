#!/usr/bin/env python3
"""Stage the .NET payload used by the CoreCLR runtime channel.

The game assemblies are plain IL, so the Windows Steam build can be paired with
an arm64 CoreCLR (built by loader/coreclr/ohos-coreclr.patch). This script
merges three sources into one self-contained layout:

    framework dlls  build/hsl/runtime/managed   (System.*, mscorlib, ...)
    game dlls       build/managed-game          (sts2.*, GodotSharp, Harmony)
    native libs     build/hsl/runtime/native    (libcoreclr, libhostfxr, ...)

    py -3 -I scripts/stage_dotnet.py [--out build/hsl/dotnet]

`build_runtime_hap.py --channel coreclr` then ships it as rawfile and the
runtime app extracts it to its sandbox on first launch.
"""
from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

NATIVE_IN_DOTNET = [
    "libhostfxr.so",
    "libhostpolicy.so",
    "libcoreclr.so",
    "libclrjit.so",
    "libclrgc.so",
    "libclrgcexp.so",
    "libSystem.Native.so",
    "libSystem.IO.Compression.Native.so",
    "libSystem.Net.Security.Native.so",
    "libSystem.Security.Cryptography.Native.OpenSsl.so",
    "libSystem.Globalization.Native.so",
    # Alpine's C++ runtime: the CoreCLR build links against libstdc++ and its
    # NEEDED names were rewritten from libc.musl-aarch64.so.1 to libc.so.
    "libstdc++.so.6",
    "libgcc_s.so.1",
]


def copy_tree(src: Path, dst: Path) -> int:
    n = 0
    for f in sorted(src.iterdir()):
        if not f.is_file():
            continue
        shutil.copyfile(f, dst / f.name)
        n += 1
    return n


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=env.HSL_BUILD / "dotnet")
    args = ap.parse_args()
    out: Path = args.out

    # Official arm64 runtime pack (managed assemblies are ReadyToRun images for
    # the target RID, so the win-x64 ones from Steam cannot be used).
    framework = env.HSL_BUILD / "fx-arm64" / "managed"
    native = env.HSL_BUILD / "runtime" / "native"
    game = env.BUILD / "managed-game"
    for d in (framework, native, game):
        if not d.is_dir():
            sys.exit(f"!! {d} missing")

    if out.is_dir():
        shutil.rmtree(out)
    out.mkdir(parents=True)

    nf = copy_tree(framework, out)
    # libSystem.* / createdump come from the same arm64 pack.
    fxn = env.HSL_BUILD / "fx-arm64" / "native"
    if fxn.is_dir():
        copy_tree(fxn, out)
    # The patched CoreCLR (NUMA/write-barrier/musl fixes) must win over the
    # pristine one from the pack, and libstdc++/libgcc come from here as well.
    copy_tree(native, out)
    ng = copy_tree(game, out)  # game files win on conflicts
    # Native libraries are NOT part of the extracted payload: OHOS' linker
    # namespaces refuse dlopen() from the app data directory, so they ship in the
    # HAP libs directory instead (build_runtime_hap.py copies them there).
    nn = 0

    total = sum(f.stat().st_size for f in out.iterdir() if f.is_file())
    print(f"  framework {nf} files, game {ng} files, native {nn} libs")
    print(f"  {out} ({total / 1e6:.1f} MB)")

    # Sanity: a self-contained layout needs these.
    for name in ("sts2.runtimeconfig.json", "sts2.deps.json", "libhostfxr.so", "libcoreclr.so"):
        if not (out / name).is_file():
            print(f"  !! missing {name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
