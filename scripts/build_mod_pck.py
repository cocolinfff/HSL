#!/usr/bin/env python3
"""Pack a mod directory into a Godot 4 PCK (format v3) plus its manifest.

A mod is plain files under `HSL/mods/<id>/`:

    mod.json     {"id","name","version","autoload","script"}
    main.gd      the autoload script (default entry: mods/<id>/main.gd)

Output (staged next to the game pack by the shell):

    <out>/<id>.pck     res://mods/<id>/<file> for every file in the dir
    <out>/<id>.json    manifest read by the engine mod loader

Format: 0x70-byte GDPC header, payload from 0x70, directory at EOF, offsets
relative to file_base, md5 per entry (verified against the engine reader).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import struct
from pathlib import Path

HEADER_SIZE = 0x70
FILE_BASE = HEADER_SIZE


def build(src: Path, out_dir: Path) -> Path:
    meta = json.loads((src / "mod.json").read_text(encoding="utf-8"))
    mod_id = meta["id"]
    prefix = f"mods/{mod_id}/"

    files = sorted(p for p in src.rglob("*") if p.is_file())
    entries = []
    blobs = {}
    for p in files:
        rel = prefix + p.relative_to(src).as_posix()
        data = p.read_bytes()
        blobs[rel] = data
        entries.append({"path": rel, "size": len(data), "md5": hashlib.md5(data).digest()})

    out_dir.mkdir(parents=True, exist_ok=True)
    pck = out_dir / f"{mod_id}.pck"

    header = bytearray(HEADER_SIZE)
    header[0:4] = b"GDPC"
    struct.pack_into("<I", header, 4, 3)          # pack format v3
    struct.pack_into("<3I", header, 8, 4, 5, 1)   # godot 4.5.1
    struct.pack_into("<I", header, 20, 0)         # flags
    struct.pack_into("<Q", header, 24, FILE_BASE)

    with pck.open("wb") as w:
        w.write(header)
        pos = FILE_BASE
        for e in entries:
            data = blobs[e["path"]]
            w.write(data)
            e["offset"] = pos - FILE_BASE
            pos += len(data)
        pad = (4 - (pos % 4)) % 4
        if pad:
            w.write(bytes(pad))
            pos += pad
        dir_off = pos
        d = bytearray(struct.pack("<I", len(entries)))
        for e in entries:
            pb = e["path"].encode("utf-8")
            plen = (len(pb) + 4) & ~3
            d += struct.pack("<I", plen) + pb + bytes(plen - len(pb))
            d += struct.pack("<QQ", e["offset"], e["size"])
            d += e["md5"] + struct.pack("<I", 0)
        w.write(d)
        struct.pack_into("<Q", header, 32, dir_off)
        w.seek(0)
        w.write(header)

    sidecar = {
        "id": mod_id,
        "name": meta.get("name", mod_id),
        "version": meta.get("version", "0"),
        "autoload": meta["autoload"],
        "script": meta.get("script", f"res://mods/{mod_id}/main.gd"),
    }
    (out_dir / f"{mod_id}.json").write_text(
        json.dumps(sidecar, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"  {pck} ({pck.stat().st_size} B, {len(entries)} files)")
    print(f"  {out_dir / (mod_id + '.json')}")
    return pck


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--src", required=True, type=Path)
    ap.add_argument("--out", default="build/mods", type=Path)
    args = ap.parse_args()
    build(args.src, args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
