extends SceneTree
# probe_img.gd — 把 PNG 的指定区域输出成 ASCII 亮度图，用于定位渲染异常
# 用法：godot --headless --script probe_img.gd -- <png> <x> <y> <w> <h> [block]

func _init() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 5:
		print("usage: png x y w h [block]")
		quit(1)
		return
	var path: String = args[0]
	var rx: int = int(args[1])
	var ry: int = int(args[2])
	var rw: int = int(args[3])
	var rh: int = int(args[4])
	var block: int = int(args[5]) if args.size() > 5 else 4

	var img := Image.load_from_file(path)
	if img == null:
		print("load failed: ", path)
		quit(1)
		return
	print("image %dx%d" % [img.get_width(), img.get_height()])
	var chars := " .:-=+*#%@"
	var step: int = max(1, block)
	for by in range(0, rh, step):
		var line := ""
		for bx in range(0, rw, step):
			var px := img.get_pixel(rx + bx, ry + by)
			var lum := int((px.r * 0.3 + px.g * 0.59 + px.b * 0.11) * 255.0)
			line += chars[clampi(lum * 10 / 256, 0, 9)]
		print(line)
	quit(0)
