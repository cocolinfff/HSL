extends SceneTree
## Offline .ctex re-encoder: decode -> optional downscale -> ASTC -> write .ctex.
##
## Run by scripts/pck_diet.py in shards:
##   godot --headless --path tools/godot_diet -s tool.gd -- <manifest.json> <out_dir>
## Manifest: [{"path":"res://.godot/imported/x.bptc.ctex","out":"x.ctex","max_side":2560,"fmt":8}]

var done := 0
var failed := 0

func _init() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 3:
		push_error("usage: <manifest> <pck> <out_dir>")
		quit(2)
		return
	var manifest := args[0]
	var pck := args[1]
	var out_dir := args[2]
	DirAccess.make_dir_recursive_absolute(out_dir)
	if not ProjectSettings.load_resource_pack(pck, true):
		push_error("cannot mount " + pck)
		quit(3)
		return
	var text := FileAccess.get_file_as_string(manifest)
	var list: Array = JSON.parse_string(text)
	for item in list:
		_convert(item, out_dir)
	print("DIET done=%d failed=%d" % [done, failed])
	quit(0)

func _convert(item: Dictionary, out_dir: String) -> void:
	var path: String = item["path"]
	var res: Resource = load(path)
	if res == null:
		push_warning("load failed: " + path)
		failed += 1
		return
	var img: Image = res.get_image()
	if img == null or img.is_empty():
		push_warning("no image: " + path)
		failed += 1
		return
	if img.is_compressed():
		if img.decompress() != OK:
			push_warning("decompress failed: " + path)
			failed += 1
			return
	var max_side: int = int(item.get("max_side", 0))
	if max_side > 0:
		var w := img.get_width()
		var h := img.get_height()
		if w > max_side or h > max_side:
			var s := float(max_side) / float(maxi(w, h))
			img.resize(maxi(1, int(round(w * s))), maxi(1, int(round(h * s))), Image.INTERPOLATE_BILINEAR)
	if img.get_format() != Image.FORMAT_RGBA8:
		img.convert(Image.FORMAT_RGBA8)
	var astc := Image.ASTC_FORMAT_8x8 if int(item.get("fmt", 8)) == 8 else Image.ASTC_FORMAT_4x4
	var err := img.compress(Image.COMPRESS_ASTC, Image.COMPRESS_SOURCE_GENERIC, astc)
	if err != OK:
		push_warning("astc failed: " + path)
		failed += 1
		return
	var out_path: String = out_dir.path_join(item["out"])
	var f := FileAccess.open(out_path, FileAccess.WRITE)
	if f == null:
		push_warning("open failed: " + out_path)
		failed += 1
		return
	f.store_buffer("GST2".to_ascii_buffer())
	f.store_32(1)
	f.store_32(img.get_width())
	f.store_32(img.get_height())
	f.store_32(0)
	f.store_32(0xFFFFFFFF)
	f.store_32(0)
	f.store_32(0)
	f.store_32(0)
	f.store_32(0)          # data_format: raw blocks
	f.store_16(img.get_width())
	f.store_16(img.get_height())
	f.store_32(0)          # mipmaps
	f.store_32(img.get_format())
	f.store_buffer(img.get_data())
	f.close()
	done += 1
	if done % 50 == 0:
		print("DIET %d" % done)
