#!/usr/bin/env python3
"""Extract the official .NET 9 linux-musl-arm64 runtime pack.

The pack is the same RID the whole pipeline targets: its `managed/` BCL is what
`stage_dotnet.py` copies on top of the game's assemblies, and its pristine
`native/` CoreCLR is what the patched build (HSL_CORECLR_NATIVE) wins over.

What you have to download yourself (unsigned, public, no account):

    https://www.nuget.org/packages/Microsoft.NETCore.App.Runtime.linux-musl-arm64/9.0.17
    Microsoft.NETCore.App.Runtime.linux-musl-arm64.9.0.17.nupkg   (~30 MB)

Put it in `downloads/` (git-ignored), then:

    py -3 -I scripts/fetch_runtime.py                    # -> HSL_DOTNET_FX (build/hsl/fx-arm64)
    py -3 -I scripts/fetch_runtime.py --out runtime      # -> build/hsl/runtime (probe layout)
    py -3 -I scripts/fetch_runtime.py --out /tmp/fx      # explicit directory

Layout produced under `<out>` (default `HSL_DOTNET_FX`):

  native/    libcoreclr.so, libclrjit.so, libSystem.*.so, ...   -> HAP libs/arm64-v8a
  managed/   System.*.dll + BCL                                  -> HAP rawfile/dotnet

`--out` accepts an absolute path, or one name relative to `HSL_BUILD`
(`build/hsl`), which is what `runtime` and `fx-arm64` are.
"""
from __future__ import annotations

import argparse
import shutil
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

EXPECTED_VERSION = "9.0.17"
RID = "linux-musl-arm64"
NUPKG = f"Microsoft.NETCore.App.Runtime.{RID}.{EXPECTED_VERSION}.nupkg"
NUGET_URL = (f"https://www.nuget.org/packages/Microsoft.NETCore.App.Runtime.{RID}/"
             f"{EXPECTED_VERSION}")


def resolve_out(raw: str) -> Path:
    """`--out` is a path; a bare name means "one directory under HSL_BUILD"."""
    p = Path(raw).expanduser()
    if p.is_absolute() or len(p.parts) > 1:
        return p
    return env.HSL_BUILD / p


def version_key(p: Path) -> tuple:
    """Numeric components of the file name (9.0.17 -> (9, 0, 17))."""
    return tuple(int(x) for x in p.name.split(".") if x.isdigit())


def find_pack() -> Path:
    downloads = env.ROOT / "downloads"
    pattern = f"microsoft.netcore.app.runtime.{RID}.*.nupkg"
    pkgs = [p for p in downloads.glob(pattern)
            if not p.name.endswith(".symbols.nupkg")]
    if not pkgs:
        sys.exit(
            f"!! no runtime pack in {downloads}\n"
            f"   download {NUPKG}\n"
            f"   from {NUGET_URL}\n"
            "   and drop it in downloads/ (git-ignored); see docs/building.md section 1.2")
    return max(pkgs, key=version_key)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", default=str(env.DOTNET_FX),
                    help=f"target directory (default {env.DOTNET_FX})")
    args = ap.parse_args()
    out = resolve_out(args.out)

    pkg = find_pack()
    print(f"  pack: {pkg.name}")
    if f".{EXPECTED_VERSION}." not in pkg.name:
        print(f"  --  note: expected {EXPECTED_VERSION}; other versions change the "
              "staged BCL (docs/building.md section 1.2 lists the pinned one)")

    native_dst = out / "native"
    managed_dst = out / "managed"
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
            marker = f"runtimes/{RID}/"
            if marker not in name:
                continue
            rest = name.split(marker, 1)[1]
            if rest.startswith("native/"):
                dst = native_dst / Path(rest).name
            elif rest.startswith("lib/net9.0/"):
                dst = managed_dst / Path(rest).name
            else:
                continue
            with z.open(info) as src, dst.open("wb") as fh:
                shutil.copyfileobj(src, fh)
            if rest.startswith("native/"):
                n_native += 1
            else:
                n_managed += 1

    missing = [n for n in ("libcoreclr.so", "libclrjit.so", "libSystem.Native.so")
               if not (native_dst / n).is_file()]
    if missing:
        sys.exit(f"!! pack layout unexpected, missing: {missing}")

    total_n = sum(f.stat().st_size for f in native_dst.iterdir())
    total_m = sum(f.stat().st_size for f in managed_dst.iterdir())
    print(f"  native  {n_native:3d} files {total_n / 1e6:7.1f} MB -> {native_dst}")
    print(f"  managed {n_managed:3d} files {total_m / 1e6:7.1f} MB -> {managed_dst}")
    print(f"  coreclr {native_dst / 'libcoreclr.so'}")
    if out != env.DOTNET_FX:
        print(f"  --  staged into {out}, not HSL_DOTNET_FX ({env.DOTNET_FX}); "
              "set HSL_DOTNET_FX if scripts/stage_dotnet.py should read this tree")
    return 0


if __name__ == "__main__":
    sys.exit(main())
