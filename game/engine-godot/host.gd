extends Node2D

const CACHE_MULTIMESH_SHADER := preload("res://engine-godot/cache_multimesh.gdshader")

class CacheCanvas extends Node2D:
	var commands: Array = []
	var opaque := false
	var cache_size := Vector2i.ZERO
	var _batch_nodes: Array[MultiMeshInstance2D] = []

	func set_commands(value: Array) -> void:
		commands = value
		var runs: Array = []
		var current = null
		for command in commands:
			if command == null:
				continue
			var texture: Texture2D = command[0]
			if current == null or current.texture != texture:
				current = { "texture": texture, "items": [] }
				runs.append(current)
			current.items.append(command)
		for i in range(runs.size()):
			var run = runs[i]
			var node: MultiMeshInstance2D
			if i < _batch_nodes.size():
				node = _batch_nodes[i]
			else:
				node = MultiMeshInstance2D.new()
				node.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
				var material := ShaderMaterial.new()
				material.shader = CACHE_MULTIMESH_SHADER
				node.material = material
				var multimesh := MultiMesh.new()
				multimesh.transform_format = MultiMesh.TRANSFORM_2D
				multimesh.use_colors = true
				multimesh.use_custom_data = true
				multimesh.mesh = QuadMesh.new()
				node.multimesh = multimesh
				add_child(node)
				_batch_nodes.append(node)
			node.visible = true
			node.texture = run.texture
			var multimesh: MultiMesh = node.multimesh
			var items: Array = run.items
			# instance_count 只增不减（扩容 = 重新分配缓冲），实际提交条数交给
			# visible_instance_count —— 战斗每回合重建缓存，省掉反复 malloc。
			if multimesh.instance_count < items.size():
				multimesh.instance_count = items.size()
			multimesh.visible_instance_count = items.size()
			var tex_w := float(run.texture.get_width())
			var tex_h := float(run.texture.get_height())
			(node.material as ShaderMaterial).set_shader_parameter(
				"tex_size", Vector2(tex_w, tex_h))
			for j in range(items.size()):
				var command = items[j]
				var rect: Rect2 = command[1]
				var source: Rect2 = command[2]
				var transform := Transform2D(0.0, rect.size, 0.0,
					rect.position + rect.size * 0.5)
				multimesh.set_instance_transform_2d(j, transform)
				multimesh.set_instance_color(j, command[3])
				# custom_data 放像素单位源矩形：非 2 的幂图集（2042x1989）下
				# CPU 归一化会在 float32 里丢精度，GPU 反乘后 floor 少一个纹素。
				multimesh.set_instance_custom_data(j, Color(
					source.position.x, source.position.y,
					source.size.x, source.size.y))
		for i in range(runs.size(), _batch_nodes.size()):
			_batch_nodes[i].visible = false

	func _draw() -> void:
		if opaque:
			draw_rect(Rect2(0, 0, cache_size.x, cache_size.y), Color.BLACK)

# Godot 宿主 —— 把 Godot 的能力桥接给 Lua，并驱动 Lua 的每帧循环。
#
# 分层（对称于 game/engine-love2d/）：
#
#   game/boot_godot.lua             ← 入口装配（对称于 main.lua 的 4 个转发）
#         │
#         ▼
#   engine-godot/engine_godot.lua   ← 97 个契约（Lua，逐行对照 engine_love2d）
#         │
#         ▼
#   engine-godot/godot_bridge.lua   ← 原子能力（唯一碰 Godot API 的 Lua 层）
#         │
#         ▼
#   host.gd（本文件）               ← 真正持有节点 / _draw / _process / 输入
#
# **本文件只做搬运，不做业务**：所有游戏逻辑在 Lua。
#
# 调用约定：
#   godot --path game/                      正常游戏
#   godot --path game/ -- --test            跑 4380 条单元测试（A 方案）
#   godot --path game/ -- --test input_manager   只跑一个模块
#
# ---------------------------------------------------------------------------
# ⚠️ 从 GDScript 调 LuaFunction 的坑（实测，Godot 4.7.2 + lua-gdextension 0.8.2）
# ---------------------------------------------------------------------------
#
# 这些写法**全部失败**：
#   f.call()            → Invalid call. Nonexistent function 'install (via call)'
#   f.call(1, 2)        → Invalid call to function '1 (via call)'
#                          Cannot convert argument 2 from int to StringName
#   f.callv([1, 2])     → Invalid call to function 'callv'. Expected 2 argument(s)
#
# 也就是说 `LuaFunction` 上的 `.call` 并不是"调用这个 Lua 函数"，
# 而是被当成 `Object.call(方法名, ...)` 一类的东西。
#
# 唯一稳定可用的方式是**在 Lua 侧求值**：
#   lua.do_string("return __DISPATCH_UPDATE(1.0/60)")
#
# 所以本文件所有跨语言调用都走 `_lua_eval()`，且 Lua 侧只暴露一个
# `__DISPATCH` 全局分发表（见 boot_godot.lua 的 M.dispatch 与末尾的注册）。

const LUA_BOOT := "res://engine-godot/boot_godot.lua"
const LUA_TESTS := "res://engine-godot/tests/run_tests.lua"

var lua: LuaState
var _frame := 0
var _started := false
var _boot_ok := false

# --- 输入缓存（Godot 的输入是"推"，而 EngineAPI.input 有"拉"的部分）---
var _mouse_pos := Vector2.ZERO
var _mouse_down := {}
var _touches := {}

func _ready() -> void:
	var argv := OS.get_cmdline_user_args()
	var want_tests := false
	var test_module := ""
	if argv.has("--test"):
		want_tests = true
		var i := argv.find("--test")
		if i + 1 < argv.size() and not argv[i + 1].begins_with("--"):
			test_module = argv[i + 1]

	print("[host] _ready  viewport=%s  renderer=%s  tests=%s" % [
		get_viewport_rect().size,
		RenderingServer.get_current_rendering_method(),
		str(want_tests)])

	lua = LuaState.new()
	lua.open_libraries()

	# ---- 注入给 Lua 的 GODOT 能力表 ----
	# LuaTable 没有 .new()（实测），只能在 Lua 侧求值出一张空表再塞字段
	var G: LuaTable = lua.do_string("return {}")
	G["host_node"] = self
	G["screen_w"] = int(get_viewport_rect().size.x)
	G["screen_h"] = int(get_viewport_rect().size.y)
	G["renderer"] = RenderingServer.get_current_rendering_method()
	# 平台名：Lua 侧 `_G.OS` 取不到（导出表里没有，实测 "OS unavailable"），
	# 由宿主直接给一个字符串，最省事也最不会踩 lua-gdextension 的坑。
	G["os_name"] = OS.get_name()

	# ---- 时间：**不往 GODOT 表里塞任何时间对象** ----
	#
	# 两条实测（都在这台机器上跑出来的，别凭直觉改回去）：
	#
	#   ① `G["ticks_msec"] = func(): return Time.get_ticks_msec()`  ← **不行**
	#      把 GDScript 的 lambda Callable 放进 LuaTable，`Boot.install` 立刻
	#      段错误（signal 11，崩在 libluagdextension.dll 内部）。
	#      换成 `= null` 或换成 Time 单例本身都正常 —— 所以问题在
	#      「Lua 调 GDScript Callable」这条路径，与 Time 无关。
	#
	#   ② `G["time_singleton"] = Time`  ← 能让 install 通过，
	#      但等于让 Lua 长期持有 autoload 单例的引用，没必要。
	#
	# 所以：**什么都不注入**。Lua 侧的 `Bridge.ticksMsec()` 自己经
	# `B.global("Time")`（内部 `load("return Time")`）瞬时取用，不长期持有。

	G["run_tests"] = want_tests
	G["test_module"] = test_module
	lua.globals["GODOT"] = G

	# Lua 的 print → Godot 的 print（Android 上会进 logcat）
	lua.do_string("""
		_raw_print = print
		function print(...)
			local n = select("#", ...)
			local parts = {}
			for i = 1, n do parts[i] = tostring((select(i, ...))) end
			_raw_print("[lua] " .. table.concat(parts, " "))
		end
	""")

	# 统一的跨语言入口：Lua 侧 dispatch 表
	lua.do_string("""
		-- **必须给非 nil 初值**：`_HOST_ARG = nil` 在 Lua 里等于删除该全局，
		-- 之后写它又会 panic（"read write to undeclared variable"）。
		-- 无参数时用 false 而不是 nil 占位。
		_HOST_ARG = false
		__DISPATCH = {}
		function __DISPATCH_CALL(what, arg)
			local f = __DISPATCH[what]
			if f == nil then return "__NO_DISPATCH__" end
			return f(arg)
		end
	""")

	if want_tests:
		_run_tests()
		return

	_run_game()

# ---------------------------------------------------------------------------
# 跨语言调用：唯一入口
# ---------------------------------------------------------------------------

# 在 Lua 侧求值（见文件头说明：LuaFunction 无法从 GDScript 直接 call）
func _lua_eval(expr: String):
	var r = lua.do_string(expr)
	if r is LuaError:
		push_error("[host] Lua error in %s: %s" % [expr, str(r)])
		return r
	return r

# 调 Lua 侧 __DISPATCH[what](arg)
func _lua_call(what: String, arg):
	var r = _lua_eval("return __DISPATCH_CALL(\"%s\", _HOST_ARG)" % what)
	# 哨兵：Lua 侧没注册这个命令
	if typeof(r) == TYPE_STRING and r == "__NO_DISPATCH__" and not _boot_ok:
		return null
	return r

# 带任意单参数的调用（先把参数塞进 Lua 全局 _HOST_ARG）
func _lua_call_with(what: String, arg) -> Variant:
	# null 会变成 Lua 的"删除全局"→ 下一次读取 panic，所以用 false 占位
	lua.globals["_HOST_ARG"] = false if arg == null else arg
	return _lua_call(what, arg)

func _run_tests() -> void:
	# 先补 package.path（run_tests.lua 自己也会补，但这里要先修好才 require 得动）
	lua.do_string("package.path = 'res://?.lua;res://?/init.lua;' .. package.path")

	var res = lua.do_file(LUA_TESTS)
	if res is LuaError:
		push_error("[host] cannot load test runner: " + str(res))
		print("[host] test runner load FAILED: ", res)
		get_tree().quit(1)
		return
	if typeof(res) != TYPE_OBJECT:
		push_error("[host] run_tests.lua must return a table, got " + str(typeof(res)))
		get_tree().quit(1)
		return

	# 把返回的表挂成全局 __RT，再在 Lua 侧求值调用 ——
	# 原因见文件头：LuaFunction 无法从 GDScript 直接 call
	lua.globals["__RT"] = res
	var r = _lua_eval("return __RT.maybeRun()")
	print("[host] tests done: ", r)
	get_tree().quit(0)

func _run_game() -> void:
	var res = lua.do_file(LUA_BOOT)
	if res is LuaError:
		push_error("[host] Lua boot failed: " + str(res))
		print("[host] Lua boot FAILED: ", res)
		return
	if typeof(res) != TYPE_OBJECT:
		push_error("[host] boot_godot.lua must return a table")
		print("[host] returned ", typeof(res), ": ", res)
		return

	# boot_godot.lua 末尾把 M.dispatch 注册到 __DISPATCH 表（Lua 侧完成）
	_boot_ok = true
	print("[host] boot_godot.lua loaded")
	var ok = _lua_call_with("install", null)
	print("[host] Boot.install -> ", ok)
	# **用 typeof 对比，不要写 `ok == true`**：
	# Lua 返回的是 Variant（可能包着 LuaError/Object），与 bool 直接 == 在
	# Godot 4.7 会抛 "Invalid operands 'Object' and 'bool' in operator '=='"
	# （实测：Android 上 Lua 侧 require 失败、返回 LuaError 时正好踩到，
	#  结果是 install 明明失败了却看不到原因，只看到一条解释器报错）。
	_started = (typeof(ok) == TYPE_BOOL and ok == true) or (typeof(ok) == TYPE_INT and ok != 0)

	# ---- 批量绘制能力：**必须在 install 之后注入** ----
	#
	# 实测：在 `install` **之前**往 GODOT 表里塞 GDScript lambda，`Boot.install`
	# 会段错误（signal 11，崩在 libluagdextension 内部）；install 之后塞完全正常。
	# 这是 sol2 的一个时序缺陷，与「塞什么」无关（Time 单例也一样）。
	#
	# 主地图每帧 4616 次绘制，逐次跨语言调用 38 ms，批量后 9.3 ms
	# （数据见 engine-godot/impl/sprite.lua 的 beginBatch 注释）。
	if _started:
		var g = lua.globals["GODOT"]
		if g != null:
			g["batch_flush"] = _batch_flush
			g["cache_blend"] = _cache_blend
			g["cache_surface"] = _cache_surface
			g["cache_render"] = _cache_render
			g["fill_circle"] = _draw_fill_circle
			g["buildingsort_files"] = _buildingsort_files
			g["decode_rle_frame"] = _decode_rle_frame
			g["prewarm_picnums"] = _prewarm_picnums
			print("[host] buildingsort_files=", typeof(_buildingsort_files))

# ---------------------------------------------------------------------------
# 批量绘制（Lua 侧攒好一批，这里一次画完）
# ---------------------------------------------------------------------------
#
# 载荷编码（每条 14 字节，小端）：
#     i16 x, i16 y, u16 w, u16 h, u8 r, u8 g, u8 b, u8 a, u16 texSlot
#
# **x/y 是有符号 16 位（补码）**：贴图部分出屏（负坐标）必须原样传过去 ——
# draw_texture_rect(Rect2(-30, y, 64, 64)) 画的是「瓦片露出的一截」，钳到 0
# 会把整个瓦片画进屏内，表现是大地图左/上边缘出现一排错瓦片（实测）。
# w/h 是尺寸，非负，按无符号解。
#
# 为什么传 base64 而不是 PackedByteArray：
#   Lua 侧的二进制串含 0x00，而 Godot 的 String 是 NUL 结尾的 ——
#   `to_ascii_buffer()` 见 0x00 就截断（实测 65,0,66 → size 1）。
#   base64 是纯 ASCII，安全；宿主侧 `Marshalls.base64_to_raw()` 是 C++ 实现。
#
# 为什么必须由 Lua 在 `_draw()` 调用栈内**同步**调用本函数：
#   Godot 只允许在 `_draw()` 内画。地图批次结束后紧接着要画 UI 文字，
#   所以 endBatch 必须当场 flush（见 sprite.lua 的 beginBatch 注释）。
#
# @param b64 String base64 载荷
# @param texArr Array Godot 原生数组（下标 0-based），Lua 侧已转好
# @return bool 画了 = true
func _batch_flush(b64: String, texArr: Array) -> bool:
	if b64.is_empty():
		return false
	var bytes: PackedByteArray = Marshalls.base64_to_raw(b64)
	var total: int = bytes.size()
	# 22B/条（Stage B）：14B 旧格式 + 8B 子区域 u16 sx, sy, sw, sh
	# （0xFFFF = 无 src，整图绘制）。旧 14B 格式不再存在 —— Lua 侧
	# （impl/sprite.lua batchAppend）与本函数同步改 22B，无兼容窗口。
	var n: int = total / 22
	if n <= 0:
		return false

	var texCount: int = texArr.size()
	for i in range(n):
		var o: int = i * 22
		var x: int = bytes[o] | (bytes[o + 1] << 8)
		if x >= 32768: x -= 65536          # i16 补码（负坐标 = 部分出屏，必须保留）
		var y: int = bytes[o + 2] | (bytes[o + 3] << 8)
		if y >= 32768: y -= 65536
		var w: int = bytes[o + 4] | (bytes[o + 5] << 8)
		var h: int = bytes[o + 6] | (bytes[o + 7] << 8)
		var col := Color8(bytes[o + 8], bytes[o + 9], bytes[o + 10], bytes[o + 11])
		# **slot 的 bit15 是「动态精灵」标记，解码时必须剥离**
		# （sprite.lua batchAppend：`if markDynamic then slotEnc = slot + 32768 end`）。
		#
		# 原来这里只减 1 不剥 bit15，于是动态记录的 slot 变成 32768+slot-1，
		# 必然 >= texCount → 被下面的 `continue` 整条丢弃。
		# 而武功动画的替身和特效**全部**经过 `setDynamicOnly(true)` 分支
		# （map.lua 的 drawBattleAnimCached），所以它们一条都画不出来 ——
		# 用户看到的「出招后人物消失、特效看不到」就是这个。
		#
		# 标记本身仍要保留在 payload 里：map.lua 的 buildAnimSplit 靠它
		# 识别哪些记录需要在每帧动态补画。这里只负责绘制时把它剥掉。
		var slotRaw: int = bytes[o + 12] | (bytes[o + 13] << 8)
		var slot: int = (slotRaw & 0x7FFF) - 1
		var sx: int = bytes[o + 14] | (bytes[o + 15] << 8)
		var sy: int = bytes[o + 16] | (bytes[o + 17] << 8)
		var sw: int = bytes[o + 18] | (bytes[o + 19] << 8)
		var sh: int = bytes[o + 20] | (bytes[o + 21] << 8)
		if slot < 0 or slot >= texCount:
			continue
		var tex = texArr[slot]
		if tex == null:
			continue
		if sw != 0xFFFF and sh != 0xFFFF:
			# PNG 图集句柄：从 sheet 纹理里取子区域
			draw_texture_rect_region(tex, Rect2(x, y, w, h),
				Rect2(sx, sy, sw, sh), col)
		else:
			draw_texture_rect(tex, Rect2(x, y, w, h), false, col)
	return true

# 跨调用缓存：精灵 Image 的某个源矩形是否「二值 alpha」（实心 255 / 透明 0）。
# 精灵素材不变 ⇒ 结果永久有效。原实现每帧 new 一个空表，导致 ~890 次
# get_region() + detect_alpha()（每次 get_region 都分配一张 Image）——
# 真机上的主要跨语言/CPU 开销。
var _mask_alpha_cache: Dictionary = {}

func _cache_blend(dest: Image, b64: String, sources: Array, first_index: int,
		last_index: int, cx1: int, cy1: int, cx2: int, cy2: int, mask_binary: bool,
		ox: int = 0, oy: int = 0) -> bool:
	if dest == null or b64.is_empty():
		return false
	var bytes := Marshalls.base64_to_raw(b64)
	var n: int = bytes.size() / 22
	var first: int = max(0, first_index)
	var last: int = min(n - 1, last_index)
	# **slot 的 bit15 是「动态精灵」标记，与 _batch_flush 同一套编码**，
	# 这里必须剥离（`& 0x7FFF`）。不剥则动态记录 slot = 32768+slot，
	# 必然越界 → 整个烘焙 return false → under/over 两张图是空的
	# → 出招期间地面和所有普通角色都不显示（用户实测「只有进攻方和
	# 受击方显示，其他在场的都消失了」）。
	for i in range(first, last + 1):
		var o: int = i * 22
		var slot: int = (bytes[o + 12] | (bytes[o + 13] << 8)) & 0x7FFF
		if slot >= sources.size() or sources[slot] == null:
			return false
	for i in range(first, last + 1):
		var o: int = i * 22
		var x: int = bytes[o] | (bytes[o + 1] << 8)
		if x >= 32768: x -= 65536
		var y: int = bytes[o + 2] | (bytes[o + 3] << 8)
		if y >= 32768: y -= 65536
		var w: int = bytes[o + 4] | (bytes[o + 5] << 8)
		var h: int = bytes[o + 6] | (bytes[o + 7] << 8)
		var col := Color8(bytes[o + 8], bytes[o + 9], bytes[o + 10], bytes[o + 11])
		var slot: int = (bytes[o + 12] | (bytes[o + 13] << 8)) & 0x7FFF
		var sx: int = bytes[o + 14] | (bytes[o + 15] << 8)
		var sy: int = bytes[o + 16] | (bytes[o + 17] << 8)
		var sw: int = bytes[o + 18] | (bytes[o + 19] << 8)
		var sh: int = bytes[o + 20] | (bytes[o + 21] << 8)
		if sw == 0xFFFF or sh == 0xFFFF:
			sx = 0
			sy = 0
			sw = w
			sh = h
		var dx1: int = max(x, cx1)
		var dy1: int = max(y, cy1)
		var dx2: int = min(x + w, cx2)
		var dy2: int = min(y + h, cy2)
		if dx2 <= dx1 or dy2 <= dy1 or sw <= 0 or sh <= 0:
			continue
		var source: Image = sources[slot]
		var src_rect := Rect2i(sx + dx1 - x, sy + dy1 - y, dx2 - dx1, dy2 - dy1)
		if col != Color.WHITE:
			source = source.get_region(src_rect)
			for py in range(source.get_height()):
				for px in range(source.get_width()):
					var p := source.get_pixel(px, py)
					source.set_pixel(px, py, col * p)
			src_rect = Rect2i(0, 0, source.get_width(), source.get_height())
		elif mask_binary:
			var source_id: int = source.get_instance_id()
			var full_rect := Rect2i(sx, sy, sw, sh)
			# 整数哈希键：避免每条精灵 5 个 %d 格式化 + 字符串分配
			# （真机 ~890 次/帧，字符串构造是隐藏成本）
			var ck: int = (source_id * 1000003 + sx * 10007 + sy * 97 + sw * 31 + sh) & 0x7FFFFFFF
			var cached = _mask_alpha_cache.get(ck, -1)
			if cached == -1:
				cached = 1 if source.get_region(full_rect).detect_alpha() == 1 else 0
				if _mask_alpha_cache.size() > 20000:
					_mask_alpha_cache.clear()
				_mask_alpha_cache[ck] = cached
			if cached == 1:
				dest.blit_rect_mask(source, source, src_rect, Vector2i(dx1 - ox, dy1 - oy))
				continue
		dest.blend_rect(source, src_rect, Vector2i(dx1 - ox, dy1 - oy))
	return true

var _cache_viewports := {}

func _cache_surface(cache_key: String, width: int, height: int) -> Texture2D:
	var entry: Dictionary = _cache_viewports.get(cache_key, {})
	var viewport: SubViewport = entry.get("viewport")
	if viewport == null:
		viewport = SubViewport.new()
		viewport.disable_3d = true
		viewport.use_hdr_2d = get_window().use_hdr_2d
		viewport.canvas_item_default_texture_filter = get_window().canvas_item_default_texture_filter
		viewport.snap_2d_transforms_to_pixel = get_window().snap_2d_transforms_to_pixel
		viewport.snap_2d_vertices_to_pixel = get_window().snap_2d_vertices_to_pixel
		viewport.transparent_bg = true
		viewport.render_target_clear_mode = SubViewport.CLEAR_MODE_ALWAYS
		viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
		viewport.gui_disable_input = true
		var canvas_node := CacheCanvas.new()
		viewport.add_child(canvas_node)
		add_child(viewport)
		entry["viewport"] = viewport
		entry["canvas"] = canvas_node
		_cache_viewports[cache_key] = entry
	if viewport.size != Vector2i(width, height):
		viewport.size = Vector2i(width, height)
	entry["canvas"].cache_size = viewport.size
	var texture := viewport.get_texture()
	if texture == null:
		push_warning("[host] cache viewport texture not ready: " + cache_key)
	return texture

# **诊断**：缓存 SubViewport 的真实渲染结果（ViewportTexture.get_image() 不可靠）
func debug_cache_image(cache_key: String) -> Image:
	var entry: Dictionary = _cache_viewports.get(cache_key, {})
	var viewport: SubViewport = entry.get("viewport")
	if viewport == null:
		return null
	var tex_rid := RenderingServer.viewport_get_texture(viewport.get_viewport_rid())
	if tex_rid == null or tex_rid == RID():
		return null
	return RenderingServer.texture_2d_get(tex_rid)


# 返回 canvas 的统计：{ nodes, visible, commands }
func debug_cache_canvas_info(cache_key: String) -> Dictionary:
	var entry: Dictionary = _cache_viewports.get(cache_key, {})
	var canvas = entry.get("canvas")
	if canvas == null:
		return {}
	var vis := 0
	for n in canvas._batch_nodes:
		if n.visible:
			vis += 1
	return {
		"nodes": canvas._batch_nodes.size(),
		"visible": vis,
		"commands": canvas.commands.size(),
		"opaque": canvas.opaque,
		"size": canvas.cache_size,
	}


func _cache_render(cache_key: String, b64: String, textures: Array, opaque: bool) -> bool:
	var entry: Dictionary = _cache_viewports.get(cache_key, {})
	var canvas: CacheCanvas = entry.get("canvas")
	var viewport: SubViewport = entry.get("viewport")
	if canvas == null or viewport == null or b64.is_empty():
		return false
	var bytes := Marshalls.base64_to_raw(b64)
	var n: int = bytes.size() / 22
	var commands: Array = []
	commands.resize(n)
	for i in range(n):
		var o: int = i * 22
		var x: int = bytes[o] | (bytes[o + 1] << 8)
		if x >= 32768: x -= 65536
		var y: int = bytes[o + 2] | (bytes[o + 3] << 8)
		if y >= 32768: y -= 65536
		var w: int = bytes[o + 4] | (bytes[o + 5] << 8)
		var h: int = bytes[o + 6] | (bytes[o + 7] << 8)
		var col := Color8(bytes[o + 8], bytes[o + 9], bytes[o + 10], bytes[o + 11])
		var slot: int = (bytes[o + 12] | (bytes[o + 13] << 8)) - 1
		if slot < 0 or slot >= textures.size() or textures[slot] == null:
			continue
		var sx: int = bytes[o + 14] | (bytes[o + 15] << 8)
		var sy: int = bytes[o + 16] | (bytes[o + 17] << 8)
		var sw: int = bytes[o + 18] | (bytes[o + 19] << 8)
		var sh: int = bytes[o + 20] | (bytes[o + 21] << 8)
		var texture: Texture2D = textures[slot]
		var source_rect := Rect2(sx, sy, sw, sh)
		if sw == 0xFFFF or sh == 0xFFFF:
			source_rect = Rect2(0, 0, texture.get_width(), texture.get_height())
		commands[i] = [texture, Rect2(x, y, w, h), source_rect, col]
	canvas.set_commands(commands)
	canvas.opaque = opaque
	viewport.transparent_bg = not opaque
	viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
	canvas.queue_redraw()
	return true

func _process(delta: float) -> void:
	if _pendingFree:
		_doFreeNow()
		return
	if not _started:
		return
	_frame += 1
	var __u0 := Time.get_ticks_usec()
	_lua_call_with("update", delta)
	var __u1 := Time.get_ticks_usec()
	# **性能采样**（2026-12-12 round 25）：每 5 秒打一次帧时间分布，
	# 让用户在真机上正常游玩即可，不需要任何探针场景。
	# 只统计不改变行为 —— 关掉 CONFIG.PerfSample 即完全消失。
	_ps_upd += float(__u1 - __u0) / 1000.0
	_ps_n += 1
	var __now := Time.get_ticks_usec()
	if _ps_t0 == 0:
		_ps_t0 = __now
	elif __now - _ps_t0 >= 5000000:
		var avg := float(__now - _ps_t0) / 1000.0 / float(maxi(1, _ps_n))
		var __st = lua.do_string("return tostring(JY and JY.Status)..','..tostring(JY and JY.Base and JY.Base['人X'])..','..tostring(JY and JY.Base and JY.Base['人Y'])")
		print("[PERF] %.1fs内 %d 帧 平均%.1fms update平均%.1fms state=%s" % [
			float(__now - _ps_t0) / 1000000.0, _ps_n, avg, _ps_upd / float(maxi(1, _ps_n)), str(__st)])
		_ps_t0 = __now
		_ps_n = 0
		_ps_upd = 0.0

	queue_redraw()

func _draw() -> void:
	if not _started:
		return
	# 契约 render.beginFrame/endFrame 的语义（Godot 里在 _draw 外调 draw_*
	# 会静默无效，不报错也不画）
	_lua_call_with("draw", null)


# **用 `_input` 而不是 `_unhandled_input`**：
#   `_unhandled_input` 只在「没人处理」时才到达。触摸事件在带 GUI/Control 的
#   场景里容易被吃掉，虚拟手柄就永远收不到点；`_input` 是所有输入的最早入口。
#   实测（Android 真机）：`_input` 能稳定收到 InputEventScreenTouch。
# **运行时诊断**：抓取当前战斗画面 + 三张缓存纹理到 user:// 并统计黑像素
#
# 用途：用户报「战斗地面黑块」时，让用户在出问题的那一帧按一次快捷键
# （由 boot 侧绑到 F9），把现场落盘，避免靠截图反推地图坐标。
func debug_dump_battle(tag: String = "manual") -> void:
	var base := "user://dbg_%s" % tag
	# ① 主视口
	var vp_tex := RenderingServer.viewport_get_texture(get_viewport().get_viewport_rid())
	if vp_tex != null and vp_tex != RID():
		var scr: Image = RenderingServer.texture_2d_get(vp_tex)
		if scr != null:
			scr.save_png(base + "_screen.png")
			print("[dbg] screen 非黑 %.1f%%" % _img_ink(scr))
	# ② 各缓存纹理
	for key in ["battle_ground", "battle_overlay", "map", "scene"]:
		var img := debug_cache_image(key)
		if img == null:
			continue
		img.save_png("%s_%s.png" % [base, key])
		var info := debug_cache_canvas_info(key)
		print("[dbg] %s 非黑 %.1f%% canvas=%s" % [key, _img_ink(img), str(info)])


## 画实心圆（虚拟手柄用）—— Godot 原生 draw_circle
##
## **为什么不走 fillRect 拼带**（2026-12-11 用户实测：大地图用摇杆移动很卡）：
## `render.fillRect` 每次都调 `flushBatchIfNeeded()` 打断渲染批次。
## 摇杆盘 + 动作键用 2px 水平带拼圆，一帧 **711 次 fillRect**
## ⇒ 主地图本来的 3000+ 次批处理被切成 711 段，批次收益全部损失。
##
## `draw_circle` 是 CanvasItem 的原生圆，一次调用画完，且**不打断 sprite 批次**
## （它在单独的绘制通道上）。代价：圆无法做"亮边 + 内盘"两层 —— 需要描边时
## 调两次（外圆亮色 + 内圆深色），仍然是 2 次调用而非 150 次。
func _draw_fill_circle(cx: float, cy: float, r: float, color: Color) -> bool:
	if r <= 0:
		return false
	# 与 `draw_rect` 同一约束：**必须在 `_draw()` 调用栈里**。
	# Lua 侧的 `render.fillCircle` 已经用 shared.drawLoop 守过。
	draw_circle(Vector2(cx, cy), r, color)
	return true


func _img_ink(img: Image) -> float:
	var nb := 0
	var t := 0
	for y in range(0, img.get_height(), 6):
		for x in range(0, img.get_width(), 6):
			t += 1
			var c := img.get_pixel(x, y)
			if c.r8 > 20 or c.g8 > 20 or c.b8 > 20:
				nb += 1
	return 100.0 * nb / max(1, t)


func _input(event: InputEvent) -> void:
	# **F9：抓取战斗现场**（地面黑块排查用）
	#
	# 只在调试构建（tests / 未导出）下响应，不影响正常游戏输入：
	# 按下后把屏幕 + 三张缓存纹理落到 user://dbg_manual_*.png，并在 logcat 打黑像素比例。
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_F9:
		debug_dump_battle("manual")
		get_viewport().set_input_as_handled()
		return
	# 缓存鼠标状态（EngineAPI.input 有"拉"的语义）
	if event is InputEventMouseMotion:
		_mouse_pos = event.position
	elif event is InputEventMouseButton:
		_mouse_pos = event.position
		_mouse_down[event.button_index] = event.pressed
	elif event is InputEventScreenTouch:
		if event.pressed:
			_touches[event.index] = event.position
		else:
			_touches.erase(event.index)
	elif event is InputEventScreenDrag:
		# **手指拖动必须更新坐标**（2026-12-10 用户实测：虚拟摇杆"不跟手"）
		#
		# `InputEventScreenTouch` 只在按下/抬起时到达；手指按住后移动发出的是
		# `InputEventScreenDrag`。原来**完全没处理** Drag ⇒ `_touches[id]` 永远
		# 停在按下时的坐标 ⇒ 虚拟摇杆每帧读到同一个位置 ⇒
		# 高亮点只在按下那一刻跳到初始位置，之后怎么拖都不动。
		#
		# 同时要标记 `touchFresh`：`EngineAPI.input.getTouches` 的「状态」通道
		# 和「事件」通道机制见 impl/input.lua 的说明，拖动只改状态即可。
		_touches[event.index] = event.position

	if not _started:
		return
	_lua_call_with("input", event)

# ---------------------------------------------------------------------------
# 有序退出：**必须在 Godot 拆场景之前先释放 LuaState**
# ---------------------------------------------------------------------------
#
# 实测（Godot 4.7.2 + lua-gdextension 0.8.2，桌面 headless）：
#
#   直接 get_tree().quit()            → exit 139（段错误）
#   lua.free() 之后再 quit            → 进程挂起（不崩，但也不退）
#   完全不建 LuaState                 → exit 0
#   只 open_libraries() 然后 quit     → exit 0
#   Boot.install() 之后 quit          → exit 139   ← 装完引擎就中
#
# 即 **LuaState 的析构与 Godot 的关停顺序冲突**，是扩展的 bug，不是本项目的。
# 用户的可见影响：关游戏时偶尔看到崩溃对话框（存档已写盘，数据不丢）。
#
# 当前策略：先把 Lua 侧与 Godot 的引用互相摘干净，尽量让析构变成空操作；
# 拿不到完美解也不强求（这是第三方 bug，强行 free() 反而挂住进程）。
# 已上报条件：lua-gdextension 0.8.2 issue。
func _notification(what: int) -> void:
	# **只在「用户关窗口」时清理，不要挂在 PREDELETE 上**
	#
	# PREDELETE 发生在场景拆解阶段，那一刻调进 Lua（`do_string`）会让进程
	# **挂死而不是退出**（实测：verify 脚本的 `--quick` 模式从 exit 0 变成超时）。
	# WM_CLOSE_REQUEST 是「真的要关了」的明确信号，安全得多。
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		_releaseLua()

var _released := false

## **测试性接口**：在安静上下文（Boot.quit 之后、退出之前）主动释放 LuaState。
##
## 背景：exit 139 的根因是 LuaState 析构与 Godot 关停顺序冲突（第三方扩展
## bug）。之前实测 lua.free() 会挂住进程，但那是在 WM_CLOSE_REQUEST 场景下
## （场景树仍在跑）。这里提供「Boot.quit 之后、事件循环空闲时」的 free 时机
## 验证是否能干净退出。
var _pendingFree := false
# **性能采样状态**（2026-12-12 round 25）：每 5 秒打一次帧时间分布
var _ps_t0: int = 0
var _ps_n: int = 0
var _ps_upd: float = 0.0

## 请求释放 LuaState：**立即停帧循环、延迟到下一帧实际清理**。
##
## 不能在调用现场立即释放：本方法可能由 Lua 回调（退出菜单的 quit 钩子）
## 触发，调用返回后 Lua 栈上还有未执行完的代码 —— 现场释放会踩到仍在
## 运行的 VM。deferred 到下一帧（Lua 栈已 unwind）再清空+释放。
func releaseLuaNow() -> void:
	# **先停帧循环**：_process/_draw/_input 在 lua 被清空后若继续跑，
	# 会在严格全局模式下触发 sol2 panic（_HOST_ARG 写入，实测）。
	_started = false
	_releaseLua()
	_pendingFree = true

func _doFreeNow() -> void:
	if not _pendingFree or lua == null:
		return
	_pendingFree = false
	# **清空整个全局表 + 强制 GC**：Lua 堆里所有 Godot 代理（Callable/
		# Texture2D/节点引用）在释放前交还，析构时 GC 无 Godot 对象可碰。
	lua.do_string("""
for k in pairs(_G) do rawset(_G, k, nil) end
package.loaded = {}
collectgarbage("collect")
collectgarbage("collect")
return true
""")
	# **LuaState 是 RefCounted**：不能 lua.free()（实测 "Can't free a
	# RefCounted object" + segfault）。释放引用 → 引用计数归零 → 析构在
		# 本帧（安静上下文、全局已清空）运行，而不是在 Godot 关停阶段。
	lua = null
	print("[host] lua freed")

func _releaseLua() -> void:
	if _released or lua == null:
		return
	_released = true
	# ① 让 Lua 侧丢掉对宿主节点的引用（否则 GDScript 对象被 Lua 的 GC 卡住）
	#
	# **GDScript 没有 pcall** —— 我第一版误用了它，导致 host.gd 整个文件
	# parse error、压根没加载（于是「退出码变成 0」是假象：什么都没跑）。
	# LuaState.do_string 本身不抛异常（错误包在返回的 LuaError 里），
	# 所以直接调用即可。
	# **必须 rawset**：严格全局模式（jymain_adapter 的 _G 元表）对「未声明
	# 全局写」抛错 → sol2 panic（exit 127，实测 2026-11-28）。GODOT/__DISPATCH
	# 虽在 boot 时 rawset 过，但新 chunk 的写入仍被元表拦下。
	lua.do_string("rawset(_G, 'GODOT', nil) rawset(_G, '__DISPATCH', nil) rawset(_G, '_HOST_ARG', false)")
	# ② GDScript 侧的 Lua 表引用：**不能**用 lua.globals["GODOT"] = null 清 ——
	# 那走严格元表的 __newindex → sol2 panic（exit 127，实测）。Lua 侧的
	# rawset 已经清掉了。
	print("[host] lua released")

# ---- 供 Lua 读的"拉"式输入状态（engine-godot 的 input.mousePosition 用）----
func get_mouse_position_cached() -> Vector2:
	return _mouse_pos

func is_mouse_button_down(button: int) -> bool:
	return _mouse_down.get(button, false) == true

func get_touch_points() -> Array:
	var out := []
	for k in _touches:
		out.append({"id": k, "x": _touches[k].x, "y": _touches[k].y})
	return out


# ---------------------------------------------------------------------------
# 建筑深度排序（GDScript 版，**自己读地图文件**；Lua 只传路径，零搬运）
# ---------------------------------------------------------------------------
#
# Lua 版三重循环真机 465ms（切图 698ms 里最大的一块）。
# 让 Lua 拼 CSV 传 24849 格 ⇒ 搬运比算法还贵（793ms，净亏）。
# 这一版 GDScript **直接读 building/buildx/buildy 三个 .002 文件**
# （480×480 u16 平坦数组），按路径缓存；Lua 只传约 100 字节的路径+视口参数。
var _bs_cache: Dictionary = {}

func _bs_load_layer(path: String) -> PackedInt32Array:
	if _bs_cache.has(path):
		return _bs_cache[path]
	var out := PackedInt32Array()
	# CC.MMapFile 里是相对路径（"data/buildx.002"），FileAccess 需要 res:// 前缀
	var p := path
	if not (p.begins_with("res://") or p.begins_with("user://")
			or p.begins_with("content://") or p.begins_with("/")):
		p = "res://" + p
	var f := FileAccess.open(p, FileAccess.READ)
	if f == null:
		_bs_cache[path] = out
		return out
	var pba := f.get_buffer(f.get_length())
	f.close()
	var n := pba.size() / 2
	out.resize(n)
	for i in range(n):
		out[i] = pba.decode_s16(i * 2)
	_bs_cache[path] = out
	return out

## spec = "buildx路径|buildy路径|building路径|xmin,xmax,ymin,ymax,W|px,py,pic"
##
## 最后一节 px,py,pic 是**主角/船**：原版把主角临时写进建筑层参与同一份深度排序
## （拆出去单独画会导致「走到大山背后整块露出来」，commit 2c8a644 的回归）。
## GDScript 读的是**磁盘文件**，看不到 Lua 侧 `setTile` 写进内存的主角格 ——
## 所以必须由 Lua 把主角位置显式传进来，这里当作一个建筑格处理。
func _buildingsort_files(spec: String) -> String:
	var parts := spec.split("|")
	if parts.size() < 4:
		return ""
	var bx := _bs_load_layer(parts[0])
	var by := _bs_load_layer(parts[1])
	var bld := _bs_load_layer(parts[2])
	if bx.size() == 0 or by.size() == 0 or bld.size() == 0:
		return ""
	var vp := parts[3].split(",")
	if vp.size() < 5:
		return ""
	# 主角（可选）：px,py,pic —— 与 Lua 侧 setTile(x,y,3,x)/setTile(x,y,4,y) 等价
	var ppx := -1
	var ppy := -1
	var ppic := 0
	if parts.size() >= 5:
		var pp := parts[4].split(",")
		if pp.size() >= 3:
			ppx = int(pp[0])
			ppy = int(pp[1])
			ppic = int(pp[2])
	var xmin := int(vp[0])
	var xmax := int(vp[1])
	var ymin := int(vp[2])
	var ymax := int(vp[3])
	var W := int(vp[4])
	var lstX := PackedInt32Array(); lstX.resize(2000)
	var lstY := PackedInt32Array(); lstY.resize(2000)
	var lstN := PackedInt32Array(); lstN.resize(2000)
	var p := 0
	# **等距菱形裁剪**（2026-12-12 真机 profile）
	#
	# 传入的遍历范围是**正方形**（x±range, y±range），但等距投影下屏幕矩形
	# 对应的地图区域是**菱形**：|(i-x)-(j-y)| <= A 且 |(i-x)+(j-y)| <= B。
	#
	# 正方形 91×91 = 8281 格，菱形内只有 2*A*B = 2640 格 —— **68% 的格子
	# 是根本不可能被看见的**，却仍要跑 `idx = j*W+i` + 两次数组读 + 判断。
	#
	# `_buildingsort_files` 实测 34~52ms/帧，是全帧最大单项开销。
	# 在取数组**之前**做两次绝对值比较即可跳过，代价远小于省下的读取。
	#
	# 边界用 A/B 而不是更紧的值：宁可多留一格，也不能漏掉可见建筑
	# （漏了就是建筑不显示/遮挡错乱）。
	#
	# **裁剪必须保持「每一格都走完整的 dy 推进语义」**（2026-12-13 修）：
	#
	# `dy` 是原版 BuildingSort 的列内游标，旋转回看窗口 `for m = j-1, dy, -1`
	# 依赖它。把裁剪写成 `continue`（甚至 `dy = j + 1; continue`）都会改变
	# 后续旋转窗口的宽度 —— 实测同一栋建筑 2826/2828 在 buildList 里被追加
	# 了 2~4 份。
	#
	# 目前的取舍：**裁剪只用于「整列不可能可见」的快速跳过**（列级，而非格级），
	# 列内仍逐格执行完整语义。这样既有大部分性能收益，又不改变排序结果。
	var A_LIM: int = int(548.0 / 18.0) + 1
	var B_LIM: int = int(402.0 / 9.0) + 1
	for i in range(xmin, xmax + 1):
		var dy := ymin
		var d_i: int = i - ppx if ppx >= 0 else 0
		# 列级快速跳过：本列的格子全部满足 |u| > A_LIM 时才可整列跳过。
		# u = d_i - d_j，d_j ∈ [ymin-ppy, ymax-ppy]，取最接近 0 的那个端点。
		# |d_i - d_j| 的最小值 = 0 若区间跨过 d_i，否则为到最近端点的距离。
		if ppx >= 0 and A_LIM >= 0:
			var dj_lo: int = ymin - ppy
			var dj_hi: int = ymax - ppy
			var u_min := 0
			if d_i < dj_lo:
				u_min = dj_lo - d_i
			elif d_i > dj_hi:
				u_min = d_i - dj_hi
			if u_min > A_LIM:
				continue
		for j in range(ymin, ymax + 1):
			var idx := j * W + i
			if idx < 0 or idx >= bx.size():
				continue
			var ij3 := bx[idx]
			var ij4 := by[idx]
			# **主角格覆盖**：与 Lua 侧 setTile(x,y,3,x)/setTile(x,y,4,y) 同语义。
			# 不覆盖的话主角不在 buildList 里 → 大地图上「隐身」（2026-12-09 用户实测）。
			var isPlayer := (ppx >= 0 and i == ppx and j == ppy)
			# **主角格必须无条件纳入**（2026-12-12 round 45）
			#
			# 原实现把主角格改写成 ij3=ppx / ij4=ppy 之后**仍然走
			# `if ij3 != 0 and ij4 != 0` 这层判断** —— 而 bx/by 用 0
			# 表示「此格没有建筑」。主角站在地图第 0 列/第 0 行时
			# ppx 或 ppy 就是 0 ⇒ 条件不成立 ⇒ **主角被整格跳过 ⇒ 人物消失**；
			# 走开一步 ppx/ppy 变非零 ⇒ 又出现。
			#
			# 修法：主角格跳过这层判断，直接进入插入流程。
			if isPlayer:
				ij3 = ppx
				ij4 = ppy
			if isPlayer or (ij3 != 0 and ij4 != 0):
				# **先把「当前项」放进 p 槽，再做旋转**（2026-12-12 round 63 修复）
				#
				# 原版 C（mainmap.c:BuildingSort）：
				#     tmpBuild = Build[p-1];                      // 当前项
				#     memmove(&Build[k+1], &Build[k], ...);
				#     Build[k] = tmpBuild;
				# 即「把当前项旋转到 k 位置，k..p-2 整体右移」，**p 不变**。
				#
				# 这里原实现（本文件早期版本）把旋转写在「写入 p 槽之前」，
				# 取到的 `lstX[p]` 是**还没用过的空槽（恒为 0）** ——
				# 旋转后往 `k` 位置写进了 `(0,0,0)` 的脏项，同时当前项被丢弃。
				# 真机后果（第 62 轮 dump）：
				#     buildList 里出现 [8:0,0,n=0] [11:0,0,n=0]，
				#     而主角 (413,250,n=5030) **完全不在列表里** ⇒ 人物消失。
				#
				# 早期「修法：先写 p 槽再旋转」**本身就是错的** —— 见下方
				# 新注释：那种写法会让 k 循环把刚写进去的项当成已存在。
				if p >= lstX.size():
					var newCap := lstX.size() * 2
					lstX.resize(newCap)
					lstY.resize(newCap)
					lstN.resize(newCap)
				# **与 Lua 慢路径逐字同构的 seenbefore / 旋转语义**
				#
				# Lua（framework/map_render.lua:224-266）是：
				#   seenbefore = false
				#   for k = 0, p-1 do
				#       if buildList[k].x == ij3 and buildList[k].y == ij4 then
				#           seenbefore = true
				#           if k == p-1 then break end
				#           ...（回看 j-1..dy，满足条件就右旋 k..p）
				#           dy = j+1; break
				#       end
				#   end
				#   if not seenbefore then buildList[p] = {...}; p = p+1 end
				#
				# **关键**：`buildList[p]` 只在「没找到过」时才写入。原实现
				# 无条件先写 `lstX[p] = ij3` 再判定，于是 k 走到 p 附近时会
				# 把「自己刚写进去的那份」当成已存在（误判 seenbefore），
				# 旋转时又读回它 —— 同一栋建筑被追加进 2~4 份副本（实测
				# 2828 出现 4 次），多余的副本排在主角之后 → 屋顶盖住主角
				# 上半身；走一格换相对位置后遮挡恢复正确。
				var seenbefore := false
				for k in range(0, p):
					if lstX[k] == ij3 and lstY[k] == ij4:
						seenbefore = true
						if k == p - 1:
							break
						for m in range(j - 1, dy - 1, -1):
							var mi := m * W + i
							if mi < 0 or mi >= bx.size():
								break
							var im3 := bx[mi]
							var im4 := by[mi]
							if im3 != 0 and im4 != 0:
								if im3 != ij3 or im4 != ij4:
									if im3 != lstX[k] or im4 != lstY[k]:
										# 右旋 [k, p)：长度不变
										var tX := lstX[p]
										var tY := lstY[p]
										var tN := lstN[p]
										for t in range(p, k, -1):
											lstX[t] = lstX[t - 1]
											lstY[t] = lstY[t - 1]
											lstN[t] = lstN[t - 1]
										lstX[k] = tX
										lstY[k] = tY
										lstN[k] = tN
						# 只在旋转分支里推进 dy，与 Lua 逐字一致
						dy = j + 1
						break
				if not seenbefore:
					lstX[p] = ij3
					lstY[p] = ij4
					if isPlayer:
						lstN[p] = ppic * 2
					else:
						var bi := ij4 * W + ij3
						if bi >= 0 and bi < bld.size():
							lstN[p] = bld[bi]
						else:
							lstN[p] = 0
					p += 1
	var out := PackedStringArray()
	for k in range(0, p):
		out.append("%d,%d,%d" % [lstX[k], lstY[k], lstN[k]])
	return ",".join(out)

# ---------------------------------------------------------------------------
# 图集帧解码（sprite_atlas.decodeFrame 的 GDScript 版）
# ---------------------------------------------------------------------------
#
# **为什么**（2026-12-08 真机定位）：`warmup("main")` 390ms 里绝大部分是
# **642 种地形帧的首次 RLE 解码**（earth 461 种 + surface 181 种）。桌面实测
# 解 642 帧要 56ms，真机 ARM 无 JIT 约 7~10 倍 ⇒ 390~560ms。
#
# GDScript 解字节比 Lua 快 10~170 倍（第 14.29 轮：解 103 万 u16 只 9ms）。
# 输入仍是**文件路径**（零搬运），输出是 RGBA（PackedByteArray）。
#
# RLE 格式（与 framework/sprite_decoder.lua 的 decodeRLE 逐字一致）：
#   帧头 8 字节：w(u16) h(u16) xoff(i16) yoff(i16)
#   然后每行：count(u8)，接着 count 个 "trans(u8) solid(u8) c1..cSolid" 三元组
#   trans = 透明像素数，solid = 实心像素数，随后 solid 个调色板色号
var _atlas_cache: Dictionary = {}

func _atlas_frames(grpPath: String, idxPath: String) -> Array:
	var key := grpPath + "|" + idxPath
	if _atlas_cache.has(key):
		return _atlas_cache[key]
	var out := []
	var fi := FileAccess.open(_res(idxPath), FileAccess.READ)
	var fg := FileAccess.open(_res(grpPath), FileAccess.READ)
	if fi == null or fg == null:
		_atlas_cache[key] = out
		return out
	var idx := fi.get_buffer(fi.get_length())
	var grp := fg.get_buffer(fg.get_length())
	# offsets[0] = 0，随后每 4 字节一个小端 u32（钳制到 grp 长度）
	var offs := PackedInt32Array()
	offs.resize(idx.size() / 4 + 1)
	offs[0] = 0
	var grpLen := grp.size()
	var n := idx.size() / 4
	for i in range(n):
		var o := i * 4
		var v := int(idx[o]) | (int(idx[o + 1]) << 8) | (int(idx[o + 2]) << 16) | (int(idx[o + 3]) << 24)
		if v > grpLen:
			v = grpLen
		offs[i + 1] = v
	out = [grp, offs]
	_atlas_cache[key] = out
	return out

func _res(p: String) -> String:
	if p.begins_with("res://") or p.begins_with("user://") or p.begins_with("content://") or p.begins_with("/"):
		return p
	return "res://" + p

## 解一帧 RLE；返回 [w, h, xoff, yoff, PackedByteArray rgba]；失败返回空数组
## spec = "grpPath|idxPath|slot(0基)|palettePath"
func _decode_rle_frame(spec: String) -> Array:
	var p := spec.split("|")
	if p.size() < 4:
		return []
	var fa := _atlas_frames(p[0], p[1])
	if fa.size() < 2:
		return []
	var grp: PackedByteArray = fa[0]
	var offs: PackedInt32Array = fa[1]
	var slot := int(p[2])          # 0 基
	if slot < 0 or slot + 1 >= offs.size():
		return []
	var s := offs[slot]
	var e := offs[slot + 1]
	if e <= s or s < 0 or e > grp.size():
		return []
	# 调色板：256 × RGB
	var pal := PackedByteArray()
	pal.resize(256 * 3)
	var fc := FileAccess.open(_res(p[3]), FileAccess.READ)
	if fc == null:
		return []
	var col := fc.get_buffer(fc.get_length())
	fc.close()
	for i in range(min(256 * 3, col.size())):
		pal[i] = col[i]
	if e - s < 8:
		return []
	var w := int(grp[s]) | (int(grp[s + 1]) << 8)
	var h := int(grp[s + 2]) | (int(grp[s + 3]) << 8)
	var xoff := _s16(grp[s + 4] | (grp[s + 5] << 8))
	var yoff := _s16(grp[s + 6] | (grp[s + 7] << 8))
	if w <= 0 or h <= 0 or w > 4096 or h > 4096:
		return []
	var total := w * h * 4
	var rgba := PackedByteArray()
	rgba.resize(total)            # 默认全 0（透明）
	var pos := s + 8
	var outIdx := 0
	for y in range(h):
		if pos >= e:
			break
		var count := int(grp[pos])
		pos += 1
		var x := 0
		var consumed := 0
		while consumed < count and pos < e:
			var trans := int(grp[pos]); pos += 1; consumed += 1
			if trans > 0:
				outIdx += trans * 4
				x += trans
			if pos >= e:
				break
			var solid := int(grp[pos]); pos += 1; consumed += 1
			for _k in range(solid):
				if pos >= e:
					break
				var ci := int(grp[pos]); pos += 1; consumed += 1
				if outIdx + 3 < total:
					rgba[outIdx] = pal[ci * 3]
					rgba[outIdx + 1] = pal[ci * 3 + 1]
					rgba[outIdx + 2] = pal[ci * 3 + 2]
					rgba[outIdx + 3] = 255
				outIdx += 4
				x += 1
		# 行尾对齐
		if x < w:
			outIdx += (w - x) * 4
	if outIdx > total:
		rgba.resize(total)
	elif outIdx < total:
		rgba.resize(outIdx)
	return [w, h, xoff, yoff, rgba]

func _s16(v: int) -> int:
	if v > 32767:
		return v - 65536
	return v

## 主地图预热：返回可见区域用到的 picnum 列表（CSV）
## spec = "earthPath|surfacePath|W|H|x|y|MMapAddX|MMapAddY|XScale|YScale|Width|Height"
## 全部遍历在 GDScript 里做，Lua 只需对返回的 picnum 列表调 getHandle。
func _prewarm_picnums(spec: String) -> String:
	var p := spec.split("|")
	if p.size() < 12:
		return ""
	var earth := _bs_load_layer(p[0])
	var surface := _bs_load_layer(p[1])
	var W := int(p[2])
	var H := int(p[3])
	var px := int(p[4])
	var py := int(p[5])
	var addX := int(p[6])
	var addY := int(p[7])
	var xs := int(p[8])
	var ys := int(p[9])
	var cw := int(p[10])
	var ch := int(p[11])
	var halfW := cw / 2
	var halfH := ch / 2
	@warning_ignore("integer_division")
	var istart := (-halfW) / (2 * xs) - 1 - addX
	var iend := (cw - halfW) / (2 * xs) + 1 + addX
	var jstart := (-halfH) / (2 * ys) - 1
	var jend := (ch - halfH) / (2 * ys) + 1
	var seen := {}
	var out := PackedStringArray()
	var jmax := 2 * jend - 2 * jstart + addY
	for j in range(0, jmax + 1):
		var jh := j / 2
		var jpar := j % 2
		for i in range(istart, iend + 1):
			var i1 := i + jh + jstart
			var j1 := -i + jh + jpar + jstart
			var gx := px + i1
			var gy := py + j1
			if gx >= 0 and gx < W and gy >= 0 and gy < H:
				var idx := gy * W + gx
				if idx >= 0 and idx < earth.size():
					var v := earth[idx]
					if v > 0 and not seen.has(v):
						seen[v] = true
						out.append(str(v))
					var v1 := surface[idx]
					if v1 > 0 and not seen.has(v1):
						seen[v1] = true
						out.append(str(v1))
	return ",".join(out)
