#!/usr/bin/env python3
"""Rewrite the game's deps.json for the arm64 CoreCLR channel.

The Steam build ships `sts2.deps.json` for `win-x64`, so hostpolicy tries to
resolve `coreclr.dll`/`hostpolicy.dll` and fails with `CoreClrResolveFailure`
(0x80008087). We rebuild the same file for `linux-musl-arm64`, taking the
runtime-pack section from the CoreCLR build we ship:

    py -3 -I scripts/fix_deps.py          # -> build/hsl/dotnet/sts2.deps.json

Run it after `stage_dotnet.py` (which wipes the output directory).
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

RID = "linux-musl-arm64"

# Native assets of the runtime pack that OHOS cannot load, so they are removed
# from the deps file even when a staged copy exists:
#   libcoreclrtraceptprovider.so -> needs liblttng-ust.so.0, no Bionic port exists,
#     and only the (disabled) diagnostics server ever dlopen()s it.
DROP_NATIVES = {"libcoreclrtraceptprovider.so", "createdump"}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--game-deps", type=Path, default=env.BUILD / "managed-game" / "sts2.deps.json")
    ap.add_argument("--fx-deps", type=Path, default=env.HSL_BUILD / "runtime" / "managed" / "Microsoft.NETCore.App.deps.json")
    ap.add_argument("--out", type=Path, default=env.HSL_BUILD / "dotnet" / "sts2.deps.json")
    ap.add_argument("--check-dir", type=Path, action="append", default=None,
                    help="directory that must contain each asset (repeatable)")
    args = ap.parse_args()

    game = json.loads(args.game_deps.read_text(encoding="utf-8"))
    fx = json.loads(args.fx_deps.read_text(encoding="utf-8"))
    fxtarget = f"{fx['runtimeTarget']['name']}" if fx["runtimeTarget"]["name"].endswith(RID) else None
    fx_key, fx_entry = next(
        (k, v) for tk in fx["targets"] if tk.endswith(RID) for k, v in fx["targets"][tk].items()
    )
    del fxtarget

    old_rid_target = next(tk for tk in game["targets"] if tk.endswith("/win-x64") or tk.endswith("/" + RID))
    old_rid = old_rid_target.rsplit("/", 1)[1]
    new_key = fx_key  # e.g. Microsoft.NETCore.App.Runtime.linux-musl-arm64/9.0.17
    # Rename to the arm64 runtime pack.
    new_key = new_key.replace(".linux-musl-arm64/", f".{RID}/")

    entry_key = None
    for k, v in game["targets"][old_rid_target].items():
        if k.startswith("runtimepack.Microsoft.NETCore.App.Runtime."):
            entry_key = k
            break
    win_pack_entry = game["targets"][old_rid_target].get(entry_key, {}) if entry_key else {}

    # Start from the arm64 pack and keep only what we actually ship.
    checks = args.check_dir or [env.HSL_BUILD / "dotnet", env.HSL_BUILD / "runtime" / "native"]

    def filter_existing(section: dict, dirs: list[Path]) -> tuple[dict, list[str]]:
        keep = {}
        missing = []
        for name, meta in section.items():
            if any((d / name).is_file() for d in dirs):
                keep[name] = meta
            else:
                missing.append(name)
        return keep, missing

    runtime_pack = {"runtime": dict(fx_entry.get("runtime", {})), "native": dict(fx_entry.get("native", {}))}
    for name in list(runtime_pack["native"]):
        if name in DROP_NATIVES:
            del runtime_pack["native"][name]
    missing_all: list[str] = []
    runtime_pack["runtime"], m = filter_existing(runtime_pack["runtime"], checks)
    missing_all += m
    runtime_pack["native"], m = filter_existing(runtime_pack["native"], checks)
    missing_all += m

    target: dict = {new_key: runtime_pack}
    libraries: dict = {
        new_key: {"type": "runtimepack", "serviceable": False, "sha512": ""},
    }

    # Game libraries keep their managed assets; native assets from the Windows
    # pack are dropped (the arm64 ones come from the entry above).
    for k, v in game["targets"][old_rid_target].items():
        if k == entry_key:
            continue
        entry = {}
        if "runtime" in v:
            entry["runtime"] = v["runtime"]
        if "dependencies" in v:
            entry["dependencies"] = v["dependencies"]
        target[k] = entry
        meta = dict(game["libraries"].get(k, {"type": "project", "serviceable": False, "sha512": ""}))
        meta.pop("path", None)
        libraries[k] = meta

    doc = {
        "runtimeTarget": {"name": f".NETCoreApp,Version=v9.0/{RID}", "signature": ""},
        "compilationOptions": {},
        "targets": {".NETCoreApp,Version=v9.0": {}, f".NETCoreApp,Version=v9.0/{RID}": target},
        "libraries": libraries,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(doc, indent=2), encoding="utf-8")
    print(f"  {args.out} ({args.out.stat().st_size / 1024:.1f} KiB), {len(target)} targets")

    # Keep the runtimeconfig's includedFrameworks version in sync with the pack
    # we actually ship (the Steam one says 9.0.7, ours is 9.0.17).
    rc_path = args.out.with_name(args.out.name.replace(".deps.json", ".runtimeconfig.json"))
    pack_version = new_key.rsplit("/", 1)[1]
    if rc_path.is_file():
        rc = json.loads(rc_path.read_text(encoding="utf-8"))
        for fw in rc.get("runtimeOptions", {}).get("includedFrameworks", []):
            if fw.get("name") == "Microsoft.NETCore.App":
                fw["version"] = pack_version
        rc_path.write_text(json.dumps(rc, indent=2), encoding="utf-8")
        print(f"  {rc_path.name}: Microsoft.NETCore.App {pack_version}")
    if win_pack_entry and not runtime_pack["native"]:
        print("  !! arm64 runtime pack has no native assets left")
    if missing_all:
        print(f"  note: {len(missing_all)} assets not staged yet (e.g. {missing_all[:3]})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
