# Godot 4.5.1 — 2D canvas ubershader feasibility (read-only study)

Status: exploration only. No engine source was modified and no `libgodot.so` rebuild
was attempted. All citations are against `D:/py/Hsts1/build/engine-src` (Godot 4.5.1
+ OpenHarmony platform port) as built for our runtime.

---

## 0. Verdict up front

| Question | Answer |
|---|---|
| Is 2D ubershader half-built in 4.5.1? | **Yes — ~90% of the plumbing exists and is dead by two integer literals.** The shader already has the `#ifdef UBERSHADER` path, `get_shader()` already indexes a 2×6 table, and the pipeline-key struct already carries `ubershader`. Only `ubershader_iterations = 1` (twice) and an unused `ubershader_iterations > 1` loop pass disable it. |
| Would it remove STS2's first-play stutter? | **No — at best it halves pipeline count for *lit* canvas batches, which is a small slice of STS2's 2D workload.** It does nothing for the 102 custom `.gdshader` assets (each is a separate `CanvasShaderData` / SPIR-V module / pipeline map) and nothing for the very first draw of any new shader. |
| Why so little? | The whole canvas shader has exactly **one** specialization bit (`use_lighting`). A ubershader collapses specialization permutations; there is almost nothing to collapse. |
| Recommendation | **Do not pursue.** Ship Plan B (offscreen warm-up + pipelined preload) and Plan A (PSO cache) instead. Revisit only if upstream adds real per-shader variant explosion. |

---

## 1. Why `_get_pipeline_specialization_or_ubershader()` and `get_shader(variant, ubershader)` exist

They are **3D scaffolding copied into the canvas renderer**, wired up but switched off.

`servers/rendering/renderer_rd/renderer_canvas_render_rd.cpp`

```cpp
:471  RID RendererCanvasRenderRD::_get_pipeline_specialization_or_ubershader(CanvasShaderData *p_shader_data, PipelineKey &r_pipeline_key, ...) {
:472      r_pipeline_key.ubershader = 0;
:474      const uint32_t ubershader_iterations = 1;          // <-- 1 = ubershader pass disabled
:475      while (r_pipeline_key.ubershader < ubershader_iterations) {
...
:486          if (r_pipeline_key.ubershader) {
:487              r_push_constant.shader_specialization = r_pipeline_key.shader_specialization;
:488              r_pipeline_key.shader_specialization = {};   // read spec consts from push constants
:489          } else {
:490              r_push_constant.shader_specialization = {};  // baked into the PSO
:491          }
:493          bool wait_for_compilation = r_pipeline_key.ubershader || ubershader_iterations == 1;  // always true
:495          RID pipeline = p_shader_data->pipeline_hash_map.get_pipeline(r_pipeline_key, key.hash(), wait_for_compilation, RS::PIPELINE_SOURCE_CANVAS);
:496          if (pipeline.is_valid()) return pipeline;
:500          r_pipeline_key.ubershader++;
:501      }
```

The `if (r_pipeline_key.ubershader)` branch at `:486-491` is **unreachable**: the loop body only
ever runs with `ubershader == 0` because `ubershader_iterations == 1`.

The shader-side table is built in the same file:

```cpp
:1731  { //shader variants
:1738      Vector<String> variants;
:1739      const uint32_t ubershader_iterations = 1;        // <-- second copy of the same literal
:1740      for (uint32_t ubershader = 0; ubershader < ubershader_iterations; ubershader++) {
:1741          const String base_define = ubershader ? "\n#define UBERSHADER\n" : "";
:1742          variants.push_back(base_define + "");                                    // QUAD
:1743          variants.push_back(base_define + "#define USE_NINEPATCH\n");             // NINEPATCH
:1744          variants.push_back(base_define + "#define USE_PRIMITIVE\n");             // PRIMITIVE
:1745          variants.push_back(base_define + "#define USE_PRIMITIVE\n#define USE_POINT_SIZE\n");
:1746          variants.push_back(base_define + "#define USE_ATTRIBUTES\n");           // ATTRIBUTES
:1747          variants.push_back(base_define + "#define USE_ATTRIBUTES\n#define USE_POINT_SIZE\n");
:1748      }
:1750      shader.canvas_shader.initialize(variants, global_defines);
```

`#define UBERSHADER` is therefore **never emitted**, only 6 of the 12 slots are initialised.

`get_shader` nevertheless addresses all 12:

```cpp
:1633  RID RendererCanvasRenderRD::CanvasShaderData::get_shader(ShaderVariant p_shader_variant, bool p_ubershader) const {
:1635      uint32_t variant_index = p_shader_variant + (p_ubershader ? SHADER_VARIANT_MAX : 0);
:1638      return canvas_singleton->shader.canvas_shader.version_get_shader(version, variant_index);
```
(and the identical offset trick for `vertex_input_masks` at `:1646`). With the current
initialisation the upper half is invalid, so `get_shader(v, true)` returns a null RID.

**Conclusion:** scaffolding, not a half-finished feature in the sense of "almost working";
it is *deliberately shipped disabled* because there is almost nothing for it to deduplicate
(see §2).

---

## 2. Specialization constants in `canvas.glsl`: exactly one bit

The canvas shader itself declares no specialization constants
(`servers/rendering/renderer_rd/shaders/canvas.glsl` contains **0** occurrences of
`constant`). The only one comes from the shared include:

`servers/rendering/renderer_rd/shaders/canvas_uniforms_inc.glsl`

```glsl
:55      uint sc_packed_0;            // in the push-constant block
...
:61  // Specialization constants.
:63  #ifdef UBERSHADER
:65  // Pull the constants from the draw call's push constants.
:66  uint sc_packed_0() { return params.sc_packed_0; }
:70  #else
:72  // Pull the constants from the pipeline's specialization constants.
:73  layout(constant_id = 0) const uint pso_sc_packed_0 = 0;
:75  uint sc_packed_0() { return pso_sc_packed_0; }
:79  #endif
:81  bool sc_use_lighting() { return ((sc_packed_0() >> 0) & 1U) != 0; }
```

So:

* **One** spec constant (`constant_id = 0`), **one** meaningful bit (`bit 0 = use_lighting`),
  **one** accessor (`sc_use_lighting()`). Verified by scanning all canvas shader sources:
  `sc_packed_0` has no other bit consumers.
* It is set on the CPU side from the batch: `renderer_canvas_render_rd.cpp:3036
  pipeline_key.shader_specialization.use_lighting = p_batch->use_lighting;`
  (bitfield declared at `renderer_canvas_render_rd.h:120-123`).
* The `#ifdef UBERSHADER` block is already written to the correct pattern — read the
  spec constant from push constants instead of baking it — which is exactly what the 3D
  renderers do (`forward_clustered/render_forward_clustered.cpp:586-588
  push_constant.ubershader.specialization = pipeline_specialization;`).

**Variant multiplication in practice:** `use_lighting` is only true for batches touched by
`Light2D`. A card animation, a Spine character, a screen-space `.gdshader` and every UI
widget are all **unlit** → `use_lighting = 0` → an ubershader would collapse them into a set
that is *already* a single value. For lit batches it collapses 2 → 1 PSOs.

---

## 3. The pipeline key, and what an ubershader can and cannot collapse

`servers/rendering/renderer_rd/renderer_canvas_render_rd.h:126-145`

```cpp
struct PipelineKey {
    ShaderVariant variant = SHADER_VARIANT_MAX;      // 6 values
    RD::FramebufferFormatID framebuffer_format_id;   // per render-target format (+samples)
    RD::VertexFormatID vertex_format_id;             // per mesh/quad vertex layout (64-bit hash)
    RD::RenderPrimitive render_primitive;            // triangles / strip / lines / points
    ShaderSpecialization shader_specialization;      // bit0 = use_lighting
    uint32_t lcd_blend = 0;
    uint32_t ubershader = 0;                          // always 0 today
    uint32_t hash() const { /* all of the above */ }
};
```
`ShaderVariant` (`renderer_canvas_render_rd.h:54-62`): `QUAD, NINEPATCH, PRIMITIVE,
PRIMITIVE_POINTS, ATTRIBUTES, ATTRIBUTES_POINTS`.

Crucially, the pipeline map is **per `CanvasShaderData`**
(`renderer_canvas_render_rd.h:147+`, `pipeline_hash_map` member; `_create_pipeline`
registered at `:1671-1672`), not global. And a `CanvasShaderData` is created per
*shader version* — `shader_set_code` / `material_create` ends up in
`RendererSharedShader`/`ShaderData` with its **own `version_create()`** and therefore its
**own SPIR-V modules**.

Consequences for STS2 (102 custom `.gdshader` + built-in canvas shaders):

| Cost source | Count | Ubershader helps? |
|---|---|---|
| `use_lighting` permutations | 2 → 1 for lit batches only | **Yes, marginally** |
| `ShaderVariant` (QUAD vs NINEPATCH vs PRIMITIVE vs ATTRIBUTES…) | 6 | **No** — different SPIR-V, different vertex input masks |
| `framebuffer_format_id` | window format + SubViewport/HDR variants | **No** |
| `vertex_format_id` (Sprite2D quad vs Mesh2D vs Poly* vs MultiMesh) | several | **No** |
| `render_primitive` | 3-4 | **No** |
| `lcd_blend` (font subpixel) | 2 | **No** |
| **distinct `.gdshader` assets** | **102**, each its own `CanvasShaderData` | **No — and this is the dominant term** |

So: an ubershader eliminates specialization/blend/lighting permutations *of the same
`.gdshader`*, and it does **not** eliminate the first draw of a brand-new `.gdshader`:
that shader's own ubershader SPIR-V still has to reach the driver and be turned into a PSO.
Without eager compilation the stall simply moves to the ubershader PSO and stays on the
first draw.

---

## 4. Could `shader_set_code` eagerly enqueue background ubershader PSO compilation?

Yes, in principle, and the infrastructure is already there:

```cpp
// servers/rendering/renderer_rd/pipeline_hash_map_rd.h
:102  void compile_pipeline(const Key &p_key, uint32_t p_key_hash, RS::PipelineSource p_source, bool p_high_priority) {
:114      if (compilations_mutex != nullptr) { MutexLock compilations_lock(*compilations_mutex); compilations[p_source]++; }
          ... WorkerThreadPool::add_native_task(...) ...
:171  RID get_pipeline(const Key &p_key, uint32_t p_key_hash, bool p_wait_for_compilation, RS::PipelineSource p_source) {
:183          compile_pipeline(p_key, p_key_hash, p_source, p_wait_for_compilation);
:185          if (p_wait_for_compilation) { wait_for_pipeline(p_key_hash); ... }   // canvas always lands here
:197          else { return RID(); }                                              // 3D path: "not ready yet"
```

* The async mechanism (`compile_pipeline(..., p_high_priority = false)` + returning an empty
  RID and retrying next frame) is **fully implemented and used by MESH/SURFACE/DRAW sources**.
* To exploit it for canvas you would flip `wait_for_compilation` to `false` for the
  *specialized* key while keeping the ubershader key synchronous — i.e. exactly the 3D
  arrangement (`forward_clustered/render_forward_clustered.cpp:498-532`).
* Eager, per-shader enqueue at `shader_set_code` time is possible too (iterate the 6
  `ShaderVariant`s × known framebuffer/vertex formats and call `compile_pipeline`), but you
  must know `framebuffer_format_id` and `vertex_format_id` **before** the first draw — the
  renderer only learns them from the draw itself (`:3033 pipeline_key.framebuffer_format_id =
  p_framebuffer_format;` and `:478-483` derive the vertex format from the mesh surface).
  That makes "compile ahead of time from `shader_set_code`" only partially achievable, and
  it is why upstream has not done it for canvas.

---

## 5. Engineering scope estimate

| Item | Estimate |
|---|---|
| Enable the ubershader pass | 2 literal changes (`:474`, `:1739`), plus keep `push_constant.ubershader` plumbing (`:486-491` already correct) — **~10 LOC** |
| Make it *useful* (async specialized compile) | Mirror the 3D flow: compile generic key synchronously, specialized key in background with `wait_for_compilation = false`, retry next frame → the entity is invisible for 1-2 frames — **~60-120 LOC** in `renderer_canvas_render_rd.cpp`/`.h`, plus a debug counter |
| Push-constant struct | `renderer_canvas_render_rd.h:322` already has `PushConstantUbershader ubershader;` — **0 LOC** |
| `SHADER_VARIANT` table | already indexes 2×6 — **0 LOC** |
| Validation | every canvas draw path (batch, ninepatch, primitive, attributes, particles, text) must be exercised; visual regressions are pop-in/flicker, not crashes |
| Real risk | **Medium.** Engine rebuild = 348 MB HAP per iteration; the 1-2 frame "missing entity" is user-visible on fast pop-in effects; interacts with the existing batching/LCD-blend paths |
| Expected stutter reduction | **≈0 for STS2's reported symptom.** ≤2× fewer pipelines for *lit* batches only; 0 for the 102 custom shaders' first draw |
| Recommendation | **Do not pursue.** Plan B buys the same (better) result from C# with no engine rebuild. |

---

## 6. What to do instead

1. **Plan B (this repo, `mods/hsl-vulkan-warmup/`)** — draw every `CanvasItemMaterial` blend
   mode, every `ShaderVariant`, and every `.gdshader` once, off-screen, a few per frame,
   inside the **real viewport** (guarantees `framebuffer_format_id` match — a `SubViewport`
   would allocate a different attachment format and silently miss the key).
2. **Plan A** — persist / pre-seed the `VkPipelineCache`
   (`user://vulkan/pipelines.<method>.<device>.cache`, `rendering_device.cpp:6878-6884`),
   which removes the driver-side cost entirely if Maleoon exposes a serializable cache.
3. **Plan D** — ASTC-retarget the diet PCK; the BC7→RGBA8 transcode is a CPU cost that no
   shader work can remove.

## 7. One more finding worth keeping (not ubershader, but adjacent)

`renderer_canvas_render_rd.cpp:3036` puts `use_lighting` into the **pipeline hash** while
`canvas.glsl` never reads `constant_id 0` outside `sc_use_lighting()`. Because Vulkan ignores
specialization entries whose `constant_id` is not declared, lit and unlit batches end up with
two *identical* SPIR-V modules but two distinct PSOs. That doubles the pipeline count for any
scene using `Light2D` for free. Not worth fixing on its own (it is the one dimension an
ubershader would address), but it explains part of the observed PSO population.
