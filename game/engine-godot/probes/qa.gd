extends Node2D
# 截图 ASCII 化探针：把 PNG 降采样成字符画，方便"看"
var file: String = ""
func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--file="):
			file = a.substr(7)
	var img = Image.new()
	img.load_png_from_file(file)
	if img == null:
		print("[qa] load fail: " + file)
		get_tree().quit(1)
		return
	var W: int = img.get_width()
	var H: int = img.get_height()
	print("[qa] " + file + " " + str(W) + "x" + str(H))
	# 降采样：每块 10x16
	var BW: int = 10
	var BH: int = 16
	var cols: int = W / BW
	var rows: int = H / BH
	var ramp: String = " .:-=+*#%@"
	for by in rows:
		var line: String = ""
		for bx in cols:
			var sum: int = 0
			var n: int = 0
			for dy in BH:
				for dx in BW:
					var c = img.get_pixel(bx * BW + dx, by * BH + dy)
					sum += int(c.r * 0.299 + c.g * 0.587 + c.b * 0.114)
					n += 1
			var idx: int = int(sum / n / 256 * (ramp.length() - 1))
			line += ramp[idx]
		print(line)
	get_tree().quit(0)
