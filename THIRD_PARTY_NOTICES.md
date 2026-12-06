# Third-party notices

HSL itself (launcher, runtime host, in-process ELF loader, OHAudio CFI shim, engine
patches, scripts, docs) is MIT-licensed, see `LICENSE`.

**HSL contains no GPL code.** The in-process ELF loader
(`launcher/entry/src/main/cpp/hsl_elf_loader.*`) is a clean-room implementation derived
from the System V / AArch64 ELF ABI and from our own relocation inventory; the *feature
list* was informed by public documentation of LZZLHY/amcl (`jdk/elf_loader`, GPL-3.0) and
of HSL's own earlier `loader/elf/hsl_elf.cpp` (MIT), but no code was copied from either.

Artifacts produced by the build pull in the components below. None of them are
redistributed inside this repository — each is taken from the user's own installation,
the official .NET runtime pack, or a Linux distribution's binary packages.

## Components shipped inside `hsl-runtime-coreclr.zip`

| Component | License | How it is used |
|---|---|---|
| Godot Engine 4.5.1 | MIT | engine source is patched (`engine/patches/`) and built into `libs/libgodot.so` (stripped) |
| .NET 9 runtime — CoreCLR, hostfxr, hostpolicy, `libSystem.*.Native.so`, BCL assemblies | MIT | official `linux-musl-arm64` self-contained runtime pack, shaped by `scripts/stage_dotnet.py` |
| OpenSSL 3 (`libcrypto.so.3`, `libssl.so.3`) | Apache-2.0 | taken from an Alpine `crossrootfs`; needed by `libSystem.Security.Cryptography.Native.OpenSsl.so`, otherwise it aborts with "No usable version of libssl was found" |
| libstdc++ / libgcc_s (`libstdc++.so.6`, `libgcc_s.so.1`) | GPL-3.0 **with the GCC Runtime Library Exception** | from the same runtime pack / crossrootfs; `libgcc_s` also provides the `_Unwind_*` symbols the MonoMod exception helper resolves |
| `libc++_shared.so` | Apache-2.0 with LLVM exception | from the game build; the engine and Spine need it |
| MonoMod / Harmony (`0Harmony.dll`, extracted `libmm_exhelper.so`) | MIT | **not** shipped by HSL: it is the copy inside the user's game / mod files. HSL patches two IL sites at staging time (Posix→Linux platform detection, `DropLibrary` path override) and extracts MonoMod's embedded `exhelper_linux_arm64.so` into the archive's `libs/` |
| FMOD / FMOD Studio (`libfmod.so`, `libfmodstudio.so`, `libGodotFmod*`) | FMOD EULA (proprietary) | shipped by the game; only ever packaged into a runtime zip built from the user's own copy |
| Spine Runtimes (`libspine_godot*`) | Spine Runtimes License | same as above |
| Slay the Spire 2 game data (PCK, C# assemblies, assets) | Mega Crit EULA | never redistributed; the "Diet" pack is produced locally from the user's own Steam copy |

> The 123 MiB NativeAOT composite image (`sts2.so`) is **not** used or shipped by HSL 3.0 —
> the runtime is CoreCLR only. There is also no separate runtime HAP any more: everything
> above except the engine lives in the zip.

## Build-time only

| Component | License | How it is used |
|---|---|---|
| OpenHarmony SDK / hvigor / Node.js / JDK 21 | Apache-2.0 / MIT / GPL-2.0+CE / GPL-2.0+CE | HAP build and signing |
| SCons (`uv run --with scons`) | MIT | engine build |
| `patchelf` | GPL-3.0 | adds `DT_NEEDED` to the extracted MonoMod exception helper |
| `llvm-strip` (OpenHarmony SDK) | Apache-2.0 with LLVM exception | strips the engine before zipping |
| `ilspycmd` (optional) | MIT | manual inspection of patched assemblies |
| amcl (`jdk/elf_loader`) | GPL-3.0 | **reference only** — no code copied; see the note at the top |
| Alpine `crossrootfs` | various (Alpine packages) | source of the OpenSSL 3 / libstdc++ / libgcc_s binaries |
| `uv` | Apache-2.0 / MIT | runs the pinned SCons |
| HoKit | proprietary (user-installed) | local debug signing; never bundled, no key material in this repository |

## Notes for anyone publishing binaries

Redistributing FMOD, Spine or any game asset is governed by their own licences, not by
HSL's. The recommended public artifact set is **source + launcher HAP**; the
`hsl-runtime-coreclr.zip` payload should be produced locally by each user from their own
Steam installation and the official .NET runtime pack. No signing certificate, private
key, provisioning profile or device identifier is part of this repository.
