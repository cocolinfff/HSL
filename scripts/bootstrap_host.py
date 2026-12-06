#!/usr/bin/env python3
"""Populate `host-template/node_modules` (the hvigor/ohpm toolchain).

The repository never ships `node_modules`. There are two ways to get it:

1. **From scratch** (no other HarmonyOS project needed) with the npm that ships
   inside DevEco Studio. `host-template/package.json` already pins the two
   packages hvigor needs (`@ohos/hvigor` and `@ohos/hvigor-ohos-plugin`), and
   `host-template/.npmrc` already points at the Huawei registry:

       cd host-template
       "<DevEco>/tools/node/npm.cmd" install          # Windows
       "<DevEco>/tools/node/bin/npm" install          # Linux / macOS

   (`<DevEco>` is usually `C:/Program Files/Huawei/DevEco Studio`. Using that
   npm matters: it is the Node 24 build hvigor 6.x is tested against.)

2. **Copied from a project that has already built once**, which is faster and
   works offline:

       py -3 -I scripts/bootstrap_host.py --from <that project>
       py -3 -I scripts/bootstrap_host.py            # or HSL_HOST_TEMPLATE

`--from` takes the project *directory*; its `node_modules` is copied into
`launcher/` (and `loader/probe/` unless `--only launcher`). Re-run after
changing the hvigor version in `host-template/package.json`.
"""
from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

ROOT = env.ROOT


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--from", dest="src", type=Path, default=None,
                    help="project directory that contains node_modules "
                         "(default: HSL_HOST_TEMPLATE from hsl.env)")
    ap.add_argument("--only", choices=["launcher", "probe", "both"], default="both")
    args = ap.parse_args()

    src_project = args.src or env.HOST_TEMPLATE
    if src_project is None:
        sys.exit(
            "!! no source project given\n"
            "   either: cd host-template && \"<DevEco>/tools/node/npm.cmd\" install\n"
            "   or    : py -3 -I scripts/bootstrap_host.py --from <project with node_modules>\n"
            "   docs/building.md section 1.5 covers both")
    src = Path(src_project) / "node_modules"
    if not src.is_dir():
        sys.exit(f"!! {src} missing -- point --from at a project that already has "
                 "node_modules (or run npm install in host-template/)")

    targets = []
    if args.only in ("launcher", "both"):
        targets.append(ROOT / "launcher")
    if args.only in ("probe", "both"):
        targets.append(ROOT / "loader" / "probe")
    for target in targets:
        dst = target / "node_modules"
        if dst.exists():
            shutil.rmtree(dst)
        print(f"  {src} -> {dst}")
        shutil.copytree(src, dst)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
