# PCK mods now, hybrid runtime later

## 1. What the current runtime is

`sts2.so` (123 MB) is a **NativeAOT** image: strings contain `NativeAOT`,
`System.Private.CoreLib`, no `coreclr_initialize`, no `clrjit`, no
`AssemblyLoadContext` loader. Consequences:

- assemblies cannot be loaded at run time (`Assembly.LoadFrom` /
  `Assembly.Load(byte[])` are `PlatformNotSupported`);
- no JIT, no `Reflection.Emit`, no dynamic method / Harmony `DynamicMethod`;
- only code that was AOT-compiled into the image exists.

The engine (`libgodot.so`) still contains the mono module's
`hostfxr → coreclr → NativeAOT` fallback, and `Hsts1/build/hsl/runtime/native/`
already has `libcoreclr.so` (6.8 MB), `libclrjit.so`, `libclrgc.so` from
`ohos-dotnet-runtime`, so the managed path is a runtime-pack decision, not an
engine rewrite.

## 2. Can a NativeAOT body run mods through an interpreter?

Short answer: **no for arbitrary StS2 mods**. The obstacles are structural, not
performance:

1. **Type identity / object layout.** A mod's `CardModel` must be the *same*
   runtime type as the game's `CardModel`. An interpreter hosted inside the AOT
   image would have to materialise the game's types, generics, vtables and
   static state — i.e. reimplement the CLR type system, which is exactly what
   an AOT image does not expose.
2. **No metadata for dynamic code.** The AOT image only keeps reflection
   metadata for what the compiler decided to keep; `Type.GetType`,
   `MakeGenericType`, `Activator.CreateInstance` for mod-only types are not
   available.
3. **GC.** Mod-created objects must live in the same GC heap as game objects.
   A separate interpreter runtime cannot hand its objects to NativeAOT's GC.
4. **Harmony.** Almost every DLL mod uses `0Harmony` (`PatchAll`, transpilers,
   `DynamicMethod`). That requires runtime metadata, JIT stubs and method
   detouring inside the *same* runtime; an interpreter cannot patch AOT code
   without a runtime hook that does not exist.
5. **Registration.** Even a content-only PCK is registered by the C# `ModManager`
   (`TryLoadMod`, `ModManifest`, `ModPoolContent`). That code exists only as AOT
   machine code; it cannot be extended from outside.

An interpreter could only work for mods that were **known at AOT build time**
(compiled together with the body), which is the "per-mod rebuild" path, not a
user-installable mod system.

## 3. Realistic hybrid designs

### D1 — CoreCLR + R2R body (the only general answer)

Ship `libcoreclr` + Godot mono module, run the original `sts2.dll` as
ReadyToRun (fast startup, IL fallback), and let the normal .NET loader load
mod DLLs and JIT them. "Interpreter" is unnecessary: the device already grants
`ALLOW_WRITABLE_CODE_MEMORY` (JIT works); CoreCLR has no IL interpreter anyway
(that is Mono).

Work items / risks:

| Item | Risk |
|---|---|
| `coreclr_initialize` returns `0x800701E7` (ERROR_INVALID_ADDRESS) | GC region reservation / PAL `mmap` on OHOS; needs `DOTNET_GCHeapHardLimit`, segment sizing, maybe a PAL patch |
| Godot mono module build for OpenHarmony | engine rebuild + `GodotSharp` API assemblies path |
| `crash_guard` signal handlers vs CoreCLR's | chain/uninstall our handlers before managed start |
| Memory / startup | CoreCLR + R2R image + PCK; measure on 16 GB device |
| Steamworks shim | move LAN patches from `sts2.so` to C#/Harmony or a shim assembly |
| Workshop enumeration | replace Steam UGC with a local `mods/` scan (C# patch or fake Steamworks assembly) |

### D2 — NativeAOT body + out-of-process CoreCLR "mod service"

Possible only for tooling/UI sidecars. Game objects, hooks and Harmony patches
cannot cross the process boundary; not a mod runtime.

### D3 — NativeAOT + script/data mods (what we have)

Support exactly two mod classes:

- PCK resource replacement (mount with `p_replace_files=true`) — works today;
- PCK + Godot autoload (our `hsts_tuning` contract) — works today.

This keeps the launcher/runtime architecture, 220 MB runtime, fastest startup
and zero CoreCLR risk. It cannot run C# mods or content that needs
`ModManager` registration.

### D4 — AOT-with-mods at build time

Weave mod DLLs into `sts2.dll` and AOT the result. Fine for a curated bundle,
useless for a store-like user experience (one 120 MB runtime per mod set).

## 4. Recommendation

1. **Now (and after the device goes offline):** finish PCK mod compatibility in
   the shell — folder import, manifest parsing, `资源替换` vs `DLL 不支持`
   labels, sandbox mirroring, engine-side "content pack mounted" logging.
   This is testable without the managed runtime and does not change the
   architecture.
2. **Next decision point:** prototype D1 in isolation (CoreCLR hello + Harmony
   patch, no game). Only if `coreclr_initialize` can be fixed does D1 become a
   product plan; otherwise stay on D3 and document the limitation.
3. **Do not build dll2pck.** It only helps data-only mods and creates a false
   expectation for code mods.

## 5. Compatibility matrix (current runtime)

| Mod | Result |
|---|---|
| Retexture / font / localization PCK | ✅ |
| `hsts_tuning`-style autoload PCK | ✅ |
| Character/card/relic content PCK (`LieRenTVmod`) | ❌ needs `ModManager` |
| Any `.dll` mod | ❌ needs CoreCLR |
| PCK + DLL mixed | ❌ |
