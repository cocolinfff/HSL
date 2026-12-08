#!/usr/bin/env python3
"""Build a shippable HSL release for a given device scope.

    py -3 -I scripts/build_release.py --version-code 7000231 --version-name 3.2.2 \
        --devices tablet,2in1 --out-dir build/release/v3.2.2

Why a wrapper: `module.deviceTypes` is the only thing that decides which devices
AGC offers the package to, and it has to be edited in the module manifest for the
duration of one build. Everything else (signing, App Pack repacking, verification)
stays in `build_app.py`.

Measured context (docs/device-matrix.md): a release-signed package cannot obtain
executable anonymous memory on any phone tested, so a phone-inclusive build ships
a configuration that is known not to run. Tablets have not been measured yet;
`tablet` is included because Huawei documents the permission for tablets, but the
release must be verified on one tablet before it is uploaded.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402
import build_app as b  # noqa: E402

ROOT = env.ROOT
LAUNCHER = ROOT / "launcher"
MODULE = LAUNCHER / "entry" / "src" / "main" / "module.json5"
APP = LAUNCHER / "AppScope" / "app.json5"
SIGNING = ROOT / "build" / "huawei-test" / "signing"
TOOL = b.sdk_tool_dir() / "hap-sign-tool.jar"
PREVIOUS_APP = ROOT / "build" / "release" / "v3.2.0" / "hsl-launcher-release-signed.app"


def patch_devices(devices: list[str]) -> bytes:
    text = MODULE.read_text(encoding="utf-8")
    start = text.index('"deviceTypes"')
    end = text.index("]", start) + 1
    MODULE.write_text(text[:start] + '"deviceTypes": ' + json.dumps(devices) + text[end:],
                      encoding="utf-8")
    return text.encode("utf-8")


def release_profile(work: Path) -> Path:
    """The 3.2.0 release profile (carries both ACLs); HSLRelease.p7b does not."""
    work.mkdir(parents=True, exist_ok=True)
    b.verify_signature(TOOL, PREVIOUS_APP, work)
    profile = work / "verify-profile.p7b"
    if not profile.is_file():
        raise SystemExit("could not extract the release profile from the previous App Pack")
    return profile


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--version-code", type=int, required=True)
    ap.add_argument("--version-name", required=True)
    ap.add_argument("--devices", default="tablet,2in1",
                    help="comma separated deviceTypes (phone,tablet,2in1)")
    ap.add_argument("--out-dir", default="")
    args = ap.parse_args()
    devices = [d.strip() for d in args.devices.split(",") if d.strip()]
    if not devices:
        raise SystemExit("no device types given")

    original = MODULE.read_bytes()
    try:
        patch_devices(devices)
        print(f"  module.json5 deviceTypes = {devices}")
        work = ROOT / "build" / "release-3.2" / "signing"
        profile = release_profile(work)
        pwd = (SIGNING / ".keystore.pwd").read_text().strip()
        cmd = [sys.executable, "-I", str(ROOT / "scripts" / "build_app.py"),
               "--version-code", str(args.version_code),
               "--version-name", args.version_name,
               "--p12", str(SIGNING / "hsl-release.p12"),
               "--cer", str(SIGNING / "HSL.cer"),
               "--p7b", str(profile),
               "--alias", "hslrelease"]
        if args.out_dir:
            cmd += ["--out-dir", args.out_dir]
        child = subprocess.run(cmd, env={**os.environ, "HSL_STORE_PWD": pwd, "HSL_KEY_PWD": pwd})
        if child.returncode != 0:
            raise SystemExit(f"build_app.py failed ({child.returncode})")
    finally:
        MODULE.write_bytes(original)

    app = env.HSL / "build" / "hsl" / "launcher" / "hsl-launcher-release-signed.app"
    if not app.is_file():
        raise SystemExit("no signed App Pack produced")

    out = Path(args.out_dir) if args.out_dir else Path("build/hsl/launcher")
    out = (ROOT / out).resolve() if not out.is_absolute() else out
    final = out / f"hsl-launcher-{args.version_name}-release-signed.app"
    shutil.copyfile(app, final)

    hap_path = out / f"hsl-launcher-{args.version_name}-release-signed.hap"
    with zipfile.ZipFile(final) as z:
        inner = next(n for n in z.namelist() if n.endswith(".hap"))
        hap_path.write_bytes(z.read(inner))

    with zipfile.ZipFile(hap_path) as z:
        module = json.loads(z.read("module.json"))
        types = module["module"]["deviceTypes"]
        if sorted(types) != sorted(devices):
            raise SystemExit(f"built HAP has deviceTypes {types}, expected {devices}")
        if module["app"]["versionCode"] != args.version_code:
            raise SystemExit("built HAP has the wrong versionCode")
        declared = [p["name"] for p in module["module"].get("requestPermissions", [])]

    sums = out / "SHA256SUMS.txt"
    sums.write_text("".join(f"{b.sha256(p)}  {p.name}\n" for p in (hap_path, final)),
                    encoding="utf-8")
    print(f"\n  app      {final}  {final.stat().st_size} bytes")
    print(f"  hap      {hap_path}  {hap_path.stat().st_size} bytes")
    print(f"  version  {args.version_name} ({args.version_code})")
    print(f"  devices  {types}")
    print(f"  perms    {declared}")
    print(f"  sums     {sums}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
