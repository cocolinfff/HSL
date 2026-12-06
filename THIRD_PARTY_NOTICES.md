# Third-party notices

HSL itself (launcher, runtime host, in-process ELF loader, OHAudio CFI shim, the
OpenHarmony engine fork, scripts, docs) is MIT-licensed, see `LICENSE`. The engine is a
git submodule (`engine/godot`, fork `cocolinfff/godot-hsl-ohos` of Godot 4.5.1-stable,
itself MIT).

**HSL contains no GPL code.** The in-process ELF loader
(`launcher/entry/src/main/cpp/hsl_elf_loader.*`) is a clean-room implementation derived
from the System V / AArch64 ELF ABI and from our own relocation inventory; the *feature
list* was informed by public documentation of LZZLHY/amcl (`jdk/elf_loader`, GPL-3.0) and
of HSL's own earlier `loader/elf/hsl_elf.cpp` (MIT), but no code was copied from either.

Artifacts produced by the build pull in the components below. None of them are
redistributed inside this repository — each is taken from the user's own installation,
an official open-source project, the official .NET runtime pack, or a Linux
distribution's binary packages.

## Exact versions this pipeline was proven with

| What | Exactly | Where it goes |
|---|---|---|
| .NET runtime pack | `Microsoft.NETCore.App.Runtime.linux-musl-arm64` **9.0.17** — CoreCLR reports **`9.0.1726.26416`** | `HSL_DOTNET_FX` (`build/hsl/fx-arm64`) |
| Patched CoreCLR | `dotnet/runtime` **`release/9.0` @ `f883accb`** + `loader/coreclr/ohos-coreclr.patch` | `HSL_CORECLR_NATIVE` (`build/hsl/runtime/native`) |
| Alpine userland | **Alpine 3.20** aarch64 (`libstdc++.so.6` / `libgcc_s.so.1` = **GCC 13.2.1**, `libssl.so.3` / `libcrypto.so.3` = **OpenSSL 3.3.7**) | same directory |
| Godot engine | 4.5.1-stable base, fork `cocolinfff/godot-hsl-ohos`, branch `hsl-4.5.1-ohos` | `libs/libgodot.so` (stripped) |
| FMOD binding | `utopia-rise/fmod-gdextension` **`6.1.0-4.5.0`** against `godot-cpp` **4.5** | `libs/libGodotFmod.android.template_release.arm64.so` |
| FMOD SDK | FMOD Engine **2.03.06** for OpenHarmony (`fmodstudioapi20306openharmony.zip`) | `libs/libfmod.so`, `libs/libfmodstudio.so` |
| Spine | `EsotericSoftware/spine-runtimes` branch **`4.2`** (`spine-godot` + `spine-cpp`) against `godot-cpp` **4.5** | `libs/libspine_godot.android.template_release.arm64.so` |
| Steamworks shim | `loader/coreclr/shims/steamworks`, `net9.0`, `AssemblyVersion 1.0.0.0` | `managed/Steamworks.NET.dll` |

OpenHarmony SDK versions are pinned per build in `hsl.env` (`OHOS_SDK` = the NDK the
engine compiles against, `DEVECO_SDK_HOME` = the SDK hvigor packages the launcher with);
see `docs/building.md` §1.

## Components shipped inside `hsl-runtime-coreclr.zip`

| Component | License | Where it comes from / how it is built |
|---|---|---|
| Godot Engine 4.5.1 | MIT | the `engine/godot` submodule (fork `cocolinfff/godot-hsl-ohos`, branch `hsl-4.5.1-ohos`) carries the OpenHarmony port; SCons builds it into `libs/libgodot.so` (stripped). It has **0 `DT_NEEDED` entries** — its imports are resolved through `libentry.so`'s global symbol scope, see `docs/architecture.md` §2.5 |
| .NET 9 runtime — CoreCLR, hostfxr, hostpolicy, `libSystem.*.Native.so`, BCL assemblies | MIT | official `Microsoft.NETCore.App.Runtime.linux-musl-arm64` **9.0.17** pack (`scripts/fetch_runtime.py`), reshaped by `scripts/stage_dotnet.py`; CoreCLR/hostfxr/hostpolicy are replaced by our own cross build of `dotnet/runtime` `release/9.0` @ `f883accb` + `loader/coreclr/ohos-coreclr.patch` |
| OpenSSL 3 (`libcrypto.so.3`, `libssl.so.3`) | Apache-2.0 | OpenSSL **3.3.7** from an **Alpine 3.20** aarch64 rootfs; needed by `libSystem.Security.Cryptography.Native.OpenSsl.so`, otherwise it aborts with "No usable version of libssl was found" |
| libstdc++ / libgcc_s (`libstdc++.so.6`, `libgcc_s.so.1`) | GPL-3.0 **with the GCC Runtime Library Exception** | **GCC 13.2.1** from the same Alpine 3.20 crossrootfs; `libgcc_s` also provides the `_Unwind_*` symbols the MonoMod exception helper resolves. The GCC RLE explicitly permits redistributing these runtime libraries |
| `libc++_shared.so` | Apache-2.0 with LLVM exception | from the OpenHarmony SDK (`native/llvm/lib/aarch64-linux-ohos/`); the engine and both GDExtensions need it by soname |
| MonoMod / Harmony (`0Harmony.dll`, extracted `libmm_exhelper.so`) | MIT | **not** shipped by HSL: it is the copy inside the user's game / mod files. HSL patches two IL sites at staging time (Posix→Linux platform detection, `DropLibrary` path override) and extracts MonoMod's embedded `exhelper_linux_arm64.so` into the archive's `libs/` |
| `libfmod.so`, `libfmodstudio.so` | FMOD EULA (proprietary, redistributable only under that EULA) | the official **FMOD Engine 2.03.06 for OpenHarmony** package (available from <https://www.fmod.com/download>, free account required) — not in this repository |
| `libGodotFmod.android.template_release.arm64.so` | FMOD EULA (links FMOD) + MIT (binding) | **cross-compiled by us** from the open-source `utopia-rise/fmod-gdextension` `6.1.0-4.5.0` binding + `godot-cpp` 4.5 against the FMOD SDK headers/libs above, for `aarch64-linux-ohos` (musl). The `.android.template_release.arm64.so` name is **not** an Android binary — it is the exact file name the game's `addons/fmod/fmod.gdextension` lists under `android.{debug,release}.arm64`, and Godot resolves it as `exe_dir/<basename>`, so the name has to match. See `docs/building.md` §5.4 |
| `libspine_godot.android.template_release.arm64.so` | Spine Runtimes License (proprietary, redistributable under that license) | **cross-compiled by us** from `EsotericSoftware/spine-runtimes` branch `4.2` (`spine-godot` GDExtension + `spine-cpp`) + `godot-cpp` 4.5, same toolchain. The `.android…` name exists for the same reason as FMOD's: it is what the game's `addons/spine/spine_godot_extension.gdextension` asks for |
| Slay the Spire 2 game data (PCK, C# assemblies, assets) | Mega Crit EULA | never redistributed; the "Diet" pack is produced locally from the user's own Steam copy |

> The 123 MiB NativeAOT composite image (`sts2.so`) is **not** used or shipped by HSL 3.x —
> the runtime is CoreCLR only. There is also no separate runtime HAP any more: the zip is
> assembled straight from the staged trees (`scripts/build_runtime_zip.py`), and everything
> above except the engine lives in it.

## The `Steamworks.NET.dll` replacement

`loader/coreclr/shims/steamworks` is HSL's own MIT code. It is a drop-in for the
game's `Steamworks.NET` (MIT, © Riley Labrecque) with the same assembly identity, so the
game's IL binds to it unchanged, but every "Steam" call becomes a frame on the HSL relay
over TCP instead of a P/Invoke into Valve's `steam_api64.dll`.

`gen/Types.g.cs` and `gen/Stubs.g.cs` are **machine output**: enum values, field names,
struct layouts and handle types were extracted once from the declarations in the copy of
`Steamworks.NET.dll` that ships inside the user's own game installation (via the
`StS2Patcher --emit-shim` tool used by the earlier AOT channel), then checked in so a
clean checkout builds without the game installed. Those declarations are Steamworks.NET
MIT content; the hand-written halves (`Api.cs`, `Bridge.cs`) and the transport are HSL's.
Nothing here contains or redistributes Valve's `steam_api64.dll`.

## Build-time only

| Component | License | How it is used |
|---|---|---|
| HarmonyOS SDK 26.0.1 + OpenHarmony NDK (API 23) + `hvigor` + Node.js 24 + JDK | Huawei SDK terms / Apache-2.0 / MIT / GPL-2.0+CE | HAP / `.app` build and signing (`DEVECO_SDK_HOME`, `OHOS_SDK`, `HOST_JDK`, `HSL_NODE`) |
| SCons (`py -3 -m pip install scons==4.11.1`) | MIT | engine and GDExtension build |
| `godot-cpp` 4.5 | MIT | GDExtension binding layer (build time only) |
| `patchelf` | GPL-3.0 | adds `DT_NEEDED` to the extracted MonoMod exception helper |
| `llvm-strip` (OpenHarmony SDK) | Apache-2.0 with LLVM exception | strips the engine before zipping |
| `ilspycmd` (optional) | MIT | manual inspection of patched assemblies |
| `dotnet` SDK 9 | MIT | builds the `Steamworks.NET.dll` shim |
| amcl (`jdk/elf_loader`) | GPL-3.0 | **reference only** — no code copied; see the note at the top |
| Alpine `crossrootfs` | various (Alpine packages) | source of the OpenSSL 3 / libstdc++ / libgcc_s binaries |
| `uv` | Apache-2.0 / MIT | optional: runs a pinned SCons without installing it |
| HoKit | proprietary (user-installed) | local debug signing; never bundled, no key material in this repository |

## Notes for anyone publishing binaries

Redistributing FMOD, Spine or any game asset is governed by their own licences, not by
HSL's. The recommended public artifact set is **source + launcher HAP**; the
`hsl-runtime-coreclr.zip` payload should be produced locally by each user from their own
Steam installation, the official .NET runtime pack, the FMOD SDK they downloaded
themselves, and the GDExtensions they cross-compiled with `docs/building.md` §5.4.
No signing certificate, private key, provisioning profile or device identifier is part of
this repository.
