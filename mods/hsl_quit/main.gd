extends Node
## HSL graceful-quit mod (test harness only).
##
## Why: the engine writes `user://shader_cache` and the Vulkan pipeline cache
## during a normal shutdown. `hdc shell aa force-stop` is a kill, so a session
## ended that way leaves *neither* behind -- which is why every "warm cache" run
## used to start by recompiling 1100+ shaders and why an A/B measured across
## force-stops is not comparable.
##
## The test harness writes `user://hsl_quit.on` when the frame budget is reached;
## this autoload then quits the tree so the engine runs its own shutdown path.
## Armed only by `user://hsl_quit_armed.on`, so a normal player session never
## picks it up by accident.

const ARM := "user://hsl_quit_armed.on"
const TRIGGER := "user://hsl_quit.on"
const LOG := "user://hsl_quit.log"

var _armed := false
var _log: FileAccess


func _ready() -> void:
	if not FileAccess.file_exists(ARM):
		return
	_log = FileAccess.open(LOG, FileAccess.WRITE)
	_armed = true
	_line("# hsl_quit armed, waiting for %s" % TRIGGER)


func _process(_dt: float) -> void:
	if not _armed:
		return
	if not FileAccess.file_exists(TRIGGER):
		return
	_armed = false
	_line("# trigger seen, quitting the tree (graceful shutdown)")
	if _log != null:
		_log.flush()
		_log.close()
		_log = null
	get_tree().quit()


func _line(s: String) -> void:
	if _log != null:
		_log.store_line(s)
		_log.flush()
