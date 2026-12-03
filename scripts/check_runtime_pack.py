#!/usr/bin/env python3
"""Validate a runtime pack against what the packed-engine runtime expects.

The runtime module maps the pack with hsl_elf (no dlopen), then hands the engine
`HSL_PACK_LIBS=<pack>/libs` and `HSL_PACK_LIBS/../payload` for GDExtension
lookups. That only works if the layout matches, so check it before shipping:

    py -3 -I scripts/check_runtime_pack.py --zip build/release/runtime/runtime-sts2-lan-1.1.0-pack.zip
    py -3 -I scripts/check_runtime_pack.py --dir Download/HSL/runtimes/sts2-lan
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import zipfile
from pathlib import Path

# The engine asks for these by basename; the first three are loaded by
# engine_loader.cpp explicitly, the rest are GDExtensions the engine resolves
# through HSL_PACK_LIBS.
REQUIRED_LIBS = ["libgodot.so", "libc++_shared.so"]
OPTIONAL_LIBS = [
    "libfmod.so",
    "libfmodstudio.so",
    "libGodotFmod.android.template_release.arm64.so",
    "libspine_godot.android.template_release.arm64.so",
]
PAYLOAD_NAMES = ["sts2.so", "libsts2.so"]


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def check(names: dict[str, int], manifest: dict) -> int:
    problems = 0
    libs = {n.split("/")[-1] for n in names if n.startswith("libs/")}
    payload = [n for n in names if n.startswith("payload/")]

    for want in REQUIRED_LIBS:
        if want not in libs:
            print(f"  !! missing libs/{want}")
            problems += 1
    for want in OPTIONAL_LIBS:
        if want not in libs:
            print(f"  -- not in pack: libs/{want} (engine will fall back to HAP)")
    if not payload:
        print("  !! no payload/ entry (the game assembly will not load)")
        problems += 1
    else:
        base = payload[0].split("/")[-1]
        if base not in PAYLOAD_NAMES:
            print(f"  -- payload is {base}; engine probes libsts2.so/sts2.so, renaming needed")
            problems += 1

    entry = manifest.get("entry", "")
    if entry not in names:
        print(f"  !! manifest entry {entry!r} missing from archive")
        problems += 1
    for f in manifest.get("files", []):
        if f["path"] not in names:
            print(f"  !! manifest lists {f['path']} but it is absent")
            problems += 1
        elif names[f["path"]] != f["size"]:
            print(f"  !! size mismatch for {f['path']}")
            problems += 1
    return problems


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--zip", type=Path)
    ap.add_argument("--dir", type=Path)
    args = ap.parse_args()
    if not args.zip and not args.dir:
        sys.exit("pass --zip or --dir")

    if args.zip:
        with zipfile.ZipFile(args.zip) as z:
            names = {i.filename: i.file_size for i in z.infolist()}
            manifest = json.loads(z.read("runtime.json"))
            print(f"pack {manifest.get('id')} v{manifest.get('version')} ({len(names)} entries)")
            problems = check(names, manifest)
            # Integrity of the native library the loader maps first.
            if "libs/libgodot.so" in names:
                digest = sha256_bytes(z.read("libs/libgodot.so"))
                print(f"  libs/libgodot.so sha256 {digest[:16]}…")
    else:
        root = args.dir
        manifest = json.loads((root / "runtime.json").read_text(encoding="utf-8"))
        names = {
            str(p.relative_to(root)).replace("\\", "/"): p.stat().st_size
            for p in root.rglob("*")
            if p.is_file()
        }
        print(f"pack {manifest.get('id')} v{manifest.get('version')} ({len(names)} entries)")
        problems = check(names, manifest)

    print("OK" if problems == 0 else f"{problems} problem(s)")
    return 0 if problems == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
