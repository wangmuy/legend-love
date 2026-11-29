extends SceneTree
# 快速整图 ASCII 概览（先 resize 到小尺寸再采样，避开逐原像素的慢循环）
# 用法: godot --headless --path game --script res://engine-godot/probes/ascci.gd -- <png> [W] [H]
func _initialize() -> void:
	var a := OS.get_cmdline_user_args()
	if a.size() == 0:
		push_error("usage: --script ascci.gd -- <png> [W] [H]")
		quit(1)
		return
	var img := Image.load_from_file(a[0])
	if img == null:
		push_error("cannot load " + a[0])
		quit(1)
		return
	var w := int(a[1]) if a.size() > 1 else 128
	var h := int(a[2]) if a.size() > 2 else 96
	var small := img.duplicate()
	small.resize(w, h, Image.INTERPOLATION_AVERAGE)
	print("img=%dx%d -> ascii %dx%d" % [img.get_width(), img.get_height(), w, h])
	for y in range(h):
		var line := ""
		for x in range(w):
			var c := small.get_pixel(x, y)
			var lum := 0.299 * c.r + 0.587 * c.g + 0.114 * c.b
			if lum > 0.55:
				line += "#"
			elif lum > 0.25:
				line += "+"
			elif lum > 0.1:
				line += "."
			else:
				line += " "
		print(line)
	quit(0)
