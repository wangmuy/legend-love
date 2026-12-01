extends Node2D

const HostScript = preload("res://engine-godot/host.gd")

var host: Node
var result_lines: Array[String] = []

func _ready() -> void:
	host = HostScript.new()
	add_child(host)
	await wait_frames(3)
	if host == null or not host.get("_started"):
		print("[VERIFY-ANDROID] FAIL host did not start")
		get_tree().quit(2)
		return

	var setup = eval_lua("""
		local EA = rawget(_G, 'EngineAPI')
		local IM = require('framework.input_manager')
		local VP = require('framework.virtual_pad')
		local defaultEnabled = VP.isEnabled()
		VP.setEnabled(true)
		local originalEnqueue = IM.enqueueAction
		rawset(_G, '__ANDROID_TOUCH', {count = 0, repeats = 0, firstRepeat = false, badFields = 0})
		IM.enqueueAction = function(ev)
			if ev and ev.fromTouchPad then
				__ANDROID_TOUCH.count = __ANDROID_TOUCH.count + 1
				if ev.repeatEvent then
					__ANDROID_TOUCH.repeats = __ANDROID_TOUCH.repeats + 1
					__ANDROID_TOUCH.firstRepeat = true
				end
				if ev.source ~= 'key' or ev.keyCode == nil or ev.index == nil then
					__ANDROID_TOUCH.badFields = __ANDROID_TOUCH.badFields + 1
				end
			end
			return originalEnqueue(ev)
		end
		return tostring(EA.system.getOS()) .. '|' .. tostring(defaultEnabled) .. '|' ..
			tostring(EA.input.getCapabilities().touch)
	""")
	if setup is LuaError:
		print("[VERIFY-ANDROID] FAIL setup: ", setup)
		check(false, "setup", str(setup))
		finish(2)
		return
	var parts = str(setup).split("|")
	check(parts.size() == 3, "setup", str(setup))
	check(parts.size() < 2 or parts[0] != "Android" or parts[1] == "true", "android-default-virtual-pad", str(setup))
	check(parts.size() >= 3 and parts[2] == "true", "touch-capability", str(setup))

	var animation = eval_lua("""
		local EA = rawget(_G, 'EngineAPI')
		local GS = require('framework.game_states')
		local MenuAsync = require('framework.menu_async')
		local IM = require('framework.input_manager')
		local oldHasMenu = MenuAsync.hasActiveMenu
		local oldSubScene, oldX, oldY = JY.SubScene, JY.Base['人X1'], JY.Base['人Y1']
		local oldAnimation, oldPic = JY.AnimationState, JY.MyPic
		local oldScene, oldGetS, oldDtoSMap = JY.Scene[70], GetS, DtoSMap
		MenuAsync.hasActiveMenu = function() return false end
		IM.disableInput = true
		JY.SubScene = 70
		JY.Base['人X1'], JY.Base['人Y1'] = 20, 20
		JY.Scene[70] = {
			['出口X1'] = -1, ['出口Y1'] = -1, ['出口X2'] = -1, ['出口Y2'] = -1,
			['出口X3'] = -1, ['出口Y3'] = -1, ['出门音乐'] = -1, ['跳转场景'] = -1,
		}
		GetS = function() return -1 end
		DtoSMap = function() end
		JY.AnimationState = {
			active = true, id = -1, startFrame = 4, endFrame = 10,
			currentFrame = 0, frameDuration = 150,
			startTime = EA.time.getTime() - 1000,
		}
		local ok, err = pcall(GS.getHandler('GAME_SMAP').update, 1.0 / 10)
		local done = not JY.AnimationState.active
		local pic = JY.MyPic
		local wall = EA.time.getTime()
		local monotonic = EA.time.getTimeSeconds() * 1000
		JY.AnimationState, JY.MyPic = oldAnimation, oldPic
		JY.SubScene, JY.Base['人X1'], JY.Base['人Y1'] = oldSubScene, oldX, oldY
		JY.Scene[70], GetS, DtoSMap = oldScene, oldGetS, oldDtoSMap
		MenuAsync.hasActiveMenu = oldHasMenu
		if not ok then error(err) end
		return tostring(done) .. '|' .. tostring(pic) .. '|' .. tostring(math.abs(wall - monotonic))
	""")
	if animation is LuaError:
		print("[VERIFY-ANDROID] FAIL animation eval: ", animation)
		check(false, "animation-eval", str(animation))
		finish(2)
		return
	var anim = str(animation).split("|")
	check(anim.size() >= 2 and anim[0] == "true", "animation-long-frame-completes", str(animation))
	check(anim.size() >= 2 and anim[1] == "5.0", "animation-final-frame", str(animation))
	check(anim.size() >= 3 and float(anim[2]) < 50.0, "wall-clock-consistency", str(animation))

	var walking = eval_lua("""
		local SA = require('framework.sprite_anim')
		local AD = require('framework.animation_defs')
		local GH = require('framework.game_hooks')
		if not SA.getSequence('person.walk.up') then
			AD.defineAll({myStartPic = CC.MyStartPic, boatStartPic = CC.BoatStartPic, walkFps = 20})
		end
		local oldDir, oldH, oldSeq = JY.Base['人方向'], __walkAnimHandle, __walkAnimSeqId
		JY.Base['人方向'] = 0
		__walkAnimHandle, __walkAnimSeqId = nil, nil
		local started = GH.advanceWalkAnim()
		local frames, unique = {}, {}
		for step = 1, 5 do
			SA.update(0.06)
			local frame = GH.getMyPic()
			frames[#frames + 1] = tostring(frame)
			unique[frame] = true
		end
		local count = 0
		for _ in pairs(unique) do count = count + 1 end
		JY.Base['人方向'] = oldDir
		__walkAnimHandle, __walkAnimSeqId = oldH, oldSeq
		return tostring(started) .. '|' .. count .. '|' .. table.concat(frames, ',')
	""")
	var walk_parts = str(walking).split("|")
	check(walk_parts.size() == 3 and walk_parts[0] == "true" and int(walk_parts[1]) >= 3,
		"walk-frame-chain-advances", str(walking))

	eval_lua("__ANDROID_TOUCH.count = 0 __ANDROID_TOUCH.repeats = 0 __ANDROID_TOUCH.firstRepeat = false")
	var start_msec := Time.get_ticks_msec()
	var start_frame: int = host.get("_frame")
	send_touch(Vector2(150, 678), true, 0)
	await get_tree().create_timer(1.2).timeout
	send_touch(Vector2(150, 678), false, 0)
	await get_tree().create_timer(0.15).timeout
	var held = eval_lua("""
		return tostring(__ANDROID_TOUCH.count) .. '|' .. tostring(__ANDROID_TOUCH.repeats) .. '|' ..
			tostring(__ANDROID_TOUCH.firstRepeat) .. '|' .. tostring(__ANDROID_TOUCH.badFields)
	""")
	var counts = str(held).split("|")
	check(counts.size() == 4 and int(counts[0]) >= 5, "touch-hold-repeat", str(held))
	check(counts.size() == 4 and int(counts[1]) >= 4, "touch-repeat-events", str(held))
	check(counts.size() == 4 and counts[2] == "true", "touch-repeat-flag", str(held))
	check(counts.size() == 4 and int(counts[3]) == 0, "touch-action-fields", str(held))
	var released_count := int(eval_lua("return __ANDROID_TOUCH.count"))
	await get_tree().create_timer(0.15).timeout
	var after_release := int(eval_lua("return __ANDROID_TOUCH.count"))
	check(after_release == released_count, "touch-release-stops-repeat", str(after_release))

	eval_lua("__ANDROID_TOUCH.count = 0 __ANDROID_TOUCH.repeats = 0")
	send_touch(Vector2(235, 593), true, 1)
	await get_tree().create_timer(0.15).timeout
	send_touch(Vector2(235, 593), false, 1)
	await get_tree().create_timer(0.1).timeout
	var tap = str(eval_lua("return tostring(__ANDROID_TOUCH.count) .. '|' .. tostring(__ANDROID_TOUCH.repeats)"))
	var tap_parts = tap.split("|")
	check(tap_parts.size() == 2 and tap_parts[0] == "1" and tap_parts[1] == "0", "touch-repress-delay", tap)

	var direction_held := str(eval_lua("""
		local VP = require('framework.virtual_pad')
		local x, y = VP.buttonCenter(VP.getLayout()[1], EngineAPI.render.getWidth(), EngineAPI.render.getHeight())
		VP.update({{id = 99, x = x, y = y}}, EngineAPI.render.getWidth(), EngineAPI.render.getHeight(),
			EngineAPI.time.getTimeSeconds(), function() end)
		return tostring(VP.isHeld('ui.up'))
	"""))
	var direction_released := str(eval_lua("""
		local VP = require('framework.virtual_pad')
		VP.update({}, EngineAPI.render.getWidth(), EngineAPI.render.getHeight(),
			EngineAPI.time.getTimeSeconds(), function() end)
		return tostring(VP.isHeld('ui.up'))
	"""))
	check(direction_held == "true", "direction-held-state", direction_held)
	check(direction_released == "false", "direction-released-state", direction_released)

	var elapsed_ms := maxi(1, Time.get_ticks_msec() - start_msec)
	var frames: int = host.get("_frame") - start_frame
	result_lines.append("device=%s" % str(eval_lua("return EngineAPI.system.getOS()")))
	result_lines.append("viewport=%s" % str(get_viewport_rect().size))
	result_lines.append("heldMs=%d" % elapsed_ms)
	result_lines.append("holdFps=%.1f" % (float(frames) * 1000.0 / float(elapsed_ms)))
	result_lines.append("held=%s" % held)
	result_lines.append("walk=%s" % walking)
	result_lines.append("tap=%s" % tap)
	finish(0)

func send_touch(position: Vector2, pressed: bool, index: int) -> void:
	var event := InputEventScreenTouch.new()
	event.position = position
	event.pressed = pressed
	event.index = index
	host._input(event)

func eval_lua(expression: String):
	var result = host.lua.do_string(expression)
	if result is LuaError:
		print("[VERIFY-ANDROID] Lua error: ", result)
	return result

func check(ok: bool, name: String, detail: String) -> void:
	if ok:
		result_lines.append("PASS %s" % name)
	else:
		result_lines.append("FAIL %s (%s)" % [name, detail])
		print("[VERIFY-ANDROID] FAIL %s (%s)" % [name, detail])

func wait_frames(count: int) -> void:
	for frame_index in range(count):
		await get_tree().process_frame

func finish(exit_code: int) -> void:
	var fails := 0
	for line in result_lines:
		if line.begins_with("FAIL "):
			fails += 1
	for line in result_lines:
		print("[VERIFY-ANDROID] " + line)
	print("[VERIFY-ANDROID] PASS=%d FAIL=%d" % [result_lines.size() - fails, fails])
	set_process(false)
	host.set_process(false)
	eval_lua("return require('framework.boot').quit()")
	await wait_frames(3)
	if host != null:
		host.releaseLuaNow()
	host = null
	await wait_frames(6)
	get_tree().quit(exit_code if fails == 0 else 2)
