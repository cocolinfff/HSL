#!/usr/bin/env python3
"""Engine mod loader: mount external .pck mods and register their autoloads.

A mod is a Godot pack plus a sidecar manifest, both living next to the cached
game pack (the shell copies the selected instance's mods there before launch):

    <main pack dir>/mods/<id>.pck      res://mods/<id>/**
    <main pack dir>/mods/<id>.json     {"id","name","autoload","script",...}

`autoload` is the singleton name and `script` the res:// path inside the pack.
The pack is mounted and the autoload registered before the engine instantiates
its autoload list, so a mod behaves like a project autoload without the game
PCK being modified.

Idempotent. Run before scripts/build_engine.py.
"""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
import os
ENGINE = Path(os.environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))
SRC = ENGINE / "main" / "main.cpp"
HDR = ENGINE / "core" / "config" / "project_settings.h"
CPP = ENGINE / "core" / "config" / "project_settings.cpp"

INC_ANCHOR = '#include "core/io/dir_access.h"\n'
INC_ADD = '#include "core/io/file_access.h"\n#include "core/io/json.h"\n'

ANCHOR = "\t\t\tif (!game_path.is_empty() || !script.is_empty()) {\n\t\t\t\t//autoload\n"
PATCH = """\t\t\tif (!game_path.is_empty() || !script.is_empty()) {
#ifdef OPENHARMONY_ENABLED
\t\t\t\t// HSL mod loader: mount <main pack dir>/mods/*.pck and register
\t\t\t\t// each pack's autoload before the list below is instantiated.
\t\t\t\t{
\t\t\t\t\tString hsl_mods_dir;
\t\t\t\t\tVector<String> hsl_candidates;
\t\t\t\t\tconst String hsl_env = OS::get_singleton()->get_environment("HSL_MODS_DIR");
\t\t\t\t\tif (!hsl_env.is_empty()) {
\t\t\t\t\t\thsl_candidates.push_back(hsl_env);
\t\t\t\t\t}
\t\t\t\t\tconst String hsl_files = OS::get_singleton()->get_environment("HSTS_FILES_DIR");
\t\t\t\t\tif (!hsl_files.is_empty()) {
\t\t\t\t\t\thsl_candidates.push_back(hsl_files.path_join("mods"));
\t\t\t\t\t}
\t\t\t\t\thsl_candidates.push_back(OS::get_singleton()->get_user_data_dir().path_join("mods"));
\t\t\t\t\thsl_candidates.push_back("/data/storage/el2/base/files/mods");
\t\t\t\t\tfor (const String &hsl_candidate : hsl_candidates) {
\t\t\t\t\t\tif (DirAccess::dir_exists_absolute(hsl_candidate)) {
\t\t\t\t\t\t\thsl_mods_dir = hsl_candidate;
\t\t\t\t\t\t\tbreak;
\t\t\t\t\t\t}
\t\t\t\t\t}
\t\t\t\t\tif (!hsl_mods_dir.is_empty() && DirAccess::dir_exists_absolute(hsl_mods_dir)) {
\t\t\t\t\t\t// Mod packs may ship .godot/global_script_class_cache.cfg; mounting
\t\t\t\t\t\t// replaces the base cache, so snapshot and restore it.
\t\t\t\t\t\tArray hsl_saved_classes = ProjectSettings::get_singleton()->get_global_class_list();
\t\t\t\t\t\tfor (const String &hsl_file : DirAccess::get_files_at(hsl_mods_dir)) {
\t\t\t\t\t\t\tif (!hsl_file.ends_with(".pck")) {
\t\t\t\t\t\t\t\tcontinue;
\t\t\t\t\t\t\t}
\t\t\t\t\t\t\tconst String hsl_pack = hsl_mods_dir.path_join(hsl_file);
\t\t\t\t\t\t\tif (!ProjectSettings::get_singleton()->load_resource_pack(hsl_pack, true, 0)) {
\t\t\t\t\t\t\t\tWARN_PRINT(vformat("HSL mod: cannot mount %s", hsl_pack));
\t\t\t\t\t\t\t\tcontinue;
\t\t\t\t\t\t\t}
\t\t\t\t\t\t\tconst String hsl_manifest = hsl_pack.get_basename() + ".json";
\t\t\t\t\t\t\tRef<JSON> hsl_json;
\t\t\t\t\t\t\thsl_json.instantiate();
\t\t\t\t\t\t\tif (hsl_json->parse(FileAccess::get_file_as_string(hsl_manifest)) != OK) {
\t\t\t\t\t\t\t\tWARN_PRINT(vformat("HSL mod: bad manifest %s", hsl_manifest));
\t\t\t\t\t\t\t\tcontinue;
\t\t\t\t\t\t\t}
\t\t\t\t\t\t\tconst Dictionary hsl_meta = hsl_json->get_data();
\t\t\t\t\t\t\tconst String hsl_name = hsl_meta.get("autoload", "");
\t\t\t\t\t\t\tconst String hsl_script = hsl_meta.get("script", "");
\t\t\t\t\t\t\tif (hsl_name.is_empty() || hsl_script.is_empty()) {
\t\t\t\t\t\t\t\tcontinue;
\t\t\t\t\t\t\t}
\t\t\t\t\t\t\tProjectSettings::AutoloadInfo hsl_info;
\t\t\t\t\t\t\thsl_info.name = hsl_name;
\t\t\t\t\t\t\thsl_info.path = hsl_script;
\t\t\t\t\t\t\thsl_info.is_singleton = true;
\t\t\t\t\t\t\tProjectSettings::get_singleton()->add_autoload(hsl_info);
\t\t\t\t\t\t\tprint_line(vformat("HSL mod: %s -> %s", hsl_name, hsl_script));
\t\t\t\t\t\t}
\t\t\t\t\t\tProjectSettings::get_singleton()->restore_global_class_list(hsl_saved_classes);
\t\t\t\t\t}
\t\t\t\t}
#endif
\t\t\t\t//autoload
"""

HDR_OLD = "\tbool load_resource_pack(const String &p_pack, bool p_replace_files, int p_offset);\n"
HDR_NEW = ("\t// HSL: the mod loader mounts packs after project setup.\n"
           "\tbool load_resource_pack(const String &p_pack, bool p_replace_files, int p_offset);\n")
HDR_ANCHOR = "protected:\n"


def patch_cpp() -> None:
    c = CPP.read_text(encoding="utf-8", errors="surrogateescape")
    if "restore_global_class_list" in c:
        return
    anchor = "void ProjectSettings::store_global_class_list(const Array &p_classes) {"
    if anchor not in c:
        sys.exit("!! project_settings.cpp: store_global_class_list not found")
    add = (
        "void ProjectSettings::restore_global_class_list(const Array &p_classes) {\n"
        "	// Used after mounting mod packs: keep the game's class list even though\n"
        "	// the mounted pack replaced res://.godot/global_script_class_cache.cfg.\n"
        "	global_class_list = p_classes;\n"
        "	is_global_class_list_loaded = true;\n"
        "}\n\n"
    )
    c = c.replace(anchor, add + anchor, 1)
    CPP.write_text(c, encoding="utf-8", errors="surrogateescape")
    print("  patched project_settings.cpp (restore_global_class_list)")


def patch_header() -> None:
    h = HDR.read_text(encoding="utf-8")
    if "restore_global_class_list" not in h:
        if HDR_OLD not in h:
            sys.exit("!! project_settings.h: load_resource_pack not found")
        h = h.replace(HDR_OLD, HDR_OLD
            + "	// HSL: restore a snapshot without touching the (read-only) pack cache.\n"
            + "	void restore_global_class_list(const Array &p_classes);\n", 1)
    if "HSL: the mod loader mounts packs" in h:
        HDR.write_text(h, encoding="utf-8")
        return
    if HDR_OLD not in h:
        sys.exit("!! project_settings.h: load_resource_pack not found")
    h = h.replace(HDR_OLD, "", 1)
    h = h.replace(HDR_ANCHOR, HDR_NEW + HDR_ANCHOR, 1)
    HDR.write_text(h, encoding="utf-8")
    print("  patched project_settings.h (load_resource_pack public)")


def main() -> int:
    if not SRC.is_file():
        sys.exit(f"!! {SRC} missing")
    patch_header()
    patch_cpp()
    s = SRC.read_text(encoding="utf-8", errors="surrogateescape")
    if "HSL mod loader: mount" in s:
        print("  already patched")
        return 0
    if ANCHOR not in s:
        sys.exit("!! anchor not found")
    if INC_ANCHOR not in s:
        sys.exit("!! include anchor not found")
    if "core/io/json.h" not in s:
        s = s.replace(INC_ANCHOR, INC_ANCHOR + INC_ADD, 1)
    s = s.replace(ANCHOR, PATCH, 1)
    SRC.write_text(s, encoding="utf-8", errors="surrogateescape")
    print(f"  patched {SRC.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
