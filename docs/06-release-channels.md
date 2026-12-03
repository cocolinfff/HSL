# Release channels: stable vs beta

> 2026-12-03 起：两个模块已合并为单模块 `entry`（引擎来自 runtime pack），本文下面
> 关于“壳与 runtime 必须成对安装”的说明只适用于历史构建。

Two independent, side-by-side build trees. Nothing experimental may land in the
stable tree.

| | stable | beta |
|---|---|---|
| payload dir | `build/hap-payload/` | `build/payload-beta/` |
| build tree | `build/hsl/` | `build/hsl-beta/hsl/` |
| runtime pack id | `sts2-dev` | `sts2-beta` |
| launcher HAP | `build/hsl/launcher/*.hap` | `build/hsl-beta/hsl/launcher/*.hap` |

Because the runtime **pack id** differs, both runtimes can live on the device at
the same time (`Download/HSL/runtimes/sts2-dev`, `.../sts2-beta`); the launcher
lets an instance pick either one. No reinstall, no data loss.

## Building beta

```bash
# 1. engine change -> beta payload (stable payload is never touched)
cd D:/py/Hsts1/build/engine-src
uv run --with scons==4.11.1 scons platform=openharmony arch=arm64 \
  target=template_release module_mono_enabled=yes vulkan=yes opengl3=no \
  use_volk=yes OPENHARMONY_SDK_PATH=D:/py/Hunciv/sdk/ohos/23 generate_bundle=no -j6
cp bin/libgodot.openharmony.template_release.arm64.so D:/py/HSL/build/payload-beta/libgodot.so

# 2. beta runtime pack (network/file install, no HAP install)
HSL_PAYLOAD=D:/py/HSL/build/payload-beta HSL_BUILD=D:/py/HSL/build/hsl-beta \
  py -3 -I scripts/build_runtime_pack.py --id sts2-beta --version beta-$(date +%Y%m%d)

# 3. beta devhost HAP (only for on-device engine testing)
HSL_PAYLOAD=D:/py/HSL/build/payload-beta HSL_BUILD=D:/py/HSL/build/hsl-beta \
HSL_HOST_TEMPLATE=D:/py/Hsts1/poc/host \
  py -3 -I scripts/build_launcher.py --with-devhost

# 4. sign (same bundle/profile as stable)
HOKIT_P12_PWD=... py -3 scripts/sign_hap_hokit.py \
  --hap build/hsl-beta/hsl/launcher/hsl-runtime-unsigned.hap \
  --bundle com.sts2ohos.hsl --profile build/hokit-provision/com.sts2ohos.hsl.p7b
```

Promotion rule: a beta pack graduates to stable only after
(a) device launch reaches the main menu, (b) a mod mount test passes, (c) FPS /
load time are no worse than the stable pack.

## Current beta content (`sts2-beta`, engine 4.5.1 + 2026-12-03 patches)

1. **Mod global-class guard.** Mounting a Workshop pack that ships
   `.godot/global_script_class_cache.cfg` (most of them do, since Godot always
   writes one) replaces the game's cache; `_load_resource_pack()` then calls
   `refresh_global_class_list()`, which re-reads the replaced file. Measured on
   the real binary: **72 global script classes → 0 after mount**. The loader now
   snapshots `ProjectSettings::get_global_class_list()` before mounting mods and
   restores it with the new `ProjectSettings::restore_global_class_list()`
   (no file write, works on a read-only pack).
2. **Content-pack logging.** Packs without `autoload`/`script` print
   `HSL mod: content pack mounted <path>` so a mounted-but-unregistered pack is
   distinguishable from a failed mount.

## Verified on PC (real game binary, diet PCK + `LieRenTVmod`)

| Check | Result |
|---|---|
| remap sidecar visible only after mount | ✅ |
| 5 remapped scenes load | ✅ |
| base UID resolution after mount | ✅ |
| global class list after mount (without guard) | ❌ 72 → 0 |

## Installing beta over the user's own builds

The installed bundle may carry a higher `versionCode` (the launcher module is
edited in parallel), and `bm install` refuses downgrades (`9568263`). Two ways
out:

1. Rebuild beta from the current launcher source with `HSL_PAYLOAD=build/payload-beta`
   (keeps the beta engine and picks up the newest shell code).
2. Repack an already-built beta HAP: rewrite `versionCode` inside `module.json`
   in the zip and re-sign (`build/hsl-beta/bump/` holds such a copy at 7000019).

Never rebuild only one of the two HAPs: shell and runtime module must share the
same `versionCode`, and a runtime module built without `HSL_PAYLOAD` silently
drops the beta engine (falls back to `build/hap-payload`).

## Why the shell cannot be updated alone (and the cheap workaround)

One bundle, two HAPs: `entry` (shell, 1.7 MB) and `runtime` (engine libs +
AOT payload, 221 MB). OpenHarmony requires **every HAP of a bundle to carry the
same `versionCode`**, and `bm install -r -p <one hap>` interprets the missing
HAP as *remove that module*. Consequences:

* `bm install` with only the shell **uninstalls the runtime module** (bundle
  loses `libgodot.so` / `sts2.so` and the game stops launching);
* a new shell version cannot reuse the runtime HAP still on the device unless
  the versionCodes match (`9568263 install version downgrade` otherwise);
* the 221 MB is *only* on the wire because the engine lives inside the HAP.

### Cheap iteration (works today)

```bash
# freeze the version at the value already installed
HSL_VERSION_CODE=7000022 HSL_PAYLOAD=build/payload-beta HSL_HOST_TEMPLATE=D:/py/Hsts1/poc/host   py -3 -I scripts/build_launcher.py --with-devhost
py -3 scripts/sign_hap_hokit.py --hap build/hsl/launcher/hsl-shell-unsigned.hap ...
# send 1.7 MB, then install *both*: new shell + runtime HAP already on device
hdc file send build/hsl/launcher/hsl-shell-unsigned-hokit-signed.hap /data/local/tmp/hslb3
hdc shell "bm install -r -g -p /data/local/tmp/hslb3/hsl-shell-...hap                                   /data/local/tmp/hslb3/hsl-runtime-...hap"
```

Same-version reinstall is accepted (verified on device). Keep the signed runtime
HAP in `/data/local/tmp/hslbN/`; it is the second argument of every later
install. Re-pin only when the *engine payload* changes — that is the only case
that must re-send 221 MB.

### The real fix

The runtime module exists only because the engine (`libgodot.so` + `sts2.so`)
currently has to be inside the HAP, so `dlopen` can resolve it. The target
architecture — engine loaded from `Download/HSL/runtimes/<id>/libs` by our ELF
loader, HAP stays ~1.5 MB, runtime arrives as a *pack* (network/file import,
never installed) — removes the coupling completely:

* engine change ⇒ new runtime **pack** (89 MB zip, imported through the UI, no
  reinstall, no versionCode);
* shell change ⇒ 1.7 MB.

Blocked on the loader: TLS relocations (582 in `libgodot.so`), TLSDESC, IFUNC and
`__register_frame` support. That work — not the packaging — is what makes the
two parts independent.
