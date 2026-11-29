# verify_mod_dir_desktop.gd —— 桌面端「真选一次目录 + 加载 MOD」的验证脚手架
#
# 做法：走**真实代码路径** EngineAPI.file.pickDirectory → framework/mod_dir 的
# ModDir.pick → ModDir.set/list → ModData.LoadIni。
# 唯一的"人工"部分是点 OK：Godot 内置 FileDialog 是场景内 Control，
# 这里用它的 public API（current_dir + get_ok_button().pressed）等价于玩家点选，
# 而不是绕过对话框直接调 ModDir.set —— 后者验证不到 pickDirectory 的接线。
#
# 用法：godot --path game -- --verify-mod-dir
extends Node2D

var _done := false

func _ready() -> void:
	if not OS.get_cmdline_user_args().has("--verify-mod-dir"):
		print("VERIFY|skip (pass --verify-mod-dir)")
		get_tree().quit(0)
		return
	var lua = LuaState.new()
	lua.open_libraries()
	var G: LuaTable = lua.do_string("return {}")
	G["host_node"] = self
	G["screen_w"] = 1024
	G["screen_h"] = 768
	lua.globals["GODOT"] = G

	# ① 装 EngineAPI（真实现，不是桩）
	var r = lua.do_string("""
		package.path = 'res://?.lua;res://?/init.lua;' .. package.path
		local EA = require('engine-godot.engine_godot')
		rawset(_G, 'EngineAPI', EA)
		return type(EA.file.pickDirectory) .. '|' .. tostring(EA.file.pickDirectory ~= nil)
	""")
	print("VERIFY|pickDirectory present = %s" % str(r))

	# ② 调 ModDir.pick（会真的弹内置 FileDialog）
	lua.globals["__PICK_RESULT"] = ""
	r = lua.do_string("""
		local ModDir = require('framework.mod_dir')
		local Settings = require('framework.settings')
		Settings.setStore(nil, nil)
		ModDir.define()
		ModDir.reset()
		ModDir.define()
		local okStart = ModDir.pick(function(ok, root, err, slug)
			rawset(_G, '__PICK_RESULT', string.format('ok=%s root=%s err=%s slug=%s',
				tostring(ok), tostring(root), tostring(err), tostring(slug)))
			print('VERIFY|pickcb| ' .. __PICK_RESULT)
		end)
		return tostring(okStart)
	""")
	print("VERIFY|pick started = %s" % str(r))

	# ③ 等 FileDialog 真的出现在场景树里，然后"点"到 mods 目录
	await get_tree().create_timer(0.6).timeout
	var dlg := _find_file_dialog(self)
	if dlg == null:
		print("VERIFY|FAIL: FileDialog 没有出现在场景树里")
		get_tree().quit(1)
		return
	print("VERIFY|dialog found: %s mode=%d access=%d native=%s" % [
		dlg.name, dlg.file_mode, dlg.access, str(dlg.use_native_dialog)])

	var target := ProjectSettings.globalize_path("res://mods")
	print("VERIFY|target dir = %s exists=%s" % [target, str(DirAccess.dir_exists_absolute(target))])
	# **只设 current_dir**：FILE_MODE_OPEN_DIR 下 OK 按钮 emit 的就是 current_dir。
	# 顺手设 current_path 会把 current_dir 顶回父目录（实测：root 变成 game/），
	# 这正是「选目录」与「选文件」语义不同的地方。
	dlg.current_dir = target
	await get_tree().create_timer(0.3).timeout

	# 等价于玩家点「确定」（FILE_MODE_OPEN_DIR 下会 emit dir_selected）
	dlg.get_ok_button().emit_signal("pressed")
	await get_tree().create_timer(0.8).timeout

	# ④ 用 pick 之后的结果去枚举 + 读 kysmod.ini（真实 MOD 内容）
	r = lua.do_string("""
		local ModDir = require('framework.mod_dir')
		local ModData = require('framework.mod_data')
		local out = {}
		out[#out+1] = 'root=' .. ModDir.get()
		local list = ModDir.list()
		out[#out+1] = 'slugs=' .. #list
		if #list > 0 then
			out[#out+1] = 'first=' .. list[1]
			out[#out+1] = 'last=' .. list[#list]
		end
		local slug = nil
		for _, s in ipairs(list) do if s == 'mingdong' then slug = s end end
		if slug == nil and #list > 0 then slug = list[1] end
		if slug ~= nil then
			ModData.SetActive(slug)
			out[#out+1] = 'active=' .. tostring(ModData.Active())
			local iniPath = ModDir.resolve(slug, 'data/kysmod.ini')
			out[#out+1] = 'ini=' .. tostring(iniPath)
			local parsed = ModData.LoadIni({ noApply = true })
			out[#out+1] = 'iniParsed=' .. tostring(parsed ~= nil)
			if parsed then
				-- ModIni 的键一律小写；原始 section 表挂在 parsed.raw
				local sys = (parsed.raw or {})['system'] or {}
				out[#out+1] = 'walk_speed=' .. tostring(sys['walk_speed'])
				local music = (parsed.raw or {})['music'] or {}
				out[#out+1] = 'volume=' .. tostring(music['volume'])
				local cfg = parsed.CONFIG or {}
				out[#out+1] = 'CONFIG.ResolutionX=' .. tostring(cfg['ResolutionX'])
			end
			-- 再验一次「MOD 的 data 文件确实走了 MOD 优先链」
			local resolved = ModData.Resolve('data/ranger.idx')
			out[#out+1] = 'Resolve(ranger.idx)=' .. tostring(resolved)
			ModData.SetActive(nil)
		end
		return table.concat(out, ' | ')
	""")
	print("VERIFY|after-pick| %s" % str(r))
	_done = true
	get_tree().quit(0)

func _find_file_dialog(n: Node) -> FileDialog:
	if n is FileDialog:
		return n
	for c in n.get_children():
		var f := _find_file_dialog(c)
		if f != null:
			return f
	return null
