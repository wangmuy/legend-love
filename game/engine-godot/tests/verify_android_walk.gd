extends Node2D

const HostScript = preload("res://engine-godot/host.gd")

var host: Node
var result_lines: Array[String] = []

func _ready() -> void:
	host = HostScript.new()
	add_child(host)
	await wait_frames(3)
	if host == null or not host.get("_started"):
		print("[VERIFY-WALK] FAIL host did not start")
		get_tree().quit(2)
		return

	var setup = eval_lua("""
		local EA = rawget(_G, 'EngineAPI')
		local IM = require('framework.input_manager')
		local VP = require('framework.virtual_pad')
		local MenuAsync = require('framework.menu_async')
		local EB = require('framework.event_bridge')
		MenuAsync.hasActiveMenu = function() return false end
		IM.disableInput = false
		VP.setEnabled(true)
		JY.SubScene = 70
		JY.Base['人X1'], JY.Base['人Y1'] = 20, 20
		JY.CurrentD = -1
		JY.AnimationState = {active = false}
		JY.Scene[70] = {
			['入口X'] = 20, ['入口Y'] = 20, ['进门音乐'] = -1,
			['出口X1'] = -1, ['出口Y1'] = -1, ['出口X2'] = -1, ['出口Y2'] = -1,
			['出口X3'] = -1, ['出口Y3'] = -1, ['出门音乐'] = -1, ['跳转场景'] = -1,
			D = {},
		}
		for i = 0, 10 do JY.Scene[70].D[i] = 0 end
		GetS = function() return -1 end
		DtoSMap = function() end
		EB.getInstance():switchState(GAME_SMAP, {showname = 0})
		for x = 0, 63 do
			for y = 0, 63 do
				for layer = 0, 5 do EA.map.setSceneTile(70, x, y, layer, 0) end
			end
		end
		JY.Base['人X1'], JY.Base['人Y1'] = 20, 20
		JY.MyPic = require('framework.game_hooks').getMyPicOr(JY.MyPic)
		return tostring(EB.getInstance():getCurrentState()) .. '|' .. tostring(JY.Base['人X1']) .. '|' .. tostring(JY.Base['人Y1'])
	""")
	if setup is LuaError:
		print("[VERIFY-WALK] FAIL setup: ", setup)
		check(false, "setup", str(setup))
		finish(2)
		return
	var setup_parts = str(setup).split("|")
	check(setup_parts.size() == 3 and setup_parts[1] == "20" and setup_parts[2] == "20",
		"open-scene-setup", str(setup))

	send_touch(Vector2(235, 593), true, 0)
	var start_ms := Time.get_ticks_msec()
	var start_frame: int = host.get("_frame")
	var last_ms := start_ms
	var intervals := PackedFloat64Array()
	var samples: Array[String] = []
	var unique_frames := {}
	while Time.get_ticks_msec() - start_ms < 2200:
		await get_tree().process_frame
		var now_ms := Time.get_ticks_msec()
		intervals.append(float(now_ms - last_ms) / 1000.0)
		last_ms = now_ms
		var sample := str(eval_lua("""
			return tostring(JY.MyPic) .. '|' .. tostring(JY.Base['人X1']) .. '|' .. tostring(JY.Base['人Y1'])
		"""))
		samples.append(sample)
		var parts := sample.split("|")
		if parts.size() == 3:
			unique_frames[parts[0]] = true
	send_touch(Vector2(235, 593), false, 0)
	var elapsed_ms := maxi(1, Time.get_ticks_msec() - start_ms)
	var frames: int = host.get("_frame") - start_frame
	var fps := float(frames) * 1000.0 / float(elapsed_ms)
	intervals.sort()
	var p90_ms := 0.0
	var max_ms := 0.0
	if not intervals.is_empty():
		p90_ms = intervals[mini(intervals.size() - 1, int(intervals.size() * 0.9))] * 1000.0
		max_ms = intervals[intervals.size() - 1] * 1000.0
	var final_sample := samples[samples.size() - 1] if not samples.is_empty() else "0|20|20"
	var final_parts := final_sample.split("|")
	var moved := 0
	if final_parts.size() == 3:
		moved = abs(int(final_parts[1]) - 20) + abs(int(final_parts[2]) - 20)
	check(unique_frames.size() >= 4, "walk-frames-alternate", str(unique_frames.size()))
	check(moved >= 3, "virtual-hold-moves-player", final_sample)
	check(fps >= 20.0, "walk-scene-fps", "%.1f" % fps)
	check(p90_ms < 100.0, "walk-frame-p90", "%.1fms" % p90_ms)
	result_lines.append("walkFps=%.1f" % fps)
	result_lines.append("walkP90Ms=%.1f" % p90_ms)
	result_lines.append("walkMaxMs=%.1f" % max_ms)
	result_lines.append("walkUniqueFrames=%d" % unique_frames.size())
	result_lines.append("walkMoved=%d" % moved)
	result_lines.append("walkFrames=%s" % ",".join(unique_frames.keys()))

	var animation = eval_lua("""
		local EA = rawget(_G, 'EngineAPI')
		JY.AnimationState = {
			active = true, id = -1, startFrame = 4, endFrame = 10,
			currentFrame = 0, frameDuration = 150,
			startTime = EA.time.getTime(),
		}
		return tostring(EA.time.getTime())
	""")
	var animation_start_ms := int(str(animation))
	var animation_done := false
	var animation_frames := {}
	var state := ""
	while Time.get_ticks_msec() - animation_start_ms < 1800:
		await get_tree().process_frame
		state = str(eval_lua("""
			return tostring(JY.AnimationState.active) .. '|' .. tostring(JY.MyPic)
		"""))
		var animation_parts := state.split("|")
		if animation_parts.size() == 2:
			animation_frames[animation_parts[1]] = true
			if animation_parts[0] == "false":
				animation_done = true
				break
	var animation_elapsed := Time.get_ticks_msec() - animation_start_ms
	check(animation_done, "event-animation-completes", state)
	check(animation_elapsed >= 500 and animation_elapsed <= 900,
		"event-animation-wall-clock", "%dms" % animation_elapsed)
	result_lines.append("eventAnimationMs=%d" % animation_elapsed)
	result_lines.append("eventAnimationFrames=%d" % animation_frames.size())

	await benchmark_cache_walk()

	var image := get_viewport().get_texture().get_image()
	if image != null and not image.is_empty():
		var nonblack := 0
		var total := 0
		for y in range(0, image.get_height(), 16):
			for x in range(0, image.get_width(), 16):
				total += 1
				if image.get_pixel(x, y).r + image.get_pixel(x, y).g + image.get_pixel(x, y).b > 0.05:
					nonblack += 1
		var ratio := float(nonblack) / float(maxi(1, total))
		check(ratio > 0.1, "walk-scene-nonblack", "%.3f" % ratio)
		result_lines.append("walkNonblack=%.3f" % ratio)
		image.save_png("user://verify_android_walk.png")
	else:
		check(false, "walk-scene-nonblack", "null image")
	result_lines.append("device=%s" % str(eval_lua("return EngineAPI.system.getOS()")))
	result_lines.append("viewport=%s" % str(get_viewport_rect().size))
	finish(0)

func benchmark_cache_walk() -> void:
	var reset = eval_lua("""
		CONFIG.SMapDynamicDirect = false
		require('framework.virtual_pad').reset()
		JY.Base['人X1'], JY.Base['人Y1'] = 20, 20
		JY.AnimationState = {active = false}
		EngineAPI.map._mapCacheReset()
		return tostring(JY.Base['人X1']) .. '|' .. tostring(JY.Base['人Y1'])
	""")
	check(not reset is LuaError, "cache-walk-reset", str(reset))
	send_touch(Vector2(235, 593), true, 0)
	var start_ms := Time.get_ticks_msec()
	var start_frame: int = host.get("_frame")
	var last_ms := start_ms
	var intervals := PackedFloat64Array()
	var unique_frames := {}
	var final_sample := "0|20|20"
	while Time.get_ticks_msec() - start_ms < 2200:
		await get_tree().process_frame
		var now_ms := Time.get_ticks_msec()
		intervals.append(float(now_ms - last_ms) / 1000.0)
		last_ms = now_ms
		final_sample = str(eval_lua("""
			return tostring(JY.MyPic) .. '|' .. tostring(JY.Base['人X1']) .. '|' .. tostring(JY.Base['人Y1'])
		"""))
		var parts := final_sample.split("|")
		if parts.size() == 3:
			unique_frames[parts[0]] = true
	send_touch(Vector2(235, 593), false, 0)
	var elapsed_ms := maxi(1, Time.get_ticks_msec() - start_ms)
	var frames: int = host.get("_frame") - start_frame
	var fps := float(frames) * 1000.0 / float(elapsed_ms)
	intervals.sort()
	var p90_ms := 0.0
	var max_ms := 0.0
	if not intervals.is_empty():
		p90_ms = intervals[mini(intervals.size() - 1, int(intervals.size() * 0.9))] * 1000.0
		max_ms = intervals[intervals.size() - 1] * 1000.0
	var parts := final_sample.split("|")
	var moved := 0
	if parts.size() == 3:
		moved = abs(int(parts[1]) - 20) + abs(int(parts[2]) - 20)
	check(unique_frames.size() >= 4, "cache-walk-frames-alternate", str(unique_frames.size()))
	check(moved >= 3, "cache-walk-moves-player", final_sample)
	result_lines.append("cacheWalkFps=%.1f" % fps)
	result_lines.append("cacheWalkP90Ms=%.1f" % p90_ms)
	result_lines.append("cacheWalkMaxMs=%.1f" % max_ms)
	result_lines.append("cacheWalkUniqueFrames=%d" % unique_frames.size())
	result_lines.append("cacheWalkMoved=%d" % moved)

func send_touch(position: Vector2, pressed: bool, index: int) -> void:
	var event := InputEventScreenTouch.new()
	event.position = position
	event.pressed = pressed
	event.index = index
	host._input(event)

func eval_lua(expression: String):
	var result = host.lua.do_string(expression)
	if result is LuaError:
		print("[VERIFY-WALK] Lua error: ", result)
	return result

func check(ok: bool, name: String, detail: String) -> void:
	if ok:
		result_lines.append("PASS %s" % name)
	else:
		result_lines.append("FAIL %s (%s)" % [name, detail])
		print("[VERIFY-WALK] FAIL %s (%s)" % [name, detail])

func wait_frames(count: int) -> void:
	for frame_index in range(count):
		await get_tree().process_frame

func finish(exit_code: int) -> void:
	var fails := 0
	for line in result_lines:
		if line.begins_with("FAIL "):
			fails += 1
	for line in result_lines:
		print("[VERIFY-WALK] " + line)
	print("[VERIFY-WALK] PASS=%d FAIL=%d" % [result_lines.size() - fails, fails])
	set_process(false)
	host.set_process(false)
	eval_lua("return require('framework.boot').quit()")
	await wait_frames(3)
	if host != null:
		host.releaseLuaNow()
	host = null
	await wait_frames(6)
	get_tree().quit(exit_code if fails == 0 else 2)
