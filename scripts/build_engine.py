#!/usr/bin/env python3
"""Build the Godot 4.5.1 OpenHarmony arm64 engine.

The engine sources are the `engine/godot` git submodule (fork
`cocolinfff/godot-hsl-ohos`, branch `hsl-4.5.1-ohos`, based on upstream
`4.5.1-stable`). The OpenHarmony port and every HSL hook live there as real
commits -- nothing is patched at build time any more, so the binary always
describes a commit that `scripts/engine_sync.py` can verify.

The tree compiled is `HSL_ENGINE_SRC` (default: `engine/godot`); set it to an
out-of-tree copy to keep an incremental build tree while still diffing it
against the submodule.

Usage:
    py -3 -m pip install scons==4.11.1
    py -3 -I scripts/build_engine.py
    py -3 -I scripts/build_engine.py --bundle
    py -3 -I scripts/build_engine.py -j8      # trailing args go to scons
(--bundle packages the ArkTS/hvigor host template; other trailing args go to
 scons.)

The OpenHarmony toolchain is found through `OPENHARMONY_SDK_PATH`, which is
`OHOS_SDK` from hsl.env -- SCons appends `/native` itself, so pass the SDK root.
"""
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402  (needs sys.path first)

ENGINE = env.ENGINE_SRC
SDK = str(env.OHOS_SDK)
LOG = env.BUILD / "engine-build.log"

# `--bundle` switches generate_bundle=yes: SCsub packages libgodot.so into the
# hvigor/ArkTS template and emits bin/openharmony_release_arm64.zip (the host
# project). Everything else goes straight to scons.
bundle = "--bundle" in sys.argv
trailing = [a for a in sys.argv[1:] if a != "--bundle"]

if not (ENGINE / "SConstruct").is_file():
    sys.exit(
        f"!! {ENGINE}/SConstruct missing -- the engine submodule is not checked out.\n"
        "   run: git submodule update --init --depth 1 engine/godot\n"
        "   (or point HSL_ENGINE_SRC at an existing Godot source tree)"
    )

cmd = [
    "scons",  # provided by `pip install scons==4.11.1`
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
LOG.parent.mkdir(parents=True, exist_ok=True)
with LOG.open("w", encoding="utf-8") as log:
    p = subprocess.run(cmd, cwd=str(ENGINE), stdout=log, stderr=subprocess.STDOUT)
print(f"  scons exit={p.returncode}")
sys.exit(p.returncode)
