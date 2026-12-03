# Third-party notices

HSL itself (launcher, runtime host, loader, engine patches, scripts, docs) is
MIT-licensed, see `LICENSE`. Artifacts produced by the build pull in the following
components; none of them are redistributed inside this repository — every one of
them is taken from the user's own installation, the official .NET runtime pack, or
a Linux distribution's binary packages.

## Components linked into / shipped by a runtime pack

| Component | License | How it is used |
|---|---|---|
| Godot Engine 4.5.1 | MIT | engine source is patched (`engine/patches/`) and built into `libgodot.so` |
| .NET 9 runtime — CoreCLR, hostfxr, hostpolicy, `libSystem.*.Native.so`, BCL assemblies | MIT | official `linux-musl-arm64` self-contained runtime pack; gone through `scripts/stage_dotnet.py` |
| OpenSSL 3 (`libcrypto.so.3`, `libssl.so.3`) | Apache-2.0 | taken from an Alpine `crossrootfs`; needed by `libSystem.Security.Cryptography.Native.OpenSsl.so`, otherwise it aborts with "No usable version of libssl was found" |
| libstdc++ / libgcc_s (`libstdc++.so.6`, `libgcc_s.so.1`) | GPL-3.0 **with the GCC Runtime Library Exception** | from the same runtime pack / crossrootfs; `libgcc_s` also provides the `_Unwind_*` symbols the MonoMod exception helper resolves |
| MonoMod / Harmony (`0Harmony.dll`) | MIT | **not** shipped by HSL: it is the copy inside the user's game / mod files. HSL patches two IL sites at staging time (`Posix→Linux` platform detection, `DropLibrary` path override) and extracts MonoMod's embedded `exhelper_linux_arm64.so` (MIT) into the HAP libs dir |
| FMOD / FMOD Studio (`libfmod.so`, `libfmodstudio.so`, `libGodotFmod*`) | FMOD EULA (proprietary) | shipped by the game; only ever packaged into a runtime pack built from the user's own copy |
| Spine Runtimes (`libspine_godot*`) | Spine Runtimes License | same as above |
| `libc++_shared.so`, `sts2.so` | LLVM Apache-2.0 w/ exception / Mega Crit EULA | from the game build |
| Slay the Spire 2 game data (PCK, C# assemblies, assets) | Mega Crit EULA | never redistributed; the "diet" PCK is produced locally from the user's own Steam copy |

## Build-time only

| Component | License | How it is used |
|---|---|---|
| SCons | MIT | engine build |
| OpenHarmony SDK / hvigor / Node.js / JDK 21 | Apache-2.0 / MIT / GPL-2.0+CE / GPL-2.0+CE | HAP build and signing |
| `patchelf` | GPL-3.0 | adds `DT_NEEDED` to the extracted MonoMod exception helper |
| `ilspycmd` (optional) | MIT | manual inspection of patched assemblies |
| amcl (`jdk/elf_loader`) | GPL-3.0 | **reference only** — the ELF loader in `loader/elf/` is an independent implementation, no code copied |
| Alpine `crossrootfs` | various (Alpine packages) | source of the OpenSSL 3 / libstdc++ / libgcc_s binaries |
| `uv` | Apache-2.0 / MIT | runs the pinned SCons |

## Notes for anyone publishing binaries

Redistributing FMOD, Spine or any game asset is governed by their own licences,
not by HSL's. The recommended public artifact set is **source + launcher HAP**;
engine binaries and the .NET/game payload should be produced locally by each user
from their own Steam installation and the official .NET runtime pack. No signing
certificate, private key, provisioning profile or device identifier is part of
this repository.
