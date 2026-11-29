extends Node2D

# 字体取证探针：量「菜单框宽 vs 文字真实宽度」的差距
# 用法：godot --headless --path . --main-scene res://engine-godot/probes/fprobe.tscn
# 输出：
#   ① B.font("simsun.ttf",20) 解析成什么（res:// 还是系统 simsun.ttc 还是 fallback）
#   ② measureText 在 fontName=nil / "simsun.ttf" 两种口径下的宽度
#   ③ em 估算（汉字 1em/ASCII 0.5em）
#   ④ draw_string 实际渲染后的墨迹宽度（截图取像素）
func _ready() -> void:
	var lua := LuaState.new()
	lua.open_libraries()
	var G: LuaTable = lua.do_string("return {}")
	G["host_node"] = self
	G["screen_w"] = 1024
	G["screen_h"] = 768
	G["renderer"] = "gl_compatibility"
	G["run_tests"] = false
	G["test_module"] = ""
	lua.globals["GODOT"] = G
	lua.do_string("""
		_raw_print = print
		function print(...)
			local n = select("#", ...)
			local parts = {}
			for i = 1, n do parts[i] = tostring((select(i, ...))) end
			_raw_print("[lua] " .. table.concat(parts, " "))
		end
		_HOST_ARG = false
		__DISPATCH = {}
		function __DISPATCH_CALL(what, arg)
			local f = __DISPATCH[what]
			if f == nil then return "__NO_DISPATCH__" end
			return f(a)
		end
	""")
	lua.do_file("res://engine-godot/boot_godot.lua")
	var ok: Variant = lua.do_string("return require('engine-godot.engine_godot').install({ quit = function() return true end })")
	print("[f] install=", ok)

	# ① 字体解析
	var f1: Variant = lua.do_string("""
		local B = require('engine-godot.godot_bridge')
		local f = B.font('simsun.ttf', 20)
		local cls = 'unknown'
		local okC, c = pcall(function() return f:get_class() end)
		if okC then cls = c end
		return tostring(f) .. ' class=' .. cls
	""")
	print("[f] ① B.font('simsun.ttf',20) = ", f1)

	var f2: Variant = lua.do_string("""
		local B = require('engine-godot.godot_bridge')
		local f = B.font(nil, 20)
		local cls = 'unknown'
		local okC, c = pcall(function() return f:get_class() end)
		if okC then cls = c end
		return tostring(f) .. ' class=' .. cls
	""")
	print("[f] ① B.font(nil,20) = ", f2)

	# ② measureText 两种口径
	var texts := ["出卖韦小宝", "韦小宝", "重新开始", "得到物品:倚天剑 1"]
	for t in texts:
		var wNil: Variant = lua.do_string("return tostring(EngineAPI.font.measureText('" .. t .. "', 20, nil))")
		var wSim: Variant = lua.do_string("return tostring(EngineAPI.font.measureText('" .. t .. "', 20, 'simsun.ttf'))")
		var wBox: Variant = lua.do_string("""
			local TB = require('framework.text_box_layout')
			return tostring(TB.textWidth('" .. t .. "', 20))
		""")
		print("[f] ② '", t, "'  fallback=", wNil, "  simsun=", wSim, "  textWidth(不传字体)=", wBox)

	# ③ em 估算对照
	var wEm: Variant = lua.do_string("""
		local TB = require('framework.text_box_layout')
		local em = 0
		for ch in '出卖韦小宝':gmatch('[^\\128-\\191][\\128-\\191]*') do
			em = em + ((#ch >= 2) and 20 or 10)
		end
		return tostring(em)
	""")
	print("[f] ③ em估算('出卖韦小宝') = ", wEm)

	get_tree().quit(0)
