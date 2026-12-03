# Mods (PCK + autoload)

## Contract

A mod is a directory `HSL/mods/<id>/` with:

```
mod.json     {"id":"<id>","name":"...","version":"1.0","autoload":"Name","script":"res://mods/<id>/main.gd"}
main.gd      Node script, added as an autoload singleton
...          any other resources (textures, scenes) under the same prefix
```

`HSL/scripts/build_mod_pck.py --src HSL/mods/<id> --out build/mods` produces
`<id>.pck` (Godot pack v3, paths prefixed `mods/<id>/`) and `<id>.json`
(the sidecar manifest the engine reads).

## Loading

The engine has one small hook (`HSL/phase3-mods/patch_mod_loader.py`,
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
