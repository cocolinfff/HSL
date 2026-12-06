#!/usr/bin/env python3
"""Stage the .NET payload used by the CoreCLR runtime channel.

Inputs, in copy order (the order is load-bearing, see below):

    game assemblies    build/managed-game            (sts2.*, GodotSharp, Harmony)
    official framework HSL_DOTNET_FX/managed         (System.*, CoreLib, arm64 R2R)
    native runtime     HSL_DOTNET_FX/native          (pristine linux-musl-arm64)
                     + HSL_CORECLR_NATIVE            (patched CoreCLR, wins)

`HSL_DOTNET_FX` defaults to `build/hsl/fx-arm64` (what `fetch_runtime.py`
produces), `HSL_CORECLR_NATIVE` to `build/hsl/runtime/native`. Both are
environment variables, so nothing here depends on where the SDK or the game
happen to live on this machine.

    py -3 -I scripts/stage_dotnet.py [--out build/hsl/dotnet]
    py -3 -I scripts/fix_deps.py    # afterwards: rewrites sts2.deps/runtimeconfig

Why game-first: the Steam build is a self-contained `win-x64` deployment, so
`build/managed-game` carries a *second* copy of the whole BCL as x64 ReadyToRun
images (`System.Private.CoreLib.dll` machine 0x8664, no ILONLY flag). Copying
it last - as this script used to - overwrote 169 arm64 framework assemblies and
CoreCLR died in `System.Private.CoreLib.dll` with 0x8007000B (COR_E_BADIMAGEFORMAT).
The game payload is therefore copied first and only its genuinely managed,
non-Windows-native assemblies are taken; the official linux-musl-arm64 pack is
copied on top of it so an arm64 framework assembly always wins a name clash.

Three gates run before the script reports success:

  1. ELF  every staged `*.so*` has `libc.musl-aarch64.so.1` rewritten to
          `libc.so` in place (OHOS' linker knows neither the name nor musl),
          then all DT_NEEDED entries are re-read and must be musl-free.
  2. PE   every staged `*.dll` must carry a CLI header and must not be an x64
          ReadyToRun image.
  3. presence of the handful of files hostfxr/coreclr cannot start without.

`build_runtime_zip.py` then packs the directory directly: its `*.so*` become the
zip's `libs/`, its `.dll`/`.json` become `managed/`. The zip is not installed as
a HAP -- the launcher unpacks it into the app data dir and maps every library
with its own ELF loader, because OHOS refuses `dlopen()` of a `.so` that did not
arrive inside a signed HAP.
"""
from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402
import _hslbin as binlib  # noqa: E402

# Native libraries that must end up in the staged directory. Only `*.so*` is
# copied out of the runtime pack: `createdump` is a Linux-only helper that
# cannot do anything useful inside an OHOS sandbox.
REQUIRED_NATIVE = [
    "libhostfxr.so",
    "libhostpolicy.so",
    "libcoreclr.so",
    "libclrjit.so",
    "libclrgc.so",
    "libclrgcexp.so",
    "libmscordaccore.so",
    "libmscordbi.so",
    "libSystem.Native.so",
    "libSystem.IO.Compression.Native.so",
    "libSystem.Net.Security.Native.so",
    "libSystem.Security.Cryptography.Native.OpenSsl.so",
    "libSystem.Globalization.Native.so",
    # Alpine's C++ runtime: CoreCLR links against libstdc++, whose own NEEDED
    # entries were rewritten from libc.musl-aarch64.so.1 to libc.so as well.
    "libstdc++.so.6",
    "libgcc_s.so.1",
]

# Never staged. libcoreclrtraceptprovider.so is listed as a native asset by
# Microsoft.NETCore.App.deps.json, but it needs liblttng-ust.so.0 (not on OHOS)
# and is only ever loaded by the diagnostics server, which the runtime host
# disables (DOTNET_EnableDiagnostics=0). fix_deps.py drops it from deps.json too.
DROP_NATIVE = {"libcoreclrtraceptprovider.so"}

# Never staged on the managed side. `HslStartupProbe.dll` is a debug-only helper
# from the Phase-0 probe; it was never part of the proven payload and loading it
# just adds a dead assembly to the binder's search set.
DROP_MANAGED = {"HslStartupProbe.dll"}

# Files hostfxr/GDMono cannot come up without.
REQUIRED_MANAGED = [
    "System.Private.CoreLib.dll",
    "GodotSharp.dll",
    "sts2.dll",
    "sts2.deps.json",
    "sts2.runtimeconfig.json",
]


def copy_tree(src: Path, dst: Path, pattern: str = "*") -> int:
    """Copy the plain files of one flat directory, overwriting the destination."""
    n = 0
    for f in sorted(src.glob(pattern)):
        if not f.is_file() or f.name in DROP_MANAGED:
            continue
        shutil.copyfile(f, dst / f.name)
        n += 1
    return n


def copy_game_payload(game: Path, out: Path) -> tuple[int, int]:
    """Copy the game's own assemblies, skipping the Windows self-contained BCL.

    Everything without a CLI header is a PE native library for win-x64
    (coreclr.dll, clrjit.dll, hostfxr.dll, msquic.dll, steam_api64.dll,
    mscordaccore*.dll, ...), and `*.exe` helpers such as createdump.exe are
    meaningless here. They are counted and skipped instead of being shipped.
    """
    copied = skipped = 0
    for f in sorted(game.iterdir()):
        if not f.is_file():
            continue
        if f.name in DROP_MANAGED:
            skipped += 1
            continue
        if f.suffix.lower() == ".dll":
            info = binlib.pe_info(f.read_bytes())
            if info is None or not info.has_cli:
                skipped += 1
                continue
        elif f.suffix.lower() not in (".json",):
            # sts2.deps.json / sts2.runtimeconfig.json travel with the game, the
            # rest (createdump.exe, *.pdb, ...) does not.
            skipped += 1
            continue
        shutil.copyfile(f, out / f.name)
        copied += 1
    return copied, skipped


def patch_elf(out: Path) -> tuple[int, list[str]]:
    """Rewrite libc.musl-aarch64.so.1 -> libc.so in every staged shared object.

    Done in place inside `.dynstr`, so sizes and offsets never move (that is why
    the payload checks compare content hashes, not sizes).
    """
    patched = 0
    problems: list[str] = []
    for so in binlib.so_files(out):
        try:
            patched += binlib.patch_musl_libc(so)
        except (ValueError, OSError) as exc:
            problems.append(f"{so.name}: DT_NEEDED rewrite failed ({exc})")
    return patched, problems


def validate_elf(out: Path) -> list[str]:
    """Re-read every staged `.so*` and report whatever is still unloadable."""
    problems: list[str] = []
    needed_count: dict[str, int] = {}
    for so in binlib.so_files(out):
        bad, notes = binlib.elf_gate_file(so)
        problems += bad
        for note in notes:
            print(f"  -- {note}")
        info = binlib.elf_dynamic(so.read_bytes())
        if info is not None and not info.error:
            for lib in info.needed_names:
                needed_count[lib] = needed_count.get(lib, 0) + 1
    if needed_count:
        summary = ", ".join(f"{k} x{v}" for k, v in sorted(needed_count.items()))
        print(f"  DT_NEEDED across staged .so*: {summary}")
    return problems


def patch_harmony(out: Path) -> str:
    """Retag 0Harmony's Posix platform as Linux (see _hslbin.patch_harmony_ohos_linux)."""
    dll = out / "0Harmony.dll"
    if not dll.is_file():
        return "absent"
    try:
        return "patched" if binlib.patch_harmony_ohos_linux(dll) else "unchanged"
    except ValueError as exc:
        return f"FAILED ({exc})"


def retag_x64_il(out: Path) -> tuple[int, list[str]]:
    """Retag pure-IL win-x64 assemblies (sts2.dll, Steamworks.NET.dll) as arm64.

    `build/managed-game/` keeps the originals; only the staged copies change.
    """
    patched = 0
    names: list[str] = []
    for f in sorted(out.iterdir()):
        if not f.is_file() or f.suffix.lower() != ".dll":
            continue
        if binlib.patch_pe_x64_il_to_arm64(f):
            patched += 1
            names.append(f.name)
    return patched, names


def validate_managed(out: Path) -> tuple[dict[str, int], list[str]]:
    """PE gate: no Windows-native DLLs, no x64 ReadyToRun images."""
    counts: dict[str, int] = {}
    problems: list[str] = []
    for f in sorted(out.iterdir()):
        if not f.is_file() or f.suffix.lower() != ".dll":
            continue
        verdict = binlib.managed_verdict(binlib.pe_info(f.read_bytes()))
        counts[verdict.bucket] = counts.get(verdict.bucket, 0) + 1
        if not verdict.ok:
            problems.append(f"{f.name}: {verdict.problem}")
    return counts, problems


def stage_steam_shim(out: Path) -> str:
    """Replace the game's Windows-only Steamworks.NET with the Steam Relay shim.

    Steam's own `Steamworks.NET.dll` is a 387 KB win-x64 wrapper that P/Invokes
    `steam_api64.dll`; that native does not exist on OHOS, so `NGame` aborts on
    Steam bring-up. The shim is a 93 KB pure-C# drop-in with the same identity
    (`Steamworks.NET, Version=1.0.0.0`) that speaks the HstsRelay wire protocol
    over TCP (`HSTS_MP_HOST`, default port 33772), so the same game code works on
    device against `HstsRelay.exe` on the LAN.

    Sources, in order: `HSL_STEAMWORKS_SHIM`, the project's own build output
    (`loader/coreclr/shims/steamworks/bin/Release/net9.0/Steamworks.NET.dll`),
    then a prebuilt `loader/coreclr/shims/Steamworks.NET.dll`.
    """
    dst = out / "Steamworks.NET.dll"
    shims = env.HSL / "loader" / "coreclr" / "shims"
    candidates = [
        env.STEAMWORKS_SHIM,
        shims / "steamworks" / "bin" / "Release" / "net9.0" / "Steamworks.NET.dll",
        shims / "Steamworks.NET.dll",
    ]
    for src in candidates:
        if src.is_file():
            if dst.is_file() and src.read_bytes() == dst.read_bytes():
                return f"already shimmed ({src})"
            shutil.copyfile(src, dst)
            return f"{src} -> Steamworks.NET.dll ({src.stat().st_size / 1024:.0f} KB)"
    return ("missing (kept the game's Windows-only copy)\n"
            "   build it: dotnet build loader/coreclr/shims/steamworks/Shim.csproj -c Release\n"
            f"   looked in: {', '.join(str(c) for c in candidates)}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=env.HSL_BUILD / "dotnet")
    args = ap.parse_args()
    out: Path = args.out

    framework = env.DOTNET_FX_MANAGED
    framework_native = env.DOTNET_FX_NATIVE
    native = env.CORECLR_NATIVE
    game = env.BUILD / "managed-game"
    for label, d, how in (
        ("HSL_DOTNET_FX/managed", framework,
         "run scripts/fetch_runtime.py (needs "
         "Microsoft.NETCore.App.Runtime.linux-musl-arm64.9.0.17.nupkg in downloads/)"),
        ("HSL_CORECLR_NATIVE", native,
         "cross-build dotnet/runtime release/9.0 + loader/coreclr/ohos-coreclr.patch "
         "(docs/building.md section 5.1)"),
        ("build/managed-game", game,
         "run scripts/stage_managed.py (needs STS2_DIR)"),
    ):
        if not d.is_dir():
            sys.exit(f"!! {label} missing: {d}\n   {how}")
    if not framework_native.is_dir():
        print(f"  -- {framework_native} missing (HSL_DOTNET_FX/native); only the "
              "patched CoreCLR will be staged")

    if out.is_dir():
        shutil.rmtree(out)
    out.mkdir(parents=True)

    # 1. Game payload first: it loses every clash against the arm64 framework.
    ng, skipped = copy_game_payload(game, out)
    print(f"  game        {ng} files ({skipped} win-x64 natives/exes skipped)")

    # 2. Official linux-musl-arm64 framework on top; arm64 R2R always wins.
    nf = copy_tree(framework, out)
    print(f"  framework   {nf} files (overwrote any x64 BCL copies)")

    # 3. Natives: pristine pack first, patched CoreCLR second (it must win).
    fn = 0
    if framework_native.is_dir():
        for f in sorted(framework_native.glob("*.so*")):
            if f.name in DROP_NATIVE:
                continue
            shutil.copyfile(f, out / f.name)
            fn += 1
    nn = 0
    for f in sorted(native.glob("*.so*")):
        if f.name in DROP_NATIVE:
            continue
        shutil.copyfile(f, out / f.name)
        nn += 1
    print(f"  natives     {fn} pack + {nn} patched ({len(DROP_NATIVE)} intentionally dropped)")

    # 4. ELF gate.
    patched, patch_problems = patch_elf(out)
    print(f"  DT_NEEDED   {patched} entries rewritten to {binlib.LIBC}")
    elf_problems = patch_problems + validate_elf(out)

    # 4b. PE machine gate: PE32+ ILONLY x64 -> arm64 (CoreCLR tags PeKind from
    # the machine field even for ILONLY images when the header is PE32+).
    retagged, retagged_names = retag_x64_il(out)
    print(
        f"  PE machine  {retagged} x64 IL assemblies retagged to arm64"
        + (f" ({', '.join(retagged_names)})" if retagged_names else "")
    )

    # 3b. Steam Relay shim (must win over the game's Windows-only copy).
    shim = stage_steam_shim(out)
    print(f"  steam shim  {shim}")

    # 4c. 0Harmony: OHOS reports "Unix"/"HarmonyOS", so MonoMod classifies the
    # platform as OSKind.Posix and every Harmony patch fails. Two bytes inside
    # DetectInfoPosix (`2c 05` -> `26 00`, pop;nop) make the `oSKind = Linux`
    # arm unconditional, with zero IL offset shifts.
    harmony = patch_harmony(out)
    print(f"  0Harmony    platform detection -> {harmony}")
    harmony_problem: list[str] = [] if harmony in ("patched", "unchanged", "absent") else [f"0Harmony.dll: {harmony}"]
    if harmony in ("patched", "unchanged"):
        try:
            n = binlib.extract_harmony_exhelper(out / "0Harmony.dll", out / "libmm_exhelper.so")
            print(f"  exhelper    libmm_exhelper.so ({n} bytes)")
            needed = binlib.add_dt_needed(out / "libmm_exhelper.so")
            print(f"  exhelper    DT_NEEDED -> {', '.join(needed)}")
        except ValueError as exc:
            harmony_problem.append(f"libmm_exhelper.so: {exc}")

    # 5. PE gate.
    counts, pe_problems = validate_managed(out)
    print("  assemblies  " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items())))

    missing = [n for n in REQUIRED_NATIVE + REQUIRED_MANAGED if not (out / n).is_file()]
    problems = elf_problems + pe_problems + harmony_problem + [f"missing {n}" for n in missing]
    total = sum(f.stat().st_size for f in out.iterdir() if f.is_file())
    print(f"  {out} ({total / 1e6:.1f} MB)")

    if problems:
        print(f"!! {len(problems)} problem(s):")
        for p in problems[:25]:
            print(f"   - {p}")
        if len(problems) > 25:
            print(f"   ... {len(problems) - 25} more")
        print("!! staged payload is NOT shippable")
        return 1
    print("  OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
