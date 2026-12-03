#!/usr/bin/env python3
"""Engine-side compat so the ORIGINAL Steam PCK can load GDExtensions.

The shipped PCK has no `openharmony.*` entries in its `.gdextension` files.
Rather than rewriting the 1.9 GB PCK (or shipping a patched copy), the engine
falls back to the Android arm64 entry: it is the same aarch64 ELF, and
OS_Unix::open_dynamic_library already resolves the bare filename against the
HAP lib dir (exe_dir). This is what makes FMOD/Spine load with an untouched
game PCK.

Idempotent. Run before scripts/build_engine.py.
"""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "build" / "engine-src" / "core" / "extension" / "gdextension_library_loader.cpp"
ANCHOR = "\t\tif (!best_library_path.is_empty()) {\n"
PATCH = '''\t\t// HSL: the original PCK has no openharmony.* library entries. The Android
\t\t// arm64 build is the same aarch64 ELF and is packaged in the HAP lib dir, so
\t\t// reuse it instead of modifying the game data.
\t\tif (best_library_path.is_empty()) {
\t\t\tif (p_config->has_section_key("libraries", "android.release.arm64")) {
\t\t\t\tconst String android_path = p_config->get_value("libraries", "android.release.arm64");
\t\t\t\tbest_library_path = "res://libs/arm64-v8a/" + android_path.get_file();
\t\t\t} else if (p_config->has_section_key("libraries", "android.debug.arm64")) {
\t\t\t\tconst String android_path = p_config->get_value("libraries", "android.debug.arm64");
\t\t\t\tbest_library_path = "res://libs/arm64-v8a/" + android_path.get_file();
\t\t\t}
\t\t}

'''

def main() -> int:
    if not SRC.is_file():
        sys.exit(f"!! {SRC} missing")
    s = SRC.read_text(encoding="utf-8")
    if "HSL: the original PCK has no openharmony" in s:
        print("  already patched")
        return 0
    if ANCHOR not in s:
        sys.exit("!! anchor not found")
    s = s.replace(ANCHOR, PATCH + ANCHOR, 1)
    SRC.write_text(s, encoding="utf-8")
    print(f"  patched {SRC.relative_to(ROOT)}")
    return 0

if __name__ == "__main__":
    sys.exit(main())
