#!/usr/bin/env python3
"""Let HSL_AUDIO_DUMMY=1 force Godot's Dummy audio driver.

OpenHarmony system libraries CFI-check indirect calls into the engine. Code that
hsl_elf maps from a runtime pack is not registered in the OS CFI shadow, so the
audio write callback traps in __cfi_slowpath_diag. Until callbacks are routed
through the HAP-resident shim (docs/14), Dummy audio keeps the rest of the engine
usable. Idempotent; run before scripts/build_engine.py.
"""
from pathlib import Path
import os
import sys

ROOT = Path(__file__).resolve().parents[2]
ENGINE = Path(os.environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))
SRC = ENGINE / "main" / "main.cpp"
ANCHOR = '\tGLOBAL_DEF_RST_NOVAL("audio/driver/driver", AudioDriverManager::get_driver(0)->get_name());\n'
PATCH = ANCHOR + '''#if defined(OPENHARMONY_ENABLED)
	if (OS::get_singleton()->get_environment("HSL_AUDIO_DUMMY") == "1") {
		audio_driver = "Dummy";
	}
#endif
'''


def main() -> int:
    if not SRC.is_file():
        sys.exit(f"!! {SRC} missing")
    s = SRC.read_text(encoding="utf-8", errors="surrogateescape")
    if "HSL_AUDIO_DUMMY" in s:
        print("  already patched")
        return 0
    if ANCHOR not in s:
        sys.exit("!! audio driver setting anchor not found")
    s = s.replace(ANCHOR, PATCH, 1)
    SRC.write_text(s, encoding="utf-8", errors="surrogateescape")
    print(f"  patched {SRC}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
