#!/usr/bin/env python3
"""Stage the managed payload for a runtime pack.

The game assemblies are plain IL (AnyCPU) even though the shipped runtime is a
NativeAOT image, so the same files can be JITed by CoreCLR on arm64. This copies
them out of the user's own Steam installation:

    py -3 -I scripts/stage_managed.py            # -> build/managed-game/
    py -3 -I scripts/stage_managed.py --out DIR

`stage_dotnet.py` then copies that directory into `build/hsl/dotnet` (first, so
the official arm64 framework wins every name clash), and `build_runtime_zip.py`
packs the result as `managed/`.
"""
from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

DEFAULT_OUT = env.BUILD / "managed-game"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    args = ap.parse_args()

    data = env.STS2_DIR / "data_sts2_windows_x86_64"
    if not data.is_dir():
        sys.exit(f"!! {data} missing (set STS2_DIR in hsl.env)")
    out: Path = args.out
    if out.is_dir():
        shutil.rmtree(out)
    out.mkdir(parents=True)

    copied = 0
    total = 0
    for src in sorted(data.iterdir()):
        if not src.is_file():
            continue
        name = src.name
        if not (name.endswith(".dll") or name.endswith(".deps.json") or name.endswith(".runtimeconfig.json")):
            continue
        # Native .dll/sidecar files are not needed by the loader.
        if name.startswith(("Microsoft.DiaSymReader.Native", "createdump")):
            continue
        shutil.copyfile(src, out / name)
        copied += 1
        total += src.stat().st_size
    print(f"  managed: {copied} files, {total / 1e6:.1f} MB -> {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
