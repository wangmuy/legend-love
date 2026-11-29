extends SceneTree
# 用纯像素分析「看清」用户截图（当前模型无法直接看图）：
#   ① 菜单框：找橙色边框行/列 → 框内文字墨迹的左右范围 → 溢出像素数
#   ② 客栈角落：左上/左下/右上/右下 输出字符画（亮=非黑），肉眼看形状
#
# 运行：godot --headless --path game --script res://engine-godot/probes/pixprobe.gd <png1> [png2 ...]

func _initialize() -> void:
	var paths := OS.get_cmdline_user_args()
	if paths.size() == 0:
		push_error("usage: --script pixprobe.gd <png>...")
		quit(1)
		return
	for p in paths:
		print("\n========== %s ==========" % p)
		var img := Image.load_from_file(p)
		if img == null:
			push_error("cannot load " + p)
			continue
		print("size = %dx%d" % [img.get_width(), img.get_height()])
		analyze_menu(img)
		analyze_corners(img)
	quit(0)

# ---------------------------------------------------------------------------
# ① 菜单框溢出分析
# ---------------------------------------------------------------------------
func analyze_menu(img: Image) -> void:
	# 找「橙色」像素行：C_ORANGE ≈ (255,128,0)；兼容 (255,165,0) 一类
	var rowOrange := {}   # y -> count
	var colOrange := {}   # x -> count
	var w := img.get_width()
	var h := img.get_height()
	for y in range(h):
		var c := 0
		for x in range(w):
			var px := img.get_pixel(x, y)
			if isOrange(px):
				c += 1
		if c > 40:   # 一条边框线至少几十个橙像素
			rowOrange[y] = c
	for x in range(w):
		var c := 0
		for y in range(h):
			if isOrange(img.get_pixel(x, y)):
				c += 1
		if c > 30:
			colOrange[x] = c

	var ys: PackedInt32Array = rowOrange.keys()
	var xs: PackedInt32Array = colOrange.keys()
	if ys.size() < 2 or xs.size() < 2:
		print("[menu] 没找到橙色菜单框（rowOrange=%d colOrange=%d）" % [ys.size(), xs.size()])
		return
	ys.sort()
	xs.sort()
	var top := ys[0]
	var bot := ys[ys.size() - 1]
	var left := xs[0]
	var right := xs[xs.size() - 1]
	print("[menu] 框: x=%d..%d (w=%d)  y=%d..%d (h=%d)" % [left, right, right - left, top, bot, bot - top])

	# 框内文字墨迹：非黑、非橙的亮像素
	var inkMinX := 99999
	var inkMaxX := -1
	var inkMinY := 99999
	var inkMaxY := -1
	for y in range(top, bot + 1):
		for x in range(left, right + 1):
			var px := img.get_pixel(x, y)
			if isOrange(px):
				continue
			# 白/亮色文字
			if px.r > 0.6 and px.g > 0.6 and px.b > 0.4:
				inkMinX = min(inkMinX, x)
				inkMaxX = max(inkMaxX, x)
				inkMinY = min(inkMinY, y)
				inkMaxY = max(inkMaxY, y)
	if inkMaxX < 0:
		print("[menu] 框内没找到亮色文字")
		return
	print("[menu] 文字墨迹: x=%d..%d (w=%d)  y=%d..%d" % [inkMinX, inkMaxX, inkMaxX - inkMinX, inkMinY, inkMaxY])
	var pad := 2.0
	var overL := (left + pad) - inkMinX
	var overR := inkMaxX - (right - pad)
	print("[menu] 左边距墨迹=%+.1f px   右边距墨迹=%+.1f px  (>0 即出框)" % [overL, overR])
	if overR > 0 or overL > 0:
		print("[menu] >>> 文字溢出边框！ <<<")
	else:
		print("[menu] 文字未溢出")

func isOrange(px: Color) -> bool:
	return px.r > 0.75 and px.g > 0.35 and px.g < 0.85 and px.b < 0.25

# ---------------------------------------------------------------------------
# ② 四角字符画（肉眼看形状）
# ---------------------------------------------------------------------------
func analyze_corners(img: Image) -> void:
	var w := img.get_width()
	var h := img.get_height()
	print_corner(img, "左上", 0, 0, 360, 150)
	print_corner(img, "左下", 0, h - 150, 360, 150)
	print_corner(img, "右上", w - 360, 0, 360, 150)
	print_corner(img, "右下", w - 360, h - 150, 360, 150)

func print_corner(img: Image, name: String, x0: int, y0: int, cw: int, ch: int) -> void:
	print("\n--- 角落 %s (x%d..%d, y%d..%d)  亮='█' 中='·' 暗=' ' ---" % [name, x0, x0 + cw, y0, y0 + ch])
	var cols := 72
	var rows := 20
	for ry in range(rows):
		var line := ""
		var py := y0 + int(ry * ch / rows)
		if py >= img.get_height():
			py = img.get_height() - 1
		for rx in range(cols):
			var px := x0 + int(rx * cw / cols)
			if px >= img.get_width():
				px = img.get_width() - 1
			var c := img.get_pixel(px, py)
			var lum := 0.299 * c.r + 0.587 * c.g + 0.114 * c.b
			if lum > 0.55:
				line += "█"
			elif lum > 0.2:
				line += "·"
			else:
				line += " "
		print(line)
