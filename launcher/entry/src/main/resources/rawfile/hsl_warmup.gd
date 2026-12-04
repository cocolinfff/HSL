# hsl_warmup.gd -- first-launch "Compiling Shaders" pass for HSL (AOT + CoreCLR).
#
# WHY
# ---
# Godot 4.5.1 has no ubershader for the 2D canvas renderer: the first draw of any
# new canvas PipelineKey blocks the render thread inside vkCreateGraphicsPipelines
#   (renderer_canvas_render_rd.cpp:474  ubershader_iterations = 1
#    renderer_canvas_render_rd.cpp:493  wait_for_compilation = ... || ubershader_iterations == 1)
# so every material the game uses for the first time costs a frame. The only
# supported way to pay that early is to DRAW each material once.
#
# HOW IT IS INSTALLED (no engine change, works on both runtime channels)
# ---------------------------------------------------------------------
#   <pck_dir>/override.cfg    -> [autoload] HslWarmup="*user://hsl_warmup.gd"
#   <user://>/hsl_warmup.gd   -> this file
# Godot loads <pck_dir>/override.cfg at project_settings.cpp:641-651 and the
# [autoload] section is instantiated at main.cpp:4396-4423; GDScript::load_source_code
# reads plain .gd straight off disk (gdscript.cpp:1105-1112), so no PCK change is
# needed. This script is prepacked in the launcher's rawfile dir and copied out.
#
# KEY DESIGN POINTS
# -----------------
# * Warm-up is drawn INSIDE the real main viewport (negative CanvasLayer, nodes
#   parked at (-8192,-8192)). A SubViewport would allocate a different attachment
#   format, so PipelineKey.framebuffer_format_id (renderer_canvas_render_rd.cpp:3033)
#   would differ and every warmed PSO would be one the game never selects.
# * Warm launches cost one FileAccess + one JSON parse + one directory scan and then
#   free themselves -- no overlay, no drawing.
# * Any third-party Mod *.pck (BaseLib, RitsuLib, mod shaders) is mounted later by
#   the game on CoreCLR, so the res:// scan is deferred by DEFER_FRAMES frames.

extends Node

const STAMP_PATH := "user://vulkan/hsl_warmup.stamp"
const CACHE_DIR := "user://vulkan"
const STAMP_VERSION := 1

const OFFSCREEN := Vector2(-8192, -8192)
const ITEMS_PER_FRAME := 3
const SHADER_LOADS_PER_FRAME := 2
const BATCH_FRAMES := 2
const DEFER_FRAMES := 12
const MAX_SHADERS := 4096
const MAX_SCAN_DIRS := 4096

# The PSO cache is only written on a clean exit or after ~3 MB of growth
# (rendering_device.cpp:6938/7242), so "file exists" is a hint, not proof. The
# stamp is our authoritative flag -- but a Settings "clear cache" wipes
# save/vulkan/ and must force a recompile, so the cache file is checked too.
const MIN_CACHE_BYTES := 200000

const OVERLAY_LAYER := 128
const WARMUP_LAYER := -128

var _overlay_layer: CanvasLayer = null
var _overlay_root: Control = null
var _warmup_layer: CanvasLayer = null
var _progress: ProgressBar = null
var _count_label: Label = null
var _name_label: Label = null

var _white: Texture2D = null
var _shaders: PackedStringArray = PackedStringArray()
var _work: Array = []
var _next := 0
var _total := 0
var _drawn := 0
var _skipped := 0
var _started_ms := 0
var _finished := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	if _is_disabled():
		print("[HslWarmup] disabled by HSL_VULKAN_WARMUP")
		queue_free()
		return

	_started_ms = Time.get_ticks_msec()
	_white = _make_white_texture()

	# Defer the res:// scan: on CoreCLR the game mounts third-party Mod .pck files
	# during NGame.GameStartup() -> ModManager.Initialize(), which runs after the
	# autoload phase. 12 frames is enough for that while staying under ~0.25 s.
	for i in DEFER_FRAMES:
		if not is_inside_tree():
			return
		await get_tree().process_frame

	_shaders = _scan_shaders()
	var signature := _shader_signature(_shaders)

	if _is_warm(signature):
		print("[HslWarmup] cache warm, skipping (%d shaders, stamp ok)" % _shaders.size())
		queue_free()
		return

	print("[HslWarmup] cold start: %d shaders, compiling canvas pipelines..." % _shaders.size())
	_build_work()
	if _work.is_empty():
		print("[HslWarmup] nothing to warm up")
		queue_free()
		return

	_build_overlay()
	await _run_warmup()
	_finish(signature)


func _is_disabled() -> bool:
	var v := OS.get_environment("HSL_VULKAN_WARMUP").strip_edges().to_lower()
	return v == "0" or v == "off" or v == "false"


# ------------------------------------------------------------------ warm check

func _stamp_dict(shader_sig: String) -> Dictionary:
	# Everything is stored as a string: JSON round-trips integers as floats
	# (JSON.parse_string gives 1.0 for 1), which would make a naive == fail.
	return {
		"v": str(STAMP_VERSION),
		"engine": String(Engine.get_version_info().get("string", "")),
		"method": RenderingServer.get_current_rendering_method(),
		"adapter": RenderingServer.get_video_adapter_name(),
		"driver": "|".join(OS.get_video_adapter_driver_info()),
		"shaders": shader_sig,
	}


func _expected_cache_path() -> String:
	# Mirrors rendering_device.cpp:6878-6884:
	#   user://vulkan/pipelines.<rendering_method>.<device.name validated, spaces->_ ,lower>.cache
	var method := RenderingServer.get_current_rendering_method()
	var adapter := RenderingServer.get_video_adapter_name().replace(" ", "_").to_lower()
	adapter = adapter.validate_filename()
	return CACHE_DIR.path_join("pipelines.%s.%s.cache" % [method, adapter])


func _is_warm(shader_sig: String) -> bool:
	if not FileAccess.file_exists(STAMP_PATH):
		return false

	# A Settings "clear cache" removes save/vulkan/* including the cache file but
	# may leave the stamp; require the actual PSO cache too.
	var cache_path := _expected_cache_path()
	if not FileAccess.file_exists(cache_path):
		print("[HslWarmup] stamp present but %s missing -> recompiling" % cache_path)
		return false
	var cache_size := 0
	var cf := FileAccess.open(cache_path, FileAccess.READ)
	if cf == null:
		return false
	cache_size = cf.get_length()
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
	for key in want.keys():
		if not parsed.has(key):
			return false
		if not _same_value(parsed[key], want[key]):
			return false
	return true


func _same_value(a, b) -> bool:
	var a_num := typeof(a) == TYPE_INT or typeof(a) == TYPE_FLOAT
	var b_num := typeof(b) == TYPE_INT or typeof(b) == TYPE_FLOAT
	if a_num and b_num:
		return float(a) == float(b)
	return str(a) == str(b)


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
	# Path + size list, so adding/removing/updating a mod shader invalidates it.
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
	# Blend modes are a per-ShaderData property (renderer_canvas_render_rd.cpp:1493),
	# so each one is a distinct pipeline set for the built-in canvas shader.
	_work.append({"kind": "blend", "mode": CanvasItemMaterial.BLEND_MODE_MIX})
	_work.append({"kind": "blend", "mode": CanvasItemMaterial.BLEND_MODE_ADD})
	_work.append({"kind": "blend", "mode": CanvasItemMaterial.BLEND_MODE_SUB})
	_work.append({"kind": "blend", "mode": CanvasItemMaterial.BLEND_MODE_MUL})
	_work.append({"kind": "blend", "mode": CanvasItemMaterial.BLEND_MODE_PREMULT_ALPHA})
	# Other canvas shader variants (renderer_canvas_render_rd.h:54-62).
	_work.append({"kind": "ninepatch"})
	_work.append({"kind": "line"})
	# Text + particles pipelines.
	_work.append({"kind": "label"})
	_work.append({"kind": "particles"})
	for p in _shaders:
		_work.append({"kind": "shader", "path": p})
	_total = _work.size()


func _make_white_texture() -> Texture2D:
	var img := Image.create_empty(4, 4, false, Image.FORMAT_RGBA8)
	img.fill(Color.WHITE)
	return ImageTexture.create_from_image(img)


# Control (NinePatchRect/Label) and Node2D (Sprite2D/Line2D/particles) both expose
# position/scale, but they share no typed base -- drive them dynamically.
func _park(node: Node) -> void:
	node.set("position", OFFSCREEN)
	node.set("scale", Vector2(0.01, 0.01))


func _make_item(item: Dictionary) -> Node:
	match String(item.get("kind", "")):
		"blend":
			var s := Sprite2D.new()
			s.texture = _white
			var mat := CanvasItemMaterial.new()
			mat.blend_mode = int(item.get("mode", 0))
			s.material = mat
			_park(s)
			return s
		"ninepatch":
			var n := NinePatchRect.new()
			n.texture = _white
			n.size = Vector2(4, 4)
			n.patch_margin_left = 1
			n.patch_margin_top = 1
			n.patch_margin_right = 1
			n.patch_margin_bottom = 1
			_park(n)
			return n
		"line":
			var l := Line2D.new()
			l.width = 2.0
			l.default_color = Color.WHITE
			l.points = PackedVector2Array([Vector2.ZERO, Vector2(2, 0)])
			_park(l)
			return l
		"label":
			var lbl := Label.new()
			lbl.text = "warm"
			if ThemeDB.fallback_font != null:
				lbl.add_theme_font_override("font", ThemeDB.fallback_font)
			_park(lbl)
			return lbl
		"particles":
			var p := GPUParticles2D.new()
			p.amount = 1
			p.lifetime = 0.2
			p.one_shot = false
			p.emitting = true
			p.process_material = ParticleProcessMaterial.new()
			_park(p)
			return p
		"shader":
			var path := String(item.get("path", ""))
			if path.is_empty() or not ResourceLoader.exists(path):
				return null
			var res = ResourceLoader.load(path)
			if res == null or not (res is Shader):
				return null
			var sm := ShaderMaterial.new()
			sm.shader = res
			var sp := Sprite2D.new()
			sp.texture = _white
			sp.material = sm
			_park(sp)
			return sp
	return null


# --------------------------------------------------------------------- overlay

func _build_overlay() -> void:
	_overlay_layer = CanvasLayer.new()
	_overlay_layer.name = "HslWarmupOverlay"
	_overlay_layer.layer = OVERLAY_LAYER
	add_child(_overlay_layer)

	_overlay_root = Control.new()
	_overlay_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	_overlay_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_overlay_layer.add_child(_overlay_root)

	var panel := PanelContainer.new()
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.anchor_left = 0.5
	panel.anchor_right = 0.5
	panel.anchor_top = 1.0
	panel.anchor_bottom = 1.0
	panel.offset_left = -360.0
	panel.offset_right = 360.0
	panel.offset_top = -168.0
	panel.offset_bottom = -40.0
	panel.grow_horizontal = Control.GROW_DIRECTION_BOTH
	panel.grow_vertical = Control.GROW_DIRECTION_BEGIN
	panel.add_theme_stylebox_override("panel", _card_style())
	_overlay_root.add_child(panel)

	var box := VBoxContainer.new()
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_theme_constant_override("separation", 6)
	panel.add_child(box)

	var title := Label.new()
	title.text = "正在编译着色器"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 22)
	title.add_theme_color_override("font_color", Color(1, 1, 1, 0.96))
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(title)

	var subtitle := Label.new()
	subtitle.text = "首次启动或驱动 / Mod 变更后自动运行，后续启动将跳过"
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
	_count_label.text = "0 / %d" % _total
	_count_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_count_label.add_theme_font_size_override("font_size", 14)
	_count_label.add_theme_color_override("font_color", Color(0.92, 0.95, 1.0, 0.95))
	_count_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(_count_label)

	_name_label = Label.new()
	_name_label.text = ""
	_name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_name_label.add_theme_font_size_override("font_size", 11)
	_name_label.add_theme_color_override("font_color", Color(0.70, 0.75, 0.82, 0.75))
	_name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(_name_label)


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


func _update_progress(name_hint: String) -> void:
	_progress.max_value = max(1, _total)
	_progress.value = _drawn + _skipped
	_count_label.text = "%d / %d" % [_drawn + _skipped, _total]
	if not name_hint.is_empty():
		_name_label.text = name_hint


# --------------------------------------------------------------------- warmup

func _run_warmup() -> void:
	_warmup_layer = CanvasLayer.new()
	_warmup_layer.name = "HslWarmupLayer"
	_warmup_layer.layer = WARMUP_LAYER
	add_child(_warmup_layer)

	while _next < _work.size() and is_inside_tree():
		var live: Array = []
		var built := 0
		var shader_loads := 0

		while built < ITEMS_PER_FRAME and _next < _work.size():
			var item: Dictionary = _work[_next]
			var is_shader := String(item.get("kind", "")) == "shader"
			if is_shader and shader_loads >= SHADER_LOADS_PER_FRAME and built > 0:
				break
			_next += 1
			var node: Node = null
			if is_shader:
				shader_loads += 1
			# A broken mod shader must never take the game down.
			node = _make_item(item)
			if node != null and is_instance_valid(node):
				_warmup_layer.add_child(node)
				live.append(node)
				_drawn += 1
				built += 1
				if is_shader and _name_label != null:
					_name_label.text = String(item.get("path", "")).get_file()
			elif is_shader:
				_skipped += 1
		_update_progress("")

		if live.is_empty() and _next >= _work.size():
			break

		# Keep the batch in the tree for a couple of frames so the renderer
		# definitely submits it (and therefore builds the PSO), then free it.
		for i in BATCH_FRAMES:
			if not is_inside_tree():
				return
			await get_tree().process_frame

		for n in live:
			if is_instance_valid(n):
				n.queue_free()


# --------------------------------------------------------------------- finish

func _write_stamp(shader_sig: String) -> void:
	DirAccess.make_dir_recursive_absolute(CACHE_DIR)
	var f := FileAccess.open(STAMP_PATH, FileAccess.WRITE)
	if f == null:
		print("[HslWarmup] WARN: cannot write %s" % STAMP_PATH)
		return
	f.store_string(JSON.stringify(_stamp_dict(shader_sig), "  "))
	f.close()


func _finish(shader_sig: String) -> void:
	if _finished:
		return
	_finished = true

	_write_stamp(shader_sig)
	var elapsed := Time.get_ticks_msec() - _started_ms
	print("[HslWarmup] complete: %d/%d drawn, %d skipped (%d ms)" % [_drawn, _total, _skipped, elapsed])

	# Fade the card out, then tear everything down. A Tween needs a live node, so
	# fall back to an immediate free if anything about it fails.
	if _overlay_root != null and is_instance_valid(_overlay_root):
		_update_progress("")
		var tw := create_tween()
		if tw != null:
			tw.tween_property(_overlay_root, "modulate:a", 0.0, 0.25)
			await tw.finished

	if _warmup_layer != null and is_instance_valid(_warmup_layer):
		_warmup_layer.queue_free()
	if _overlay_layer != null and is_instance_valid(_overlay_layer):
		_overlay_layer.queue_free()
	queue_free()
