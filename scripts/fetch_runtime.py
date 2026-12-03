#!/usr/bin/env python3
"""Extract the official .NET 9 linux-musl-arm64 runtime pack for the Phase-0 probe.

The pack is the same RID the AOT pipeline already targets, and it is the
cheapest way to falsify/confirm the two core assumptions of HSL Phase 1:

  * does libcoreclr.so (JIT) initialize inside the OpenHarmony app sandbox?
  * can 0Harmony create a detour on arm64 (needs writable executable memory)?

Layout produced under build/hsl/runtime/:

  native/    libcoreclr.so, libclrjit.so, libSystem.*.so, ...   -> HAP libs/arm64-v8a
  managed/   System.*.dll + BCL                                  -> HAP rawfile/dotnet

Usage:
    py -3 -I HSL/scripts/fetch_runtime.py
"""
from __future__ import annotations

import shutil
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402


def main() -> int:
    pkgs = sorted((env.ROOT / "downloads").glob("microsoft.netcore.app.runtime.linux-musl-arm64.*.nupkg"))
    if not pkgs:
        sys.exit("!! runtime pack not found under downloads/ (need microsoft.netcore.app.runtime.linux-musl-arm64)")
    pkg = max(pkgs, key=lambda p: tuple(int(x) for x in p.stem.split(".")[-3:] if x.isdigit()) or (0,))
    print(f"  pack: {pkg.name}")

    native_dst = env.RUNTIME / "native"
    managed_dst = env.RUNTIME / "managed"
    for d in (native_dst, managed_dst):
        if d.is_dir():
            shutil.rmtree(d)
        d.mkdir(parents=True)

    n_native = n_managed = 0
    with zipfile.ZipFile(pkg) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            name = info.filename
            marker = "runtimes/linux-musl-arm64/"
            if marker not in name:
                continue
            rest = name.split(marker, 1)[1]
            if rest.startswith("native/"):
                dst = native_dst / Path(rest).name
            elif rest.startswith("lib/net9.0/"):
                dst = managed_dst / Path(rest).name
            else:
                continue
            with z.open(info) as src, dst.open("wb") as out:
                shutil.copyfileobj(src, out)
            if rest.startswith("native/"):
                n_native += 1
            else:
                n_managed += 1

    missing = [n for n in ("libcoreclr.so", "libclrjit.so", "libSystem.Native.so") if not (native_dst / n).is_file()]
    if missing:
        sys.exit(f"!! pack layout unexpected, missing: {missing}")

    total_n = sum(f.stat().st_size for f in native_dst.iterdir())
    total_m = sum(f.stat().st_size for f in managed_dst.iterdir())
    print(f"  native  {n_native:3d} files {total_n/1e6:7.1f} MB -> {native_dst}")
    print(f"  managed {n_managed:3d} files {total_m/1e6:7.1f} MB -> {managed_dst}")
    print(f"  coreclr {native_dst/'libcoreclr.so'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
