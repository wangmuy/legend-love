extends Node2D

# 真机三场景帧率探针
#
# 覆盖与桌面 verify_desktop 同等：
#   ① 小场景 SMAP（新游戏场景 70）
#   ② 大地图 MMAP（把主角放到出口格，由游戏自身出口判定切图）
#   ③ 战斗 WMAP（起 WarMainCoroutine）
#
# **采样方式**：`await get_tree().process_frame` 逐帧取 `Time.get_ticks_usec()`
# 差值得真实渲染帧间隔 —— 与 verify_desktop.sample_frames 同构。
# 不能用 `_process(delta)`：delta 是逻辑帧间隔，与渲染帧不是一回事
# （实测 delta 均值 0.7ms，画面其实是 60fps）。
#
# 判据：p50 ≤ 16.8ms 且 p90 ≤ 20ms。
#
# 用法：主场景指向本场景后导出 APK，adb logcat -s godot | grep '\[SC\]'

const SAMPLE := 150
const HOST_SCENE := "res://engine-godot/main.tscn"

var lua: LuaState
var host: Node
var _frames := 0
var _done := false
var _results: Array = []


func _ready() -> void:
	print("[SC] === 三场景帧率探针 ===")
	host = load(HOST_SCENE).instantiate()
	add_child(host)
	_run()


const VK_RETURN := 13
const VK_DOWN := 1073741905


func _key(code: int) -> void:
	_lua_str("require('framework.input_manager').enqueueKeyEvent(%d) return 'ok'" % code)


func _wait_frames(n: int) -> void:
	for i in range(n):
		await get_tree().process_frame


func _lua_str(e: String) -> String:
	if host == null or host.lua == null:
		return ""
	return str(host.lua.do_string(e))


func _status() -> int:
	return int(_lua_str(LUA_STATUS))


func _lua_state() -> String:
	return _lua_str(LUA_STATE_LINE)


func _wait_until(expr: String, max_frames: int) -> bool:
	for i in range(max_frames):
		await get_tree().process_frame
		_frames += 1
		if host.lua == null:
			continue
		if str(host.lua.do_string(expr)) == "true":
			return true
	return false


func _sample(n: int, label: String) -> Dictionary:
	var ft: Array[float] = []
	var proc := 0.0
	var dc := 0.0
	var prim := 0.0
	# **先等几帧让场景稳定**（首帧有纹理上传/缓存构建）
	for i in range(10):
		await get_tree().process_frame
	var prev := Time.get_ticks_usec()
	var t0 := prev
	for i in range(n):
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		var ms := float(now - prev) / 1000.0
		ft.append(ms)
		if ms > 20.0:
			var pinfo := _lua_str(LUA_PHASE)
			print("[SC] 尖峰 #%d %.1fms proc=%.1f obj=%.0f prim=%.0f dc=%.0f %s | %s" % [
				i, ms,
				Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0,
				Performance.get_monitor(Performance.OBJECT_NODE_COUNT),
				Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME),
				Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME),
				pinfo, _lua_str(LUA_CACHE)])
		prev = now
		proc += Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
		dc += Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)
		prim += Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)
	var elapsed := float(prev - t0) / 1000.0
	ft.sort()
	var p50: float = ft[ft.size() / 2]
	var p90: float = ft[mini(ft.size() - 1, int(ft.size() * 0.9))]
	var mx: float = ft[ft.size() - 1]
	# **权威 FPS 用 Engine.get_frames_per_second()**：它由引擎按真实提交帧统计，
	# 不受「_process 循环次数」影响。前面 p50/p90 只作分布参考。
	var engine_fps: float = Engine.get_frames_per_second()
	var fps: float = engine_fps
	return {
		"label": label, "fps": fps, "p50raw": p50,
		"p50": p50, "p90": p90, "max": mx,
		"proc": proc / float(n), "dc": dc / float(n), "prim": prim / float(n),
		"state": _lua_state(),
	}


func _report(r: Dictionary) -> void:
	var ok: bool = r["p50"] <= 16.8 and r["p90"] <= 20.0
	print("[SC] ==== %s ====" % r["label"])
	print("[SC] fps=%.1f p50=%.2f p90=%.2f max=%.2f process=%.2f draw_calls=%.1f prim=%.0f %s" % [
		r["fps"], r["p50"], r["p90"], r["max"], r["proc"], r["dc"], r["prim"],
		"✔ 60fps" if ok else "✘ 未达 60fps"])
	print("[SC] state: %s" % r["state"])
	var img: Image = RenderingServer.texture_2d_get(
		RenderingServer.viewport_get_texture(get_viewport().get_viewport_rid()))
	if img != null:
		img.save_png("user://sc_%02d.png" % _results.size())
	_results.append("%s fps=%.1f p50=%.2f p90=%.2f max=%.2f prim=%.0f %s" % [
		r["label"], r["fps"], r["p50"], r["p90"], r["max"], r["prim"],
		"PASS" if ok else "**FAIL**"])


func _run() -> void:
	# 等 Boot 完成
	for i in range(120):
		await get_tree().process_frame
	print("[SC] boot: ", _lua_state())
	_lua_str("rawset(_G,'__SKIP_DYN',true) return 'ok'")
	print("[SC] *** 已跳过动态补画（二分定位用）***")

	# ---- ① SMAP ----
	print("[SC] 进小场景: ", _lua_str(LUA_BOOT_SMAP))
	var in_smap := await _wait_until("return tostring(JY and JY.Status == 4)", 600)
	print("[SC] SMAP 到达=%s state=%s" % [str(in_smap), _lua_state()])
	_report(await _sample(SAMPLE, "① 小场景 SMAP"))

	# ---- ② MMAP ----
	print("[SC] 去大地图: ", _lua_str(LUA_GOTO_MMAP))
	var in_mmap := await _wait_until("return tostring(JY and JY.Status == 2)", 900)
	print("[SC] MMAP 到达=%s state=%s" % [str(in_mmap), _lua_state()])
	if in_mmap:
		_report(await _sample(SAMPLE, "② 大地图 MMAP"))
	else:
		_results.append("② 大地图 MMAP 未到达（跳过）")

	# ---- ③ WMAP ----
	print("[SC] 起战斗: ", _lua_str(LUA_BATTLE))
	var in_wmap := await _wait_until("return tostring(JY and JY.Status == 5)", 900)
	print("[SC] WMAP 到达=%s state=%s" % [str(in_wmap), _lua_state()])
	if in_wmap:
		# **开着分段计时，让真实按键推进到出招动画**
		_lua_str("local sh=rawget(_G,'EngineAPI')._shared if sh then sh.dbgSeg={} end return 'ok'")
		var hit_anim := false
		for attempt in range(60):
			var dm := _lua_str("return tostring(WAR and WAR.DrawMode)")
			if dm == "4":
				hit_anim = true
				break
			# 交替 DOWN / RETURN：菜单默认「移动」，DOWN 一次切到「攻击」，
			# RETURN 确认；后续 RETURN 依次选武功、选目标
			if attempt % 2 == 0:
				_key(VK_DOWN)
			else:
				_key(VK_RETURN)
			await _wait_frames(8)
		print("[SC] 出招动画触发=%s" % str(hit_anim))
		_report(await _sample(SAMPLE, "③ 战斗 WMAP"))
		print("[SC] 分段: ", _lua_str(
			"local sh=rawget(_G,'EngineAPI')._shared local t=(sh and sh.dbgSeg) or {} "
			+ "local o={} for i=1,math.min(#t,8) do o[#o+1]=tostring(t[i]) end "
			+ "if #o == 0 then return '（无记录）' end "
			+ "return table.concat(o, ' | ')"))
	else:
		_results.append("③ 战斗 WMAP 未到达（跳过）")

	print("[SC] ==== 汇总 ====")
	for r in _results:
		print("[SC] ", r)
	get_tree().quit(0)


const LUA_RENDER := """
local out = {}
local P = Performance
out[#out+1] = string.format('prim=%d dc=%d obj=%d',
    P.get_monitor(P.RENDER_TOTAL_PRIMITIVES_IN_FRAME),
    P.get_monitor(P.RENDER_TOTAL_DRAW_CALLS_IN_FRAME),
    P.get_monitor(P.OBJECT_COUNT))
return table.concat(out, ' ')
"""

# 战斗阶段：区分"我方行动/敌方行动/动画中/空闲"
const LUA_PHASE := """
local W = rawget(_G, 'WAR')
if W == nil then return 'noWAR' end
local out = {}
out[#out+1] = 'CurID=' .. tostring(W.CurID)
local p = W.Person and W.Person[W.CurID]
if p then
    out[#out+1] = 'me=' .. tostring(p['我方'])
end
out[#out+1] = 'Busy=' .. tostring(W.Busy)
out[#out+1] = 'AnimPic=' .. tostring(W.AnimPic)
out[#out+1] = 'AnimEffect=' .. tostring(W.AnimEffect)
return table.concat(out, ' ')
"""

const LUA_CACHE := """
local out = {}
local W = rawget(_G, 'WAR')
out[#out+1] = 'DrawMode=' .. tostring(W and W.DrawMode)
local EA = rawget(_G, 'EngineAPI')
local c = EA and EA._shared and EA._shared.clip
if c ~= nil then
    out[#out+1] = string.format('clip=%d,%d %dx%d', c.x, c.y, c.w, c.h)
else
    out[#out+1] = 'clip=nil'
end
return table.concat(out, ' ')
"""

const LUA_STATUS := """
return tostring(JY and JY.Status or -1)
"""

const LUA_STATE_LINE := """
local out = {}
out[#out+1] = 'status=' .. tostring(JY and JY.Status)
out[#out+1] = 'sub=' .. tostring(JY and JY.SubScene)
if JY and JY.Base then
    out[#out+1] = 'xy=' .. tostring(JY.Base['人X1']) .. ',' .. tostring(JY.Base['人Y1'])
end
return table.concat(out, ' ')
"""

const LUA_BOOT_SMAP := """
pcall(LoadRecord, 0)
pcall(function()
    local MenuAsync = require('framework.menu_async')
    MenuAsync.clear()
end)
local EventBridge = require('framework.event_bridge')
local GameStates = require('framework.game_states')
JY.SubScene = CC.NewGameSceneID
JY.Base['人X1'] = CC.NewGameSceneX
JY.Base['人Y1'] = CC.NewGameSceneY
JY.Base['人方向'] = 0
JY.MyPic = 2501
JY.oldSMapX = -1
JY.oldSMapY = -1
EventBridge.getInstance():switchState(GameStates.getStateId('GAME_SMAP'))
return 'SubScene=' .. tostring(JY.SubScene)
"""

const LUA_GOTO_MMAP := """
local ok, r = pcall(function()
    local s = JY.Scene[JY.SubScene]
    if s == nil then return 'no scene' end
    for i = 1, 3 do
        local x, y = s['出口X' .. i], s['出口Y' .. i]
        if type(x) == 'number' and type(y) == 'number' and x > 0 and y > 0 then
            JY.Base['人X1'] = x
            JY.Base['人Y1'] = y
            return string.format('exit=(%d,%d)', x, y)
        end
    end
    return 'no exit'
end)
return tostring(r)
"""

const LUA_BATTLE := """
local ok, r = pcall(function()
    local WA = require('framework.war_async')
    local CS = require('framework.coroutine_scheduler')
    local sched = CS.getInstance()
    local co = sched:create(function()
        return WA.WarMainCoroutine(20, 1)
    end, 'sc_battle')
    sched:start(co)
    return 'ok'
end)
return tostring(r)
"""
