# Phase 4 — Launcher shell

Pure ArkTS/ArkUI launcher (no webview, no JS bundle, no third-party UI libs) plus
a separate `:game` process that hosts Godot. The shell process never loads
`libentry.so` / `libgodot.so`, so the launcher stays small and the game process
can crash without taking the UI down.

## Why this shape

| decision | reason |
|---|---|
| ArkUI only | no Web component, no embedded browser engine: a few MB of UI code instead of a runtime |
| `EntryAbility` + `GameAbility` in `:game` | engine memory, Vulkan driver and game heap live in the game process; the shell keeps a single ArkUI window |
| JSON files, not a DB | instances/versions are a handful of records; a readable tree is easier to debug on device |
| external game data | the HAP carries `libentry.so` only — **no engine, no .NET, no PCK**; the runtime comes from the zip, game data is imported by the user |
| stable `active/game.pck` link | `rawfile/_cl_` is read before the engine starts, so it points at a fixed path; the launcher re-points the symlink to the selected version |

## Data layout

Single user-visible root, AMCL GameStorage style:

```
<Download>/HSL/                 (Environment.getUserDownloadDir() + /HSL)
  games/<id>/{game.pck,meta.json}
  runtimes/<id>/{runtime.json,libs/,payload/}
  instances/<id>/instance.json
  active/game.pck
```

The `:game` process cannot open the public Download mount, so the shell keeps a
cache copy at `/data/storage/el2/base/files/games/dev/game.pck` and `_cl_`
points there. Download remains the single source of truth for the user.

## Old sandbox layout (`<filesDir>`)

```
versions/<vid>/meta.json          {id,name,importedAt,pckBytes,hasData}
versions/<vid>/game.pck           imported PCK
versions/<vid>/data/sts2.dll      managed assemblies (needed by P2/CoreCLR)
instances/<iid>/instance.json     {name,versionId,mods[],renderScale,mpHost,...}
instances/<iid>/mods/*.dll|*.pck  per-instance mod files (loaded from P3 on)
active/game.pck -> ../versions/<vid>/game.pck
mp_host.txt                       written before launch; native host exports HSTS_MP_HOST
stdout.log / stderr.log / crash.txt   evidence channels (native host)
```

## Screens

* `pages/Launcher` — single-screen PC workbench: instance sidebar, inline runtime
  pack switcher, game body selector, render scale / LAN host / console config,
  mod checklist & importer, readiness indicators, and launch dock.
* `pages/Import` — pick a game folder (folder picker), a `.zip` (system zlib), or
  type a path; scans for `SlayTheSpire2.pck` (+ optional managed assemblies),
  copies into `games/`, then creates a default instance.
* `pages/Runtime` — download/import/delete runtime packs (`runtime-*.zip`).
* `pages/Settings` — secondary menu for storage permissions, `:game` PCK cache
  warm/clear, LAN TCP 48700 status, launcher preferences, version cleanup, and about.
* `pages/Logs` — `crash.txt` / `stderr.log` / `stdout.log` (+ `.prev`).
* `pages/Game` — the XComponent + engine input bridge, unchanged from the
  validated host (`build/host/entry/src/main/ets/pages/Index.ets`).

## Build

```
py -3 -I scripts/build_launcher.py                   # debug HAP, unsigned
py -3 -I scripts/build_launcher.py --release --sign  # installable, HoKit-signed
```

Output: `build/hsl/launcher/hsl-launcher[-release]-unsigned.hap`, and
`…-unsigned-hokit-signed.hap` when `--sign` is used.
Its `libs/` holds `libentry.so` and **nothing else**: `build_launcher.py` wipes
`entry/libs/arm64-v8a/` before hvigor and then re-opens the HAP to prove it. The
engine and the whole .NET payload are mapped out of `hsl-runtime-coreclr.zip` at
runtime by `hsl_elf_loader.cpp`.

## Runtime zip (data, not installed)

```
py -3 -I scripts/build_runtime_zip.py        # -> build/hsl/runtime-zip/hsl-runtime-coreclr.zip
# device: Runtime page -> import zip, or push it to the debug LAN inbox
py -3 -I scripts/push_runtime.py --host <device-ip> \
    --file build/hsl/runtime-zip/hsl-runtime-coreclr.zip
```

The zip holds `libs/` + `managed/` + `runtime_manifest.json` (per-file md5 + the
engine md5). There is no runtime HAP and no `runtime.json` pack format any more:
the shell verifies the archive, unpacks it into el2 once and maps every library
with its own ELF loader.

The debug inbox listens on TCP 48700 (1 MB-ack protocol) and is UI-less by
design: a `*.pck` becomes the active game PCK, any other file is handed to the
runtime-zip import path.

## Launch chain

1. Launcher picks instance → `prepareLaunch()` symlinks `active/game.pck`.
2. `startAbility({abilityName:'GameAbility', parameters:{instanceId}})`.
3. `:game` process loads `libentry.so`, `_cl_` passes
   `--main-pack /data/storage/el2/base/files/active/game.pck` to `godot_init`.
4. `FileAccessOpenHarmony` forwards non-bundle absolute paths to
   `FileAccessUnix`, so the sandbox PCK is seekable like any file.
5. On exit, the launcher's Logs page shows `crash.txt` / `stderr.log`.

## Current limits (by design, until later phases)

* Mods are stored and toggled but **not loaded** yet — the runtime loader is P3.
* `renderScale` / `mpHost` are persisted; `mpHost` is wired through
  `mp_host.txt`, `renderScale` needs the P3/`port_compat` hook to reach the
  engine.
* The game code is still the AOT `sts2.so` inside the HAP; P2 replaces it with
  CoreCLR + the imported `sts2.dll` and the HAP drops ~113 MB.
* Import copies the PCK (~2 GB). A later pass can hard-link or stream from a
  user-granted directory.

## Sign & install

Same HoKit chain as the rest of the project (`--bundle` must match the HAP:
the profile is bundle-bound):

```
set HOKIT_P12_PWD=...
py -3 scripts/sign_hap_hokit.py --hap build/hsl/launcher/hsl-launcher-release-unsigned.hap \
    --bundle com.sts2ohos.hsl --connect <device-ip>:40483

py -3 -I scripts/device.py --connect <device-ip>:40483     # prints target + udid
hdc -t <target> file send build/hsl/launcher/hsl-launcher-release-unsigned-hokit-signed.hap /data/local/tmp/
hdc -t <target> shell "bm install -r -g -p /data/local/tmp/hsl-launcher-release-unsigned-hokit-signed.hap"
hdc -t <target> shell "aa start -b com.sts2ohos.hsl -a EntryAbility"
```

`scripts/hsl_device_test.py` wraps the whole loop (install, launch, screenshots, log
pull) if you would rather not type `hdc` by hand. Signing is `docs/building.md` §8,
the pre-flight checks §9.
