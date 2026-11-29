extends Node2D
var lua: LuaState
func _ready() -> void:
	lua = LuaState.new()
	lua.open_libraries()
	var G: LuaTable = lua.do_string("return {}")
	G["host_node"] = self
	G["screen_w"] = 1024
	G["screen_h"] = 768
	lua.globals["GODOT"] = G
	lua.do_string("__DISPATCH={} function __DISPATCH_CALL(w,a) local f=__DISPATCH[w]; if f==nil then return '__NO__' end return f(a) end")
	lua.do_file("res://engine-godot/boot_godot.lua")
	lua.do_string("return __DISPATCH_CALL('prep', false)")
	var out = lua.do_string("""
local CC = rawget(_G, "CC") or {}
local B = require("engine-godot.godot_bridge")
local r = {}
r[1] = "HAL=" .. tostring(rawget(_G, "HORIZONTAL_ALIGNMENT_LEFT"))
r[2] = "FontName=" .. tostring(CC.FontName) .. " DefaultFont=" .. tostring(CC.DefaultFont)
local f = B.font(CC.FontName, CC.DefaultFont)
r[3] = "font class=" .. tostring(f and f:get_class())
local ok1, v1 = pcall(function() return f:get_string_size("名称", nil, -1, CC.DefaultFont) end)
r[4] = "size(nil) ok=" .. tostring(ok1) .. " v=" .. tostring(v1)
local ok2, v2 = pcall(function() return f:get_string_size("名称", 0, -1, CC.DefaultFont) end)
r[5] = "size(0) ok=" .. tostring(ok2) .. " v=" .. tostring(v2)
local EA = rawget(_G, "EngineAPI")
local ok3, v3 = pcall(EA.font.measureText, "名称", CC.DefaultFont, CC.FontName)
r[6] = "measureText ok=" .. tostring(ok3) .. " v=" .. tostring(v3)
local ok4, v4 = pcall(EA.font.measureText, "测试abc", 24, CC.FontName)
r[7] = "measureText24 ok=" .. tostring(ok4) .. " v=" .. tostring(v4)
local line = "倚天剑        12000"
local ok5, v5 = pcall(EA.font.measureText, line, CC.DefaultFont, CC.FontName)
r[8] = "measureLine ok=" .. tostring(ok5) .. " v=" .. tostring(v5)
return table.concat(r, "\\n")
""")
	print(out)
	get_tree().quit(0)
