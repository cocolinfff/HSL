#!/usr/bin/env python3
"""PCK diet: prune unused content and re-encode textures for Maleoon.

Input is the untouched Steam PCK (read-only). Output is a new PCK:

    python scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck" \
        --out build/pck/SlayTheSpire2.diet.pck

Stages:
  1. plan       - drop unused fonts/locales/debug assets; classify textures
  2. encode     - Godot editor (tools/godot_diet) decodes .ctex, resizes and
                  re-encodes to ASTC (4x4 for UI, 8x8 for the rest)
  3. repack     - stream every surviving entry into a fresh pack

Why ASTC: the shipped pack is BC7/BC3 (desktop); Maleoon does not support BPTC
and the engine was converting to RGBA8 at load. ASTC is native, quarter size at
8x8, removes the conversion and the PNG decode for 2455 PNG-in-ctex files.

Rules (one pass, no quality tiers):
  * >= 3000 px long side -> resize to 2560, ASTC 8x8
  * < 256 px            -> ASTC 4x4 (icons/UI stay crisp)
  * everything else     -> ASTC 8x8
Fonts: keep Simplified Chinese + Latin, drop JP/KR/TC/serif-TC.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import struct
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GODOT = ROOT / "build" / "tools" / "Godot_v4.5.1-stable_win64_console.exe"
DIET = ROOT / "build" / "diet"
PROJECT = ROOT / "tools" / "godot_diet"
HEADER = 0x70
GODOT_VER = (4, 5, 1)

DROP_FONT = ("CJKjp", "CJKtc", "Gyeonggi", "SourceHanSerifTC")
KEEP_LOCALES = {"eng", "zhs"}
# debug_audio is still referenced by the main-menu logo animation and the dev
# console; test_subject by run history. Both are small — keep them.
DROP_PATH_PARTS = ("RiderTestRunner",)
DROP_NAME_PARTS = ("character_icon_deprecated", "boot_sequence")


def align4(n: int) -> int:
    return (n + 3) & ~3


def read_pck(path: Path):
    f = path.open("rb")
    h = f.read(HEADER)
    if h[:4] != b"GDPC":
        sys.exit("not a Godot PCK")
    fmt = struct.unpack_from("<I", h, 4)[0]
    ver = struct.unpack_from("<3I", h, 8)
    flags = struct.unpack_from("<I", h, 20)[0]
    file_base, dir_off = struct.unpack_from("<QQ", h, 24)
    f.seek(dir_off)
    count = struct.unpack_from("<I", f.read(4))[0]
    entries = []
    for _ in range(count):
        plen = struct.unpack_from("<I", f.read(4))[0]
        raw = f.read(plen).rstrip(b"\x00")
        off, size = struct.unpack_from("<QQ", f.read(16))
        f.read(16)
        fl = struct.unpack_from("<I", f.read(4))[0]
        entries.append({"raw": raw, "path": raw.decode("utf-8", "replace"),
                        "off": off, "size": size, "flags": fl})
    return f, {"fmt": fmt, "ver": ver, "flags": flags, "file_base": file_base,
               "dir_off": dir_off}, entries


def read_ctex_header(f, base: int, e) -> tuple[int, int, int]:
    f.seek(base + e["off"])
    b = f.read(52)
    if len(b) < 52 or b[:4] != b"GST2":
        return 0, 0, 0
    datafmt, w, h, mips, fmt = struct.unpack_from("<IHHII", b, 36)
    return w, h, datafmt


def _text(f, base, e) -> str:
    f.seek(base + e["off"])
    return f.read(e["size"]).decode("utf-8", "replace")


def atlas_images(entries, f, base) -> set:
    """Texture basenames whose pixels are addressed by region/atlas metadata.

    Resizing these changes the pixel grid under Spine .atlas, TexturePacker
    .tpsheet and AtlasTexture.region, which shows up as tiled/wrapped garbage.
    """
    import re
    unsafe = set()
    for e in entries:
        p = e["path"]
        if p.endswith((".atlas", ".spatlas")):
            txt = _text(f, base, e)
            if p.endswith(".spatlas"):
                # Godot stores Spine's atlas text as {"atlas_data": "..."}.
                try:
                    txt = json.loads(txt).get("atlas_data", "")
                except Exception:
                    txt = ""
            for line in txt.splitlines():
                line = line.strip()
                if line.lower().endswith((".png", ".jpg", ".webp")) and ":" not in line:
                    unsafe.add(line.split("/")[-1])
        elif p.endswith(".tpsheet"):
            for m in re.finditer(r"[\w\-./]+\.(?:png|jpg)", _text(f, base, e)):
                unsafe.add(m.group().split("/")[-1])
    for e in entries:
        p = e["path"]
        if not p.endswith((".tscn", ".tres")):
            continue
        txt = _text(f, base, e)
        if "AtlasTexture" not in txt:
            continue
        ids = {}
        for m in re.finditer(r'\[ext_resource[^\]]*?path="([^"]+)"[^\]]*?id="([^"]+)"', txt):
            ids[m.group(2)] = m.group(1)
        for m in re.finditer(r'AtlasTexture[\s\S]{0,400}?atlas\s*=\s*ExtResource\("([^"]+)"\)', txt):
            path = ids.get(m.group(1), "")
            if path:
                unsafe.add(path.split("/")[-1])
    return unsafe


def plan(entries, f, base, unsafe):
    drops = set()
    jobs = []
    for i, e in enumerate(entries):
        p = e["path"]
        name = p.rsplit("/", 1)[-1]
        drop = False
        if p.endswith(".fontdata") and any(k in p for k in DROP_FONT):
            drop = True
        if p.startswith("localization/"):
            seg = p.split("/")
            # localization/completion.json is shared by every language.
            if len(seg) >= 3 and seg[1] not in KEEP_LOCALES:
                drop = True
        if p.endswith(".md") or any(part in p for part in DROP_PATH_PARTS):
            drop = True
        if any(k in name for k in DROP_NAME_PARTS):
            drop = True
        if p.endswith(".ctex"):
            w, h, datafmt = read_ctex_header(f, base, e)
            if w > 0:
                mx = max(w, h)
                # Never resize: atlases and region-based resources address
                # pixels by coordinate, so even "safe looking" images can be
                # shared. Native-resolution ASTC is the GPU win; size is secondary.
                if mx < 256:
                    jobs.append({"i": i, "path": p, "w": w, "h": h,
                                 "max_side": 0, "fmt": 4})
                else:
                    jobs.append({"i": i, "path": p, "w": w, "h": h,
                                 "max_side": 0, "fmt": 8})
        if drop:
            drops.add(i)
    return drops, jobs


def estimate(jobs):
    total = 0
    for j in jobs:
        w, h = j["w"], j["h"]
        if j["max_side"] and max(w, h) > j["max_side"]:
            s = j["max_side"] / max(w, h)
            w, h = max(1, round(w * s)), max(1, round(h * s))
        b = 4 if j["fmt"] == 4 else 8
        total += math.ceil(w / b) * math.ceil(h / b) * 16
    return total


def write_manifest(jobs, out_dir: Path):
    out_dir.mkdir(parents=True, exist_ok=True)
    shards = [[] for _ in range(6)]
    for k, j in enumerate(jobs):
        shards[k % len(shards)].append(j)
    paths = []
    for si, shard in enumerate(shards):
        if not shard:
            continue
        items = []
        for j in shard:
            j["out"] = f"{j['i']:05d}.ctex"
            items.append({"path": "res://" + j["path"], "out": j["out"],
                          "max_side": j["max_side"], "fmt": j["fmt"]})
        mp = out_dir / f"manifest-{si}.json"
        mp.write_text(json.dumps(items), encoding="utf-8")
        paths.append(mp)
    return paths


def run_encoder(manifests, pck: Path, out_dir: Path):
    if not GODOT.is_file():
        sys.exit(f"!! {GODOT} missing (download Godot 4.5.1 to build/tools)")
    out_dir.mkdir(parents=True, exist_ok=True)
    procs = []
    for mp in manifests:
        cmd = [str(GODOT), "--headless", "--path", str(PROJECT), "-s", "tool.gd",
               "--", str(mp.resolve()), str(pck.resolve()), str(out_dir.resolve())]
        log = (out_dir / (mp.stem + ".log")).open("w", encoding="utf-8")
        print(f"  encode {mp.name}")
        procs.append((subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT), log, mp))
    t0 = time.time()
    for p, log, mp in procs:
        rc = p.wait()
        log.close()
        if rc != 0:
            sys.exit(f"!! encoder failed ({rc}) for {mp.name}; see {out_dir}")
    print(f"  encoder done in {time.time() - t0:.0f}s")


def patch_project(data: bytes) -> bytes:
    """Disable the engine boot splash (the opening logo). ECFG is a flat list."""
    if data[:4] != b"ECFG":
        return data
    count = struct.unpack_from("<I", data, 4)[0]
    pos = 8
    entries = []
    for _ in range(count):
        klen = struct.unpack_from("<I", data, pos)[0]
        key = data[pos + 4:pos + 4 + klen]
        pos += 4 + klen
        vlen = struct.unpack_from("<I", data, pos)[0]
        val = data[pos + 4:pos + 4 + vlen]
        pos += 4 + vlen
        entries.append([key, val])
    key = b"application/boot_splash/show_image"
    value = struct.pack("<I", 1) + struct.pack("<I", 0)  # Variant BOOL false
    for e in entries:
        if e[0] == key:
            e[1] = value
            break
    else:
        entries.append([key, value])
    out = bytearray(b"ECFG" + struct.pack("<I", len(entries)))
    for k, v in entries:
        padded = (len(v) + 3) & ~3
        out += struct.pack("<I", len(k)) + k
        out += struct.pack("<I", padded) + v + bytes(padded - len(v))
    return bytes(out)


def repack(pck: Path, hdr, entries, drops, repl: dict[int, Path], out: Path):
    out.parent.mkdir(parents=True, exist_ok=True)
    kept = [i for i in range(len(entries)) if i not in drops]
    data = bytearray(HEADER)
    data[0:4] = b"GDPC"
    struct.pack_into("<I", data, 4, 3)
    struct.pack_into("<3I", data, 8, *GODOT_VER)
    struct.pack_into("<I", data, 20, 0)
    struct.pack_into("<Q", data, 24, HEADER)

    with pck.open("rb") as src, out.open("wb") as w:
        w.write(data)
        pos = HEADER
        dir_entries = []
        for n, i in enumerate(kept, 1):
            e = entries[i]
            if i in repl:
                blob = repl[i].read_bytes()
            else:
                src.seek(hdr["file_base"] + e["off"])
                blob = src.read(e["size"])
            w.write(blob)
            dir_entries.append({"raw": e["raw"], "off": pos - HEADER,
                                "size": len(blob), "md5": hashlib.md5(blob).digest(),
                                "flags": e["flags"]})
            pos += len(blob)
            if n % 500 == 0:
                print(f"    packed {n}/{len(kept)}")
        pad = align4(pos) - pos
        if pad:
            w.write(b"\x00" * pad)
            pos += pad
        d = bytearray(struct.pack("<I", len(dir_entries)))
        for e in dir_entries:
            plen = align4(len(e["raw"]))
            d += struct.pack("<I", plen) + e["raw"] + b"\x00" * (plen - len(e["raw"]))
            d += struct.pack("<QQ", e["off"], e["size"]) + e["md5"] + struct.pack("<I", e["flags"])
        w.write(d)
        struct.pack_into("<Q", data, 32, pos)
        w.seek(0)
        w.write(data)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--pck", type=Path, required=True)
    ap.add_argument("--out", type=Path, default=ROOT / "build" / "pck" / "SlayTheSpire2.diet.pck")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--skip-encode", action="store_true")
    args = ap.parse_args()

    t0 = time.time()
    f, hdr, entries = read_pck(args.pck)
    print(f"  source {args.pck}  {sum(e['size'] for e in entries)/2**30:.2f} GiB  {len(entries)} entries")
    unsafe = atlas_images(entries, f, hdr["file_base"])
    print(f"  atlas/region textures (no resize): {len(unsafe)}")
    drops, jobs = plan(entries, f, hdr["file_base"], unsafe)
    print(f"  drop {len(drops)} entries ({sum(entries[i]['size'] for i in drops)/2**20:.1f} MiB)")
    print(f"  textures to encode {len(jobs)}  estimated {estimate(jobs)/2**20:.1f} MiB")
    if args.dry_run:
        return 0

    manifests = write_manifest(jobs, DIET / "manifests")
    repl_dir = DIET / "out"
    if not args.skip_encode:
        run_encoder(manifests, args.pck, repl_dir)

    repl = {}
    for i, e in enumerate(entries):
        if e["path"] == "project.binary":
            f.seek(hdr["file_base"] + e["off"])
            patched = patch_project(f.read(e["size"]))
            tmp = DIET / "project.binary"
            tmp.parent.mkdir(parents=True, exist_ok=True)
            tmp.write_bytes(patched)
            repl[i] = tmp
            print("  boot splash disabled")
    missing = 0
    for j in jobs:
        p = repl_dir / j["out"]
        if p.is_file():
            repl[j["i"]] = p
        else:
            missing += 1
    if missing:
        print(f"  !! {missing} textures missing; keeping originals")
    repack(args.pck, hdr, entries, drops, repl, args.out)
    size = args.out.stat().st_size
    print(f"  wrote {args.out}  {size/2**20:.1f} MiB  ({time.time()-t0:.0f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
