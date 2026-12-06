#!/usr/bin/env python3
"""Compile the unused 3D attractor/collider code out of the particles shader.

WHY
---
`servers/rendering/renderer_rd/shaders/particles.glsl` always compiles the whole
attractor switch (Sphere/Box/VectorField + sampler3D reads) and the whole
collider switch (2D SDF / 3D Box / SDF / HeightField), because both are
runtime-bounded loops with no `#ifdef` around them. On Maleoon 935 the resulting
compute pipeline costs **1.1-1.45 s** in `vkCreateComputePipelines`, and the
persistent `VkPipelineCache` is accepted by the driver but does not help.

The shipped Slay the Spire 2 pack never uses either feature:

    ParticleProcessMaterial blocks : 1424
      with collision_*             :    0
      with attractor_interaction   :    0   (note: the C++ default is TRUE,
                                            which is why gating on that flag
                                            silently disabled an earlier attempt)
    GPUParticlesAttractor* nodes   :    0
    GPUParticlesCollision* nodes   :    0

Measured effect (same device, same pack, `[psocache] CREATE compute`):

    before: 1093.48 / 1102.27 / 1112.58 / 1138.11 / 1196.68 ms
    after :    2.5 / 2.9 / 3.4 / 4.9 / 5.0 ms

WHAT
----
1. `particles.glsl`: wrap the attractor loop and the collider block in
   `#ifndef HSL_NO_ATTRACTORS` / `#ifndef HSL_NO_COLLIDERS`.
2. `ParticlesStorage::ParticlesStorage()`: add both defines to the particles
   ShaderRD defines, gated by the project setting
   `rendering/particles/enable_3d_attractors_colliders` (default false).

Applying the define at the ShaderRD level (not per material) is what makes it
cover *custom* `.gdshader` particle materials too. A per-material version was
tried and measured `PSC_PIPE ... FULL` for those.

Do not trim only the collider half: the two blocks are what make the compile
expensive, and a partially trimmed build still measured ~1.1 s.

Revert for a 3D project by setting the project setting to true:

    [rendering]
    particles/enable_3d_attractors_colliders=true

    HSL_ENGINE_SRC=<engine-src> py -3 engine/patches/particles_attractor_trim.py
"""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent.parent
ENGINE = Path(__import__("os").environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))

GLSL = "servers/rendering/renderer_rd/shaders/particles.glsl"
STORAGE = "servers/rendering/renderer_rd/storage_rd/particles_storage.cpp"

changes: list[str] = []


def patch(rel: str, old: str, new: str, label: str, count: int = 1, marker: str = "") -> None:
    p = ENGINE / rel
    if not p.is_file():
        sys.exit(f"!! {p} missing")
    s = p.read_text(encoding="utf-8", errors="surrogateescape")
    look = marker or new
    if look in s:
        print(f"  ==   {label}: already applied")
        return
    n = s.count(old)
    if n != count:
        sys.exit(f"!! {rel}: anchor for [{label}] found {n}x, expected {count}")
    p.write_text(s.replace(old, new, count), encoding="utf-8", errors="surrogateescape")
    changes.append(label)
    print(f"  ++   {label}")


ATTR_OLD = "\t\tfor (uint i = 0; i < FRAME.attractor_count; i++) {\n\t\t\tvec3 dir;\n\t\t\tfloat amount;"
ATTR_NEW = "#ifndef HSL_NO_ATTRACTORS\n" + ATTR_OLD

ATTR_END_OLD = "\t\t\tattractor_force -= mass * amount * dir * FRAME.attractors[i].strength;\n\t\t}\n"
ATTR_END_NEW = ATTR_END_OLD + "#endif // HSL_NO_ATTRACTORS\n"

COL_OLD = "\t\tif (FRAME.collider_count == 1 && FRAME.colliders[0].type == COLLIDER_TYPE_2D_SDF) {"
COL_NEW = "#ifndef HSL_NO_COLLIDERS\n" + COL_OLD

COL_END_OLD = "\t\t\t}\n\t\t}\n\t}\n\n\tif (particle_active) {\n#CODE : PROCESS"
COL_END_NEW = "\t\t\t}\n\t\t}\n#endif // HSL_NO_COLLIDERS\n\t}\n\n\tif (particle_active) {\n#CODE : PROCESS"

DEF_OLD = '\t\tString defines = "#define SAMPLERS_BINDING_FIRST_INDEX " + itos(SAMPLERS_BINDING_FIRST_INDEX) + "\\n";\n'
DEF_NEW = DEF_OLD + (
    "\t\t// HSL: see engine/patches/particles_attractor_trim.py. The attractor and\n"
    "\t\t// collider blocks are dead code for this game (0 uses in the shipped PCK)\n"
    "\t\t// and dominate vkCreateComputePipelines (1.1-1.45 s -> 2-5 ms). Applied at\n"
    "\t\t// the ShaderRD level so custom particle materials are covered too.\n"
    "\t\tif (!bool(GLOBAL_DEF(\"rendering/particles/enable_3d_attractors_colliders\", false))) {\n"
    "\t\t\tdefines += \"#define HSL_NO_ATTRACTORS\\n\";\n"
    "\t\t\tdefines += \"#define HSL_NO_COLLIDERS\\n\";\n"
    "\t\t}\n"
)


def main() -> int:
    patch(GLSL, ATTR_OLD, ATTR_NEW, "particles.glsl: attractor guard start",
          marker="#ifndef HSL_NO_ATTRACTORS")
    patch(GLSL, ATTR_END_OLD, ATTR_END_NEW, "particles.glsl: attractor guard end",
          marker="#endif // HSL_NO_ATTRACTORS")
    patch(GLSL, COL_OLD, COL_NEW, "particles.glsl: collider guard start",
          marker="#ifndef HSL_NO_COLLIDERS")
    patch(GLSL, COL_END_OLD, COL_END_NEW, "particles.glsl: collider guard end",
          marker="#endif // HSL_NO_COLLIDERS")
    patch(STORAGE, DEF_OLD, DEF_NEW, "particles_storage: emit the defines",
          marker="HSL_NO_ATTRACTORS")
    print(f"\n  {len(changes)} changes applied to {ENGINE}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
