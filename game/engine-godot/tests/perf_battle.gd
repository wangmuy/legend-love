extends Node2D

# 战斗性能探针 —— **纯采样**，不伪造任何绘制
#
# 设计原则：之前的版本在探针自己的 `_draw()` 里直接调 `WarDrawMap(flag)`，
# 但 host.gd 的 `_draw()` 也在画同一帧。两次调用用了不同的 (x,y)/(v1,v2,v3)，
# 交替写入 `BattleCache.lastDrawSignature` → `stableFrames` 永远停在 1 →
# 缓存永不落定。**那个「稳定帧也不快」是探针自己制造的**，不是产品问题。
#
# 现在：探针只
#   ① 起一场战斗（和玩家路径一致：LoadRecord → WarMainCoroutine）
#   ② 每帧读 Performance 监视器 + 累加自己的 _process 间隔
#   ③ 按阶段打印 p50/p90/max 与 draw_calls/prim
#
# 真正的绘制由 host.gd 完成（Boot.draw → GAME_WMAP → WarDrawMap）。
#
# 用法：
#   桌面  godot --headless --path game --main-scene res://engine-godot/tests/perf_battle.tscn
#   真机  把 project.godot 的 run/main_scene 指到本场景后导出，adb logcat -s godot

const WARMUP := 60
const SAMPLE := 120

var lua: LuaState
var host: Node
var _frames := 0
var _phase := 0
var _mark := 0
var _samples: Array[float] = []
var _prims: Array[float] = []
var _dcls: Array[float] = []
var _ready_at := -1


func _ready() -> void:
	print("[BP] === 战斗性能探针启动 ===")
	host = load("res://engine-godot/main.tscn").instantiate()
	add_child(host)


func _process(delta: float) -> void:
	_frames += 1
	if host == null or host.lua == null:
		return

	if _frames == 5:
		print("[BP] OS=%s 渲染=%s viewport=%s" % [
			OS.get_name(), RenderingServer.get_current_rendering_method(),
			str(get_viewport().get_visible_rect().size)])
		Engine.max_fps = 0
		print("[BP] 起战斗: ", _lua_str(LUA_START))
		return

	if _ready_at < 0 and _frames > 20:
		if _lua_str("return type(rawget(_G,'__BP_state'))") == "function" \
				and _lua_str("return __BP_state()") == "5":
			_ready_at = _frames
			print("[BP] 已进入 GAME_WMAP（frame=%d）" % _frames)
		return
	if _ready_at < 0:
		return

	# 相位：0 预热 → 1 采样待机 → 完成
	if _phase == 0 and _frames >= _ready_at + WARMUP:
		_samples.clear()
		_prims.clear()
		_dcls.clear()
		_mark = _frames
		_phase = 1
		print("[BP] 开始采样（真实战斗待机帧，host 自己绘制）")
		return

	if _phase == 1:
		_samples.append(delta * 1000.0)
		_prims.append(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))
		_dcls.append(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
		# 尖峰帧当场记下缓存状态 —— 「为什么这一帧慢」的答案就在这里，
		# 事后再问已经晚了（状态每帧都在变）。
		if delta * 1000.0 > 20.0:
			print("[BP] 尖峰 f%d %.1fms prim=%.0f %s" % [
				_samples.size(), delta * 1000.0,
				Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME),
				_lua_str(LUA_CACHE_STATE)])
			# process 时间 vs 帧时间：process 大 = Lua 侧忙；process 小 = GPU/等待
			print("[BP]    frame=%.1fms process=%.2fms physics=%.2fms" % [
				delta * 1000.0,
				Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0,
				Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000.0])
		if _samples.size() >= SAMPLE:
			_report()
			# 存档真机截图作为证据（goal 要求「真机截图验证」）。
			# 必须等 frame_post_draw 才能拿到已渲染的 viewport 纹理。
			await RenderingServer.frame_post_draw
			var img: Image = get_viewport().get_texture().get_image()
			if img != null:
				img.save_png("user://battle_60fps.png")
				print("[BP] 截图: user://battle_60fps.png (%dx%d)" % [
					img.get_width(), img.get_height()])
			get_tree().quit(0)


func _report() -> void:
	var sorted := _samples.duplicate()
	sorted.sort()
	var n := sorted.size()
	var sum := 0.0
	for v in sorted:
		sum += v
	var avg := sum / float(n)
	var p50: float = sorted[int(n * 0.5)]
	var p90: float = sorted[int(min(n - 1, int(n * 0.9)))]
	var p99: float = sorted[int(min(n - 1, int(n * 0.99)))]
	print("[BP] ==== 战斗待机（真实帧，%d 帧）====" % n)
	print("[BP] avg=%.2fms p50=%.2fms p90=%.2fms p99=%.2fms max=%.2fms" % [
		avg, p50, p90, p99, sorted[n - 1]])
	print("[BP] fps avg=%.1f p50=%.1f p90=%.1f" % [
		1000.0 / max(0.01, avg), 1000.0 / max(0.01, p50), 1000.0 / max(0.01, p90)])
	# prim/draw_calls 的分布：缓存命中时应该很小且恒定
	var psum := 0.0
	for v in _prims:
		psum += v
	var dsum := 0.0
	for v in _dcls:
		dsum += v
	print("[BP] prim avg=%.0f max=%.0f   draw_calls avg=%.0f max=%.0f" % [
		psum / float(n), _prims.max(), dsum / float(n), _dcls.max()])
	# 超 20ms 的帧序号（周期性尖峰 = 用户感知的「卡」）
	# 尖峰在时间轴上的位置（不是排序后的位置）——「是不是只在开头」一眼看出
	var spikes: Array[int] = []
	for i in range(n):
		if _samples[i] > 20.0:
			spikes.append(i)
	print("[BP] >20ms 帧序号（时间轴）: %s" % str(spikes))
	# 去掉前 10 帧后的分布（= 稳态）
	var steady: Array[float] = []
	for i in range(10, n):
		steady.append(_samples[i])
	steady.sort()
	if steady.size() > 0:
		var sn := steady.size()
		var ssum := 0.0
		for v in steady:
			ssum += v
		print("[BP] 稳态（去掉前 10 帧，%d 帧）: avg=%.2f p50=%.2f p90=%.2f max=%.2f → fps=%.1f" % [
			sn, ssum / float(sn), steady[int(sn * 0.5)],
			steady[int(min(sn - 1, int(sn * 0.9)))], steady[sn - 1],
			1000.0 / max(0.01, steady[int(sn * 0.5)])])
	print("[BP] 缓存状态: ", _lua_str(LUA_CACHE_STATE))


# 当前活跃的协程名（尖峰时谁在跑）
const LUA_COROUTINES := """
local ok, sched = pcall(require, 'framework.coroutine_scheduler')
if not ok then return '?' end
local inst = sched.getInstance and sched.getInstance()
local list = inst and inst.coroutines
if type(list) ~= 'table' then return '?' end
local names = {}
for _, co in ipairs(list) do
	if type(co) == 'table' and co.name and co.isDone ~= true then
		names[#names + 1] = tostring(co.name)
	end
end
return '[' .. table.concat(names, ',') .. ']'
"""

const LUA_START := """
local ok = pcall(LoadRecord, 0)
pcall(function() require('framework.menu_async').clear() end)
local WA = require('framework.war_async')
local scheduler = require('framework.coroutine_scheduler').getInstance()
scheduler:create(function() return WA.WarMainCoroutine(20, 1) end, 'perf_battle')
rawset(_G, '__BP_state', function()
	return tostring(require('framework.state_machine').getInstance():getCurrentState())
end)
return 'load=' .. tostring(ok)
"""

# 只读：把 BattleCache / BattleGroundCache 的命中状态暴露出来
const LUA_CACHE_STATE := """
local EA = rawget(_G, 'EngineAPI')
local BC
for i = 1, 64 do
	local name, value = debug.getupvalue(EA.map.drawBattle, i)
	if name == nil then break end
	if name == 'BattleCache' then BC = value break end
end
local BG, BV
for i = 1, 64 do
	local name, value = debug.getupvalue(EA.map.drawBattle, i)
	if name == nil then break end
	if name == 'BattleGroundCache' then BG = value end
	if name == 'battleGroundVersion' then BV = value end
end
local function fmt(n, c, cur)
	if c == nil then return n .. '=nil' end
	return string.format('%s[dirty=%s last=%s tex=%s gpu=%s]', n,
		tostring(c.dirty), tostring(c.lastVersion),
		tostring(c.texture ~= nil), tostring(c.gpuActive))
end
return fmt('O', BC) .. ' ' .. fmt('G', BG) .. ' groundVer=' .. tostring(BV)
"""


func _lua_str(expr: String) -> String:
	if host == null or host.lua == null:
		return ""
	return str(host.lua.do_string(expr))
