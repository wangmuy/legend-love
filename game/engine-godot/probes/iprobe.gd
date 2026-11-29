extends Node2D

# 图像取证探针：扫描截图的左边缘/顶边缘非黑像素带
# 用法：godot --headless --path . --main-scene res://engine-godot/probes/iprobe.tscn -- <png路径>

var img: Image
var w: int = 0
var h: int = 0

func _dark(c: Color) -> bool:
	return (c.r + c.g + c.b) <= 0.18

func _scan_band(x0: int, x1: int, y0: int, y1: int, label: String) -> void:
	print("--- ", label, " x=", x0, "-", x1, " y=", y0, "-", y1, " ---")
	var run0 := -1
	var run1 := -1
	for y in range(y0, y1 + 1):
		var has := false
		for x in range(x0, x1 + 1):
			if not _dark(img.get_pixel(x, y)):
				has = true
				break
		if has:
			if run0 < 0:
				run0 = y
				run1 = y
			else:
				run1 = y
		elif run0 >= 0:
			print("  band y=", run0, "..", run1, " (h=", run1 - run0 + 1, ")")
			run0 = -1
			run1 = -1
	if run0 >= 0:
		print("  band y=", run0, "..", run1, " (h=", run1 - run0 + 1, ")")

func _scan_top() -> void:
	print("--- top edge (y0-11) ---")
	var run0 := -1
	var run1 := -1
	for x in range(0, w):
		var has := false
		for y in range(0, 12):
			if not _dark(img.get_pixel(x, y)):
				has = true
				break
		if has:
			if run0 < 0:
				run0 = x
				run1 = x
			else:
				run1 = x
		elif run0 >= 0:
			print("  topband x=", run0, "..", run1, " (w=", run1 - run0 + 1, ")")
			run0 = -1
			run1 = -1
	if run0 >= 0:
		print("  topband x=", run0, "..", run1, " (w=", run1 - run0 + 1, ")")

func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 1:
		print("usage: -- <png>")
		get_tree().quit(1)
		return
	img = Image.new()
	var err := img.load(args[0])
	print("load err=", err, " size=", img.get_size())
	w = img.get_width()
	h = img.get_height()
	_scan_band(0, 11, 0, h - 1, "left edge (x0-11)")
	_scan_band(12, 39, 0, h - 1, "left edge (x12-39)")
	_scan_top()
	var n0 := 0
	for y in range(0, h):
		for x in range(0, 12):
			if not _dark(img.get_pixel(x, y)):
				n0 += 1
	print("left12 non-black pixels: ", n0)
	get_tree().quit(0)
