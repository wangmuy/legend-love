extends Node2D

# 韦小宝菜单溢出取证宿主：boot 真实游戏 → do_file("res://engine-godot/probes/menu_probe.lua")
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
			return f(arg)
		end
	""")
	lua.do_string("package.path = 'res://?.lua;res://?/init.lua;' .. package.path")
	lua.do_file("res://engine-godot/boot_godot.lua")
	var ok: Variant = lua.do_string("return __DISPATCH_CALL('install', false)")
	print("[p] install=", ok)
	if typeof(ok) == TYPE_BOOL and ok == true:
		var r = lua.do_file("res://engine-godot/probes/menu_probe.lua")
		if r is LuaError:
			print("[p] mprobe ERR: ", r)
	get_tree().quit(0)
