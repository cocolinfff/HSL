#!/usr/bin/env python3
"""Validate a runtime pack, or a coreclr-channel runtime HAP.

Two modes:

1. Legacy engine pack (what the packed-engine runtime maps through hsl_elf):

    py -3 -I scripts/check_runtime_pack.py --zip build/release/runtime/runtime-sts2-lan-1.1.0-pack.zip
    py -3 -I scripts/check_runtime_pack.py --dir Download/HSL/runtimes/sts2-lan

2. coreclr channel payload (`--hap` takes a .hap zip *or* a staged/unpacked
   directory, i.e. anything with `libs/arm64-v8a/` or `libs/arm64/` below it):

    py -3 -I scripts/check_runtime_pack.py --hap build/hsl/runtime-app/coreclr/hsl-runtime-coreclr-unsigned.hap --channel coreclr
    py -3 -I scripts/check_runtime_pack.py --hap runtime-host/entry

   It gates on the failures we actually hit:
     * every native + managed file the CLR needs is in the libs dir,
     * every `.dll` is a CLI assembly and none is an x64 ReadyToRun image
       (0x8007000B on `System.Private.CoreLib.dll`),
     * no `.so` still needs `libc.musl-aarch64.so.1` and no RPATH points outside
       the HAP,
     * `sts2.deps.json` targets linux-musl-arm64, its framework version matches
       `sts2.runtimeconfig.json`, and every asset it lists is really shipped,
     * `libcoreclr.so` carries a version stamp (not `Version N/A`),
     * no Windows native DLLs and no leftover `resources/rawfile/dotnet*`.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hslbin as binlib  # noqa: E402

# --------------------------------------------------------------------------- #
# Legacy engine pack (unchanged behaviour)
# --------------------------------------------------------------------------- #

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


# --------------------------------------------------------------------------- #
# coreclr channel
# --------------------------------------------------------------------------- #

# Native libraries hostfxr/coreclr dlopen directly.
CORECLR_NATIVE = [
    "libcoreclr.so",
    "libclrjit.so",
    "libclrgc.so",
    "libclrgcexp.so",
    "libhostfxr.so",
    "libhostpolicy.so",
    "libmscordaccore.so",
    "libmscordbi.so",
    "libSystem.Native.so",
    "libSystem.IO.Compression.Native.so",
    "libSystem.Net.Security.Native.so",
    "libSystem.Security.Cryptography.Native.OpenSsl.so",
    # OpenSSL 3 for the crypto shim (it aborts when both are absent).
    "libcrypto.so.3",
    "libssl.so.3",
    "libSystem.Globalization.Native.so",
    "libmm_exhelper.so",
    "libstdc++.so.6",
    "libgcc_s.so.1",
]
CORECLR_MANAGED = [
    "sts2.dll",
    "sts2.deps.json",
    "sts2.runtimeconfig.json",
    "System.Private.CoreLib.dll",
]
# Assemblies that only exist for Windows: shipping any of these means a staging
# step copied from the Steam build again.
WINDOWS_NATIVE = {
    "coreclr.dll", "clrjit.dll", "clrgc.dll", "clrgcexp.dll", "hostfxr.dll",
    "hostpolicy.dll", "mscordaccore.dll", "mscordbi.dll", "msquic.dll",
    "mscorrc.dll", "clretwrc.dll", "steam_api64.dll", "sni.dll",
    "system.io.compression.native.dll", "system.net.security.native.dll",
    "system.security.cryptography.native.openssl.dll",
    "system.globalization.native.dll",
}
LIBS_PREFIXES = ("libs/arm64-v8a/", "libs/arm64/")

LIBCODECLR_VERSION = re.compile(rb"@\(#\)Version ([^ @\x00]+) @Commit: ([0-9a-f]{7,40})")
RID = "linux-musl-arm64"


class Source:
    """Uniform read access to a HAP zip or an unpacked directory."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self._zip = zipfile.ZipFile(root) if root.is_file() else None
        if self._zip is not None:
            self.names = [i.filename for i in self._zip.infolist() if not i.is_dir()]
        else:
            self.names = sorted(
                str(p.relative_to(root)).replace("\\", "/")
                for p in root.rglob("*") if p.is_file()
            )

    def read(self, name: str) -> bytes:
        if self._zip is not None:
            return self._zip.read(name)
        return (self.root / name).read_bytes()

    def close(self) -> None:
        if self._zip is not None:
            self._zip.close()


def resolve_libs_root(root: Path) -> tuple[Path, str] | None:
    """Find the module dir that owns `libs/arm64*` inside a HAP/staged tree."""
    for cand, label in ((root, ""), (root / "entry", "entry/")):
        if not cand.is_dir():
            continue
        for prefix in LIBS_PREFIXES:
            if (cand / prefix.rstrip("/")).is_dir():
                return cand, prefix
    return None


def coreclr_check(src: Source, prefix: str, allow_unversioned: bool) -> int:
    problems = 0

    def bad(msg: str) -> None:
        nonlocal problems
        problems += 1
        print(f"  !! {msg}")

    libs = {n[len(prefix):]: n for n in src.names if n.startswith(prefix)}
    print(f"  {prefix}*: {len(libs)} files")
    if not libs:
        bad(f"no entries under {prefix}")
        return problems
    for name in libs:
        if "/" in name:
            bad(f"{prefix}{name}: nested directories are not loadable on OHOS")

    # 1. required files ------------------------------------------------------
    for name in CORECLR_NATIVE + CORECLR_MANAGED:
        if name not in libs:
            bad(f"missing {prefix}{name}")

    # 2. managed PE gate -----------------------------------------------------
    counts: dict[str, int] = {}
    for name, full in sorted(libs.items()):
        if not name.lower().endswith(".dll"):
            continue
        verdict = binlib.managed_verdict(binlib.pe_info(src.read(full)))
        counts[verdict.bucket] = counts.get(verdict.bucket, 0) + 1
        if not verdict.ok:
            bad(f"{prefix}{name}: {verdict.problem}")
    print("  assemblies: " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items())))

    # 3. ELF gate -----------------------------------------------------------
    needed_count: dict[str, int] = {}
    for name, full in sorted(libs.items()):
        if ".so" not in name:
            continue
        bad_msgs, notes = binlib.elf_gate(name, src.read(full))
        for msg in bad_msgs:
            bad(f"{prefix}{msg}")
        for note in notes:
            print(f"  -- {note}")
        info = binlib.elf_dynamic(src.read(full))
        if info is not None and not info.error:
            for lib in info.needed_names:
                needed_count[lib] = needed_count.get(lib, 0) + 1
    if needed_count:
        print("  DT_NEEDED: " + ", ".join(f"{k} x{v}" for k, v in sorted(needed_count.items())))

    # 4. deps.json / runtimeconfig.json -------------------------------------
    deps_name, rc_name = "sts2.deps.json", "sts2.runtimeconfig.json"
    deps = rc = None
    if deps_name in libs:
        try:
            deps = json.loads(src.read(libs[deps_name]).decode("utf-8-sig"))
        except (ValueError, UnicodeDecodeError) as exc:
            bad(f"{prefix}{deps_name}: not valid JSON ({exc})")
    if rc_name in libs:
        try:
            rc = json.loads(src.read(libs[rc_name]).decode("utf-8-sig"))
        except (ValueError, UnicodeDecodeError) as exc:
            bad(f"{prefix}{rc_name}: not valid JSON ({exc})")

    if deps is not None:
        target_name = deps.get("runtimeTarget", {}).get("name", "")
        print(f"  runtimeTarget: {target_name}")
        if not target_name.endswith("/" + RID):
            bad(f"{prefix}{deps_name}: runtimeTarget does not end with /{RID}")
        rid = target_name.rsplit("/", 1)[-1]
        keys = [k for k in deps.get("targets", {}) if k.endswith("/" + rid)]
        if not keys:
            bad(f"{prefix}{deps_name}: no target for {rid}")
        for key in keys:
            pack_versions = set()
            for lib, assets in deps["targets"][key].items():
                for section in ("runtime", "native", "resources"):
                    for asset in assets.get(section, {}):
                        # The HAP ships every managed assembly flat in libs/, so
                        # a package path such as lib/net8.0/Foo.dll is satisfied
                        # by libs/arm64/Foo.dll.
                        base = asset.rsplit("/", 1)[-1]
                        if base not in libs:
                            bad(f"{prefix}{deps_name}: {lib}/{section} asset {asset} "
                                f"({base}) is not shipped")
                # e.g. "Microsoft.NETCore.App.Runtime.linux-musl-arm64/9.0.17"
                if lib.startswith("Microsoft.NETCore.App.Runtime.") and "/" in lib:
                    pack_versions.add(lib.rsplit("/", 1)[1])
            if pack_versions:
                print(f"  deps runtimepack: {', '.join(sorted(pack_versions))}")
                if rc is not None:
                    wanted = {f.get("name"): f.get("version")
                              for f in (rc.get("runtimeOptions", {}).get("includedFrameworks")
                                        or rc.get("runtimeOptions", {}).get("frameworks")
                                        or [])}
                    got = wanted.get("Microsoft.NETCore.App")
                    print(f"  runtimeconfig Microsoft.NETCore.App: {got}")
                    if got not in pack_versions:
                        bad(f"{prefix}{rc_name}: Microsoft.NETCore.App {got} != deps "
                            f"{'/'.join(sorted(pack_versions))}")

    # 5. libcoreclr.so version stamp ---------------------------------------
    if "libcoreclr.so" in libs:
        blob = src.read(libs["libcoreclr.so"])
        m = LIBCODECLR_VERSION.search(blob)
        if m is None:
            if not allow_unversioned:
                bad(f"{prefix}libcoreclr.so: no '@(#)Version ... @Commit: ...' stamp")
            else:
                print("  -- libcoreclr.so: no version stamp (allowed)")
        else:
            version = m.group(1).decode("ascii", "replace")
            commit = m.group(2).decode("ascii", "replace")
            print(f"  libcoreclr.so Version {version} Commit {commit}")
            if version == "N/A" and not allow_unversioned:
                bad(f"{prefix}libcoreclr.so is an unstamped build (Version N/A); "
                    "pass --allow-unversioned-coreclr to accept it")

    # 6. Windows leftovers ---------------------------------------------------
    for name, full in sorted(libs.items()):
        low = name.lower()
        if low in WINDOWS_NATIVE or (low.startswith("mscordaccore_") and low.endswith(".dll")):
            bad(f"{prefix}{name}: Windows native .NET library")
        elif low.endswith(".exe"):
            bad(f"{prefix}{name}: Windows executable")
    for name in src.names:
        if name.startswith("resources/rawfile/dotnet"):
            bad(f"{name}: stale extracted payload (rawfile/dotnet is dead since hsl_extract_dotnet was removed)")
    if "libcoreclrtraceptprovider.so" in libs:
        print("  -- libcoreclrtraceptprovider.so shipped; it needs liblttng-ust.so.0 "
              "(absent on OHOS) but is never loaded with DOTNET_EnableDiagnostics=0")
    return problems


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--zip", type=Path, help="legacy engine runtime pack (.zip)")
    ap.add_argument("--dir", type=Path, help="legacy engine runtime pack (directory)")
    ap.add_argument("--hap", type=Path, help="runtime HAP (.hap) or staged/unpacked directory")
    ap.add_argument("--channel", default="coreclr", choices=["coreclr"],
                    help="payload flavour to validate for --hap (default: coreclr)")
    ap.add_argument("--allow-unversioned-coreclr", action="store_true",
                    help="accept a libcoreclr.so built without a version stamp (Version N/A)")
    args = ap.parse_args()

    if args.hap:
        root = args.hap
        if not root.exists():
            sys.exit(f"!! {root} does not exist")
        resolved = resolve_libs_root(root) if root.is_dir() else None
        if root.is_dir() and resolved is None:
            sys.exit(f"!! {root} has no libs/arm64-v8a or libs/arm64 below it")
        src = Source(resolved[0] if resolved else root)
        prefix = resolved[1] if resolved else next(
            (p for p in LIBS_PREFIXES if any(n.startswith(p) for n in src.names)), None)
        if prefix is None:
            sys.exit(f"!! {root} contains no {' or '.join(LIBS_PREFIXES)} entries")
        print(f"coreclr check {root} (channel={args.channel})")
        problems = coreclr_check(src, prefix, args.allow_unversioned_coreclr)
        src.close()
        print("OK" if problems == 0 else f"{problems} problem(s)")
        return 0 if problems == 0 else 1

    if not args.zip and not args.dir:
        sys.exit("pass --zip/--dir (engine pack) or --hap (coreclr payload)")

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
