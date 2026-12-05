extends Node2D

# 真实玩家路径战斗取证
#
# **不伪造任何绘制状态**：像玩家一样启动 WarMainCoroutine，然后每若干帧
# 注入一个按键事件（走 InputManager 的真实队列），让它自己走完
# 「移动 → 攻击 → 选武功 → 选目标 → 出招动画」。
#
# 每帧记录：WAR.DrawMode / AnimPic / AnimEffect / 画面哈希。
# 判据：DrawMode 出现 4 且有多个不同 AnimPic 对应多个不同画面哈希 → 动画正常。

const KEY_FRAMES := 18
var lua: LuaState
var host: Node
var _frames := 0
var _ready_at := -1
var _started := false
var _rows: Array = []
var _injected := 0
var _last_combo := ""
var _changes := 0


func _ready() -> void:
	print("[Q] === 真实玩家路径取证 ===")


func _process(_d: float) -> void:
	_frames += 1
	if host == null:
		host = load("res://engine-godot/main.tscn").instantiate()
		add_child(host)
		return
	if host.lua == null:
		return
	if _frames == 5:
		_lua_str(LUA_BOOT)
		return
	if _ready_at < 0 and _frames > 20:
		if _lua_str("return type(rawget(_G,'__Q'))") == "function" \
				and _lua_str("return __Q()") == "5":
			_ready_at = _frames
			_lua_str("local EA=rawget(_G,'EngineAPI') rawset(_G,'__QTC',EA.map.tickClouds) EA.map.tickClouds=function() end return true")
			_lua_str(LUA_TRACE)
			_lua_str("rawset(_G,'__MTIMES',{}) return 'ok'")
			print("[Q] 战斗就绪（不冻结云以外的任何东西）")
		return
	if _ready_at < 0:
		return
	# 每 KEY_FRAMES 帧注入一个按键：回车 → 选「攻击」→ 选武功 → 选目标
	if (_frames - _ready_at) % KEY_FRAMES == 0:
		_injected += 1
		_lua_str(LUA_KEY)
		if _injected <= 12:
			print("[Q] 注入按键 %d, 状态=%s" % [_injected, _lua_str(LUA_STATE)])
	queue_redraw()


func _draw() -> void:
	var dm := _lua_str("return tostring(WAR and WAR.DrawMode)")
	var pic := _lua_str("return tostring(WAR and WAR.AnimPic)")
	var eft := _lua_str("return tostring(WAR and WAR.AnimEffect)")
	var img: Image = RenderingServer.texture_2d_get(
		RenderingServer.viewport_get_texture(get_viewport().get_viewport_rid()))
	var sig := -1
	var nonblack := -1
	if img != null:
		var acc := 0
		var nb := 0
		var tot := 0
		for y in range(320, 392):
			for x in range(490, 545):
				var c2 := img.get_pixel(x, y)
				acc = (acc * 131 + c2.r8 * 7 + c2.g8 * 11 + c2.b8 * 13) % 1000000007
		# 整屏非黑比例（每 8 像素抽样）
		for y in range(0, 768, 8):
			for x in range(0, 1024, 8):
				var c3 := img.get_pixel(x, y)
				tot += 1
				if c3.r8 > 20 or c3.g8 > 20 or c3.b8 > 20:
					nb += 1
		sig = acc
		nonblack = nb * 100 / max(1, tot)
	if _rows.size() < 400:
		_rows.append("%s|%s|%s|%d|%d" % [dm, pic, eft, sig, nonblack])
		# 只在 (DrawMode,AnimPic,Eft) 组合变化时打印 —— 否则同一动画帧会重复几十行
		var combo := "%s|%s|%s" % [dm, pic, eft]
		var hdl := _lua_str("local SA=require('framework.sprite_atlas') local W=rawget(_G,'WAR') if W==nil or W.AnimPic==nil then return '-' end local h=SA.getHandle(W.AnimType or 0, W.AnimPic) if h==nil then return 'NOHANDLE' end return string.format('%dx%d', h.w or -1, h.h or -1)")
		if combo != _last_combo:
			_last_combo = combo
			var tm := _lua_str("local t = rawget(_G,'__MTIMES') or {} return table.concat(t, ' ')")
			print("[Q] 变化 #%02d %s 哈希=%d | %s" % [_changes, combo, sig, tm])
			_changes += 1
	if _rows.size() == 400:
		_summary()


func _summary() -> void:
	var uniq := {}
	var animPics := {}
	var animSigs := {}
	for r in _rows:
		var p: PackedStringArray = str(r).split("|")
		uniq[p[3]] = true
		if p[0] == "4":
			animPics[p[1]] = true
			animSigs[p[3]] = true
	print("[Q] 总帧=%d 画面哈希种类=%d | DrawMode=4 的 AnimPic 数=%d, 其画面哈希种类=%d" % [
		_rows.size(), uniq.size(), animPics.size(), animSigs.size()])
	if animPics.size() >= 2 and animSigs.size() >= 2:
		print("[Q] ✔ 武功动画逐帧渲染正常")
	elif animPics.size() >= 2:
		print("[Q] ✘ AnimPic 在变但画面不变 → 动画没渲染")
	else:
		print("[Q] ? 没抓到足够的动画帧（战斗可能没走到出招）")
	get_tree().quit(0)


# 记录每次 SA.draw(档案>=4) 的完整参数
const LUA_TRACE := """
local SA = require('framework.sprite_atlas')
local o = SA.draw
rawset(_G, '__QT', {})
SA.draw = function(atlasId, picnum, x, y, flags, alpha)
	if atlasId >= 3 then
		local t = rawget(_G, '__QT')
		t[#t+1] = string.format('a%d/f%s@%s,%s', tostring(atlasId), tostring(picnum), tostring(x), tostring(y))
		if #t > 40 then table.remove(t, 1) end
	end
	return o(atlasId, picnum, x, y, flags, alpha)
end
return 'traced'
"""

const LUA_TEX := """
local SA = require('framework.sprite_atlas')
local out = {}
for _, f in ipairs({26, 28, 30, 32, 36, 40, 44, 48, 50}) do
	local h = SA.getHandle(4, f)
	if h ~= nil and h.tex ~= nil then
		local img = h.tex:get_image()
		if img ~= nil then
			local w, hh = img.get_width(), img.get_height()
			local ne, tot, sum = 0, 0, 0
			for yy = 0, hh - 1, 2 do
				for xx = 0, w - 1, 2 do
					local c = img.get_pixel(xx, yy)
					tot = tot + 1
					if c.a > 0.02 then
						ne = ne + 1
						sum = (sum * 131 + c.r8 * 7 + c.g8 * 11 + c.b8 * 13) % 1000000007
					end
				end
			end
			out[#out+1] = string.format('f%d %dx%d 不透明=%d%% 校验=%d', f, w, hh,
				ne * 100 / math.max(1, tot), sum)
		else
			out[#out+1] = string.format('f%d img=nil', f)
		end
	else
		out[#out+1] = string.format('f%d h=nil', f)
	end
end
return table.concat(out, ' || ')
"""

const LUA_BOOT := """
pcall(LoadRecord, 0)
pcall(function() require('framework.menu_async').clear() end)
require('framework.coroutine_scheduler').getInstance():create(function()
	return require('framework.war_async').WarMainCoroutine(20, 1)
end, 'q_b')
rawset(_G, '__Q', function()
	return tostring(require('framework.state_machine').getInstance():getCurrentState())
end)
return 'ok'
"""

const LUA_STATE := """
local W = rawget(_G, 'WAR')
if W == nil then return 'no WAR' end
return string.format('CurID=%s DrawMode=%s 回合=%s', tostring(W.CurID),
	tostring(W.DrawMode), tostring(W.WarRound))
"""

# 注入一个「确认」按键：走 InputManager 真实队列（不是直接改状态）
const LUA_KEY := """
local IM = require('framework.input_manager')
IM.enqueueKeyEvent(13)
return 'ok'
"""


func _lua_str(e: String) -> String:
	if host == null or host.lua == null:
		return ""
	return str(host.lua.do_string(e))
