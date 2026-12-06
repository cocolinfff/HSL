# hsl_warmup.gd (v4) -- first-launch shader/PSO compilation, silent VFX preload,
# real-scene cloning (SceneState) and Mod PCK (GDPC) warmup.
#
# WHY
# ---
# Godot 4.5.1 has no ubershader for the 2D canvas renderer: the first draw of any
# new canvas PipelineKey blocks the render thread inside vkCreateGraphicsPipelines
#   (renderer_canvas_render_rd.cpp:474  ubershader_iterations = 1
#    renderer_canvas_render_rd.cpp:493  wait_for_compilation = ... || ubershader_iterations == 1)
# and ParticleProcessMaterial builds one `shader_type particles` module per
# MaterialKey (scene/resources/particle_process_material.h:158-188), i.e. one
# compute pipeline per unique feature tuple. The only supported way to pay these
# costs early is to DRAW each configuration once.
#
# The PipelineKey (renderer_canvas_render_rd.h:126-145) contains
#   variant (QUAD/NINEPATCH/PRIMITIVE/PRIMITIVE_POINTS/ATTRIBUTES/ATTRIBUTES_POINTS)
#   framebuffer_format_id, vertex_format_id, render_primitive,
#   shader_specialization.use_lighting, lcd_blend
# so the same .gdshader needs a different PSO on a Sprite2D than on a Line2D,
# CPUParticles2D, MeshInstance2D or Spine sprite. v1 only drew Sprite2D (QUAD),
# which covered ~55% of what combat needs; v2 walks the whole matrix, driven by
# `hsl_warmup_plan.json` extracted from the shipped PCK by
# scripts/extract_warmup_plan.py.
#
# TWO PARTS
# ---------
#  Part A (foreground, cold only): compile every PSO, behind a progress overlay.
# v3 closes the four remaining vanilla GPU gaps (particles process shaders,
# inline .tscn shaders, GPUParticles2D x custom canvas shader, 3D particle
# pipelines), adds a texture-bind poke pass, and - behind user://hsl_warmup_cfg.json
# {"mod_warmup": true} or HSL_MOD_WARMUP=1 - scans non-vanilla res:// roots for
# Mod shaders/materials/VFX too.
#
#  Part B (background, EVERY launch): thread-load the combat VFX .tscn files so
#         Godot's C++ ResourceCache is warm. The Vulkan PSO cache persists on
#         disk; ResourceCache lives in RAM and resets every launch, so Part B has
#         to run again each time -- silently, pipelined, 4 requests in flight.
#
# INSTALL (both channels, no engine change):
#   <pck_dir>/override.cfg   -> [autoload] HslWarmup="*user://hsl_warmup.gd"
#   <user://>/hsl_warmup.gd, <user://>/hsl_warmup_plan.json

extends Node

const PLAN_PATH := "user://hsl_warmup_plan.json"
const PLAN_PATH_FALLBACK := "res://hsl_warmup_plan.json"
const STAMP_PATH := "user://vulkan/hsl_warmup.stamp"
## The only stamp fields that may invalidate a warm cache on their own.
const STAMP_GATED_KEYS := ["engine"]
const CACHE_DIR := "user://vulkan"
const STAMP_VERSION := "5"
const CFG_PATH := "user://hsl_warmup_cfg.json"
## Durable warm/cold evidence. GDScript `print()` does NOT reach a file on this
## build (stdout/stderr belong to the native host, hilog carries nothing), so a
## harness could not tell a warm boot from a cold one and called every warm run
## `warmup_done=false`. The decision goes into its own file instead -- same
## reasoning as `user://hsl_gctune.log` ("hilog rotates, the file does not").
const NOTE_PATH := "user://hsl_warmup.log"
const NOTE_MAX_BYTES := 65536

const OFFSCREEN := Vector2(-8192, -8192)
const ITEMS_PER_FRAME := 3
const SHADER_LOADS_PER_FRAME := 2
const BATCH_FRAMES := 4
const DEFER_FRAMES := 12
# Extra frames so Maleoon/Vulkan can drain in-flight work before RIDs vanish.
const DRAIN_FRAMES := 10
const MAX_SHADERS := 4096
const MAX_SCAN_DIRS := 4096
const MIN_CACHE_BYTES := 200000

const OVERLAY_LAYER := 128
## Pre-flight stand-in background; also the window clear colour for that pass.
const BACKDROP_COLOR := Color(0.043, 0.047, 0.063)
const WARMUP_LAYER := -128

# Part B
const VFX_IN_FLIGHT := 4
const VFX_MAX_BYTES := 256 * 1024
const VFX_MEM_BUDGET_MB := 512

# v3: Mod warmup (experimental) + texture poke
# Part B is background work that can land *during gameplay*. Measured on the
# shipped PCK: `scriptframe` (GDScript per-frame) hit 1772 ms and one `draw`
# 882 ms while the player was drawing cards, because the VFX preload finalised
# up to VFX_IN_FLIGHT scenes in a single frame. Every step is therefore
# time-budgeted, and the whole background pass gives up after a deadline.
const STEP_BUDGET_MS := 4
const PARTB_DEADLINE_MS := 15000
const MOD_WAIT_FRAMES := 240
const MOD_WAIT_POLL := 6
const MOD_WAIT_STABLE := 12
const MOD_MATERIAL_CAP := 128
const MOD_PRELOAD_CAP := 400
const MOD_MEM_DELTA_MB := 150
const POKE_PER_FRAME := 12
const POKE_TTL_FRAMES := 3
const POKE_DRAIN_FRAMES := 4
const SCENES_PER_FRAME := 2
const FINAL_DRAIN_FRAMES := 15

const PHASE_PPM := "粒子与拖尾管线"
const PHASE_CANVAS := "全着色器兜底网"
const PHASE_SCENES := "真实场景管线编译"
const PHASE_OFFSCREEN := "离屏与 3D 后处理"

var _preflight := false   # the launcher asked for a warm-up-only pass
var _overlay_layer: CanvasLayer = null
var _overlay_root: Control = null
var _warmup_layer: CanvasLayer = null
var _progress: ProgressBar = null
var _count_label: Label = null
var _phase_label: Label = null
var _name_label: Label = null

var _white: Texture2D = null
var _curve: CurveTexture = null
var _gradient: GradientTexture1D = null

var _plan: Dictionary = {}
var _plan_hash := ""
var _shaders: PackedStringArray = PackedStringArray()
var _work: Array = []
var _next := 0
var _total := 0
var _drawn := 0
var _skipped := 0
var _started_ms := 0
var _finished_a := false
var _skipped_why: Array = []
var _phase := ""

# Part B state
var _partb_started_ms := 0
var _vfx_queue: Array = []
var _vfx_inflight: Array = []
var _vfx_pending: Dictionary = {}
var _preloaded_vfx: Array = []
var _vfx_total := 0
# Pin every Material/Shader/Mesh handed to the GPU: Godot keeps 3 frames of
# Vulkan work in flight and the worker pool may still be compiling for these
# RIDs after the node is freed (use-after-free -> SIGTRAP / SIGSEGV addr=0x28).
var _keep_refs: Array = []
var _vfx_done := 0
var _vfx_failed := 0
var _vfx_mem0 := 0
var _vfx_started_ms := 0
var _vfx_busy := false

# v3 state
var _mod_warmup := false
var _gpu_particles_warm := true
var _vanilla_dirs := {}
var _mod_roots: Array = []
var _mod_assets_sig := ""
var _stage := 0

var _poke_queue: Array = []
var _poke_layer: CanvasLayer = null
var _poke_live: Array = []
var _poke_ttl := 0
var _poke_drain := 0
var _poke_total := 0
var _poke_done := 0
var _poke_started_ms := 0
var _poke_sprites: Array = []

var _mod_queue: Array = []
var _mod_inflight: Array = []
var _mod_total := 0
var _mod_done := 0
var _mod_skipped := 0
var _mod_started_ms := 0
var _mod_mem0 := 0
var _mod_textures: Array = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	if _is_disabled("HSL_VULKAN_WARMUP"):
		print("[HslWarmup] disabled by HSL_VULKAN_WARMUP")
		queue_free()
		return

	_preflight = FileAccess.file_exists(WARMUP_ONLY)
	if _preflight:
		# The pre-flight pass owns the screen: nothing of the game should show.
		RenderingServer.set_default_clear_color(BACKDROP_COLOR)

	_started_ms = Time.get_ticks_msec()
	_white = _make_white_texture()
	_curve = _make_curve_texture()
	_gradient = _make_gradient_texture()

	_plan = _load_plan()
	_plan_hash = _hash_plan()
	_load_cfg()
	_vanilla_dirs = _vanilla_dir_map()

	# On CoreCLR the game mounts third-party Mod .pck files during
	# NGame.GameStartup() -> ModManager.Initialize(), after the autoload phase.
	await _wait_for_mods()

	_shaders = _scan_shaders()
	var signature := _shader_signature(_shaders)
	if _mod_warmup:
		_mod_pck = _scan_mod_pcks()
		_mod_assets_sig = _combined_mod_sig()
		print("[HslWarmup] mod pck scan: %d scenes, %d shaders, %d materials, %d textures (sig=%s)" % [
			_mod_pck["scenes"].size(), _mod_pck["shaders"].size(),
			_mod_pck["materials"].size(), _mod_pck["textures"].size(),
			_mod_assets_sig.substr(0, 12)])

	if _is_warm(signature):
		# PSOs persist on disk; Godot's ResourceCache does NOT -- it is rebuilt in
		# RAM every launch. So skip Part A entirely, but still run Part B.
		print("[HslWarmup] cache warm, skipping shader compilation (%d shaders, %d plan materials)"
			% [_shaders.size(), _plan.get("shader_matrix", {}).size()])
		_note("warm skip shaders=%d plan=%d" % [_shaders.size(), _plan.get("shader_matrix", {}).size()])
		if FileAccess.file_exists(WARMUP_ONLY):
			# Pre-flight pass with nothing to compile: leave instead of sitting in
			# the launcher's 10-minute deadline while the player waits. Part B is
			# pointless here -- this process is about to die anyway.
			print("[HslWarmup] warmup-only: cache already warm, nothing to do; exiting")
			await get_tree().process_frame
			if is_inside_tree():
				get_tree().quit()
			OS.kill(OS.get_process_id())
			return
		_start_vfx_preload()
		return

	print("[HslWarmup] cold start: %d shaders, %d plan materials, %d particle configs" % [
		_shaders.size(),
		_plan.get("shader_matrix", {}).size(),
		_plan.get("particle_materials", []).size()])
	_note("cold start shaders=%d plan=%d particles=%d" % [
		_shaders.size(),
		_plan.get("shader_matrix", {}).size(),
		_plan.get("particle_materials", []).size()])
	_build_work()
	if _work.is_empty():
		print("[HslWarmup] nothing to warm up")
		queue_free()
		return

	_build_overlay()
	await _run_warmup()
	_finish(signature)


func _is_disabled(env_name: String) -> bool:
	var v := OS.get_environment(env_name).strip_edges().to_lower()
	return v == "0" or v == "off" or v == "false"


## Append one line of durable evidence: `<unix> <text>`.
func _note(line: String) -> void:
	var f := FileAccess.open(NOTE_PATH, FileAccess.READ_WRITE)
	if f == null:
		f = FileAccess.open(NOTE_PATH, FileAccess.WRITE)
	if f == null:
		print("[HslWarmup] WARN: cannot write %s" % NOTE_PATH)
		return
	if f.get_length() > NOTE_MAX_BYTES:
		f.close()
		f = FileAccess.open(NOTE_PATH, FileAccess.WRITE)
		if f == null:
			return
	else:
		f.seek_end()
	f.store_line("%d %s" % [int(Time.get_unix_time_from_system()), line])
	f.close()


# ------------------------------------------------------------------- v3 config

func _load_cfg() -> void:
	var enabled := false
	if FileAccess.file_exists(CFG_PATH):
		var f := FileAccess.open(CFG_PATH, FileAccess.READ)
		if f != null:
			var txt := f.get_as_text()
			f.close()
			var o = JSON.parse_string(txt)
			if typeof(o) == TYPE_DICTIONARY and bool(o.get("mod_warmup", false)):
				enabled = true
	var env := OS.get_environment("HSL_MOD_WARMUP").strip_edges().to_lower()
	if env == "1" or env == "true":
		enabled = true
	elif env == "0" or env == "false" or env == "off":
		enabled = false
	_mod_warmup = enabled
	var gp := OS.get_environment("HSL_WARMUP_GPU_PARTICLES").strip_edges().to_lower()
	_gpu_particles_warm = not (gp == "0" or gp == "false" or gp == "off")
	print("[HslWarmup] config: mod_warmup=%s gpu_particles_custom_shader=%s" % [
		str(_mod_warmup), str(_gpu_particles_warm)])


func _vanilla_dir_map() -> Dictionary:
	var d := {}
	for n in _plan.get("vanilla_top_dirs", []):
		d[String(n)] = true
	return d


func _detect_mod_roots() -> Array:
	# A Mod .pck mounts its files under its own res:// root (see
	# engine/godot (cocolinfff/godot-hsl-ohos) + scripts/build_mod_pck.py -> res://mods/<id>/).
	# Anything top-level that vanilla does not ship is a Mod root.
	var out: Array = []
	var da := DirAccess.open("res://")
	if da == null:
		return out
	for d in da.get_directories():
		var name := String(d)
		if name.begins_with(".") or _vanilla_dirs.has(name):
			continue
		out.append("res://" + name)
	out.sort()
	return out


func _needs_mod_wait() -> bool:
	return _mod_warmup and OS.get_environment("HSL_FORCE_DOTNET").strip_edges() == "1"


func _wait_for_mods() -> void:
	# Fast path: 12 frames (~0.2 s). AOT never mounts mod .pck files, and CoreCLR
	# with mod warmup disabled does not need them.
	if not _needs_mod_wait():
		for i in DEFER_FRAMES:
			if not is_inside_tree():
				return
			await get_tree().process_frame
		return

	# CoreCLR + mod warmup: poll until the Mod roots appear and stop growing.
	var waited := 0
	var stable := 0
	var last := -1
	while waited < MOD_WAIT_FRAMES and is_inside_tree():
		await get_tree().process_frame
		waited += 1
		if waited % MOD_WAIT_POLL != 0:
			continue
		_mod_roots = _detect_mod_roots()
		var n := _mod_roots.size()
		if n > 0:
			if n == last:
				stable += MOD_WAIT_POLL
			else:
				stable = 0
			last = n
			if stable >= MOD_WAIT_STABLE:
				break
	if _mod_roots.is_empty():
		_mod_roots = _detect_mod_roots()
	if _mod_roots.size() > 0:
		print("[HslWarmup] mod roots detected: %s" % str(_mod_roots))
	else:
		print("[HslWarmup] mod warmup on, but no mod roots mounted")


func _combined_mod_sig() -> String:
	# A Mod PCK can mount under vanilla top-level dirs (LexNinja2 ships
	# res://images/... and res://scenes/...), so the res:// root scan alone can be
	# empty. The PCK path/size/mtime signature is always non-empty when a Mod .pck
	# is installed, and changes whenever any Mod changes.
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(String(_mod_pck.get("sig", "")).to_utf8_buffer())
	ctx.update(_mod_asset_signature().to_utf8_buffer())
	return ctx.finish().hex_encode()


func _mod_asset_signature() -> String:
	# HashingContext keeps this escape-free and deterministic.
	var parts := PackedStringArray()
	for root in _mod_roots:
		for p in _scan_tree(String(root), [".gdshader", ".tres", ".res"], MAX_SCAN_DIRS):
			parts.append(p)
	parts.sort()
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	for p in parts:
		ctx.update(p.to_utf8_buffer())
	return ctx.finish().hex_encode()


func _scan_tree(root: String, suffixes: Array, max_dirs: int) -> PackedStringArray:
	var found := PackedStringArray()
	var stack: Array = [root]
	var visited := 0
	while stack.size() > 0 and visited < max_dirs:
		var dir := String(stack.pop_back())
		visited += 1
		var da := DirAccess.open(dir)
		if da == null:
			continue
		for f in da.get_files():
			var name := String(f)
			for suf in suffixes:
				if name.ends_with(String(suf)):
					found.append(dir.path_join(name))
					break
		for d in da.get_directories():
			stack.append(dir.path_join(String(d)))
	return found


# ------------------------------------------------------- v4: Mod PCK scanner
#
# Mods can mount their files under VANILLA top-level dirs (LexNinja2 ships
# res://images/... and res://scenes/...), so "non-vanilla res:// root" detection
# cannot see them. A tiny GDPC reader over <HSL_MODS_DIR>/*.pck does, in ~2 ms per
# pack, and gives us scenes/shaders/materials/textures plus a real signature.

const GDPC_HEADER := 112
const MOD_PCK_MAX_DEPTH := 2
const MOD_TEXTURE_CAP := 400
const CLONE_WHITELIST := ["Node2D", "Control", "Sprite2D", "TextureRect", "ColorRect",
	"NinePatchRect", "Line2D", "Polygon2D", "MeshInstance2D", "CPUParticles2D",
	"GPUParticles2D", "GPUParticles3D", "CanvasGroup", "BackBufferCopy",
	"SubViewport", "SubViewportContainer"]
const CLONE_SKIP_PROPS := ["script", "owner", "metadata/_edit_lock_", "metadata/_edit_group_"]

var _mod_pck := {"scenes": [], "shaders": [], "materials": [], "textures": [], "sig": ""}
var _prop_cache := {}


func _scan_mod_pcks() -> Dictionary:
	var out := {"scenes": [], "shaders": [], "materials": [], "textures": [], "sig": ""}
	var mods_dir := OS.get_environment("HSL_MODS_DIR").strip_edges()
	if mods_dir.is_empty():
		return out
	var pcks: Array = []
	_collect_pcks(mods_dir, pcks, 0)
	if pcks.is_empty():
		return out
	pcks.sort()
	var sig_parts := PackedStringArray()
	for p in pcks:
		var path := String(p)
		var f := FileAccess.open(path, FileAccess.READ)
		if f == null:
			continue
		# path+size only: file mtimes are not stable across HarmonyOS media
		# providers and an unstable signature would re-warm on every launch.
		sig_parts.append("%s:%d" % [path, f.get_length()])
		_parse_gdpc(f, out)
		f.close()
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	for x in sig_parts:
		ctx.update(x.to_utf8_buffer())
	out["sig"] = ctx.finish().hex_encode()
	out["scenes"] = _dedup(out["scenes"])
	out["shaders"] = _dedup(out["shaders"])
	out["materials"] = _dedup(out["materials"])
	out["textures"] = _dedup(out["textures"])
	return out


func _dedup(a: Array) -> Array:
	var seen := {}
	var out: Array = []
	for x in a:
		var s := String(x)
		if s.is_empty() or seen.has(s):
			continue
		seen[s] = true
		out.append(s)
	out.sort()
	return out


func _collect_pcks(dir_path: String, out: Array, depth: int) -> void:
	var da := DirAccess.open(dir_path)
	if da == null:
		return
	for f in da.get_files():
		var name := String(f)
		if name.ends_with(".pck"):
			out.append(dir_path.path_join(name))
	for d in da.get_directories():
		var name := String(d)
		if depth >= MOD_PCK_MAX_DEPTH:
			continue
		var low := name.to_lower()
		if name.begins_with(".") or low.contains("disabled") or low.contains("off"):
			continue
		_collect_pcks(dir_path.path_join(name), out, depth + 1)


func _parse_gdpc(f: FileAccess, out: Dictionary) -> void:
	var total := f.get_length()
	if total < GDPC_HEADER:
		return
	f.seek(0)
	if f.get_buffer(4) != "GDPC".to_utf8_buffer():
		return
	f.seek(32)
	var dir_off := f.get_64()
	if dir_off <= 0 or dir_off >= total:
		return
	f.seek(dir_off)
	var count := f.get_32()
	if count <= 0 or count > 500000:
		return
	for i in count:
		if f.get_position() + 4 > total:
			return
		var plen := f.get_32()
		if plen <= 0 or plen > 8192 or f.get_position() + plen + 36 > total:
			return
		var raw := f.get_buffer(plen)
		var end := raw.size()
		while end > 0 and raw[end - 1] == 0:
			end -= 1
		var pname := raw.slice(0, end).get_string_from_utf8()
		f.seek(f.get_position() + 16)   # offset + size
		f.seek(f.get_position() + 16)   # md5
		f.seek(f.get_position() + 4)    # flags
		_classify_pck_entry(pname, out)


func _classify_pck_entry(pname: String, out: Dictionary) -> void:
	if pname.is_empty() or pname.begins_with(".godot/"):
		return
	var res := "res://" + pname
	if pname.ends_with(".tscn") or pname.ends_with(".scn"):
		out["scenes"].append(res)
	elif pname.ends_with(".tscn.remap") or pname.ends_with(".scn.remap"):
		out["scenes"].append("res://" + pname.trim_suffix(".remap"))
	elif pname.ends_with(".gdshader"):
		out["shaders"].append(res)
	elif pname.ends_with(".tres") or pname.ends_with(".res"):
		out["materials"].append(res)
	elif pname.ends_with(".png.import") or pname.ends_with(".webp.import") \
			or pname.ends_with(".jpg.import") or pname.ends_with(".jpeg.import"):
		out["textures"].append("res://" + pname.trim_suffix(".import"))


# ------------------------------------------------------- v4: real-scene cloner

func _has_prop(node: Node, pname: String) -> bool:
	var cls := node.get_class()
	if not _prop_cache.has(cls):
		var set_names := {}
		for pl in node.get_property_list():
			set_names[String(pl.get("name", ""))] = true
		_prop_cache[cls] = set_names
	return _prop_cache[cls].has(pname)


func _clone_scene(path: String) -> Node:
	if path.is_empty() or not ResourceLoader.exists(path):
		return null
	var ps = ResourceLoader.load(path)
	if ps == null or not (ps is PackedScene):
		return null
	var st: SceneState = (ps as PackedScene).get_state()
	if st == null:
		return null
	var root := Node2D.new()
	root.name = "HslWarmClone"
	var nodes: Array = []
	var by_path := {}
	for i in st.get_node_count():
		var ntype := String(st.get_node_type(i))
		if not CLONE_WHITELIST.has(ntype):
			nodes.append(null)
			continue
		var n: Node = ClassDB.instantiate(ntype)
		if n == null:
			nodes.append(null)
			continue
		# Unique names: a scene may reuse names under different parents and
		# add_child() would rename silently, breaking get_node_path lookups.
		n.name = "n%d" % i
		for p in st.get_node_property_count(i):
			var pname := String(st.get_node_property_name(i, p))
			if CLONE_SKIP_PROPS.has(pname):
				continue
			if not _has_prop(n, pname):
				continue
			var v = st.get_node_property_value(i, p)
			n.set(pname, v)
			if v is Resource:
				_keep_refs.append(v)
			elif v is Array:
				for el in v:
					if el is Resource:
						_keep_refs.append(el)
		nodes.append(n)
		by_path[String(st.get_node_path(i))] = n
	# Parent by the SceneState paths.
	var root_count := 0
	for i in st.get_node_count():
		if nodes[i] == null:
			continue
		var parent_path := String(st.get_node_path(i, true))
		var par = by_path.get(parent_path, null)
		if par != null and par != nodes[i] and not nodes[i].is_ancestor_of(par):
			par.add_child(nodes[i])
		else:
			root.add_child(nodes[i])
			root_count += 1
	if root_count == 0:
		return null
	_force_draw(root)
	_park(root)
	return root


func _force_draw(node: Node) -> void:
	if node is GPUParticles2D:
		var g := node as GPUParticles2D
		g.amount = 1
		g.lifetime = 0.2
		g.preprocess = 0.05
		g.fixed_fps = 0
		g.one_shot = false
		g.emitting = true
		if g.texture == null:
			g.texture = _white
	elif node is CPUParticles2D:
		var c := node as CPUParticles2D
		c.amount = 1
		c.lifetime = 0.2
		c.preprocess = 0.05
		c.one_shot = false
		c.emitting = true
		if c.texture == null:
			c.texture = _white
	elif node is SubViewport:
		var vp := node as SubViewport
		if vp.size.x < 16 or vp.size.y < 16:
			vp.size = Vector2i(16, 16)
		vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	elif node is SubViewportContainer:
		var sc := node as SubViewportContainer
		if sc.size.x < 16 or sc.size.y < 16:
			sc.size = Vector2(16, 16)
		sc.stretch = false
	elif node is Camera3D:
		(node as Camera3D).current = true
	elif node is CanvasItem:
		(node as CanvasItem).visible = true
	for ch in node.get_children():
		_force_draw(ch)


func _make_ppm_trail_item(cfg: Dictionary) -> Node:
	var g := GPUParticles2D.new()
	g.texture = _white
	g.amount = 1
	g.lifetime = 0.2
	g.preprocess = 0.05
	g.fixed_fps = 0
	g.one_shot = false
	g.emitting = true
	g.trail_enabled = true
	g.trail_sections = 4
	g.trail_section_subdivisions = 1
	g.trail_lifetime = 0.2
	g.process_material = _make_ppm(cfg)
	_keep_refs.append(g.process_material)
	_park(g)
	return g


func _log_pso_cache(stage: String) -> void:
	var path := _expected_cache_path()
	if not FileAccess.file_exists(path):
		print("[HslWarmup] pso cache size: 0 B (%s, file absent)" % stage)
		return
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		print("[HslWarmup] pso cache size: unreadable (%s)" % stage)
		return
	var n := f.get_length()
	f.close()
	print("[HslWarmup] pso cache size: %d B (%s)" % [n, stage])


## `<mtime>:<bytes>`, or "missing". Both parts matter: a save rewrites the file
## through a rename (mtime moves) and only happens when the cache actually grew
## (bytes move), so a change means new pipelines reached the disk.
func _cache_state(path: String) -> String:
	if not FileAccess.file_exists(path):
		return "missing"
	var f := FileAccess.open(path, FileAccess.READ)
	var n := -1
	if f != null:
		n = f.get_length()
		f.close()
	return "%d:%d" % [int(FileAccess.get_modified_time(path)), n]


## Wait for the engine to persist the PSOs Part A just compiled.
##
## This used to be a blind 1500-frame (~25 s, 32 s from the launcher) sleep, and
## the sleep is why a pre-warm cost ~25-32 s more than the compilation itself.
## The engine only saves when it is due (>= 20 s since the last save) AND the
## cache grew, so the only thing the wait has to guarantee is "one save landed
## after the last draw". Poll the file for exactly that; FLUSH_MAX_FRAMES stays
## as the ceiling so a cold cache is never lost.
func _wait_pso_flush() -> String:
	var path := _expected_cache_path()
	var before := _cache_state(path)
	var t0 := Time.get_ticks_msec()
	var frames := 0
	while frames < FLUSH_MAX_FRAMES:
		if not is_inside_tree():
			return "left the tree after %d ms" % (Time.get_ticks_msec() - t0)
		await get_tree().process_frame
		frames += 1
		if frames % FLUSH_POLL_EVERY != 0:
			continue
		var now_state := _cache_state(path)
		if now_state != before:
			for i in FLUSH_SETTLE_FRAMES:
				if not is_inside_tree():
					break
				await get_tree().process_frame
			return "saved after %d ms (%s -> %s)" % [
				Time.get_ticks_msec() - t0, before, _cache_state(path)]
	return "no bigger cache within %d frames (%d ms), leaving anyway" % [
		FLUSH_MAX_FRAMES, Time.get_ticks_msec() - t0]

# ------------------------------------------------------------------- the plan

func _load_plan() -> Dictionary:
	for path in [PLAN_PATH, PLAN_PATH_FALLBACK]:
		if not FileAccess.file_exists(path):
			continue
		var f := FileAccess.open(path, FileAccess.READ)
		if f == null:
			continue
		var text := f.get_as_text()
		f.close()
		var parsed = JSON.parse_string(text)
		if typeof(parsed) == TYPE_DICTIONARY:
			print("[HslWarmup] plan loaded from %s" % path)
			return parsed
		print("[HslWarmup] WARN: %s is not valid JSON" % path)
	return {}


func _hash_plan() -> String:
	for path in [PLAN_PATH, PLAN_PATH_FALLBACK]:
		if not FileAccess.file_exists(path):
			continue
		var f := FileAccess.open(path, FileAccess.READ)
		if f == null:
			continue
		var text := f.get_as_text()
		f.close()
		return text.sha256_text()
	return ""


# ------------------------------------------------------------------ warm check

func _stamp_dict(shader_sig: String) -> Dictionary:
	# Strings only: JSON round-trips integers as floats, which would break a
	# naive equality check.
	return {
		"v": STAMP_VERSION,
		"engine": String(Engine.get_version_info().get("string", "")),
		"method": RenderingServer.get_current_rendering_method(),
		"adapter": RenderingServer.get_video_adapter_name(),
		"driver": "|".join(OS.get_video_adapter_driver_info()),
		"shaders": shader_sig,
		"plan": _plan_hash,
		"mod_warmup": "1" if _mod_warmup else "0",
		"mod_assets": _mod_assets_sig,
	}


func _expected_cache_path() -> String:
	# Mirrors rendering_device.cpp:6878-6884.
	var method := RenderingServer.get_current_rendering_method()
	var adapter := RenderingServer.get_video_adapter_name().replace(" ", "_").to_lower()
	adapter = adapter.validate_filename()
	return CACHE_DIR.path_join("pipelines.%s.%s.cache" % [method, adapter])


func _same_value(a, b) -> bool:
	var a_num := typeof(a) == TYPE_INT or typeof(a) == TYPE_FLOAT
	var b_num := typeof(b) == TYPE_INT or typeof(b) == TYPE_FLOAT
	if a_num and b_num:
		return float(a) == float(b)
	return str(a) == str(b)


func _is_warm(shader_sig: String) -> bool:
	if not FileAccess.file_exists(STAMP_PATH):
		return false

	# Settings "clear cache" wipes save/vulkan/ but may leave the stamp.
	var cache_path := _expected_cache_path()
	if not FileAccess.file_exists(cache_path):
		print("[HslWarmup] stamp present but %s missing -> recompiling" % cache_path)
		return false
	var cf := FileAccess.open(cache_path, FileAccess.READ)
	if cf == null:
		return false
	var cache_size := cf.get_length()
	cf.close()
	if cache_size < MIN_CACHE_BYTES:
		print("[HslWarmup] PSO cache is %d B (< %d) -> recompiling" % [cache_size, MIN_CACHE_BYTES])
		return false

	var sf := FileAccess.open(STAMP_PATH, FileAccess.READ)
	if sf == null:
		return false
	var text := sf.get_as_text()
	sf.close()

	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return false

	var want := _stamp_dict(shader_sig)
	# Which stamp fields still decide whether the caches are usable.
	#
	# Deliberately narrow. The stamp also records the plan hash, the shader scan
	# and the mod asset signature, and those used to invalidate it -- so any
	# content change (a new card, a mod update, a regenerated plan) silently
	# triggered a full 2100-item rebuild on the next launch. Compiling once has
	# to mean once: only the engine identity gates it, because a different binary
	# invalidates the pipeline cache by construction. Everything else is rebuilt
	# only when the player resets it from the launcher.
	for key in STAMP_GATED_KEYS:
		if not want.has(key):
			continue
		if not parsed.has(key):
			return false
		if not _same_value(parsed[key], want[key]):
			return false
	return true


# ---------------------------------------------------------------- shader scan

func _scan_shaders() -> PackedStringArray:
	var found := PackedStringArray()
	var stack: Array = ["res://"]
	var visited := 0
	while stack.size() > 0 and found.size() < MAX_SHADERS and visited < MAX_SCAN_DIRS:
		var dir = stack.pop_back()
		visited += 1
		var da := DirAccess.open(dir)
		if da == null:
			continue
		for f in da.get_files():
			if String(f).ends_with(".gdshader"):
				found.append(String(dir).path_join(String(f)))
				if found.size() >= MAX_SHADERS:
					break
		for d in da.get_directories():
			stack.append(String(dir).path_join(String(d)))
	found.sort()
	return found


func _shader_signature(paths: PackedStringArray) -> String:
	var parts := PackedStringArray()
	for p in paths:
		var size := 0
		var f := FileAccess.open(p, FileAccess.READ)
		if f != null:
			size = f.get_length()
			f.close()
		parts.append("%s:%d" % [p, size])
	return "\n".join(parts).sha256_text()


# ------------------------------------------------------------------- work list

func _build_work() -> void:
	_work.clear()
	_total = 0

	# ---- Phase 1: particle compute + trail ribbons
	var ppms: Array = _plan.get("particle_materials", [])
	for cfg in ppms:
		_work.append({"phase": PHASE_PPM, "kind": "ppm", "cfg": cfg})
	# trail_enabled is a different draw (ribbon vertex format); 17 real uses.
	var trail_n := 0
	for cfg in ppms:
		if trail_n >= 24:
			break
		_work.append({"phase": PHASE_PPM, "kind": "ppm_trail", "cfg": cfg})
		trail_n += 1
	_work.append({"phase": PHASE_PPM, "kind": "ppm_trail_default"})
	for p in _plan.get("particle_shaders", []):
		_work.append({"phase": PHASE_PPM, "kind": "particle_shader", "shader": String(p)})

	# ---- Phase 2: real scenes as script-stripped SceneState clones
	for s in _plan.get("warmup_scenes", []):
		_work.append({"phase": PHASE_SCENES, "kind": "scene_clone", "path": String(s)})
	if _mod_warmup:
		for s in _mod_pck.get("scenes", []):
			_work.append({"phase": PHASE_SCENES, "kind": "scene_clone", "path": String(s)})

	# ---- Phase 3: synthetic safety net
	for blend in range(5):
		for k in ["sprite", "cpu_particles", "gpu_particles", "line2d",
				  "mesh", "mesh_arrays", "polygon2d", "ninepatch"]:
			_work.append({"phase": PHASE_CANVAS, "kind": k, "blend": blend})
	_work.append({"phase": PHASE_CANVAS, "kind": "cpu_particles", "particles_anim": true})
	_work.append({"phase": PHASE_CANVAS, "kind": "label", "lcd": true})
	_work.append({"phase": PHASE_CANVAS, "kind": "label", "lcd": false})
	for e in _plan.get("inline_shaders", []):
		_work.append({"phase": PHASE_CANVAS, "kind": "inline", "entry": e})

	# Shaders no scene references (loaded from C#): full variant spread.
	var matrix: Dictionary = _plan.get("shader_matrix", {})
	var planned := {}
	for res in matrix.keys():
		planned[String(res)] = true
	for p in _shaders:
		if planned.has(String(p)):
			continue
		for k in ["sprite", "cpu_particles", "mesh", "line2d", "polygon2d", "mesh_arrays"]:
			_work.append({"phase": PHASE_CANVAS, "kind": k, "shader": String(p)})

	# Every shader/material in the matrix also gets an EXPLICIT draw.
	#
	# Scene clones alone were not enough: a clone reproduces only the mesh that
	# scene happened to use, so shaders that live on cards / relics / VFX never
	# produced their plain-canvas pipeline. Measured on device (2026-12-06):
	# the warm-up created 15 distinct graphics pipeline keys, a single 5-minute
	# session created 33, and 20 of the 22 missing ones were `var=0 vtx=-1` --
	# the key a plain CanvasItem produces, which the mesh_arrays draw cannot.
	#
	# `sprite` covers vtx=-1; `mesh_arrays` keeps the vertex-attribute variant.
	# 266 entries x 2 kinds is ~180 extra frames of warm-up (~3 s), which is the
	# loading phase and therefore not part of the gameplay KPI.
	for res in matrix.keys():
		var kinds: Array = ["sprite", "mesh_arrays"]
		var meta = matrix[res]
		if typeof(meta) == TYPE_DICTIONARY:
			for k in meta.get("k", []):
				var ks := String(k)
				if kinds.find(ks) < 0:
					kinds.append(ks)
		for k in kinds:
			_work.append({"phase": PHASE_CANVAS, "kind": String(k), "shader": String(res)})

	# Mod shaders / materials discovered by the GDPC scanner.
	if _mod_warmup:
		for s in _mod_pck.get("shaders", []):
			for k in ["sprite", "cpu_particles"]:
				_work.append({"phase": PHASE_CANVAS, "kind": k, "shader": String(s)})
		for m in _mod_pck.get("materials", []):
			_work.append({"phase": PHASE_CANVAS, "kind": "mod_material", "path": String(m)})

	# 3D + offscreen fallbacks
	_work.append({"phase": PHASE_OFFSCREEN, "kind": "subviewport"})
	_work.append({"phase": PHASE_OFFSCREEN, "kind": "subviewport3d"})
	_work.append({"phase": PHASE_OFFSCREEN, "kind": "canvasgroup"})
	_work.append({"phase": PHASE_OFFSCREEN, "kind": "backbuffer"})

	_total = _work.size()
	print("[HslWarmup] work list: %d items (%d scenes, mod scenes=%d, mod textures=%d)" % [
		_total, _plan.get("warmup_scenes", []).size(),
		_mod_pck.get("scenes", []).size(), _mod_pck.get("textures", []).size()])


func _scan_mod_materials() -> Array:
	return _mod_pck.get("materials", [])


func _make_white_texture() -> Texture2D:
	var img := Image.create_empty(4, 4, false, Image.FORMAT_RGBA8)
	img.fill(Color.WHITE)
	return ImageTexture.create_from_image(img)


func _make_curve_texture() -> CurveTexture:
	var c := Curve.new()
	c.add_point(Vector2(0, 0.5))
	c.add_point(Vector2(1, 1.0))
	var ct := CurveTexture.new()
	ct.curve = c
	return ct


func _make_gradient_texture() -> GradientTexture1D:
	var g := Gradient.new()
	g.add_point(0.0, Color(1, 1, 1, 1))
	g.add_point(1.0, Color(1, 1, 1, 0))
	var gt := GradientTexture1D.new()
	gt.gradient = g
	return gt


# Control (NinePatchRect/Label) and Node2D both have position/scale but no shared
# typed base, so drive them dynamically.
func _park(node: Node) -> void:
	node.set("position", OFFSCREEN)
	node.set("scale", Vector2(0.01, 0.01))


# ---------------------------------------------------- ParticleProcessMaterial

func _apply_ppm_textures(ppm: ParticleProcessMaterial, textures: Array) -> void:
	for t in textures:
		var name := String(t)
		if name == "color_ramp" or name == "color_initial_ramp":
			ppm.set(name, _gradient)
		elif name.ends_with("_curve"):
			ppm.set(name, _curve)
		else:
			ppm.set(name, _white)


# Property names drift between Godot versions (e.g. collision_scale vs
# collision_use_scale), and a wrong name is a SCRIPT ERROR per particle config.
# Resolve once against the real property list, then set only what exists.
var _ppm_prop_names := {}


func _ppm_has(prop: String) -> bool:
	if _ppm_prop_names.is_empty():
		for p in ParticleProcessMaterial.new().get_property_list():
			_ppm_prop_names[String(p.get("name", ""))] = true
	return _ppm_prop_names.has(prop)


func _set_if(ppm: ParticleProcessMaterial, prop: String, value) -> void:
	if _ppm_has(prop):
		ppm.set(prop, value)


func _make_ppm(cfg: Dictionary) -> ParticleProcessMaterial:
	var ppm := ParticleProcessMaterial.new()
	_set_if(ppm, "emission_shape", int(cfg.get("es", 0)))
	var pf := int(cfg.get("pf", 0))
	_set_if(ppm, "particle_flag_align_y", (pf & 1) != 0)
	_set_if(ppm, "particle_flag_rotate_y", (pf & 2) != 0)
	_set_if(ppm, "particle_flag_disable_z", (pf & 4) != 0)
	_set_if(ppm, "particle_flag_damping_as_friction", (pf & 8) != 0)
	_set_if(ppm, "sub_emitter_mode", int(cfg.get("sub", 0)))
	_set_if(ppm, "collision_mode", int(cfg.get("col", 0)))
	_set_if(ppm, "collision_use_scale", int(cfg.get("cs", 0)) == 1)
	_set_if(ppm, "attractor_interaction_enabled", int(cfg.get("att", 0)) == 1)
	_set_if(ppm, "turbulence_enabled", int(cfg.get("turb", 0)) == 1)
	_apply_ppm_textures(ppm, cfg.get("tx", []))
	return ppm


# ---------------------------------------------------------------- node factory

func _make_screen_shader() -> Shader:
	# Deliberately inline: a screen-reading shader is what forces
	# CopyShaderRD / BlitShaderRD / BlurRasterShaderRD to exist.
	var sh := Shader.new()
	sh.code = """shader_type canvas_item;
uniform sampler2D screen_tex : hint_screen_texture, filter_linear;
uniform float amount = 0.0;
void fragment() {
	vec4 c = texture(screen_tex, SCREEN_UV);
	COLOR = vec4(c.rgb * (1.0 - amount) + vec3(amount), c.a);
}
"""
	return sh


func _make_item(item: Dictionary) -> Node:
	var kind := String(item.get("kind", ""))
	match kind:
		"ppm":
			return _make_ppm_item(item.get("cfg", {}), null)
		"ppm_trail":
			return _make_ppm_trail_item(item.get("cfg", {}))
		"ppm_trail_default":
			return _make_ppm_trail_item({})
		"scene_clone":
			return _clone_scene(String(item.get("path", "")))
		"particle_shader":
			return _make_particle_shader_item(String(item.get("shader", "")))
		"inline":
			return _make_inline_item(item.get("entry", {}))
		"mod_material":
			return _make_mod_material_item(String(item.get("path", "")))
		"subviewport":
			return _make_subviewport_item()
		"subviewport3d":
			return _make_3d_particles_item()
		"canvasgroup", "backbuffer":
			return _make_offscreen_item(kind)
		_:
			pass

	var shader_res: Shader = null
	if item.has("shader"):
		var path := String(item["shader"])
		if not path.ends_with(".gdshader"):
			return _make_tres_material_item(path, kind)
		if not ResourceLoader.exists(path):
			return null
		var res = ResourceLoader.load(path)
		if res == null or not (res is Shader):
			return null
		shader_res = res
		_keep_refs.append(shader_res)
		if shader_res.get_mode() == Shader.MODE_PARTICLES:
			return _make_particle_shader_item_from(shader_res)
		if shader_res.get_mode() != Shader.MODE_CANVAS_ITEM:
			return null

	var n := _make_empty(kind)
	if n == null:
		return null
	var mat: Material = null
	if shader_res != null:
		var sm := ShaderMaterial.new()
		sm.shader = shader_res
		_keep_refs.append(sm)
		mat = sm
	elif item.has("blend"):
		var cim := CanvasItemMaterial.new()
		cim.blend_mode = int(item["blend"])
		_keep_refs.append(cim)
		mat = cim
	elif item.has("particles_anim"):
		var cim2 := CanvasItemMaterial.new()
		cim2.particles_animation = true
		_keep_refs.append(cim2)
		mat = cim2
	if mat != null:
		n.set("material", mat)
	_park(n)
	return n


func _make_tres_material_item(path: String, kind: String) -> Node:
	if not ResourceLoader.exists(path):
		return null
	var mres = ResourceLoader.load(path)
	if mres == null:
		return null
	_keep_refs.append(mres)
	if mres is Shader:
		var sh := mres as Shader
		if sh.get_mode() == Shader.MODE_PARTICLES:
			return _make_particle_shader_item_from(sh)
		if sh.get_mode() != Shader.MODE_CANVAS_ITEM:
			return null
		var sm2 := ShaderMaterial.new()
		sm2.shader = sh
		_keep_refs.append(sm2)
		return _apply_and_park(_make_empty(kind), sm2)
	if mres is ShaderMaterial:
		var smm := mres as ShaderMaterial
		if smm.shader != null and smm.shader.get_mode() == Shader.MODE_PARTICLES:
			return _make_particle_shader_item_from(smm.shader)
		return _apply_and_park(_make_empty(kind), mres)
	if mres is ParticleProcessMaterial:
		return _make_gpu_with_process_material(mres)
	if mres is Material:
		return _apply_and_park(_make_empty(kind), mres)
	return null


func _apply_and_park(node: Node, mat: Material) -> Node:
	if node == null:
		return null
	node.set("material", mat)
	_park(node)
	return node


func _make_gpu_with_process_material(pm: Material) -> Node:
	var g := GPUParticles2D.new()
	g.texture = _white
	g.amount = 1
	g.lifetime = 0.2
	g.one_shot = false
	g.emitting = true
	g.process_material = pm
	_keep_refs.append(pm)
	_park(g)
	return g


func _make_particle_shader_item(path: String) -> Node:
	if path.is_empty() or not ResourceLoader.exists(path):
		return null
	var res = ResourceLoader.load(path)
	if res == null or not (res is Shader):
		return null
	_keep_refs.append(res)
	return _make_particle_shader_item_from(res)


func _make_particle_shader_item_from(shader_res: Shader) -> Node:
	if shader_res == null or shader_res.get_mode() != Shader.MODE_PARTICLES:
		return null
	var sm := ShaderMaterial.new()
	sm.shader = shader_res
	_keep_refs.append(sm)
	return _make_gpu_with_process_material(sm)


func _make_inline_item(entry: Dictionary) -> Node:
	var code := String(entry.get("code", ""))
	if code.is_empty():
		return null
	var sh := Shader.new()
	sh.code = code
	_keep_refs.append(sh)
	match sh.get_mode():
		Shader.MODE_CANVAS_ITEM:
			var sm := ShaderMaterial.new()
			sm.shader = sh
			_keep_refs.append(sm)
			var s := Sprite2D.new()
			s.texture = _white
			s.material = sm
			_park(s)
			return s
		Shader.MODE_PARTICLES:
			return _make_particle_shader_item_from(sh)
		_:
			return null


func _make_mod_material_item(path: String) -> Node:
	if path.is_empty() or not ResourceLoader.exists(path):
		return null
	var res = ResourceLoader.load(path)
	if res == null:
		return null
	_keep_refs.append(res)
	if res is ShaderMaterial:
		var sm := res as ShaderMaterial
		if sm.shader != null and sm.shader.get_mode() == Shader.MODE_PARTICLES:
			return _make_particle_shader_item_from(sm.shader)
		return _apply_and_park(_make_empty("sprite"), sm)
	if res is ParticleProcessMaterial:
		return _make_gpu_with_process_material(res)
	if res is Material:
		return _apply_and_park(_make_empty("sprite"), res)
	if res is Shader:
		var sh := res as Shader
		if sh.get_mode() == Shader.MODE_PARTICLES:
			return _make_particle_shader_item_from(sh)
		if sh.get_mode() != Shader.MODE_CANVAS_ITEM:
			return null
		var sm2 := ShaderMaterial.new()
		sm2.shader = sh
		_keep_refs.append(sm2)
		return _apply_and_park(_make_empty("sprite"), sm2)
	return null


func _make_3d_particles_item() -> Node:
	# A 16x16 own-world SubViewport with a Camera3D + GPUParticles3D warms the
	# SceneForwardMobileShaderRD 3D particle pipeline (the pack has two such
	# scenes: vfx_power_up_3d_back / vfx_ghostly_power_up_3d_back).
	var vp := SubViewport.new()
	vp.size = Vector2i(16, 16)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ONCE
	vp.transparent_bg = false
	var cam := Camera3D.new()
	cam.position = Vector3(0, 0, 4)
	cam.current = true
	vp.add_child(cam)
	var p3 := GPUParticles3D.new()
	p3.amount = 1
	p3.lifetime = 0.2
	p3.one_shot = false
	p3.emitting = true
	p3.process_material = ParticleProcessMaterial.new()
	var qm := QuadMesh.new()
	qm.size = Vector2(1, 1)
	var std := StandardMaterial3D.new()
	std.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	std.albedo_color = Color.WHITE
	qm.material = std
	p3.draw_pass_1 = qm
	_keep_refs.append(p3.process_material)
	_keep_refs.append(qm)
	_keep_refs.append(std)
	vp.add_child(p3)
	var holder := SubViewportContainer.new()
	holder.stretch = false
	holder.size = Vector2(16, 16)
	holder.add_child(vp)
	_park(holder)
	return holder


func _make_color_arrays_mesh() -> ArrayMesh:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = PackedVector2Array([
		Vector2.ZERO, Vector2(2, 0), Vector2(0, 2)])
	arrays[Mesh.ARRAY_TEX_UV] = PackedVector2Array([
		Vector2.ZERO, Vector2(1, 0), Vector2(0, 1)])
	arrays[Mesh.ARRAY_COLOR] = PackedColorArray([
		Color.WHITE, Color.WHITE, Color.WHITE])
	var am := ArrayMesh.new()
	# NB: ArrayMesh.add_surface_from_arrays() is exposed to GDScript as `void`,
	# so the error code cannot be captured here (a `var err := ...` fails to
	# parse and takes the whole warm-up autoload down with it).
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	if am.get_surface_count() < 1:
		return null
	return am


func _make_empty(kind: String) -> Node:
	match kind:
		"sprite":
			var s := Sprite2D.new()
			s.texture = _white
			s.centered = false
			return s
		"cpu_particles":
			var c := CPUParticles2D.new()
			c.amount = 1
			c.lifetime = 0.2
			c.one_shot = false
			c.emitting = true
			c.texture = _white
			return c
		"gpu_particles":
			var g := GPUParticles2D.new()
			g.amount = 1
			g.lifetime = 0.2
			g.one_shot = false
			g.emitting = true
			g.texture = _white
			g.process_material = ParticleProcessMaterial.new()
			_keep_refs.append(g.process_material)
			return g
		"mesh":
			var m := MeshInstance2D.new()
			var q := QuadMesh.new()
			q.size = Vector2(4, 4)
			m.mesh = q
			_keep_refs.append(q)
			return m
		"mesh_arrays":
			# VERTEX + UV + COLOR: the vertex layout Polygon2D/VFX meshes produce.
			# Godot derives the surface format (and therefore PipelineKey
			# .vertex_format_id) from the arrays actually present.
			var mi := MeshInstance2D.new()
			var am := _make_color_arrays_mesh()
			if am == null:
				return null
			mi.mesh = am
			_keep_refs.append(am)
			return mi
		"line2d":
			var l := Line2D.new()
			l.width = 2.0
			l.default_color = Color.WHITE
			l.points = PackedVector2Array([Vector2.ZERO, Vector2(2, 0)])
			return l
		"polygon2d":
			var p := Polygon2D.new()
			p.polygon = PackedVector2Array([Vector2.ZERO, Vector2(2, 0), Vector2(0, 2)])
			p.color = Color.WHITE
			return p
		"ninepatch":
			var n := NinePatchRect.new()
			n.texture = _white
			n.size = Vector2(4, 4)
			n.patch_margin_left = 1
			n.patch_margin_top = 1
			n.patch_margin_right = 1
			n.patch_margin_bottom = 1
			return n
		"label":
			var lbl := Label.new()
			lbl.add_theme_font_override("font", ThemeDB.fallback_font)
			lbl.text = "Warm"
			return lbl
	return null


func _make_ppm_item(cfg: Dictionary, shader_res: Shader) -> Node:
	var g := GPUParticles2D.new()
	g.amount = 1
	g.lifetime = 0.2
	g.one_shot = false
	g.emitting = true
	g.texture = _white
	var ppm := _make_ppm(cfg)
	g.process_material = ppm
	_keep_refs.append(ppm)
	if shader_res != null:
		var sm := ShaderMaterial.new()
		sm.shader = shader_res
		g.material = sm
		_keep_refs.append(sm)
		_keep_refs.append(shader_res)
	_park(g)
	return g


func _make_subviewport_item() -> Node:
	var vp := SubViewport.new()
	vp.size = Vector2i(16, 16)
	vp.render_target_update_mode = SubViewport.UPDATE_ONCE
	vp.transparent_bg = false
	for k in ["sprite", "cpu_particles", "gpu_particles", "line2d"]:
		var child := _make_empty(k)
		if child != null:
			child.set("position", Vector2(2, 2))
			child.set("scale", Vector2(0.01, 0.01))
			vp.add_child(child)
	var holder := SubViewportContainer.new()
	# stretch + size(0,0) collapses the SubViewport to 0x0, which the Maleoon
	# driver rejects while building the framebuffer pipeline.
	holder.stretch = false
	holder.size = Vector2(16, 16)
	holder.add_child(vp)
	_park(holder)
	return holder


func _make_offscreen_item(kind: String) -> Node:
	var group := CanvasGroup.new()
	var bb := BackBufferCopy.new()
	bb.copy_mode = BackBufferCopy.COPY_MODE_VIEWPORT
	group.add_child(bb)
	var rect := ColorRect.new()
	rect.size = Vector2(4, 4)
	rect.color = Color(1, 1, 1, 1)
	var sm := ShaderMaterial.new()
	sm.shader = _make_screen_shader()
	rect.material = sm
	group.add_child(rect)
	var sprite := Sprite2D.new()
	sprite.texture = _white
	sprite.position = Vector2(2, 2)
	group.add_child(sprite)
	_park(group)
	return group


# --------------------------------------------------------------------- overlay

func _card_style() -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.055, 0.065, 0.085, 0.88)
	sb.border_color = Color(1, 1, 1, 0.10)
	sb.set_border_width_all(1)
	sb.set_corner_radius_all(14)
	sb.set_content_margin_all(18)
	sb.shadow_color = Color(0, 0, 0, 0.45)
	sb.shadow_size = 12
	return sb


func _bar_style(c: Color) -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = c
	sb.set_corner_radius_all(5)
	return sb


func _build_overlay() -> void:
	_overlay_layer = CanvasLayer.new()
	_overlay_layer.name = "HslWarmupOverlay"
	_overlay_layer.layer = OVERLAY_LAYER
	add_child(_overlay_layer)

	_overlay_root = Control.new()
	_overlay_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	_overlay_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_overlay_layer.add_child(_overlay_root)

	if _preflight:
		# Cover the whole window so the game's own menu never shows through.
		# The warm-up items live on WARMUP_LAYER (-128) and are still drawn and
		# still build their pipelines; they just end up underneath this rect.
		var backdrop := ColorRect.new()
		backdrop.name = "HslWarmupBackdrop"
		backdrop.color = BACKDROP_COLOR
		backdrop.set_anchors_preset(Control.PRESET_FULL_RECT)
		backdrop.mouse_filter = Control.MOUSE_FILTER_STOP
		_overlay_root.add_child(backdrop)

	var panel := PanelContainer.new()
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.anchor_left = 0.5
	panel.anchor_right = 0.5
	panel.anchor_top = 1.0
	panel.anchor_bottom = 1.0
	panel.offset_left = -380.0
	panel.offset_right = 380.0
	if _preflight:
		panel.anchor_top = 0.5
		panel.anchor_bottom = 0.5
		panel.offset_top = -95.0
		panel.offset_bottom = 95.0
		panel.grow_vertical = Control.GROW_DIRECTION_BOTH
	else:
		panel.offset_top = -186.0
		panel.offset_bottom = -40.0
		panel.grow_vertical = Control.GROW_DIRECTION_BEGIN
	panel.add_theme_stylebox_override("panel", _card_style())
	_overlay_root.add_child(panel)

	var box := VBoxContainer.new()
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_theme_constant_override("separation", 6)
	panel.add_child(box)

	var title := Label.new()
	title.text = "首次启动：正在编译着色器" if _preflight else "正在编译着色器"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 22)
	title.add_theme_color_override("font_color", Color(1, 1, 1, 0.96))
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(title)

	var subtitle := Label.new()
	subtitle.text = "首次启动或更新后自动优化，后续启动将直接跳过"
	subtitle.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	subtitle.add_theme_font_size_override("font_size", 12)
	subtitle.add_theme_color_override("font_color", Color(0.78, 0.82, 0.88, 0.85))
	subtitle.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(subtitle)

	_progress = ProgressBar.new()
	_progress.min_value = 0
	_progress.max_value = max(1, _total)
	_progress.value = 0
	_progress.show_percentage = false
	_progress.custom_minimum_size = Vector2(0, 10)
	_progress.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_progress.add_theme_stylebox_override("background", _bar_style(Color(1, 1, 1, 0.10)))
	_progress.add_theme_stylebox_override("fill", _bar_style(Color(0.36, 0.72, 1.0, 0.95)))
	box.add_child(_progress)

	_count_label = Label.new()
	_count_label.text = "0 / %d (0%%)" % _total
	_count_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_count_label.add_theme_font_size_override("font_size", 14)
	_count_label.add_theme_color_override("font_color", Color(0.92, 0.95, 1.0, 0.95))
	_count_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(_count_label)

	_phase_label = Label.new()
	_phase_label.text = PHASE_PPM
	_phase_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_phase_label.add_theme_font_size_override("font_size", 11)
	_phase_label.add_theme_color_override("font_color", Color(0.62, 0.76, 0.95, 0.80))
	_phase_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(_phase_label)

	_name_label = Label.new()
	_name_label.text = ""
	_name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_name_label.add_theme_font_size_override("font_size", 11)
	_name_label.add_theme_color_override("font_color", Color(0.70, 0.75, 0.82, 0.70))
	_name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(_name_label)


func _update_progress(current: String) -> void:
	if _progress == null:
		return
	var done := _drawn + _skipped
	var pct := 0
	if _total > 0:
		pct = int(round(100.0 * float(done) / float(_total)))
	_progress.max_value = max(1, _total)
	_progress.value = done
	_count_label.text = "%d / %d (%d%%)" % [done, _total, pct]
	if not _phase.is_empty() and _phase_label != null:
		_phase_label.text = _phase
	if not current.is_empty() and _name_label != null:
		_name_label.text = current


# --------------------------------------------------------------------- Part A

func _run_warmup() -> void:
	_warmup_layer = CanvasLayer.new()
	_warmup_layer.name = "HslWarmupLayer"
	_warmup_layer.layer = WARMUP_LAYER
	add_child(_warmup_layer)

	# DRAIN_FRAMES is amortised: every RID we hand to the GPU is pinned in
	# _keep_refs forever, so the UAF the drain guards against cannot happen; the
	# drain is only rate-limiting worker-pool compiles. Draining every batch cost
	# 14 frames per batch (~90 s on device); every 6th batch keeps the same safety
	# with ~1/6 of the wall time.
	var batch := 0
	while _next < _work.size() and is_inside_tree():
		batch += 1
		var live: Array = []
		var built := 0
		var shader_loads := 0
		var scenes_built := 0

		while built < ITEMS_PER_FRAME and _next < _work.size():
			var item: Dictionary = _work[_next]
			var phase := String(item.get("phase", ""))
			if phase != _phase:
				_phase = phase
			var wants_shader := item.has("shader")
			var is_scene := String(item.get("kind", "")) == "scene_clone"
			if wants_shader and shader_loads >= SHADER_LOADS_PER_FRAME and built > 0:
				break
			if is_scene and scenes_built >= SCENES_PER_FRAME and built > 0:
				break
			_next += 1
			if wants_shader:
				shader_loads += 1

			var node: Node = null
			# A broken Mod shader must never take the game down.
			node = _make_item(item)
			if node != null and is_instance_valid(node):
				_warmup_layer.add_child(node)
				live.append(node)
				_drawn += 1
				built += 1
				if is_scene:
					scenes_built += 1
				if wants_shader and _name_label != null:
					_phase_label.text = PHASE_CANVAS
					_name_label.text = String(item.get("shader", "")).get_file()
				elif phase == PHASE_PPM and _phase_label != null:
					_phase_label.text = PHASE_PPM
			else:
				_skipped += 1
				if _skipped_why.size() < 20:
					_skipped_why.append(str(item.get("shader", item.get("kind", "?"))))
		_update_progress("")

		if live.is_empty() and _next >= _work.size():
			break

		# Keep the batch in the tree so the renderer submits it (and therefore
		# builds the PSO), then free it.
		for i in BATCH_FRAMES:
			if not is_inside_tree():
				return
			await get_tree().process_frame

		for n in live:
			if is_instance_valid(n):
				n.queue_free()
		# Submit + let the worker pool finish compiling before the RIDs go away.
		var drain := DRAIN_FRAMES if (batch % 8) == 0 else 0
		for i in drain:
			if not is_inside_tree():
				return
			await get_tree().process_frame


func _write_stamp(shader_sig: String) -> void:
	DirAccess.make_dir_recursive_absolute(CACHE_DIR)
	var f := FileAccess.open(STAMP_PATH, FileAccess.WRITE)
	if f == null:
		print("[HslWarmup] WARN: cannot write %s" % STAMP_PATH)
		return
	f.store_string(JSON.stringify(_stamp_dict(shader_sig), "  "))
	f.close()


## The launcher writes this for the pre-flight pass: warm the caches, then quit
## WITHOUT starting the game. "Compile shaders before the game starts" has to be
## a separate process, because an autoload cannot hold back the main scene.
const WARMUP_ONLY := "user://hsl_warmup_only.on"
## CEILING for the post-Part-A flush, not a wait: _wait_pso_flush() returns the
## moment the cache on disk advances. 1500 frames (~25 s at 60 fps) covers one
## full engine save interval (HSL_PIPELINE_CACHE_SAVE_INTERVAL_MS = 20000 in
## rendering_device.cpp) plus margin, which is all a cold cache ever needs.
const FLUSH_MAX_FRAMES := 1500
## Frames to keep running after the save was seen: the engine serializes, writes
## a .tmp and renames, so let the rename land before the process goes away.
const FLUSH_SETTLE_FRAMES := 30
## Frames between two file probes (a stat per frame would be pointless).
const FLUSH_POLL_EVERY := 10


func _finish(shader_sig: String) -> void:
	if _finished_a:
		return
	_finished_a = true

	# Final drain: give RenderingDevice time to flush every PSO chunk to
	# user://vulkan/pipelines.<method>.<adapter>.cache before we stamp the warm
	# state (rendering_device.cpp:6912-6972 saves in save_chunk_size_mb chunks).
	for i in FINAL_DRAIN_FRAMES:
		if not is_inside_tree():
			return
		await get_tree().process_frame
	_log_pso_cache("part A end")

	if FileAccess.file_exists(WARMUP_ONLY):
		print("[HslWarmup] warmup-only pass complete; flushing the PSO cache")
		# The stamp is the launcher's "the caches on disk are complete" signal, so
		# it is written AFTER the flush: a kill in the middle then means the next
		# boot redoes Part A, instead of measuring a cache that is missing the last
		# batch of pipelines. The flush is polled, not slept through.
		var flush := await _wait_pso_flush()
		_log_pso_cache("after flush")
		print("[HslWarmup] warmup-only: pso cache %s" % flush)
		_note("warmup-only flush: %s" % flush)
		if not is_inside_tree():
			return
		_write_stamp(shader_sig)
		print("[HslWarmup] warmup-only: exiting the process")
		# get_tree().quit() alone is not enough: the CoreCLR shutdown path is known
		# to stall, which would leave this throw-away process holding the bundle so
		# the real launch just re-focuses it.
		if is_inside_tree():
			get_tree().quit()
		OS.kill(OS.get_process_id())
		return

	_write_stamp(shader_sig)
	_log_pso_cache("after stamp")
	var elapsed := Time.get_ticks_msec() - _started_ms
	print("[HslWarmup] complete: %d/%d drawn, %d skipped (%d ms)" % [_drawn, _total, _skipped, elapsed])
	_note("complete drawn=%d/%d skipped=%d ms=%d" % [_drawn, _total, _skipped, elapsed])
	if _skipped_why.size() > 0:
		print("[HslWarmup] skipped: %s" % ", ".join(PackedStringArray(_skipped_why)))

	if _overlay_root != null and is_instance_valid(_overlay_root):
		_update_progress("")
		var tw := create_tween()
		if tw != null:
			tw.tween_property(_overlay_root, "modulate:a", 0.0, 0.25)
			await tw.finished

	for i in DRAIN_FRAMES:
		if not is_inside_tree():
			return
		await get_tree().process_frame
	if _warmup_layer != null and is_instance_valid(_warmup_layer):
		_warmup_layer.queue_free()
	# Safe now: every batch was submitted and its pipelines are cached.
	_keep_refs.clear()
	if _overlay_layer != null and is_instance_valid(_overlay_layer):
		_overlay_layer.queue_free()

	# Part A is done; hand over to the silent background preloader. The node stays
	# alive (tiny, no children) to keep the PackedScene references alive.
	_start_vfx_preload()


# --------------------------------------------------------------------- Part B
#
# B1  thread-load the 369 vanilla combat VFX .tscn (ResourceCache is RAM-only and
#     resets every launch, so this runs on EVERY launch, warm or cold).
# B2  bind-poke the 430 VFX textures: they are already hot in ResourceCache from
#     B1, so this is pure CPU->GPU upload + BC/BPTC -> RGBA8 transcode on Maleoon,
#     which is the actual first-play hitch for card-exclusive art.
# B3  experimental: Mod .tscn/.scn + Mod textures, behind {"mod_warmup": true}.

func _start_vfx_preload() -> void:
	if _is_disabled("HSL_VFX_PRELOAD"):
		print("[HslWarmup] vfx preload disabled by HSL_VFX_PRELOAD")
		queue_free()
		return

	for p in _plan.get("vfx_scenes", []):
		var path := String(p)
		if ResourceLoader.exists(path):
			_vfx_queue.append(path)

	_vfx_total = _vfx_queue.size()
	_vfx_mem0 = OS.get_static_memory_usage()
	_vfx_started_ms = Time.get_ticks_msec()
	print("[HslWarmup] vfx preload start: %d scenes, %d in flight, static_mem=%d MB" % [
		_vfx_total, VFX_IN_FLIGHT, _vfx_mem0 / (1024 * 1024)])
	_stage = 1
	set_process(true)
	if _vfx_total == 0:
		_vfx_finished()


func _pump_vfx(t0: int) -> void:
	# Collect finished requests first, so slots are reused in the same frame.
	# `load_threaded_get()` *finalises* the load on this thread (texture uploads,
	# material build, Spine atlas parse) which is where the multi-hundred-ms cost
	# lives, so allow exactly one per frame and stop when the frame budget is gone.
	var still: Array = []
	var finalised := 0
	for path in _vfx_inflight:
		var status := ResourceLoader.load_threaded_get_status(String(path))
		if status == ResourceLoader.THREAD_LOAD_IN_PROGRESS:
			still.append(path)
			continue
		if status == ResourceLoader.THREAD_LOAD_LOADED:
			if finalised >= 1 or _over_budget(t0):
				still.append(path)
				continue
			finalised += 1
			var res = ResourceLoader.load_threaded_get(String(path))
			if res != null:
				_preloaded_vfx.append(res)   # holds the ResourceCache entry
				_vfx_done += 1
			else:
				_vfx_failed += 1
		else:
			_vfx_failed += 1
	_vfx_inflight = still

	# use_sub_threads stays false: Spine's GDExtension loaders are not documented
	# as re-entrant, and 4-deep pipelining already saturates the loader.
	while _vfx_inflight.size() < VFX_IN_FLIGHT and _vfx_queue.size() > 0:
		var path := String(_vfx_queue.pop_front())
		var err := ResourceLoader.load_threaded_request(path, "", false,
				ResourceLoader.CACHE_MODE_REUSE)
		if err == OK:
			_vfx_inflight.append(path)
		else:
			_vfx_failed += 1

	if _vfx_inflight.size() == 0 and _vfx_queue.size() == 0:
		_vfx_finished()


func _vfx_finished() -> void:
	var elapsed := Time.get_ticks_msec() - _vfx_started_ms
	var mem := OS.get_static_memory_usage()
	print("[HslWarmup] vfx preload complete: %d/%d scenes cached in %d ms, failed=%d, static_mem=%d MB" % [
		_vfx_done, _vfx_total, elapsed, _vfx_failed, mem / (1024 * 1024)])
	_vfx_queue.clear()
	_vfx_inflight.clear()
	_start_texture_poke()


# --------------------------------------------------------------- B2: texture poke

func _start_texture_poke() -> void:
	for t in _plan.get("vfx_textures", []):
		_poke_queue.append(String(t))
	_poke_total = _poke_queue.size()
	_poke_started_ms = Time.get_ticks_msec()
	_poke_layer = CanvasLayer.new()
	_poke_layer.name = "HslWarmupPoke"
	_poke_layer.layer = WARMUP_LAYER
	add_child(_poke_layer)
	_stage = 2
	print("[HslWarmup] vfx texture poke start: %d textures" % _poke_total)
	if _poke_total == 0:
		_poke_finished()


func _pump_poke(t0: int) -> void:
	# Free the previous batch after its TTL, but keep the texture references:
	# _preloaded_vfx pins them so ResourceCache cannot evict mid-warmup.
	if _poke_ttl > 0:
		_poke_ttl -= 1
		if _poke_ttl == 0:
			for n in _poke_live:
				if is_instance_valid(n):
					n.queue_free()
			_poke_live.clear()

	if _poke_queue.is_empty():
		if _poke_live.is_empty():
			_poke_drain += 1
			if _poke_drain >= POKE_DRAIN_FRAMES:
				_poke_finished()
		return

	if _poke_ttl > 0:
		return

	var built := 0
	while built < POKE_PER_FRAME and _poke_queue.size() > 0:
		if _over_budget(t0):
			break
		var path := String(_poke_queue.pop_front())
		if not ResourceLoader.exists(path):
			continue
		var res = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REUSE)
		if res == null or not (res is Texture2D):
			continue
		_preloaded_vfx.append(res)
		var sp := Sprite2D.new()
		sp.texture = res
		sp.centered = false
		_park(sp)
		_poke_layer.add_child(sp)
		_poke_live.append(sp)
		_poke_done += 1
		built += 1
	if _poke_live.size() > 0:
		_poke_ttl = POKE_TTL_FRAMES


func _poke_finished() -> void:
	var elapsed := Time.get_ticks_msec() - _poke_started_ms
	print("[HslWarmup] vfx texture poke complete: %d/%d bound in %d ms" % [
		_poke_done, _poke_total, elapsed])
	_poke_queue.clear()
	if _poke_layer != null and is_instance_valid(_poke_layer):
		_poke_layer.queue_free()
	_poke_layer = null
	_poke_live.clear()
	_start_mod_preload()


# ------------------------------------------------------- B3: experimental mods

func _start_mod_preload() -> void:
	if not _mod_warmup:
		_finish_b()
		return

	# The GDPC scan is authoritative: it sees Mod files even when they mount under
	# vanilla top-level dirs (LexNinja2 ships res://images/... and res://scenes/...).
	if _mod_pck.get("scenes", []).is_empty() and _mod_pck.get("textures", []).is_empty():
		_mod_pck = _scan_mod_pcks()

	for s in _mod_pck.get("scenes", []):
		_mod_queue.append(String(s))
		if _mod_queue.size() >= MOD_PRELOAD_CAP:
			break
	var tex_left := MOD_TEXTURE_CAP
	for t in _mod_pck.get("textures", []):
		if tex_left <= 0:
			break
		_mod_textures.append(String(t))
		tex_left -= 1
	# Unpacked-Mod fallback (files mounted without a .pck).
	if _mod_roots.is_empty():
		_mod_roots = _detect_mod_roots()
	for root in _mod_roots:
		for p in _scan_tree(String(root), [".tscn", ".scn"], MAX_SCAN_DIRS):
			_mod_queue.append(String(p))
			if _mod_queue.size() >= MOD_PRELOAD_CAP:
				break

	_mod_total = _mod_queue.size() + _mod_textures.size()
	_mod_mem0 = OS.get_static_memory_usage()
	_mod_started_ms = Time.get_ticks_msec()
	print("[HslWarmup] mod preload start: %d scenes + %d textures (%d roots)" % [
		_mod_queue.size(), _mod_textures.size(), _mod_roots.size()])
	_stage = 3
	if _mod_total == 0:
		_mod_finished()


func _pump_mod(t0: int) -> void:
	# Textures first: they come straight from the ResourceCache-free path but are
	# cheap, and poking them warms the Mod's first-draw uploads.
	if _mod_queue.size() > 0:
		var still: Array = []
		var finalised := 0
		for path in _mod_inflight:
			var status := ResourceLoader.load_threaded_get_status(String(path))
			if status == ResourceLoader.THREAD_LOAD_IN_PROGRESS:
				still.append(path)
				continue
			if status == ResourceLoader.THREAD_LOAD_LOADED:
				if finalised >= 1 or _over_budget(t0):
					still.append(path)
					continue
				finalised += 1
				var res = ResourceLoader.load_threaded_get(String(path))
				if res != null:
					_preloaded_vfx.append(res)
					_mod_done += 1
				else:
					_mod_skipped += 1
			else:
				_mod_skipped += 1
		_mod_inflight = still

		while _mod_inflight.size() < VFX_IN_FLIGHT and _mod_queue.size() > 0:
			var path := String(_mod_queue.pop_front())
			var err := ResourceLoader.load_threaded_request(path, "", false,
					ResourceLoader.CACHE_MODE_REUSE)
			if err == OK:
				_mod_inflight.append(path)
			else:
				_mod_skipped += 1

		# Hard circuit breaker: static memory delta, and total ceiling. On release
		# builds get_static_memory_usage() can return 0; the MOD_PRELOAD_CAP of 200
		# resources and the 256 KB scene cap still bound memory strictly.
		var mem := OS.get_static_memory_usage()
		if mem > 0:
			if mem - _mod_mem0 > MOD_MEM_DELTA_MB * 1024 * 1024 or mem > VFX_MEM_BUDGET_MB * 1024 * 1024:
				print("[HslWarmup] mod preload stopped at memory budget (%d MB)" % (mem / (1024 * 1024)))
				_mod_queue.clear()
				_mod_inflight.clear()
		return

	# Then textures: bind-poke them offscreen, 12/frame.
	if _mod_textures.size() > 0:
		var built := 0
		while built < POKE_PER_FRAME and _mod_textures.size() > 0:
			var path := String(_mod_textures.pop_front())
			var res = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REUSE)
			if res == null or not (res is Texture2D):
				_mod_skipped += 1
				continue
			_preloaded_vfx.append(res)
			_mod_done += 1
			built += 1
		return

	_mod_finished()


func _mod_finished() -> void:
	var elapsed := Time.get_ticks_msec() - _mod_started_ms
	print("[HslWarmup] mod preload complete: %d/%d cached in %d ms, skipped=%d" % [
		_mod_done, _mod_total, elapsed, _mod_skipped])
	_mod_queue.clear()
	_mod_inflight.clear()
	_mod_textures.clear()
	_finish_b()


func _finish_b() -> void:
	_stage = 0
	set_process(false)
	print("[HslWarmup] part B done; node idle (holds %d resource refs)" % _preloaded_vfx.size())


func _process(_delta: float) -> void:
	if _stage == 0:
		return
	if _partb_started_ms == 0:
		_partb_started_ms = Time.get_ticks_msec()
	if Time.get_ticks_msec() - _partb_started_ms > PARTB_DEADLINE_MS:
		print("[HslWarmup] background warm-up deadline (%d ms) hit at stage %d; dropping the rest " % [PARTB_DEADLINE_MS, _stage])
		_abandon_part_b()
		return
	var t0 := Time.get_ticks_usec()
	match _stage:
		1:
			var mem := OS.get_static_memory_usage()
			if mem > 0 and mem - _vfx_mem0 > VFX_MEM_BUDGET_MB * 1024 * 1024:
				print("[HslWarmup] vfx preload stopped at memory budget (%d MB)" % (mem / (1024 * 1024)))
				_vfx_queue.clear()
				_vfx_inflight.clear()
				_vfx_finished()
				return
			_pump_vfx(t0)
		2:
			_pump_poke(t0)
		3:
			_pump_mod(t0)


func _over_budget(t0: int) -> bool:
	return float(Time.get_ticks_usec() - t0) / 1000.0 >= STEP_BUDGET_MS


func _abandon_part_b() -> void:
	_vfx_queue.clear()
	_vfx_inflight.clear()
	_poke_queue.clear()
	for n in _poke_live:
		if is_instance_valid(n):
			n.queue_free()
	_poke_live.clear()
	_mod_queue.clear()
	_mod_inflight.clear()
	_stage = 0
