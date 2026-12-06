extends Node
## HSL tuning mod (render scale + VFX density), loaded from a mounted mod pack.
##
## Originally the HSL autoload injected into the game PCK; now it is a mod so
## the original Steam PCK stays byte-identical. Requires the engine mod loader
## (`HSL_MODS_DIR` mounting in `engine/godot`'s `main/main.cpp`) and
## `Window.render_scale`.
##
## The engine fork (`cocolinfff/godot-hsl-ohos`) adds `Window.render_scale`: the
## root viewport is allocated at
## screen_size * render_scale and upscaled by the compositor, while the
## 1920x1280 UI layout and mouse mapping stay unchanged.
##
## This autoload
##   1. restores the saved render scale / VFX density at boot,
##   2. injects game-styled rows into Settings > Graphics, and
##   3. renders the common combat VFX once offscreen so the first Bash/attack
##      does not pay the shader/pipeline compilation hitch.

const CONFIG_PATH := "user://hsts_tuning.cfg"
const CONFIG_SECTION := "hsts"
const CONFIG_SCALE := "render_scale"
const CONFIG_VFX := "vfx_density"
const CONFIG_CONSOLE := "full_console"
const CHOICES := [0.25, 0.5, 0.75, 1.0]
const DEFAULT_SCALE := 0.5
const DEFAULT_VFX := 1.0

# VfxCmd.AssetPaths (vfx/<name> -> res://scenes/vfx/<name>.tscn). First-use
# shader/pipeline compilation is a 50-100 ms hitch on the Maleoon GPU.
const WARMUP_VFX := [
	"res://scenes/vfx/vfx_attack_blunt.tscn",
	"res://scenes/vfx/vfx_heavy_blunt.tscn",
	"res://scenes/vfx/vfx_attack_slash.tscn",
	"res://scenes/vfx/vfx_block.tscn",
	"res://scenes/vfx/vfx_bloody_impact.tscn",
	"res://scenes/vfx/vfx_bite.tscn",
	"res://scenes/vfx/common/vfx_common_hit_flare.tscn",
	"res://scenes/vfx/hit_spark_vfx.tscn",
]

var _scale := DEFAULT_SCALE
var _vfx_density := DEFAULT_VFX
var _rows_added := false

func _ready() -> void:
	_load_config()
	_enable_dev_console()
	write_mp_host()
	_apply_scale(_scale)
	_apply_density()
	get_tree().node_added.connect(_on_node_added)
	_hook_tree(get_tree().root)
	print("[hsts] render scale %.2f, vfx density %.2f" % [_scale, _vfx_density])
	_warmup_deferred()

# ---------------------------------------------------------------- perf probe
#
# Objective frame accounting so a slow fight can be attributed instead of
# guessed at. Every PERF_INTERVAL seconds we log fps + median/p95 frame time +
# CPU-side process time + draw calls / objects / video memory. When fps is low
# but TIME_PROCESS is small the frame is GPU/bandwidth bound; when process time
# approaches the frame time the managed/simulation side is the problem.
const PERF_INTERVAL := 2.0
const PERF_WINDOW := 120
const PERF_SPIKE_MS := 45.0
const PERF_SPIKE_COOLDOWN := 0.5

var _perf_on := true
var _perf_t := 0.0
var _frames := PackedFloat32Array()
var _worst_ms := 0.0
var _worst_at := ""
var _last_spike_log := 0.0

func _process(delta: float) -> void:
	if not _perf_on:
		return
	var ms := delta * 1000.0
	_frames.append(ms)
	if _frames.size() > PERF_WINDOW:
		_frames.remove_at(0)
	if ms > _worst_ms:
		_worst_ms = ms
		_worst_at = _scene_tag()
	if ms >= PERF_SPIKE_MS:
		var now := Time.get_ticks_msec() / 1000.0
		if now - _last_spike_log >= PERF_SPIKE_COOLDOWN:
			_last_spike_log = now
			print("[hsts] spike %.1fms cpu=%.1fms draw=%d obj=%d %s" % [
				ms,
				Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0,
				int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
				int(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME)),
				_worst_at])
	if not _console_done:
		_console_timer += delta
		if _console_timer >= CONSOLE_RETRY_S and _console_retries < CONSOLE_RETRY_MAX:
			_console_retries += 1
			_console_timer = 0.0
			_enable_dev_console()

	_perf_t += delta
	if _perf_t < PERF_INTERVAL:
		return
	_perf_t = 0.0
	var sorted := _frames.duplicate()
	sorted.sort()
	var median := sorted[int(float(sorted.size() - 1) * 0.5)] if sorted.size() > 0 else 0.0
	var p95 := sorted[int(float(sorted.size() - 1) * 0.95)] if sorted.size() > 0 else 0.0
	print("[hsts] perf fps=%.1f frame=%.1fms p95=%.1fms worst=%.1fms cpu=%.1fms draw=%d obj=%d prim=%d vmem=%dMB %s" % [
		Performance.get_monitor(Performance.TIME_FPS),
		median,
		p95,
		_worst_ms,
		Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0,
		int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
		int(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME)),
		int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)),
		int(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / (1024 * 1024)),
		_scene_tag()])
	_worst_ms = 0.0
	_worst_at = ""

## Short description of where we are: run scene plus the visible overlay screen.
func _scene_tag() -> String:
	var tree := get_tree()
	if tree == null:
		return "?"
	var parts: Array[String] = []
	if tree.current_scene != null:
		parts.append(str(tree.current_scene.name))
	var game := tree.root.get_node_or_null("Game/RootSceneContainer")
	if game == null:
		return "/".join(parts)
	for cname in ["OverlayScreensContainer", "TopBar"]:
		var found := game.find_child(cname, true, false)
		if found == null:
			continue
		for i in range(found.get_child_count() - 1, -1, -1):
			var c := found.get_child(i)
			# Skip full-screen backstops/backgrounds; they are always first and
			# would hide the screen that actually owns the frame.
			if str(c.name).begins_with("OverlayBackstop") or str(c.name).begins_with("Bg"):
				continue
			if c is CanvasItem and (c as CanvasItem).visible:
				parts.append(str(c.name))
				break
	return "/".join(parts)

# ------------------------------------------------------- potion diagnostics
#
# The first potion slot reports as a `PotionHolder` node while the other slots
# come back as `@Control@NNN` instances. Hover lands on the holder itself, yet
# NPotionHolder.OnRelease does not open the popup there. Dump the subtree and
# the popup state around a press so the difference is visible in the log.
var _potion_probe: Node = null

func _input(event: InputEvent) -> void:
	if event is not InputEventMouseButton or event.button_index != MOUSE_BUTTON_LEFT:
		return
	var vp := get_viewport()
	var hovered := vp.gui_get_hovered_control()
	if event.pressed:
		print("[hsts] click pos=%s hovered=%s" % [
			event.position, hovered.get_path() if hovered != null else "<null>"])
		var holder := _potion_holder_of(hovered)
		if holder != null:
			_potion_probe = holder
			print("[hsts] potion press hovered=%s holder=%s" % [
				hovered.get_path(), holder.get_path()])
			_dump_control(holder, "  ")
		return
	if _potion_probe != null and is_instance_valid(_potion_probe):
		var popup := _potion_probe.get_node_or_null("PotionPopup")
		print("[hsts] potion release popup=%s visible=%s" % [
			"yes" if popup != null else "none",
			str((popup as CanvasItem).visible) if popup is CanvasItem else "?"])
		_potion_probe = null

func _potion_holder_of(node: Control) -> Node:
	var n: Node = node
	while n != null:
		if String(n.name) == "PotionHolder" or (n.get_parent() != null and String(n.get_parent().name) == "PotionHolders"):
			return n
		n = n.get_parent()
	return null

func _dump_control(node: Node, indent: String) -> void:
	if not (node is Control):
		return
	var c := node as Control
	print("%s%s :%s filter=%d vis=%s rect=%s" % [
		indent, c.name, c.get_class(), c.mouse_filter, str(c.visible), str(c.get_global_rect())])
	if indent.length() > 6:
		return
	for child in c.get_children():
		_dump_control(child, indent + "  ")

# ------------------------------------------------------- LAN multiplayer
#
# The ENet join path needs a host address and the app sandbox cannot be written
# by hdc, so the address is baked into the pack's command line (`--mp-host=`)
# and mirrored here into the file the native host layer reads at boot
# (crash_guard.cpp: export_lan_host). One launch writes it, the next launch has
# HSTS_MP_HOST set; the C# patch picks it up when the join screen opens.
func write_mp_host() -> void:
	var value := _mp_host_value()
	if value.is_empty():
		return
	var f := FileAccess.open("user://mp_host.txt", FileAccess.WRITE)
	if f == null:
		return
	f.store_string(value)
	f.close()
	print("[hsts] mp host hint %s" % value)


## `--mp-host=<ip>[:port]` from the command line, else from the rawfile the
## engine consumed (`res://_cl_`), which is how the HAP bootstraps its argv.
func _mp_host_value() -> String:
	for arg in OS.get_cmdline_args():
		if arg.begins_with("--mp-host="):
			return arg.substr("--mp-host=".length()).strip_edges()
	# _cl_ is a HAP rawfile, not a PCK entry: the engine maps BUNDLE_RESOURCE_DIR
	# paths onto OH_ResourceManager rawfile reads (see docs/HOST.md).
	var cl := FileAccess.open("/data/storage/el1/bundle/resources/rawfile/_cl_",
		FileAccess.READ)
	if cl != null:
		while not cl.eof_reached():
			var line := cl.get_line().strip_edges()
			if line.begins_with("--mp-host="):
				cl.close()
				return line.substr("--mp-host=".length()).strip_edges()
		cl.close()
	return ""


# ------------------------------------------------------- developer console
# The game ships a dev console (res://scenes/debug/dev_console.tscn) gated by
# `full_console` in settings.save. On desktop the usual way to turn it on is to
# edit %APPDATA%/SlayTheSpire2/steam/settings.save by hand (see the community
# wiki); on OpenHarmony the file lives in the app sandbox, so this autoload
# flips the flag at boot -- before the game loads its settings.
#
# The console then toggles with the ` key: host/overrides ... Index.ets maps
# KEYCODE_GRAVE to Key::QUOTELEFT, which is what the game listens for.
const DEFAULT_CONSOLE := false

var _full_console := DEFAULT_CONSOLE
var _console_done := false
var _console_timer := 0.0
var _console_retries := 0
const CONSOLE_RETRY_S := 10.0
const CONSOLE_RETRY_MAX := 18

func _enable_dev_console() -> void:
	if not _full_console or _console_done:
		return
	var found := false
	for root in ["user://default", "user://modded"]:
		var profiles := DirAccess.open(root)
		if profiles == null:
			continue
		for profile in profiles.get_directories():
			found = _patch_settings(root.path_join(profile).path_join("settings.save")) or found
	if not found:
		# settings.save appears on the first quit/change; retry from _process.
		_console_timer = 0.0


## Returns true when a settings file existed (patched, or already carrying the key).
func _patch_settings(path: String) -> bool:
	if not FileAccess.file_exists(path):
		return false
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return true
	var text := f.get_as_text()
	f.close()
	if text.contains("\"full_console\""):
		_console_done = true
		return true
	var brace := text.find("{")
	if brace < 0:
		return true
	# Textual insert: the game rejects a re-serialised file and renames it to
	# *.UNR.corrupt, so never round-trip the JSON here.
	var patched := text.substr(0, brace + 1) + "\n  \"full_console\": true," + text.substr(brace + 1)
	var w := FileAccess.open(path, FileAccess.WRITE)
	if w == null:
		return true
	w.store_string(patched)
	w.close()
	_console_done = true
	print("[hsts] dev console enabled (%s)" % path)
	return true


# ---------------------------------------------------------------- config

func _load_config() -> void:
	var cfg := ConfigFile.new()
	if cfg.load(CONFIG_PATH) != OK:
		return
	_scale = clampf(float(cfg.get_value(CONFIG_SECTION, CONFIG_SCALE, DEFAULT_SCALE)), 0.1, 1.0)
	_vfx_density = clampf(float(cfg.get_value(CONFIG_SECTION, CONFIG_VFX, DEFAULT_VFX)), 0.1, 1.0)
	_full_console = bool(cfg.get_value(CONFIG_SECTION, CONFIG_CONSOLE, DEFAULT_CONSOLE))

func _save_config() -> void:
	var cfg := ConfigFile.new()
	cfg.load(CONFIG_PATH)
	cfg.set_value(CONFIG_SECTION, CONFIG_SCALE, _scale)
	cfg.set_value(CONFIG_SECTION, CONFIG_VFX, _vfx_density)
	cfg.set_value(CONFIG_SECTION, CONFIG_CONSOLE, _full_console)
	cfg.save(CONFIG_PATH)

# ---------------------------------------------------------------- apply

func _apply_scale(v: float) -> void:
	var root := get_tree().root
	if root != null and root.has_method("set_render_scale"):
		root.call("set_render_scale", v)

func _apply_density() -> void:
	_apply_density_tree(get_tree().root)

func _apply_density_tree(node: Node) -> void:
	if node is GPUParticles2D:
		(node as GPUParticles2D).amount_ratio = _vfx_density
	for child in node.get_children():
		_apply_density_tree(child)

func _on_node_added(node: Node) -> void:
	# NOTE: do not rewrite mouse_filter here. An earlier attempt forced every
	# visual descendant of PotionHolder/UseButton/DiscardButton to
	# MOUSE_FILTER_IGNORE to "unblock" the potion icon. That silenced the
	# potion scene's own clickable child, so the first potion slot stopped
	# opening its popup, while dynamically created slots (whose nodes are named
	# @Control@NNN and therefore never matched) kept working. The real cause of
	# the dead clicks was the duplicated touch+mouse event pair (see
	# host Index.ets: HSTS dedupe), so the filters must stay untouched.
	if node is GPUParticles2D:
		(node as GPUParticles2D).amount_ratio = _vfx_density
	_hook(node)

# ---------------------------------------------------------------- settings rows

func _hook_tree(node: Node) -> void:
	_hook(node)
	for child in node.get_children():
		_hook_tree(child)

func _hook(node: Node) -> void:
	if not (node is Control) or node.name != "GraphicsSettings":
		return
	var box := node.get_node_or_null("VBoxContainer") as VBoxContainer
	if box == null or box.has_node("HstsRenderScale"):
		return
	var template_label := box.get_node_or_null("Msaa/Label") as RichTextLabel
	if template_label == null:
		return
	_add_slider_row(box, template_label, "HstsRenderScale", "渲染倍率",
		25, 100, 25, int(round(_scale * 100.0)), _on_scale_slider)
	_add_slider_row(box, template_label, "HstsVfxDensity", "特效密度",
		25, 100, 25, int(round(_vfx_density * 100.0)), _on_vfx_slider)
	_rows_added = true

func _add_slider_row(box: VBoxContainer, template_label: RichTextLabel, name: String,
		title: String, min_value: int, max_value: int, step: int, value: int,
		handler: Callable) -> void:
	var row := HBoxContainer.new()
	row.name = name
	row.custom_minimum_size = Vector2(0, 64)

	var label := template_label.duplicate() as RichTextLabel
	label.text = title
	label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	row.add_child(label)

	var slider_scene := load("res://scenes/screens/settings_slider.tscn") as PackedScene
	var slider := slider_scene.instantiate()
	slider.name = "Slider"
	slider.custom_minimum_size = Vector2(324, 64)
	slider.size_flags_horizontal = Control.SIZE_SHRINK_END
	row.add_child(slider)

	var slider_range := slider.get_node("Slider") as Range
	slider_range.min_value = min_value
	slider_range.max_value = max_value
	slider_range.step = step
	slider_range.value = value
	_update_value_label(slider, value)
	slider_range.value_changed.connect(_on_slider_changed.bind(slider, handler))

	# Insert before the Reset button, with the same divider style as the
	# game's own rows.
	var reset := box.get_node_or_null("ResetGraphics") as Control
	var insert_at: int = reset.get_index() if reset != null else box.get_child_count()
	var line := ColorRect.new()
	line.custom_minimum_size = Vector2(0, 2)
	line.color = Color(0.909804, 0.862745, 0.745098, 0.25098)
	line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(line)
	box.move_child(line, insert_at)
	box.add_child(row)
	box.move_child(row, insert_at + 1)

func _update_value_label(slider: Node, value: int) -> void:
	var value_label := slider.get_node_or_null("SliderValue") as Label
	if value_label != null:
		value_label.text = "%d%%" % value

func _on_slider_changed(value: float, slider: Node, handler: Callable) -> void:
	_update_value_label(slider, int(value))
	handler.call(value)

func _on_scale_slider(value: float) -> void:
	_scale = clampf(value / 100.0, 0.1, 1.0)
	_apply_scale(_scale)
	_save_config()

func _on_vfx_slider(value: float) -> void:
	_vfx_density = clampf(value / 100.0, 0.1, 1.0)
	_apply_density()
	_save_config()

# ---------------------------------------------------------------- VFX warmup

func _warmup_deferred() -> void:
	# Let the main menu finish loading; this is a one-time startup cost.
	await get_tree().create_timer(3.0).timeout
	if not is_inside_tree():
		return
	var started := Time.get_ticks_msec()
	var vp := SubViewport.new()
	vp.size = Vector2i(512, 512)
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	vp.transparent_bg = true
	add_child(vp)
	var holder := Node2D.new()
	holder.position = Vector2(256, 256)
	vp.add_child(holder)

	var warmed := 0
	for path in WARMUP_VFX:
		if not ResourceLoader.exists(path):
			continue
		var packed := load(path) as PackedScene
		if packed == null:
			continue
		var inst := packed.instantiate()
		if inst == null:
			continue
		# Do not run the VFX's C# _Ready (it expects a live combat room);
		# the visual/material properties are baked into the scene.
		_strip_scripts(inst)
		holder.add_child(inst)
		_start_particles(inst)
		await RenderingServer.frame_post_draw
		await get_tree().process_frame
		inst.queue_free()
		warmed += 1

	vp.queue_free()
	print("[hsts] vfx warmup %d scenes in %d ms" % [warmed, Time.get_ticks_msec() - started])

func _strip_scripts(node: Node) -> void:
	if node.get_script() != null:
		node.set_script(null)
	for child in node.get_children():
		_strip_scripts(child)

func _start_particles(node: Node) -> void:
	if node is GPUParticles2D:
		node.emitting = true
		node.restart()
	elif node is CPUParticles2D:
		node.emitting = true
		node.restart()
	for child in node.get_children():
		_start_particles(child)
