# verify_mod_dir_android.gd —— Android 端「应用专属外部目录」真机验证脚手架
#
# 验证目标（真机 MI MAX 2 / Android 7.1 / API 25）：
#   ① 引擎给出的默认根是 /storage/emulated/0/Android/data/<pkg>/files/mods/
#   ② 该目录可枚举（ModDir.list 能列出玩家放进去的 MOD）
#   ③ 能读到 MOD 的 data/kysmod.ini（走 ModData.LoadIni 的真实链路）
#   ④ SAF 树 URI 根：`树URI#相对路径` 读写（若把 URI 塞进 user://content_uri.txt）
#
# 用法（ADB 安装后直接启动，无需参数）：
#   godot --path game res://engine-godot/tests/verify_mod_dir_android.tscn
#   adb logcat -d | grep 'VMOD|'
extends Node2D

func _ready() -> void:
	var lua = LuaState.new()
	lua.open_libraries()
	var G: LuaTable = lua.do_string("return {}")
	G["host_node"] = self
	G["screen_w"] = 1024
	G["screen_h"] = 768
	lua.globals["GODOT"] = G

	var r = lua.do_string("""
		package.path = 'res://?.lua;res://?/init.lua;' .. package.path
		local EA = require('engine-godot.engine_godot')
		rawset(_G, 'EngineAPI', EA)
		-- 关掉 debug.log 的文件落盘（Android 上写 res:// 会失败并刷日志）
		local ModDir = require('framework.mod_dir')
		local ModData = require('framework.mod_data')
		local Settings = require('framework.settings')
		local out = {}
		local function note(s) out[#out+1] = tostring(s) end

		-- 不注入 store：本次验证不需要持久化，避免 settings.ini 干扰
		Settings.setStore(nil, nil)
		ModDir.reset()
		ModDir.define()
		ModDir.reset()
		ModDir.define()

		note('platform=' .. tostring(EA.system and EA.system.getOS and EA.system.getOS()))
		note('defaultModsRoot=' .. tostring(EA.file.defaultModsRoot and EA.file.defaultModsRoot()))
		note('root=' .. ModDir.get())

		local list = ModDir.list()
		note('slugs=' .. #list)
		for i = 1, math.min(#list, 8) do note('  [' .. i .. '] ' .. list[i]) end

		-- 挑一个有 data/kysmod.ini 的 MOD 真读一次
		local hit = nil
		for _, s in ipairs(list) do
			local p = ModDir.resolve(s, 'data/kysmod.ini')
			if p and EA.file.exists(p) then hit = s break end
		end
		note('with-ini=' .. tostring(hit))
		if hit then
			ModData.SetActive(hit)
			local parsed = ModData.LoadIni({ noApply = true })
			note('iniParsed=' .. tostring(parsed ~= nil))
			if parsed then
				local sys = (parsed.raw or {})['system'] or {}
				note('walk_speed=' .. tostring(sys['walk_speed']))
			end
			local resolved = ModData.Resolve('data/ranger.idx')
			-- 测试用 MOD 里只放了 kysmod.ini（122M 的真 MOD 不适合做这个验证），
			-- 所以 ranger.idx 不存在 → ModData.Resolve 按设计**回退原版路径**。
			-- 先验证「MOD 优先候选指向 MOD 目录」，再验证回退到原版。
			local modPreferred = ModDir.resolve(hit, 'data/ranger.idx')
			note('modPreferred=' .. tostring(modPreferred))
			note('modPreferred startsWith-root=' ..
				tostring(modPreferred:sub(1, #ModDir.get()) == ModDir.get()))
			note('Resolve(ranger.idx)=' .. tostring(resolved))
			note('fallback-to-vanilla=' .. tostring(resolved == 'data/ranger.idx'))
			ModData.SetActive(nil)
		end

		-- SAF：若 user://content_uri.txt 存在则测 `树URI#相对路径` 读写
		if EA.file.exists('user://content_uri.txt') then
			local uri = (EA.file.read('user://content_uri.txt') or ''):gsub('%s+$', '')
			note('saf-uri=' .. uri)
			local root, slug = ModDir.splitUri(uri)
			note('saf-split=' .. tostring(root) .. '/' .. tostring(slug))
			local ini = ModDir.resolveAt(root, slug, 'data/kysmod.ini')
			note('saf-ini=' .. tostring(ini))
			note('saf-exists=' .. tostring(EA.file.exists(ini)))
			local body = EA.file.read(ini)
			note('saf-read=' .. tostring(body ~= nil) .. ' len=' .. tostring(body and #body or 0))
		end
		return table.concat(out, ' | ')
	""")
	print("VMOD| %s" % str(r))
	await get_tree().create_timer(0.5).timeout
	get_tree().quit(0)
