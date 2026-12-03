#!/usr/bin/env python3
"""Copy the hvigor/ohpm toolchain (node_modules) from an existing project.

The repo never ships node_modules. On a machine that has already built any
HarmonyOS project with hvigor, point this at that project:

    py -3 tools/bootstrap_host.py --from D:/py/Hunciv/poc/host

It copies node_modules into phase4-launcher/ (and the probe project when
present). Re-run after changing hvigor versions.
"""
from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--from", dest="src", required=True, type=Path,
                    help="project directory that contains node_modules")
    ap.add_argument("--only", choices=["launcher", "probe", "both"], default="both")
    args = ap.parse_args()
    src = args.src / "node_modules"
    if not src.is_dir():
        sys.exit(f"!! {src} missing")
    targets = []
    if args.only in ("launcher", "both"):
        targets.append(ROOT / "phase4-launcher")
    if args.only in ("probe", "both"):
        targets.append(ROOT / "phase1-coreclr" / "probe")
    for target in targets:
        dst = target / "node_modules"
        if dst.exists():
            shutil.rmtree(dst)
        print(f"  {src} -> {dst}")
        shutil.copytree(src, dst)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
