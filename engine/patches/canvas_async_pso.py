#!/usr/bin/env python3
"""Non-blocking canvas Vulkan pipeline (PSO) creation.

WHY
---
`RendererCanvasRenderRD` forces `wait_for_compilation = true` for every canvas
PipelineKey (renderer_canvas_render_rd.cpp:

    bool wait_for_compilation = r_pipeline_key.ubershader || ubershader_iterations == 1;

and `ubershader_iterations` is the literal 1, so the expression is *always*
true). The first draw of any new key therefore blocks the render thread inside
`pipeline_hash_map.get_pipeline()` -> `wait_for_pipeline()` ->
`RD::render_pipeline_create()` -> `vkCreateGraphicsPipelines`.

Measured on Maleoon 935 / HarmonyOS PC with the shipped StS2 PCK: 50-111 ms per
key, e.g.

    +PSO hash=1079882141 ver=71 var=4(ATTRIBUTES) vtx=6 prim=5  92.25 ms
    +PSO hash=1632729391 ver=24 var=4(ATTRIBUTES) vtx=4 prim=5 111.05 ms

That is the residual "some animations drop frames" symptom: the shader/PSO
warm-up (`hsl_warmup.gd`, `mods/hsl-vulkan-warmup`) can only draw the
(shader x variant x vertex-format) combinations it can construct, and the game
keeps finding new ones at runtime. Every miss is a hard stall on the frame that
first shows the effect.

WHAT
----
The pipeline hash map already supports exactly what the 3D renderer uses
(`pipeline_hash_map_rd.h:171`): compile the key on a worker thread and return an
empty RID until it is ready. This patch stops forcing the synchronous wait and
makes the four canvas draw paths skip a batch/surface whose pipeline is not
compiled yet, so the effect simply appears 1-2 frames later instead of freezing
the frame for up to 111 ms.

Toggle (default: enabled):

    [rendering]
    rendering_device/canvas_async_pipeline=false

Idempotent; run via scripts/patch_engine.py or directly:
    HSL_ENGINE_SRC=<engine-src> py -3 engine/patches/canvas_async_pso.py
"""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent.parent
ENGINE = Path(__import__("os").environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))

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


CANVAS = "servers/rendering/renderer_rd/renderer_canvas_render_rd.cpp"

HELPER_ANCHOR = "RID RendererCanvasRenderRD::_get_pipeline_specialization_or_ubershader("

HELPER = '''// ---- HSL: non-blocking canvas pipeline creation ---------------------------
//
// A first-use canvas PipelineKey used to stall the render thread inside
// vkCreateGraphicsPipelines (wait_for_compilation is forced true below; the
// ubershader loop has a literal iteration count of 1, so the expression is
// always true). On Maleoon 935 that is 50-110 ms per key, i.e. the "some
// animations drop frames" symptom. With this switch the key is compiled on a
// worker thread and the draw is skipped until it lands (1-2 frames of pop-in
// for that effect). Disable via:
//     [rendering]
//     rendering_device/canvas_async_pipeline=false
static bool _hsl_canvas_async_pipeline() {
	static int cached = -1;
	if (cached < 0) {
		bool enabled = true;
		ProjectSettings *ps = ProjectSettings::get_singleton();
		if (ps && ps->has_setting("rendering/rendering_device/canvas_async_pipeline")) {
			enabled = bool(ps->get("rendering/rendering_device/canvas_async_pipeline"));
		}
		cached = enabled ? 1 : 0;
	}
	return cached == 1;
}

RID RendererCanvasRenderRD::_get_pipeline_specialization_or_ubershader('''

WAIT_OLD = "\t\tbool wait_for_compilation = r_pipeline_key.ubershader || ubershader_iterations == 1;\n"
WAIT_NEW = (
    "\t\t// HSL: never stall the render thread on a new canvas key.\n"
    "\t\tbool wait_for_compilation = _hsl_canvas_async_pipeline() ? false : (r_pipeline_key.ubershader || ubershader_iterations == 1);\n"
)

RECT_OLD = (
    "\t\t\tpipeline = _get_pipeline_specialization_or_ubershader(p_shader_data, pipeline_key, push_constant);\n"
    "\t\t\tRD::get_singleton()->draw_list_bind_render_pipeline(p_draw_list, pipeline);\n"
)
RECT_NEW = (
    "\t\t\tpipeline = _get_pipeline_specialization_or_ubershader(p_shader_data, pipeline_key, push_constant);\n"
    "\t\t\tif (pipeline.is_null()) {\n"
    "\t\t\t\tbreak; // HSL: pipeline still compiling on a worker thread; draw it next frame.\n"
    "\t\t\t}\n"
    "\t\t\tRD::get_singleton()->draw_list_bind_render_pipeline(p_draw_list, pipeline);\n"
)

MESH_OLD = (
    "\t\t\t\tpipeline = _get_pipeline_specialization_or_ubershader(p_shader_data, pipeline_key, push_constant, mesh_instance, surface, j, &vertex_array);\n"
    "\t\t\t\tRD::get_singleton()->draw_list_bind_render_pipeline(p_draw_list, pipeline);\n"
)
MESH_NEW = (
    "\t\t\t\tpipeline = _get_pipeline_specialization_or_ubershader(p_shader_data, pipeline_key, push_constant, mesh_instance, surface, j, &vertex_array);\n"
    "\t\t\t\tif (pipeline.is_null()) {\n"
    "\t\t\t\t\tcontinue; // HSL: pipeline still compiling; this surface appears next frame.\n"
    "\t\t\t\t}\n"
    "\t\t\t\tRD::get_singleton()->draw_list_bind_render_pipeline(p_draw_list, pipeline);\n"
)


def main() -> int:
    patch(CANVAS, HELPER_ANCHOR, HELPER, "canvas async pipeline helper",
          marker="_hsl_canvas_async_pipeline")
    patch(CANVAS, WAIT_OLD, WAIT_NEW, "canvas async pipeline wait",
          marker="_hsl_canvas_async_pipeline() ? false")
    # TYPE_RECT/TYPE_NINEPATCH, TYPE_POLYGON and TYPE_PRIMITIVE share this shape
    # (two space-indented tabs + the identical bind line), so they are patched
    # separately: the first occurrence is RECT, then POLYGON, then PRIMITIVE.
    p = ENGINE / CANVAS
    s = p.read_text(encoding="utf-8", errors="surrogateescape")
    if s.count(RECT_OLD) != 3:
        sys.exit(f"!! {CANVAS}: expected 3 rect/polygon/primitive bind sites, "
                 f"found {s.count(RECT_OLD)}")
    if RECT_NEW not in s:
        s = s.replace(RECT_OLD, RECT_NEW, 3)
        p.write_text(s, encoding="utf-8", errors="surrogateescape")
        changes.append("canvas async pipeline null guards (rect/polygon/primitive)")
        print("  ++   canvas async pipeline null guards (rect/polygon/primitive)")
    if p.read_text(encoding="utf-8", errors="surrogateescape").count(RECT_NEW) != 3:
        sys.exit("!! null guards were not written; refusing to continue")
    patch(CANVAS, MESH_OLD, MESH_NEW, "canvas async pipeline null guard (mesh)",
          marker="this surface appears next frame")

    print(f"\n  {len(changes)} changes applied to {ENGINE}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
