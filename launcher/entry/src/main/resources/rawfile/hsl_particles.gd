# hsl_particles.gd -- the launcher's "粒子效果" switch.
#
# Reads user://hsl_particles.cfg ("full" | "light" | "off", default "light") and
# applies it to every GPUParticles2D in the tree:
#
#   full  : amount_ratio = 1.0,  visible
#   light : amount_ratio = 0.35, visible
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
	if v == "full" or v == "light" or v == "off":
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
	match _mode:
		"full":
			p.amount_ratio = 1.0
			p.visible = true
		"light":
			p.amount_ratio = LIGHT_RATIO
			p.visible = true
		_:
			p.amount_ratio = 0.0
			p.emitting = false
			p.visible = false
