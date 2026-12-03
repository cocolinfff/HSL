#!/usr/bin/env python3
"""Build the Godot 4.5.1 OpenHarmony arm64 engine from build/engine-src.

The engine source is a patched COPY (scripts/patch_engine.py), never the pristine
third_party tree. This wrapper pins the cwd, the scons version, the SDK path and
all load-bearing flags so a build cannot silently drift.

Usage:
    uv run --with scons==4.11.1 python -I scripts/build_engine.py
    uv run --with scons==4.11.1 python scripts/build_engine.py --bundle
(--bundle packages the ArkTS/hvigor host template; other trailing args go to
 scons, e.g. -j8.)
"""
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ROOT / "build" / "engine-src"
sys.path.insert(0, str(Path(__file__).resolve().parent))
import _env  # noqa: E402  (needs sys.path first)

SDK = str(_env.OHOS_SDK)
LOG = ROOT / "build" / "engine-build.log"

# `--bundle` switches generate_bundle=yes: SCsub packages libgodot.so into the
# hvigor/ArkTS template and emits bin/openharmony_release_arm64.zip (the host
# project). Everything else goes straight to scons.
bundle = "--bundle" in sys.argv
trailing = [a for a in sys.argv[1:] if a != "--bundle"]

if not (ENGINE / "SConstruct").is_file():
    sys.exit(f"!! {ENGINE}/SConstruct missing -- run scripts/patch_engine.py first")

# Idempotent engine patches (render scale etc.) live outside the template, so
# re-running them every build keeps build/engine-src in the intended state.
patch_script = ROOT / "tools" / "patch_engine.py"
if patch_script.is_file():
    subprocess.run([sys.executable, str(patch_script)], check=True)

cmd = [
    "scons",  # provided by `uv run --with scons==4.11.1`
    "platform=openharmony", "arch=arm64", "target=template_release",
    "module_mono_enabled=yes", "vulkan=yes", "opengl3=no", "use_volk=yes",
    f"OPENHARMONY_SDK_PATH={SDK}",
    "generate_bundle=yes" if bundle else "generate_bundle=no",
    "-j6",
]
cmd += trailing

print(f"  cwd   {ENGINE}")
print(f"  cmd   {' '.join(cmd)}")
print(f"  log   {LOG}")
with LOG.open("w", encoding="utf-8") as log:
    p = subprocess.run(cmd, cwd=str(ENGINE), stdout=log, stderr=subprocess.STDOUT)
print(f"  scons exit={p.returncode}")
sys.exit(p.returncode)
