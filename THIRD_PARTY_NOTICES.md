# Third-party notices

HSL itself (launcher, loader, engine patches, scripts, docs) is MIT-licensed, see
`LICENSE`. Artifacts produced by the build pull in the following components; none
of them are redistributed inside this repository.

| Component | License | How it is used |
|---|---|---|
| Godot Engine 4.5.1 | MIT | engine source is patched and built into `libgodot.so` (runtime pack) |
| .NET runtime / CoreCLR | MIT | `libcoreclr.so`, BCL assemblies (beta runtime pack only) |
| FMOD / FMOD Studio | FMOD EULA (proprietary) | `libfmod*.so` shipped by the game; redistributed only inside a runtime pack built from a user's own copy |
| Spine Runtimes | Spine Runtimes License | `libspine_godot*.so`, same as above |
| Harmony (0Harmony) | MIT | loaded by the game at runtime, not shipped by HSL |
| amcl (jdk/elf_loader) | GPL-3.0 | **reference only** — the ELF loader in `loader/elf/` is an independent implementation, no code copied |
| Slay the Spire 2 game data | Mega Crit EULA | never redistributed; the "diet" PCK is produced locally from the user's own Steam copy |

Before publishing binaries, check that redistributing FMOD/Spine/game assets is
permitted by their licences; the recommended public artifact set is
**source + launcher HAP**, with engine/payload packs produced by the user from
their own installation.
