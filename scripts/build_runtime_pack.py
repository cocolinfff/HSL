#!/usr/bin/env python3
"""Build a runtime pack: the data-only bundle the shell is supposed to receive
over the network / from a file / over the debug LAN channel -- never installed.

Layout (zip, deflated):

    runtime.json
    libs/libgodot.so ...                 engine + GDExtension libs
    payload/sts2.so                      current AOT payload (until CoreCLR)
    managed/*.dll                        optional BCL/runtime assemblies
    libs/libcoreclr.so ...               optional CoreCLR runtime

runtime.json:
    {schema, id, version, abi, engine, entry, created, files:[{path,size,sha256}]}

The shell verifies every entry before publishing the pack under
<files>/runtime/<id>/ and writes an install receipt.

    py -3 -I HSL/scripts/build_runtime_pack.py --id sts2-dev
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import time
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

PAYLOAD = env.PAYLOAD
OUT = env.HSL_BUILD / "runtime-pack"

ENGINE_LIBS = [
    # libc++ is needed by the GDExtensions; the loader maps it first.
    "libc++_shared.so",
    "libgodot.so",
    "libGodotFmod.android.template_release.arm64.so",
    "libfmod.so",
    "libfmodstudio.so",
    "libspine_godot.android.template_release.arm64.so",
]
CORE_LIBS = [
    # Patched build, see loader/coreclr/README.md.
    "libcoreclr.so", "libclrjit.so", "libclrgc.so", "libclrgcexp.so",
    "libhostfxr.so", "libhostpolicy.so",
    "libSystem.Native.so",
    "libSystem.Globalization.Native.so",
    "libSystem.Security.Cryptography.Native.OpenSsl.so",
    "libSystem.IO.Compression.Native.so",
]


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 22), b""):
            h.update(chunk)
    return h.hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--id", default="", help="pack id (default: payload hash prefix)")
    ap.add_argument("--version", default=time.strftime("%Y.%m.%d"))
    ap.add_argument("--with-coreclr", action="store_true",
                    help="include the linux-musl CoreCLR bits from build/hsl/runtime/native")
    ap.add_argument("--managed-dir", type=Path, default=None,
                    help="pack every file of this directory as managed/ (game assemblies)")
    ap.add_argument("--with-managed", action="store_true",
                    help="include the trimmed BCL from the probe manifest")
    ap.add_argument("--out", type=Path, default=None)
    args = ap.parse_args()

    staged: list[tuple[str, Path]] = []
    for name in ENGINE_LIBS:
        src = PAYLOAD / name
        if src.is_file():
            staged.append((f"libs/{name}", src))
        else:
            print(f"  -- missing {name} (skipped)")
    app = PAYLOAD / "sts2.so"
    if app.is_file():
        staged.append(("payload/sts2.so", app))

    if args.with_coreclr:
        for name in CORE_LIBS:
            src = env.RUNTIME / "native" / name
            if src.is_file():
                staged.append((f"libs/{name}", src))

    if args.managed_dir is not None:
        for f in sorted(args.managed_dir.iterdir()):
            if f.is_file():
                staged.append((f"managed/{f.name}", f))

    if args.with_managed:
        sys.path.insert(0, str(env.HSL / "scripts"))
        from build_probe import MANAGED  # type: ignore
        for name in MANAGED:
            src = env.RUNTIME / "managed" / name
            if src.is_file():
                staged.append((f"managed/{name}", src))

    if not staged:
        sys.exit("!! nothing to pack -- run root scripts/stage_payload.py first")

    files = []
    for arc, src in staged:
        files.append({"path": arc, "size": src.stat().st_size, "sha256": sha256(src)})

    digest = hashlib.sha256("".join(f["sha256"] for f in files).encode()).hexdigest()
    pack_id = args.id or ("sts2-" + digest[:12])
    manifest = {
        "schema": 1,
        "id": pack_id,
        "version": args.version,
        "abi": "arm64-v8a",
        "engine": "4.5.1",
        "entry": "libs/libgodot.so",
        "payload": "payload/sts2.so" if any(f["path"].startswith("payload/") for f in files) else "",
        "created": int(time.time()),
        "digest": digest,
        "files": files,
    }

    out = args.out or (OUT / f"runtime-{pack_id}.zip")
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix(".zip.tmp")
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        z.writestr("runtime.json", json.dumps(manifest, ensure_ascii=False, indent=2))
        for arc, src in staged:
            z.write(src, arc)
    tmp.replace(out)

    print(f"  pack {pack_id} v{args.version}")
    print(f"  files {len(files)}  content {sum(f['size'] for f in files)/1e6:.1f} MB")
    print(f"  zip   {out} ({out.stat().st_size/1e6:.1f} MB)")
    print(f"  sha256 {sha256(out)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
