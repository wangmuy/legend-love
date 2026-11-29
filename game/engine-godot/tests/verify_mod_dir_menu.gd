# verify_mod_dir_menu.gd —— 系统菜单「MOD 目录」项的接线验证
#
# 分两段，各自验一件事（混在一起会互相掩盖）：
#   ① **菜单项与回调接线**：把 AsyncMessageBox / ModDir.pick 换成同步桩，
#      在真协程里跑 Menu_ModDir，确认「状态提示 → pick → 结果提示」三条都走到、
#      且最终 ModDir 的根被更新。这一段不依赖真实对话框，纯逻辑。
#   ② **真实 FileDialog**：由 verify_mod_dir_desktop.tscn 单独验证
#      （那里验的是 EngineAPI.file.pickDirectory 真的拉起内置对话框并回传路径）。
#
# 为什么不在一个脚本里"全自动点完"：消息框是异步 + 动画的，靠注入动作推进
# 既脆弱又与被测代码无关；拆开后每一段失败都能直接定位。
#
# 用法：godot --path game res://engine-godot/tests/verify_mod_dir_menu.tscn -- --verify-mod-dir-menu
extends Node2D

var _driving := false
var _lua: LuaState

func _ready() -> void:
	if not OS.get_cmdline_user_args().has("--verify-mod-dir-menu"):
		print("VMENU|skip")
		get_tree().quit(0)
		return
	await get_tree().process_frame
	print("VMENU|start")

	var lua = LuaState.new()
	lua.open_libraries()
	_lua = lua
	var G: LuaTable = lua.do_string("return {}")
	G["host_node"] = self
	G["screen_w"] = 1024
	G["screen_h"] = 768
	lua.globals["GODOT"] = G

	var r = lua.do_string("""
		package.path = 'res://?.lua;res://?/init.lua;' .. package.path
		local EA = require('engine-godot.engine_godot')
		rawset(_G, 'EngineAPI', EA)
		local Boot = require('framework.boot')
		return tostring(Boot.install({ quit = function() return true end }))
	""")
	print("VMENU|boot installed = %s" % str(r))
	await get_tree().create_timer(0.8).timeout

	# 菜单项文本（不依赖对话框）
	r = lua.do_string("""
		local ModDir = require('framework.mod_dir')
		local Settings = require('framework.settings')
		Settings.setStore(nil, nil)
		ModDir.reset(); ModDir.define(); ModDir.reset(); ModDir.define()
		return 'root=' .. ModDir.get() .. ' | label=' .. ModDir.rootLabel() ..
			' | itemText=MOD 目录    ' .. ModDir.rootLabel()
	""")
	print("VMENU|menu-item| %s" % str(r))

	# ① 接线验证：桩掉消息框与 pick，同步跑完 Menu_ModDir
	_driving = true
	r = lua.do_string("""
		rawset(_G, '__VMENU_LOG', {})
		local function logline(s) table.insert(__VMENU_LOG, tostring(s)) end

		-- 桩 1：消息框直接返回（不阻塞、不要动画）
		local AMB = require('framework.async_message_box')
		local realShow = AMB.ShowMessageCoroutine
		AMB.ShowMessageCoroutine = function(x, y, msg, color, size)
			logline('BOX|' .. tostring(msg):gsub('\\n', ' / '))
			return true
		end

		-- 桩 2：pick 立刻成功回调（模拟玩家选到 /sdcard/mymods）
		local ModDir = require('framework.mod_dir')
		local realPick = ModDir.pick
		ModDir.pick = function(cb)
			logline('PICK|started')
			cb(true, '/sdcard/mymods', nil, nil)
			return true
		end
		-- list 也桩掉：验证的是接线，不是真实文件系统
		local realList = ModDir.list
		ModDir.list = function() return { 'mingdong', 'Dragon' } end
		local realSet = ModDir.set
		ModDir.set = function(p)
			logline('SET|' .. tostring(p))
			return realSet(p)
		end

		local CoroutineScheduler = require('framework.coroutine_scheduler')
		local JyMainAsync = require('framework.jymain_async')
		local sched = CoroutineScheduler.getInstance()
		rawset(_G, '__VMENU_DONE', false)
		local id = sched:create(function()
			JyMainAsync.Menu_ModDir()
			rawset(_G, '__VMENU_DONE', true)
		end, 'vmenu')
		local ok, err = sched:start(id)

		-- 还原桩
		AMB.ShowMessageCoroutine = realShow
		ModDir.pick = realPick
		ModDir.list = realList
		ModDir.set = realSet

		return 'started=' .. tostring(ok) .. '/' .. tostring(err) ..
			' log=' .. table.concat(__VMENU_LOG, ' ;; ')
	""")
	print("VMENU|wiring| %s" % str(r))
	_driving = false

	await get_tree().create_timer(0.4).timeout
	r = lua.do_string("return tostring(rawget(_G, '__VMENU_DONE'))")
	print("VMENU|menu-done| %s" % str(r))
	get_tree().quit(0)
