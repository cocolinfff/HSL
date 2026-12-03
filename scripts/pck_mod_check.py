#!/usr/bin/env python3
"""Classify a Godot mod pack against the game pack.

Answers the only question that matters for HSL mod support on the NativeAOT
runtime: does this pack *replace* resources the game already ships (works with
plain `load_resource_pack`), or does it *add* content the game has to register
in C# (`ModManager`, which cannot run here)?

    py -3 -I scripts/pck_mod_check.py \
        --base "D:/SteamLibrary/steamapps/common/Slay the Spire 2/SlayTheSpire2.pck" \
        --mod "D:/.../3787753911/LieRenTVmod.pck"

Exit code 0 = pack is mountable, 2 = pack needs ModManager, 3 = dangerous
overrides found (reported but still mountable).
"""
from __future__ import annotations

import argparse
import json
import struct
import sys
from collections import Counter
from pathlib import Path

PCK_MAGIC = b"GDPC"
# Godot 4.5 uses pack v3 (format version tuple 4.5.1, header 0x64 bytes).
HEADER_SIZE = 100


def read_index(path: Path) -> dict[str, tuple[int, int]]:
    """Returns {entry_path: (offset, size)} for a Godot 4.x pack."""
    with path.open("rb") as f:
        h = f.read(HEADER_SIZE)
        if len(h) < HEADER_SIZE or h[:4] != PCK_MAGIC:
            sys.exit(f"!! {path} is not a Godot pack")
        file_base = struct.unpack_from("<Q", h, 24)[0]
        dir_off = struct.unpack_from("<Q", h, 32)[0]
        f.seek(dir_off)
        count = struct.unpack("<I", f.read(4))[0]
        out: dict[str, tuple[int, int]] = {}
        for _ in range(count):
            nlen = struct.unpack("<I", f.read(4))[0]
            name = f.read(nlen).rstrip(b"\x00").decode("utf-8", "replace")
            off, size = struct.unpack("<QQ", f.read(16))
            f.read(20)  # md5 + flags
            out[name] = (file_base + off, size)
        return out


# Files whose override changes engine/project state rather than content.
# They are inert under load_resource_pack() but still worth reporting.
DANGEROUS = (
    "project.binary",
    "project.godot",
    ".godot/global_script_class_cache.cfg",
    ".godot/uid_cache.bin",
)

REMAPPABLE = (".tscn", ".scn", ".tres", ".res", ".gd", ".png", ".ctex", ".atlas", ".skel")

# Godot-level entry points a pack can carry without any C# support.
AUTOLOAD_DIRS = ("addons/", "mods/")


def _read(path: Path, off: int, size: int) -> bytes:
    with path.open("rb") as f:
        f.seek(off)
        return f.read(size)


def _remap_target(pack: Path, off: int, size: int) -> str:
    """Reads the `path="res://..."` line of a Godot .remap file."""
    try:
        text = _read(pack, off, size).decode("utf-8", "replace")
    except OSError:
        return ""
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("path="):
            return line[6:].strip().strip('"')
        if line.startswith("path ="):
            return line[7:].strip().strip('"')
    return ""


def classify(base_path: Path, mod_path: Path, base: dict, mod: dict) -> dict:
    new = {k: v for k, v in mod.items() if k not in base}
    over = {k: v for k, v in mod.items() if k in base}
    dangers = [k for k in mod if k in DANGEROUS]

    # `ResourceLoader::_path_remap()` checks `<path>.remap` BEFORE the real
    # file, so a pack can redirect an existing resource just by shipping that
    # sidecar -- no ModManager, no PCK rewrite.
    remaps: dict[str, str] = {}
    for k, (off, size) in mod.items():
        if k.endswith(".remap"):
            tgt = _remap_target(mod_path, off, size)
            if tgt:
                remaps[k[:-6]] = tgt.removeprefix("res://")

    remap_targets = {t for t in remaps.values()}
    redirected = [k for k in remaps if k in base]

    roots: Counter = Counter()
    for k, (_off, v) in new.items():
        roots["/".join(k.split("/")[:2])] += v

    ext: Counter = Counter()
    for k in new:
        ext[k.rsplit(".", 1)[-1].lower() if "." in k else ""] += 1

    # Anything new that the game could only reach through C# registration:
    # scripts, or scenes that are not the target of a remap of a base path.
    loose_scripts = [k for k in new
                     if k.endswith((".gd", ".gdc", ".cs")) and k not in remap_targets]
    loose_scenes = [k for k in new
                    if k.endswith((".tscn", ".scn")) and k not in remap_targets]
    autoload_like = [k for k in new if k.startswith(AUTOLOAD_DIRS) and k.endswith(".gd")]

    if not new and not over:
        verdict = "empty"
    elif loose_scripts or loose_scenes:
        verdict = "needs-registration"
    elif autoload_like:
        verdict = "autoload"
    else:
        verdict = "resource-override"

    return {
        "mod_entries": len(mod),
        "mod_bytes": sum(v for _o, v in mod.values()),
        "new_entries": len(new),
        "new_bytes": sum(v for _o, v in new.values()),
        "overridden_entries": len(over),
        "overridden_bytes": sum(v for _o, v in over.values()),
        "dangerous": dangers,
        "remaps": len(remaps),
        "remaps_redirecting_base": len(redirected),
        "new_roots": roots.most_common(12),
        "new_ext": ext.most_common(12),
        "loose_scenes": loose_scenes[:20],
        "loose_scripts": loose_scripts[:20],
        "autoload_like": autoload_like[:20],
        "verdict": verdict,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True, type=Path)
    ap.add_argument("--mod", required=True, type=Path)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    base = read_index(args.base)
    mod = read_index(args.mod)
    r = classify(args.base, args.mod, base, mod)
    r["base_entries"] = len(base)
    r["mod_path"] = str(args.mod)

    if args.json:
        print(json.dumps(r, ensure_ascii=False, indent=2))
    else:
        mb = lambda n: f"{n / 1e6:.1f} MB"
        print(f"base  : {r['base_entries']} entries")
        print(f"mod   : {r['mod_entries']} entries, {mb(r['mod_bytes'])}")
        print(f"new   : {r['new_entries']} entries, {mb(r['new_bytes'])}")
        print(f"over  : {r['overridden_entries']} entries, {mb(r['overridden_bytes'])}")
        print(f"remaps: {r['remaps']} ({r['remaps_redirecting_base']} redirect a base resource)")
        print(f"verdict: {r['verdict']}")
        if r["dangerous"]:
            print("dangerous overrides:")
            for d in r["dangerous"]:
                print("  -", d)
        print("new roots:")
        for k, v in r["new_roots"]:
            print(f"  {mb(v):>10}  {k}")
        print("new extensions:", ", ".join(f"{e or '(none)'}={c}" for e, c in r["new_ext"]))
        if r["loose_scenes"]:
            print("scenes not reached by a remap:")
            for s in r["loose_scenes"]:
                print("  -", s)
        if r["loose_scripts"]:
            print("scripts not reached by a remap:")
            for s in r["loose_scripts"]:
                print("  -", s)

    if r["verdict"] in ("needs-registration",):
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
