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
		if _samples.size() >= SAMPLE:
			_report()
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
	var spikes: Array[int] = []
	for i in range(n):
		if sorted[i] > 20.0:
			spikes.append(i)
	print("[BP] >20ms 帧数=%d/%d" % [spikes.size(), n])
	print("[BP] 缓存状态: ", _lua_str(LUA_CACHE_STATE))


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
if not BC then return 'no BattleCache' end
return string.format('dirty=%s ver=%s last=%s stable=%s tex=%s gpu=%s',
	tostring(BC.dirty), tostring(BC.seenVersion), tostring(BC.lastVersion),
	tostring(BC.stableFrames), tostring(BC.texture ~= nil), tostring(BC.gpuActive))
"""


func _lua_str(expr: String) -> String:
	if host == null or host.lua == null:
		return ""
	return str(host.lua.do_string(expr))
