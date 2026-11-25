# probe_saf.gd —— 临时探针（验证完就删，结论见 engine-godot/README.md「MOD 目录」）
#
# 回答四件事：
#   ① DisplayServer.file_dialog_show(OPEN_DIR) 在 Android 能否拉起 SAF、能否拿到 URI
#   ② 拿到 URI 后 FileAccess / DirAccess 能否读写（`treeUri#相对路径` 形态）
#   ③ AndroidRuntime / JavaClassWrapper 能否调 Java（SAF 兜底 / 持久化 URI 权限）
#   ④ OS.get_system_dir() 返回什么；绝对路径 /storage/emulated/0 能否枚举、能否读写
#
# 用法：
#   godot --path game -- --probe              非交互项后退出
#   godot --path game -- --probe --dialog     额外弹系统目录选择框
#   Android ②：把树 URI 写进 user://content_uri.txt（adb/root），探针会用它测
#
# **Lua 侧也测一遍**：真正要落地的是 Lua（framework/mod_dir.lua + impl/file.lua），
# 所以 GDScript 能做的事必须在 Lua 里再确认一次。
extends Node2D

var _quit_at := 0.0
var _want_dialog := false

func _ready() -> void:
	var argv := OS.get_cmdline_user_args()
	_want_dialog = argv.has("--dialog") or OS.has_feature("android")
	print("PROBE|start platform=%s os=%s api=%s" % [
		OS.get_name(), OS.get_version(), _getprop("ro.build.version.sdk")])

	_probe_dialog_capability()
	_probe_system_dirs()
	_probe_absolute_paths()
	_probe_app_external_dir()
	_probe_android_runtime()
	_probe_uri_from_file()
	_probe_lua()

	if _want_dialog:
		print("PROBE|dialog: scheduling native OPEN_DIR dialog in 1.5s")
		_quit_at = 150.0
		await get_tree().create_timer(1.5).timeout
		_open_native_dir_dialog()
	else:
		_quit_at = 8.0

func _process(delta: float) -> void:
	_quit_at -= delta
	if _quit_at <= 0.0:
		print("PROBE|end")
		get_tree().quit(0)

# ---------------------------------------------------------------------------
# ① 原生对话框能力
# ---------------------------------------------------------------------------
func _probe_dialog_capability() -> void:
	print("PROBE|FEATURE_NATIVE_DIALOG_FILE=%s" % str(DisplayServer.has_feature(DisplayServer.FEATURE_NATIVE_DIALOG_FILE)))
	print("PROBE|FILE_DIALOG_MODE_OPEN_DIR=%d" % DisplayServer.FILE_DIALOG_MODE_OPEN_DIR)

func _open_native_dir_dialog() -> void:
	var start_dir := OS.get_system_dir(OS.SYSTEM_DIR_DOCUMENTS)
	var cb := func(status: bool, paths: PackedStringArray, filter_index: int) -> void:
		_on_dialog_result(status, paths, filter_index)
	var err := DisplayServer.file_dialog_show(
		"选择 MOD 目录", start_dir, "", false,
		DisplayServer.FILE_DIALOG_MODE_OPEN_DIR, PackedStringArray(), Callable(cb))
	print("PROBE|dialog: file_dialog_show returned %d (%s)" % [err, error_string(err)])

func _on_dialog_result(status: bool, paths: PackedStringArray, filter_index: int) -> void:
	print("PROBE|dialog: callback status=%s count=%d" % [str(status), paths.size()])
	for i in range(paths.size()):
		print("PROBE|dialog: path[%d]=%s" % [i, paths[i]])
	if paths.size() > 0:
		_probe_uri_access(paths[0])
	else:
		print("PROBE|dialog: no path returned (cancel or unsupported)")
	_quit_at = 5.0

# ---------------------------------------------------------------------------
# ② URI 读写
# ---------------------------------------------------------------------------
func _probe_uri_from_file() -> void:
	if not FileAccess.file_exists("user://content_uri.txt"):
		print("PROBE|uri: no user://content_uri.txt, skip")
		return
	var f := FileAccess.open("user://content_uri.txt", FileAccess.READ)
	var uri := f.get_as_text().strip_edges()
	f.close()
	print("PROBE|uri: from file = %s" % uri)
	_probe_uri_access(uri)

func _probe_uri_access(uri: String) -> void:
	print("PROBE|uri: raw=%s is_content=%s" % [uri, str(uri.begins_with("content://"))])
	print("PROBE|uri: dir_exists_absolute=%s" % str(DirAccess.dir_exists_absolute(uri)))
	print("PROBE|uri: file_exists(uri)=%s" % str(FileAccess.file_exists(uri)))
	_try_list(uri, "plain")
	_try_list(uri + "#mingdong", "hash-mingdong")
	_try_read(uri + "#mingdong/data/kysmod.ini", "hash-kysmod.ini")
	_try_write(uri + "#probe_write.txt", "hash-write")

func _try_read(path: String, label: String) -> void:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		print("PROBE|read %s: FAIL exists=%s err=%s" % [
			label, str(FileAccess.file_exists(path)), error_string(FileAccess.get_open_error())])
		return
	var data := f.get_buffer(48)
	f.close()
	print("PROBE|read %s: OK %s" % [label, data.get_string_from_utf8().c_escape()])

func _try_list(path: String, label: String) -> void:
	var d := DirAccess.open(path)
	if d == null:
		print("PROBE|list %s: FAIL (null)" % label)
		return
	var names := d.get_files() + d.get_directories()
	print("PROBE|list %s: OK count=%d items=%s" % [label, names.size(), str(names.slice(0, 5))])

func _try_write(path: String, label: String) -> void:
	var w := FileAccess.open(path, FileAccess.WRITE)
	if w == null:
		print("PROBE|write %s: FAIL err=%s" % [label, error_string(FileAccess.get_open_error())])
		return
	w.store_string("probe-saf-ok")
	w.close()
	var r := FileAccess.open(path, FileAccess.READ)
	var back := r.get_as_text() if r != null else "<null>"
	if r != null:
		r.close()
	print("PROBE|write %s: OK readback=%s" % [label, back])

# ---------------------------------------------------------------------------
# ③ AndroidRuntime / JavaClassWrapper
# ---------------------------------------------------------------------------
func _probe_android_runtime() -> void:
	var ar := Engine.get_singleton("AndroidRuntime")
	print("PROBE|AndroidRuntime=%s" % ("<null>" if ar == null else str(ar)))
	if ar != null:
		print("PROBE|AndroidRuntime.context=%s" % str(ar.call("getApplicationContext")))
		print("PROBE|AndroidRuntime.activity=%s" % str(ar.call("getActivity")))

# ---------------------------------------------------------------------------
# ④ OS.get_system_dir / 绝对路径
# ---------------------------------------------------------------------------
func _probe_system_dirs() -> void:
	var names := {
		"DESKTOP": OS.SYSTEM_DIR_DESKTOP,
		"DOCUMENTS": OS.SYSTEM_DIR_DOCUMENTS,
		"DOWNLOADS": OS.SYSTEM_DIR_DOWNLOADS,
	}
	for n in names:
		print("PROBE|sysdir %s shared=%s app=%s" % [
			n, OS.get_system_dir(names[n]), OS.get_system_dir(names[n], false)])
	print("PROBE|user_data_dir=%s" % OS.get_user_data_dir())

func _probe_absolute_paths() -> void:
	for p in ["/storage/emulated/0", "/storage/emulated/0/JYMODS"]:
		print("PROBE|abspath %s dir_exists=%s" % [p, str(DirAccess.dir_exists_absolute(p))])
		_try_list(p, "abs " + p)
		_try_read(p + "/JYMODS/mingdong/data/kysmod.ini", "abs " + p + "/JYMODS/...")
	_try_write("/storage/emulated/0/JYMODS/probe_abs.txt", "abs-write")

# 应用专属外部目录（Android 4.4+ 免权限；adb / 文件管理器都能放文件）
func _probe_app_external_dir() -> void:
	var base := OS.get_system_dir(OS.SYSTEM_DIR_DOCUMENTS, false)
	var appFiles := base.get_base_dir()
	var dirs := []
	if appFiles != "":
		dirs.append(appFiles + "/mods")
	dirs.append("user://mods")
	for p in dirs:
		print("PROBE|appdir %s dir_exists=%s" % [p, str(DirAccess.dir_exists_absolute(p))])
		DirAccess.make_dir_recursive_absolute(p)
		_try_write(p + "/probe.txt", p + "/probe.txt")
		_try_list(p, p)

# ---------------------------------------------------------------------------
# ⑤ 同一批能力在 **Lua** 里再验证一次（真正落地的语言）
# ---------------------------------------------------------------------------
func _probe_lua() -> void:
	var lua = LuaState.new()
	lua.open_libraries()
	var G: LuaTable = lua.do_string("return {}")
	G["host_node"] = self
	G["screen_w"] = 1024
	G["screen_h"] = 768
	lua.globals["GODOT"] = G
	-- 桌面弹系统对话框是**模态**的，会卡住主线程 → 只在 Android 上真调
	lua.globals["__PROBE_ALLOW_DIALOG"] = OS.has_feature("android")
	var r = lua.do_string("""
		package.path = 'res://?.lua;res://?/init.lua;' .. package.path
		local out = {}
		local function note(s) out[#out+1] = tostring(s) end
		local DS = load('return DisplayServer')()
		local FA = load('return FileAccess')()
		local DA = load('return DirAccess')()
		local PSA = load('return PackedStringArray')()
		-- Callable 构造（lua-gdextension 0.8.1+ 支持 Callable(function)）
		local okCb, cb = pcall(function() return Callable(function(...) end) end)
		note('Callable=' .. tostring(okCb))
		-- PackedStringArray 构造：必须 PSA()，PSA:new() 不存在
		local okPsa, psa = pcall(function() return PSA() end)
		note('PSA()=' .. tostring(okPsa))
		-- file_dialog_show 的 Lua 调用形态（仅 Android：桌面是模态框）
		if okCb and okPsa and rawget(_G, '__PROBE_ALLOW_DIALOG') == true then
			local okFd, ret = pcall(function()
				return DS:file_dialog_show('probe', '', '', false,
					DS.FILE_DIALOG_MODE_OPEN_DIR, psa, cb)
			end)
			note('file_dialog_show=' .. tostring(okFd) .. '/' .. tostring(ret))
		else
			note('file_dialog_show=skipped')
		end
		-- Engine:get_singleton 在 Lua 里
		local EN = load('return Engine')()
		local okAr, ar = pcall(function() return EN:get_singleton('AndroidRuntime') end)
		note('AndroidRuntime=' .. tostring(okAr) .. '/' .. tostring(ar))
		if okAr and ar ~= nil then
			local okPersist, pr = pcall(function()
				return ar:updatePersistableUriPermission(
					'content://com.android.externalstorage.documents/tree/primary%3AJYMODS', false)
			end)
			note('updatePersistableUriPermission=' .. tostring(okPersist) .. '/' .. tostring(pr))
		end
		-- FILE 探测走 EngineAPI.file（contract），确认 resolvePath 拒绝 content:// 的现状
		local EA = require('engine-godot.engine_godot')
		rawset(_G, 'EngineAPI', EA)
		local uri = 'content://com.android.externalstorage.documents/tree/primary%3AJYMODS'
		local okE, e = pcall(function() return EA.file.exists(uri .. '#data/kysmod.ini') end)
		note('EngineAPI.file.exists=' .. tostring(okE) .. '/' .. tostring(e))
		local okL, l = pcall(function() return EA.file.listDirectory(uri) end)
		note('EngineAPI.file.listDirectory=' .. tostring(okL) .. '/' .. tostring(l and #l or 'nil'))
		-- DirAccess 在 Lua 里对绝对路径枚举（应为 0，见 GDScript 结论）
		local okAbs, n = pcall(function()
			local d = DA:open('/storage/emulated/0')
			if d == nil then return 'null' end
			return #d:get_files() + #d:get_directories()
		end)
		note('DirAccess luaside /storage/emulated/0=' .. tostring(okAbs) .. '/' .. tostring(n))
		return table.concat(out, ' | ')
	""")
	print("PROBE|lua: %s" % str(r))
