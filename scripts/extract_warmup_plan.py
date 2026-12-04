#!/usr/bin/env python3
"""Extract a warm-up plan from the game PCK for `hsl_warmup.gd`.

Everything the 2D canvas renderer compiles lazily is derived here, from the
actual assets, instead of guessed:

  particle_materials  unique `ParticleProcessMaterial::MaterialKey` feature tuples.
                      Godot 4.5 builds one `shader_type particles` GDShader per key
                      (scene/resources/particle_process_material.h:158-188
                      `_compute_key()`), so each tuple is a separate SPIR-V module
                      and a separate compute PSO.
  shader_matrix       which node kinds actually draw each `.gdshader` / `.tres`
                      material. Godot's canvas PipelineKey includes ShaderVariant
                      (QUAD / NINEPATCH / PRIMITIVE / ATTRIBUTES...), so a shader
                      used on a Line2D needs a different PSO than the same shader
                      on a Sprite2D (renderer_canvas_render_rd.h:126-145).
  vfx_scenes          the combats' VFX scenes, minus debug bloat, for the silent
                      background preloader (CPU-side hitch: AssetCache.LoadAsset
                      falls back to a synchronous ResourceLoader.Load).
  post_process        whether the pack uses SubViewport / CanvasGroup /
                      BackBufferCopy / WorldEnvironment, i.e. whether the copy /
                      blur / blit / bokeh shader families are reachable at all.

Output: launcher/entry/src/main/resources/rawfile/hsl_warmup_plan.json
        (compact keys, deterministic ordering, UTF-8 + LF)

Usage: py -3 scripts/extract_warmup_plan.py [--pck PATH] [--out PATH] [--print]
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pck_diet import read_pck  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_PCK = ROOT / "build" / "pck" / "SlayTheSpire2.diet.pck"
DEFAULT_OUT = (
    ROOT / "launcher" / "entry" / "src" / "main" / "resources" / "rawfile"
    / "hsl_warmup_plan.json"
)

PLAN_VERSION = 5

# ---------------------------------------------------------------- node kinds
# Order matters: this is the wire format of "k" in the plan.
KINDS = ["sprite", "cpu_particles", "gpu_particles", "mesh", "line2d",
         "polygon2d", "ninepatch", "label"]

NODE_TO_KIND = {
    "Sprite2D": "sprite",
    "CPUParticles2D": "cpu_particles",
    "GPUParticles2D": "gpu_particles",
    "MeshInstance2D": "mesh",
    "Line2D": "line2d",
    "Polygon2D": "polygon2d",
    "NinePatchRect": "ninepatch",
    "Label": "label",
    "RichTextLabel": "label",
}

# ParticleProcessMaterial enums, Godot 4.5.1
# (scene/resources/particle_process_material.h:72-108)
EMISSION_POINTS = 4          # EMISSION_SHAPE_POINTS .. EMISSION_SHAPE_RING
PPM_FLAGS = ["particle_flag_align_y", "particle_flag_rotate_y",
             "particle_flag_disable_z", "particle_flag_damping_as_friction"]
# Texture parameters that feed MaterialKey.texture_mask / the curve bits.
PPM_TEXTURE_PROPS = [
    "color_ramp", "color_initial_ramp", "emission_color_texture",
    "emission_curve", "alpha_curve", "velocity_limit_curve",
    "angle_texture", "angular_velocity_texture", "direction_texture",
    "damping_texture", "scale_texture", "scale_over_velocity_texture",
    "hue_variation_texture", "anim_speed_texture", "anim_offset_texture",
    "linear_accel_texture", "radial_accel_texture", "tangent_accel_texture",
    "radial_velocity_texture", "orbit_velocity_texture", "velocity_texture",
]

VFX_PREFIXES = ("scenes/vfx/",)
COMBAT_PREFIXES = ("scenes/cards/", "scenes/orbs/", "scenes/combat/")
SKIP_SCENE_MARKERS = (
    "debug", "test", "_playground", "sandbox", "benchmark", "temp",
)
MAX_VFX_BYTES = 256 * 1024          # matches the runtime guard in hsl_warmup.gd

TEXTURE_EXT_RE = re.compile(
    r'\[ext_resource type="(?:Texture2D|CompressedTexture2D)"[^\]]*?path="([^"]*)"[^\]]*?id="([^"]*)"'
    r'|\[ext_resource type="(?:Texture2D|CompressedTexture2D)"[^\]]*?id="([^"]*)"[^\]]*?path="([^"]*)"')

# Node types that make a scene worth cloning for PSO warm-up (must match the
# whitelist in hsl_warmup.gd).
VISUAL_NODE_RE = re.compile(
    r'\[node name="[^"]*" type="(Sprite2D|TextureRect|ColorRect|NinePatchRect|Line2D|'
    r'Polygon2D|MeshInstance2D|CPUParticles2D|GPUParticles2D|GPUParticles3D|'
    r'CanvasGroup|BackBufferCopy|SubViewport|SubViewportContainer)"')

MAX_WARMUP_SCENE_BYTES = 512 * 1024

# Scenes that are pure debug/test: their inline shaders are not worth warming.
SKIP_SCENE_DEBUG_ONLY = ("/debug/", "debug_", "test_", "_playground")

EXT_RE = re.compile(r'^\[ext_resource type="([^"]*)"[^\]]*?path="([^"]*)"[^\]]*?id="([^"]*)"')
EXT_RE_ALT = re.compile(r'^\[ext_resource type="([^"]*)"[^\]]*?id="([^"]*)"[^\]]*?path="([^"]*)"')
SUB_RE = re.compile(r'^\[sub_resource type="([^"]*)" id="([^"]*)"')
NODE_RE = re.compile(r'^\[node name="[^"]*"(?: type="([^"]*)")?')
RES_RE = re.compile(r'^\[resource\]')


def parse_inline_shaders(d: str, owner: str) -> list[dict]:
    """Extract [sub_resource type="Shader"] blocks (multi-line `code = "..."`)."""
    out: list[dict] = []
    lines = d.splitlines()
    marker = "[sub_resource type=" + chr(34) + "Shader" + chr(34)
    code_prefix = "code = " + chr(34)
    i = 0
    while i < len(lines):
        if not lines[i].startswith(marker):
            i += 1
            continue
        i += 1
        code = ""
        while i < len(lines):
            ln = lines[i]
            if ln.startswith(code_prefix):
                code = ln[len(code_prefix):]
                # Godot writes the closing quote at the end of the last code line.
                while i < len(lines) and not code.endswith(chr(34)):
                    i += 1
                    if i < len(lines):
                        code = code + chr(10) + lines[i]
                if code.endswith(chr(34)):
                    code = code[:-1]
                break
            if ln.startswith("["):
                break
            i += 1
        mode = "canvas_item"
        for ln in code.splitlines():
            st = ln.strip()
            if st.startswith("shader_type "):
                mode = st[len("shader_type "):].rstrip(";").strip()
                break
        if code and not any(o["code"] == code for o in out):
            out.append({"owner": owner, "mode": mode, "code": code})
        i += 1
    return out


def read_text(fh, base: int, e: dict, limit: int | None = None) -> str:
    fh.seek(base + e["off"])
    size = e["size"] if limit is None else min(limit, e["size"])
    return fh.read(size).decode("utf-8", "replace")


def parse_ext(line: str):
    m = EXT_RE.match(line)
    if m:
        return m.group(1), m.group(2), m.group(3)
    m = EXT_RE_ALT.match(line)
    if m:
        return m.group(1), m.group(3), m.group(2)
    return None


# ------------------------------------------------------- particle materials
def ppm_key(props: dict) -> dict:
    """Canonical ParticleProcessMaterial::MaterialKey, from serialized props."""
    def as_int(name: str, default: int = 0) -> int:
        v = props.get(name)
        try:
            return int(v)
        except (TypeError, ValueError):
            return default

    def has(name: str) -> bool:
        return name in props

    flags = 0
    for i, name in enumerate(PPM_FLAGS):
        if str(props.get(name, "false")).lower() == "true":
            flags |= 1 << i

    emission_shape = as_int("emission_shape")
    textures = sorted(n for n in PPM_TEXTURE_PROPS if has(n))
    return {
        "es": emission_shape,
        "pf": flags,
        # MaterialKey.texture_mask: we key on the *set of texture params* set,
        # which is what the mask encodes; keeping names makes the plan readable
        # and lets the .gd build the matching GradientTexture1D / CurveTexture.
        "tx": textures,
        "tc": 1 if has("color_ramp") else 0,
        "ec": 1 if (emission_shape >= EMISSION_POINTS and has("emission_color_texture")) else 0,
        "sub": as_int("sub_emitter_mode"),
        "col": as_int("collision_mode"),
        "cs": 1 if str(props.get("collision_use_scale", "false")).lower() == "true" else 0,
        "att": 1 if str(props.get("attractor_interaction_enabled", "false")).lower() == "true" else 0,
        "turb": 1 if str(props.get("turbulence_enabled", "false")).lower() == "true" else 0,
        "lim": 1 if has("velocity_limit_curve") else 0,
        "ac": 1 if has("alpha_curve") else 0,
        "ecv": 1 if has("emission_curve") else 0,
        "ramp": 1 if has("color_initial_ramp") else 0,
        # CurveXYZTexture vs plain CurveTexture for orbit velocity; the plan only
        # records the common case, the .gd feeds a CurveTexture (same bit 0).
        "orbitx": 0,
    }


# ------------------------------------------------------------------ main pass
def build(pck: Path) -> dict:
    fh, hdr, entries = read_pck(pck)
    base = hdr["file_base"]

    ppm_unique: dict[str, dict] = {}
    ppm_instances = 0

    # resource path -> set of node kinds drawing it
    mat_kinds: dict[str, set[str]] = {}
    # .gdshader seen anywhere
    gdshaders: set[str] = set()
    mat_blend: dict[str, set[int]] = {}
    mat_light: dict[str, set[int]] = {}
    mat_particles_anim: set[str] = set()

    special = {"subviewport": 0, "canvas_group": 0, "backbuffer": 0,
               "world_environment": 0, "light2d": 0, "skeleton2d": 0}

    vfx_scenes: list[str] = []
    vfx_textures: set[str] = set()
    particle_shaders: set[str] = set()
    inline_shaders: list[dict] = []
    vanilla_top_dirs: set[str] = set()
    for x in entries:
        top = x["path"].split("/")[0]
        if top and not top.startswith(".") and "/" in x["path"]:
            vanilla_top_dirs.add(top)
    warmup_scenes: list[str] = []
    warmup_skipped_big = 0
    warmup_skipped_debug = 0
    vfx_total = 0
    vfx_skipped_big = 0
    vfx_skipped_debug = 0

    tscn = [e for e in entries if e["path"].endswith(".tscn")]
    tres = [e for e in entries if e["path"].endswith(".tres")]

    for e in tscn:
        d = read_text(fh, base, e)
        res = "res://" + e["path"]

        if e["path"].startswith(VFX_PREFIXES + COMBAT_PREFIXES):
            vfx_total += 1
            low = e["path"].lower()
            if any(m in low for m in SKIP_SCENE_MARKERS):
                vfx_skipped_debug += 1
            elif e["size"] > MAX_VFX_BYTES:
                vfx_skipped_big += 1
            else:
                vfx_scenes.append(res)
                for mm in TEXTURE_EXT_RE.finditer(d):
                    path_g = mm.group(1) or mm.group(4)
                    if path_g:
                        vfx_textures.add(path_g)

        low_path = e["path"].lower()
        if any(m in low_path for m in SKIP_SCENE_MARKERS):
            warmup_skipped_debug += 1
        elif e["size"] > MAX_WARMUP_SCENE_BYTES:
            warmup_skipped_big += 1
        elif VISUAL_NODE_RE.search(d):
            warmup_scenes.append(res)

        ext_shader: dict[str, str] = {}
        ext_material: dict[str, str] = {}
        sub_shader: dict[str, str] = {}      # sub id -> shader path
        sub_ppm: list[str] = []

        cur = None
        for ln in d.splitlines():
            m = parse_ext(ln)
            if m:
                t, p, i = m
                if t == "Shader":
                    ext_shader[i] = p
                    if p.endswith(".gdshader"):
                        gdshaders.add(p)
                elif t in ("Material", "ShaderMaterial", "CanvasItemMaterial"):
                    ext_material[i] = p
                cur = None
                continue

            m = SUB_RE.match(ln)
            if m:
                t, i = m.groups()
                cur = ("sub", t, i)
                if t == "ParticleProcessMaterial":
                    sub_ppm.append(i)
                continue

            m = NODE_RE.match(ln)
            if m:
                t = m.group(1) or "Node2D"
                cur = ("node", t)
                kind = NODE_TO_KIND.get(t)
                if t in ("SubViewport",):
                    special["subviewport"] += 1
                elif t == "CanvasGroup":
                    special["canvas_group"] += 1
                elif t == "BackBufferCopy":
                    special["backbuffer"] += 1
                elif t == "WorldEnvironment":
                    special["world_environment"] += 1
                elif t in ("Light2D", "PointLight2D", "DirectionalLight2D"):
                    special["light2d"] += 1
                elif t == "Skeleton2D":
                    special["skeleton2d"] += 1
                continue

            if cur is None:
                continue
            s = ln.strip()

            if cur[0] == "sub":
                kind = cur[1]
                if kind == "ShaderMaterial":
                    mm = re.match(r'shader = ExtResource\("([^"]*)"\)', s)
                    if mm and mm.group(1) in ext_shader:
                        sub_shader[cur[2]] = ext_shader[mm.group(1)]
                elif kind == "CanvasItemMaterial":
                    if s.startswith("blend_mode"):
                        mat_blend.setdefault(cur[2], set()).add(1)
                    if s.startswith("particles_animation = true"):
                        mat_particles_anim.add(cur[2])
                continue

            # inside a node block
            kind = NODE_TO_KIND.get(cur[1])
            if not kind:
                continue
            mm = re.match(r'material = (SubResource|ExtResource)\("([^"]*)"\)', s)
            if not mm:
                continue
            ref_kind, ref_id = mm.group(1), mm.group(2)
            if ref_kind == "SubResource" and ref_id in sub_shader:
                mat_kinds.setdefault(sub_shader[ref_id], set()).add(kind)
            elif ref_kind == "ExtResource" and ref_id in ext_material:
                mat_kinds.setdefault(ext_material[ref_id], set()).add(kind)

        # Inline shaders ([sub_resource type="Shader"]) are invisible to a
        # res://**.gdshader scan and to the plan's shader_matrix, yet they still
        # compile a PSO on first use (card_library is opened by every player).
        if '[sub_resource type="Shader"' in d and not any(m in e["path"].lower() for m in SKIP_SCENE_DEBUG_ONLY):
            inline_shaders.extend(parse_inline_shaders(d, res))

        # ParticleProcessMaterial bodies (property lines only, no nested blocks)
        if sub_ppm:
            ppm_instances += len(sub_ppm)
            active = None
            for ln in d.splitlines():
                s = ln.strip()
                m = SUB_RE.match(ln)
                if m:
                    active = m.group(2) if m.group(1) == "ParticleProcessMaterial" else None
                    if active:
                        continue
                if active is None:
                    continue
                if s.startswith("[") or not s or " = " not in s:
                    continue
                k, _, v = s.partition(" = ")
                ppm_props.setdefault(active, {})[k] = v
            for pid in sub_ppm:
                key = ppm_key(ppm_props.get(pid, {}))
                tag = json.dumps(key, sort_keys=True, separators=(",", ":"))
                ppm_unique.setdefault(tag, key)
            ppm_props.clear()

    # ---- standalone .tres materials (shader materials not used from .tscn)
    for e in entries:
        if e["path"].endswith(".gdshader"):
            head = read_text(fh, base, e, limit=4096)
            if "shader_type particles" in head:
                particle_shaders.add("res://" + e["path"])

    for e in tres:
        d = read_text(fh, base, e, limit=64 * 1024)
        path = "res://" + e["path"]
        if not d.startswith("[gd_resource"):
            continue
        is_shader_mat = 'type="ShaderMaterial"' in d.splitlines()[0]
        is_canvas_mat = 'type="CanvasItemMaterial"' in d.splitlines()[0]
        if not (is_shader_mat or is_canvas_mat):
            continue
        if is_canvas_mat:
            blend = re.search(r"^blend_mode = (\d+)", d, re.M)
            light = re.search(r"^light_mode = (\d+)", d, re.M)
            if blend:
                mat_blend.setdefault(path, set()).add(int(blend.group(1)))
            if light:
                mat_light.setdefault(path, set()).add(int(light.group(1)))
            if re.search(r"^particles_animation = true", d, re.M):
                mat_particles_anim.add(path)
            mat_kinds.setdefault(path, set())
            continue
        for ln in d.splitlines():
            m = parse_ext(ln)
            if m and m[0] == "Shader":
                if m[1].endswith(".gdshader"):
                    gdshaders.add(m[1])
                mat_kinds.setdefault(path, set())
                shader_of_tres[path] = m[1]
                break

    # ---- assemble shader_matrix
    all_res = set(mat_kinds.keys())
    # Any .gdshader that nothing referenced (loaded from C# / runtime) gets the
    # "everything, lit and unlit" default matrix: the user asked for maximum
    # coverage, and an extra PSO is cheap next to a first-play hitch.
    unreferenced = sorted(g for g in gdshaders if g not in all_res)

    matrix: dict[str, dict] = {}
    for res in sorted(all_res):
        kinds = sorted(mat_kinds.get(res, set()))
        entry = {"k": kinds}
        if res in mat_blend:
            entry["b"] = sorted(mat_blend[res])
        if res in mat_light:
            entry["l"] = sorted(mat_light[res])
        if res in mat_particles_anim:
            entry["pa"] = 1
        if res in shader_of_tres:
            entry["s"] = shader_of_tres[res]
        matrix[res] = entry

    for g in unreferenced:
        matrix[g] = {"k": ["sprite", "cpu_particles", "gpu_particles",
                           "mesh", "line2d", "polygon2d"],
                     "full": 1}

    for g in sorted(gdshaders):
        matrix.setdefault(g, {"k": ["sprite"], "full": 1})

    plan = {
        "v": PLAN_VERSION,
        "kinds": KINDS,
        "particle_materials": [ppm_unique[k] for k in sorted(ppm_unique)],
        "shader_matrix": matrix,
        "vfx_scenes": sorted(set(vfx_scenes)),
        "warmup_scenes": sorted(set(warmup_scenes)),
        "particle_shaders": sorted(particle_shaders),
        "inline_shaders": inline_shaders,
        "vfx_textures": sorted(vfx_textures),
        "vanilla_top_dirs": sorted(vanilla_top_dirs),
        "post_process": special,
        "stats": {
            "ppm_instances": ppm_instances,
            "ppm_unique": len(ppm_unique),
            "materials": len(matrix),
            "gdshaders": len(gdshaders),
            "gdshaders_unreferenced": len(unreferenced),
            "vfx_total": vfx_total,
            "vfx_kept": len(set(vfx_scenes)),
            "vfx_skipped_debug": vfx_skipped_debug,
            "vfx_skipped_big": vfx_skipped_big,
            "warmup_scenes": len(set(warmup_scenes)),
            "warmup_skipped_debug": warmup_skipped_debug,
            "warmup_skipped_big": warmup_skipped_big,
            "particle_shaders": len(particle_shaders),
            "inline_shaders": len(inline_shaders),
            "vfx_textures": len(vfx_textures),
            "vanilla_top_dirs": len(vanilla_top_dirs),
        },
    }
    return plan


ppm_props: dict[str, dict] = {}
shader_of_tres: dict[str, str] = {}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pck", type=Path, default=DEFAULT_PCK)
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    ap.add_argument("--print", dest="do_print", action="store_true",
                    help="dump the stats block")
    args = ap.parse_args()

    if not args.pck.is_file():
        sys.exit(f"!! {args.pck} missing")

    plan = build(args.pck)
    # Compact on purpose: generated artifact consumed by JSON.parse_string.
    text = json.dumps(plan, ensure_ascii=False, sort_keys=True,
                      separators=(",", ":")) + chr(10)

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(text, encoding="utf-8", newline="\n")

    st = plan["stats"]
    print(f"wrote {args.out} ({len(text.encode('utf-8'))} B)")
    print(f"  particle_materials : {st['ppm_unique']} unique "
          f"(from {st['ppm_instances']} instances)")
    print(f"  shader_matrix      : {st['materials']} resources "
          f"({st['gdshaders']} .gdshader, {st['gdshaders_unreferenced']} unreferenced->full matrix)")
    print(f"  warmup_scenes      : {st['warmup_scenes']} "
          f"(skip debug={st['warmup_skipped_debug']}, big={st['warmup_skipped_big']})")
    print(f"  vfx_scenes         : {st['vfx_kept']}/{st['vfx_total']} "
          f"(skip debug={st['vfx_skipped_debug']}, big={st['vfx_skipped_big']})")
    print(f"  post_process       : {plan['post_process']}")
    if args.do_print:
        print(json.dumps(st, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
