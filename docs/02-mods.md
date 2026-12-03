# Mods (PCK + autoload)

## Contract

A mod is a directory `mods/<id>/` with:

```
mod.json     {"id":"<id>","name":"...","version":"1.0","autoload":"Name","script":"res://mods/<id>/main.gd"}
main.gd      Node script, added as an autoload singleton
...          any other resources (textures, scenes) under the same prefix
```

`HSL/scripts/build_mod_pck.py --src HSL/mods/<id> --out build/mods` produces
`<id>.pck` (Godot pack v3, paths prefixed `mods/<id>/`) and `<id>.json`
(the sidecar manifest the engine reads).

## Loading

The engine has one small hook (`engine/patches/mod_loader.py`,
`Main::start()`): before the autoload list is instantiated it looks for

```
/data/storage/el2/base/files/mods/*.pck
```

mounts each pack with `ProjectSettings::load_resource_pack()`, then registers
`autoload`/`script` from the `.json` sidecar via `ProjectSettings::add_autoload()`.
That directory is the app-level sandbox shared with the `:game` process; the
public Download mount is not readable there.

The shell mirrors `Download/HSL/instances/<id>/mods/` into that directory in
`prepareLaunch()` (see `GameStorage.publishMods`), so enabling a mod for an
instance is data-only: no PCK edit, no runtime rebuild.

## Why an engine hook

Autoloads are baked into `project.godot` inside the game PCK and are only read
at startup; there is no runtime "mount an extra pack" API exposed to scripts.
Patching the PCK (the previous port did this) changes the game and is exactly
what produced the old render-scale autoload. The hook keeps the Steam PCK
byte-identical.

## Shipped mod

`hsts_tuning` — render scale (0.25/0.5/0.75/1.0) and VFX density, plus the
perf probe. It reuses the old `scripts/ohos_render_scale.gd` and relies on the
engine's `Window.render_scale` patch (`scripts/patch_engine.py`, section G).

## Workshop-style mods (PCK-only)

Steam Workshop items are flat folders: `<name>.pck` + `<name>.json`
(`id`, `name`, `version`, `has_pck`, `has_dll`, `dependencies`,
`affects_gameplay`). The shell imports them with **添加文件夹** (or drag the
folder's files) into `instances/<id>/mods/`; `publishMods()` mirrors
`.pck`/`.json` into the sandbox and the engine mounts every pack.

### Analysing a pack: `scripts/pck_mod_check.py`

```
py -3 -I scripts/pck_mod_check.py   --base "<Steam>/SlayTheSpire2.pck" --mod "<workshop>/<id>/<name>.pck"
```

It diffs the pack against the game index and reports new vs overridden
entries, remaps, and any engine-state files the pack ships. Exit code `0`
= mountable as-is, `2` = needs C# registration.

### Why resource mods work: `<path>.remap` wins

`ResourceLoader::_path_remap()` checks `FileAccess::exists(path + ".remap")`
**before** opening `path`. A pack that ships only a remap sidecar therefore
redirects an existing resource even though the game still has the original
file, and `load_resource_pack(pck, replace_files = true)` makes that sidecar
visible. Measured with the real game binary (diet PCK + `LieRenTVmod`):

| Check | Result |
|---|---|
| `res://scenes/creature_visuals/silent.tscn.remap` before mount | absent |
| after mount | present, points at `res://.godot/exported/…-silent.scn` |
| 5 remapped scenes `ResourceLoader.load()` | all OK |
| base UID still resolves after mount (`ResourceUID.get_id_path`) | OK |

So a workshop pack whose scenes/textures reach the game **through remaps of
existing paths** is fully functional on the NativeAOT runtime. `LieRenTVmod`
(3787753911) is exactly this: 469 new entries, 218 overrides, 112 remaps,
103 of which redirect a base resource → verdict `resource-override`.

### Hazards measured

| File in the mod pack | Effect |
|---|---|
| `.godot/global_script_class_cache.cfg` | measured on the real binary: **clobbers** the base list: measured 72 global script classes → 0 after mount, because `_load_resource_pack()` calls `refresh_global_class_list()` which re-reads the (now replaced) file. **Guarded**: `engine/patches/mod_loader.py` snapshots the list before mounting and calls `store_global_class_list()` afterwards. |
| `.godot/uid_cache.bin` | harmless: `load_from_cache(false)` merges without reset, base UIDs keep resolving. |
| `project.binary` / `project.godot` | inert: `_load_resource_pack()` never re-reads project settings; only the class list and UID cache are refreshed. |

### What still cannot work

| Mod kind | Why |
|---|---|
| PCK that **adds** characters/cards/relics without remapping an existing path | the game's C# `ModManager` (`TryLoadMod`, `ModManifest`, `ModPoolContent`) only enumerates Steam Workshop items; mounted packs are invisible to it and that code is AOT-compiled |
| `has_dll: true` / any `.dll` | NativeAOT image: no `Assembly.LoadFrom`, no JIT, no `Reflection.Emit`, no Harmony |

The launcher labels packs `资源替换` / `autoload` / `DLL 不支持` accordingly.

## Running the game managed (future)

Full DLL compatibility requires hosting CoreCLR (Godot mono module +
`libcoreclr`), see `docs/05-runtime-hybrid.md`. The engine already has a
`hostfxr → coreclr → NativeAOT` fallback chain, so that switch is a runtime
pack change, not a loader rewrite.
