# hsl_particles.gd -- the launcher's "粒子效果" switch.
#
# Reads user://hsl_particles.cfg ("full" | "light" | "off", default "light") and
# applies it to every GPUParticles2D in the tree:
#
#   full  : amount_ratio = 1.0,  fixed_fps = 0 (simulate every frame), visible
#   light : amount_ratio = 0.35, fixed_fps = 30, decorative emitters hidden
#   off   : amount_ratio = 0.0,  emitting = false, visible = false
#
# Node type is never changed, so game/mod code that does
# GetNode<GpuParticles2D>() keeps working (replacing the node with a plain
# Node2D would throw there). The setting is cosmetic only: it changes how many
# particles are simulated/drawn, never gameplay state.
#
# Re-applied on node_added plus a slow sweep, because the game re-enables
# emitting/visible on its own when a VFX is (re)spawned.

extends Node

const CFG := "user://hsl_particles.cfg"
const SWEEP_FRAMES := 120
const LIGHT_RATIO := 0.35
# Particle simulation is fixed-step; 30 Hz halves the per-frame compute while the
# rendered result stays visually identical at 60 fps (interpolation is on).
const LIGHT_FIXED_FPS := 30
const MINIMAL_RATIO := 0.15
const MINIMAL_FIXED_FPS := 20
# Scenes that exist to decorate (menus, backgrounds, ambient event loops). Their
# emitters are hidden in "light": they never carry gameplay information, and a
# hidden emitter never triggers its own vkCreateComputePipelines (~0.5-1.1 s on
# Maleoon 935, measured). Combat feedback (impact, damage, status, orbs, cards)
# is never matched here.
const DECOR_SCENE_PARTS := [
	"/vfx/backgrounds/",
	"/vfx/events/",
	"main_menu",
	"menu_background",
	"title_screen",
]
const DECOR_NAME_PARTS := [
	"ambient", "rain", "snow", "fog", "nebula", "dust", "embers",
	"waterfall", "starry", "vignette", "logos", "glow_big", "bgeffect",
]

var _mode := "light"
var _frames := 0

func _ready() -> void:
	_mode = _read_mode()
	get_tree().node_added.connect(_on_node_added)
	_apply_tree(get_tree().root)
	print("[HslParticles] mode=%s" % _mode)

func _read_mode() -> String:
	if not FileAccess.file_exists(CFG):
		return "light"
	var f := FileAccess.open(CFG, FileAccess.READ)
	if f == null:
		return "light"
	var v := f.get_as_text().strip_edges().to_lower()
	f.close()
	if v == "full" or v == "light" or v == "minimal" or v == "off":
		return v
	return "light"

func _on_node_added(node: Node) -> void:
	if node is GPUParticles2D:
		_apply(node)

func _process(_delta: float) -> void:
	_frames += 1
	if _frames % SWEEP_FRAMES == 0:
		_apply_tree(get_tree().root)

func _apply_tree(node: Node) -> void:
	if node is GPUParticles2D:
		_apply(node)
	var children := node.get_children()
	for c in children:
		_apply_tree(c)

func _apply(p: GPUParticles2D) -> void:
	# Assign only when the value actually changes: the fixed_fps and amount_ratio
	# setters free and rebuild the particle buffers (ParticlesStorage::
	# particles_set_fixed_fps -> _particles_free_data), so re-applying them on
	# every sweep cost ~1.3 s every 120 frames with a few dozen emitters alive.
	match _mode:
		"full":
			_apply_state(p, 1.0, 0, true, true)
		"light":
			if _is_decorative(p):
				_apply_state(p, 0.0, LIGHT_FIXED_FPS, false, false)
			else:
				_apply_state(p, LIGHT_RATIO, LIGHT_FIXED_FPS, true, true)
		"minimal":
			# "极简" also switches rendering/particles/disable_turbulence, which is
			# what actually removes the 0.5-1.1 s compiles; here we only thin out
			# what is still drawn.
			if _is_decorative(p):
				_apply_state(p, 0.0, MINIMAL_FIXED_FPS, false, false)
			else:
				_apply_state(p, MINIMAL_RATIO, MINIMAL_FIXED_FPS, true, true)
		_:
			_apply_state(p, 0.0, LIGHT_FIXED_FPS, false, false)

func _apply_state(p: GPUParticles2D, ratio: float, fps: int, visible_want: bool, emitting_want: bool) -> void:
	if not is_equal_approx(p.amount_ratio, ratio):
		p.amount_ratio = ratio
	if p.fixed_fps != fps:
		p.fixed_fps = fps
	if p.visible != visible_want:
		p.visible = visible_want
	if p.emitting != emitting_want:
		p.emitting = emitting_want

## True for emitters that belong to a decorative scene (see DECOR_SCENE_PARTS).
## The scene path comes from the instantiated scene root; the name heuristic is
## the fallback for nodes that are not owned by a file scene (procedural VFX).
func _is_decorative(p: GPUParticles2D) -> bool:
	var root: Node = p.owner if p.owner != null else p
	var scene_path := ""
	if root != null:
		scene_path = root.scene_file_path
	if scene_path.length() > 0:
		var low := scene_path.to_lower()
		for part in DECOR_SCENE_PARTS:
			if low.contains(part):
				return true
		return false
	var name_low := p.name.to_lower()
	if root != p and root != null:
		name_low += " " + root.name.to_lower()
	for part in DECOR_NAME_PARTS:
		if name_low.contains(part):
			return true
	return false
