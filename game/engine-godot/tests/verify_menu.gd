extends Node2D

# verify_menu.gd —— 韦小宝商店菜单溢出取证：
#   用生产 main.tscn 宿主跑真实渲染帧，以 MenuAsync.ShowMenu 打开
#   instruct_64 同款菜单数据并截图。

const HOST_SCENE := "res://engine-godot/main.tscn"
const SHOT_DIR := "res://engine-godot/verify_shots"

var host: Node = null
var lua: LuaState = null
var frame := 0

func _ready() -> void:
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 60
	host = load(HOST_SCENE).instantiate()
	add_child(host)
	lua = host.lua
	if lua == null:
		push_error("[vmenu] host.lua null")
		get_tree().quit(1)
		return
	await wait(10)
	# optional: override font via --font <path> user arg
	var uargs := OS.get_cmdline_user_args()
	if uargs.has("--font"):
		var fp: String = uargs[uargs.find("--font") + 1]
		lua.do_string("local c = rawget(_G,'CONFIG') c.FontName = '" + fp + "' local cc = rawget(_G,'CC') if cc then cc.FontName = c.FontName end local B = require('engine-godot.godot_bridge') B.clearFontCache() return true")
		print("[vmenu] font override: ", fp)
	var r = lua.do_string("return (LoadRecord(0))")
	print("[vmenu] LoadRecord=", r)
	await wait(5)

	var info = lua.do_string("""
local CC = rawget(_G, 'CC')
local JY = rawget(_G, 'JY')
local CS = require('framework.coroutine_scheduler')
local EE = require('framework.event_executor')
JY.SubScene = 1
local co = CS:create(function() EE.oldCallEventCoroutine(938) end, "probe938")
CS:start(co, "start")
return 'event 938 started'
""")
	print("[vmenu] ", info)
	lua.do_string("""
local B = require('engine-godot.godot_bridge')
local EA = rawget(_G, 'EngineAPI')
local ofont = B.font
rawset(_G, '__fontLog', {})
B.font = function(name, size)
	local f = ofont(name, size)
	local cls = "?"
	pcall(function() cls = f:get_class() end)
	local ent = tostring(name) .. '|' .. tostring(size) .. ' -> ' .. cls
	local t = rawget(_G, '__fontLog')
	if t[#t] ~= ent then t[#t + 1] = ent end
	return f
end
local RT = EA.render
local otext = RT.text
RT.text = function(x, y, s, c, size, fname)
	local t = rawget(_G, '__fontLog')
	t[#t + 1] = 'TEXT size=' .. tostring(size) .. ' font=' .. tostring(fname) .. ' s=' .. tostring(s):sub(1, 8)
	return otext(x, y, s, c, size, fname)
end
return true
""")
	await wait(60)
	await shot("menu_shop_talk")
	# advance dialogue until menu appears
	for i in range(8):
		await press(KEY_ENTER)
		await wait(10)
		var m = lua_str("local MSM = require('framework.menu_state_machine') local mm = MSM.getInstance().activeMenu return mm and tostring(mm.w) or 'nil'")
		print("[vmenu] menu w after ", i, ": ", m)
		if m != "nil":
			break
	await wait(20)
	print("[vmenu] measure: ", lua_str("""
local MSM = require('framework.menu_state_machine')
local mm = MSM.getInstance().activeMenu
if not mm then return 'no menu' end
local B = require('engine-godot.godot_bridge')
local TBL = require('framework.text_box_layout')
local CC = rawget(_G,'CC')
local out = {'w=' .. tostring(mm.w) .. ' x1=' .. tostring(mm.x1) .. ' y1=' .. tostring(mm.y1) .. ' border=' .. tostring(CC.MenuBorderPixel) .. ' size=' .. tostring(mm.size)}
for i = 1, mm.newNumItem do
	local s = mm.newMenu[i][1]
	local ok, raw = pcall(B.measureText, s, mm.size, CC.FontName)
	out[#out+1] = '[' .. i .. '] len=' .. #s .. ' tbl=' .. string.format('%.1f', TBL.textWidth(s, mm.size)) .. ' raw=' .. (ok and string.format('%.1f', raw) or 'ERR:' .. tostring(raw))
end
return table.concat(out, ' ;; ')
"""))
	await shot("menu_shop")
	await press(KEY_DOWN)
	await wait(5)
	await shot("menu_shop_sel2")
	print("[vmenu] fontlog: ", lua_str("return table.concat(rawget(_G,'__fontLog') or {}, ' ;; ')"))
	lua.do_string("return require('framework.boot').quit()")
	await wait(3)
	get_tree().quit(0)

func lua_str(expr: String) -> String:
	var r = lua.do_string(expr)
	if r == null or r is LuaError:
		return "nil"
	return str(r)

func wait(n: int) -> void:
	for i in range(n):
		await get_tree().process_frame
		frame += 1

func press(keycode: int) -> void:
	var down := InputEventKey.new()
	down.keycode = keycode
	down.physical_keycode = keycode
	down.pressed = true
	get_viewport().push_input(down)
	await get_tree().process_frame
	var up := InputEventKey.new()
	up.keycode = keycode
	up.physical_keycode = keycode
	up.pressed = false
	get_viewport().push_input(up)
	await get_tree().process_frame

func shot(name: String) -> void:
	await RenderingServer.frame_post_draw
	var img: Image = get_viewport().get_texture().get_image()
	DirAccess.make_dir_recursive_absolute(SHOT_DIR)
	var err := img.save_png("%s/%s.png" % [SHOT_DIR, name])
	print("[vmenu] shot ", name, " err=", err, " size=", img.get_size())
