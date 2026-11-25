# probe_saf.gd —— 临时探针（验证完就删）
#
# 目的：回答 Android 上「MOD 目录选择」的四个问题
#   ① DisplayServer.file_dialog_show(OPEN_DIR) 在 Android 能否返回 SAF 树 URI？
#   ② 拿到 URI 后 FileAccess / DirAccess 能否读写？
#   ③ Engine.get_singleton("AndroidRuntime") 是否可用（Java SAF 兜底）？
#   ④ OS.get_system_dir() 返回什么？/sdcard 绝对路径能否枚举？
#
# 用法：
#   godot --path game -- --probe            只跑非交互测试后退出
#   godot --path game -- --probe --dialog   额外弹出系统目录选择框（需要人工/脚本点击）
#
# 所有结论都用 `PROBE|` 前缀打印，便于 logcat / grep 提取。
extends Node2D

var _dialog_done := false
var _dialog_uri := ""
var _seen_content_uri := ""
var _quit_at := 0.0
var _want_dialog := false
var _dialog_opened := false

func _ready() -> void:
	var argv := OS.get_cmdline_user_args()
	# Android 导出版拿不到 -- 之后的用户参数（intent extras 会被剥离），
	# 所以真机上默认就跑完整流程（含弹框）。
	_want_dialog = argv.has("--dialog") or OS.has_feature("android")
	print("PROBE|start platform=%s os=%s ver=%s api=%s" % [
		OS.get_name(), OS.get_version(), OS.get_distribution_name(),
		_getprop("ro.build.version.sdk")])
	print("PROBE|engine=%s has_feature(android)=%s" % [
		Engine.get_version_info().get("string", "?"), str(OS.has_feature("android"))])

	_probe_dialog_capability()
	_probe_system_dirs()
	_probe_absolute_paths()
	_probe_android_runtime()
	_probe_lua_picker()

	if _want_dialog:
		print("PROBE|dialog: scheduling native OPEN_DIR dialog in 1.5s")
		_quit_at = 180.0
		await get_tree().create_timer(1.5).timeout
		_open_native_dir_dialog()
	else:
		_quit_at = 2.0

func _process(delta: float) -> void:
	_quit_at -= delta
	if _quit_at <= 0.0:
		print("PROBE|end")
		get_tree().quit(0)

# ---------------------------------------------------------------------------
# ① 原生对话框能力
# ---------------------------------------------------------------------------
func _probe_dialog_capability() -> void:
	var ds := DisplayServer
	print("PROBE|FEATURE_NATIVE_DIALOG_FILE=%s" % str(ds.has_feature(DisplayServer.FEATURE_NATIVE_DIALOG_FILE)))
	print("PROBE|FEATURE_NATIVE_DIALOG_FILE_EXTRA=%s" % str(ds.has_feature(DisplayServer.FEATURE_NATIVE_DIALOG_FILE_EXTRA)))
	print("PROBE|FILE_DIALOG_MODE_OPEN_DIR=%d MODE_OPEN_FILE=%d MODE_SAVE_FILE=%d" % [
		DisplayServer.FILE_DIALOG_MODE_OPEN_DIR,
		DisplayServer.FILE_DIALOG_MODE_OPEN_FILE,
		DisplayServer.FILE_DIALOG_MODE_SAVE_FILE])

func _open_native_dir_dialog() -> void:
	var start_dir := OS.get_system_dir(OS.SYSTEM_DIR_DOCUMENTS)
	print("PROBE|dialog: initial dir = %s" % start_dir)
	var cb := func(status: bool, paths: PackedStringArray, filter_index: int) -> void:
		_on_dialog_result(status, paths, filter_index)
	var err := DisplayServer.file_dialog_show(
		"选择 MOD 目录", start_dir, "", false,
		DisplayServer.FILE_DIALOG_MODE_OPEN_DIR, PackedStringArray(), Callable(cb))
	print("PROBE|dialog: file_dialog_show returned %d (%s)" % [err, error_string(err)])
	_dialog_opened = true

func _on_dialog_result(status: bool, paths: PackedStringArray, filter_index: int) -> void:
	_dialog_done = true
	print("PROBE|dialog: callback status=%s count=%d filter_index=%d" % [
		str(status), paths.size(), filter_index])
	for i in range(paths.size()):
		print("PROBE|dialog: path[%d]=%s" % [i, paths[i]])
	if paths.size() > 0:
		_dialog_uri = paths[0]
		_probe_uri_access(_dialog_uri)
	else:
		print("PROBE|dialog: no path returned (cancel or unsupported)")
	_quit_at = 3.0

# ---------------------------------------------------------------------------
# ② 拿到 URI 之后：FileAccess / DirAccess 实测
# ---------------------------------------------------------------------------
func _probe_uri_access(uri: String) -> void:
	print("PROBE|uri: raw=%s" % uri)
	var is_content := uri.begins_with("content://")
	print("PROBE|uri: is_content_uri=%s" % str(is_content))

	# (a) DirAccess 直接开树 URI
	var d := DirAccess.open(uri)
	print("PROBE|uri: DirAccess.open(uri)=%s" % ("<null>" if d == null else "OK"))
	if d != null:
		var entries := d.get_files() + d.get_directories()
		print("PROBE|uri: DirAccess entries=%d first=%s" % [
			entries.size(), entries[0] if entries.size() > 0 else "-"])
	print("PROBE|uri: DirAccess.dir_exists_absolute(uri)=%s" % str(DirAccess.dir_exists_absolute(uri)))

	# (b) 文档要求的 `treeUri#relative/path` 形态
	var ini := uri + "#data/kysmod.ini"
	print("PROBE|uri: FileAccess.file_exists(%s)=%s" % [ini, str(FileAccess.file_exists(ini))])
	var f := FileAccess.open(ini, FileAccess.READ)
	if f != null:
		var head := f.get_buffer(48).get_string_from_utf8()
		f.close()
		print("PROBE|uri: READ OK first 48 bytes=%s" % head.c_escape())
	else:
		print("PROBE|uri: READ FAIL err=%s" % error_string(FileAccess.get_open_error()))

	# (c) 目录枚举（Godot 4.7 的 SAF 目录支持到底如何）
	var sub_dir := uri + "#sound"
	var d2 := DirAccess.open(sub_dir)
	print("PROBE|uri: DirAccess.open(tree#sound)=%s" % ("<null>" if d2 == null else "OK"))

	# (d) 写：SAF 树 URI 下能否创建文件并读回
	var wpath := uri + "#probe_write.txt"
	var wf := FileAccess.open(wpath, FileAccess.WRITE)
	if wf != null:
		wf.store_string("probe-saf-ok")
		wf.close()
		var rf := FileAccess.open(wpath, FileAccess.READ)
		var back := rf.get_as_text() if rf != null else "<null>"
		if rf != null: rf.close()
		print("PROBE|uri: WRITE+READBACK=%s" % back)
	else:
		print("PROBE|uri: WRITE FAIL err=%s" % error_string(FileAccess.get_open_error()))

# ---------------------------------------------------------------------------
# ③ AndroidRuntime / JavaClassWrapper
# ---------------------------------------------------------------------------
func _probe_android_runtime() -> void:
	var ar := Engine.get_singleton("AndroidRuntime")
	print("PROBE|AndroidRuntime singleton=%s" % ("<null>" if ar == null else str(ar)))
	if ar != null:
		for m in ["getActivity", "getApplicationContext", "updatePersistableUriPermission", "createRunnableFromGodotCallable"]:
			print("PROBE|AndroidRuntime.%s=%s" % [m, str(ar.has_method(m))])
		var ctx = ar.call("getApplicationContext")
		print("PROBE|AndroidRuntime.context=%s" % ("<null>" if ctx == null else str(ctx)))
		var act = ar.call("getActivity")
		print("PROBE|AndroidRuntime.activity=%s" % ("<null>" if act == null else str(act)))
	# JavaClassWrapper 能否包 Android 类（②不行时的最后一条路）
	var jcw := Engine.get_singleton("JavaClassWrapper")
	print("PROBE|JavaClassWrapper singleton=%s" % ("<null>" if jcw == null else str(jcw)))
	if jcw != null:
		for cls in ["android.provider.DocumentsContract", "android.os.Environment", "java.io.File"]:
			var wrapped = jcw.call("wrap", cls)
			print("PROBE|JavaClassWrapper.wrap(%s)=%s" % [cls, "<null>" if wrapped == null else str(wrapped)])
		var ex = jcw.call("get_exception")
		print("PROBE|JavaClassWrapper.last_exception=%s" % ("<null>" if ex == null else str(ex)))

# ---------------------------------------------------------------------------
# ④ OS.get_system_dir / 绝对路径
# ---------------------------------------------------------------------------
func _probe_system_dirs() -> void:
	var names := {
		"DESKTOP": OS.SYSTEM_DIR_DESKTOP,
		"DCIM": OS.SYSTEM_DIR_DCIM,
		"DOCUMENTS": OS.SYSTEM_DIR_DOCUMENTS,
		"DOWNLOADS": OS.SYSTEM_DIR_DOWNLOADS,
		"PICTURES": OS.SYSTEM_DIR_PICTURES,
	}
	for n in names:
		var p := OS.get_system_dir(names[n])
		var p2 := OS.get_system_dir(names[n], false)
		print("PROBE|sysdir %s shared=%s app=%s" % [n, p, p2])
	print("PROBE|user_data_dir=%s" % OS.get_user_data_dir())
	print("PROBE|executable=%s" % OS.get_executable_path())

func _probe_absolute_paths() -> void:
	var candidates := ["/storage/emulated/0", "/sdcard", "/storage/emulated/0/JYMODS"]
	for p in candidates:
		var exists := DirAccess.dir_exists_absolute(p)
		var f_exists := FileAccess.file_exists(p)
		print("PROBE|abspath %s dir_exists=%s file_exists=%s" % [p, str(exists), str(f_exists)])
		var d := DirAccess.open(p)
		if d != null:
			var entries := d.get_files() + d.get_directories()
			print("PROBE|abspath %s list OK count=%d has_JYMODS=%s" % [
				p, entries.size(), str(entries.has("JYMODS"))])

func _getprop(name: String) -> String:
	if not OS.has_feature("android"):
		return "-"
	var out := []
	OS.execute("getprop", [name], out)
	return out[0].strip_edges() if out.size() > 0 else "?"

# ---------------------------------------------------------------------------
# Lua 侧：真实走 EngineAPI.file.pickDirectory（验证 impl/file.lua 的实现）
# ---------------------------------------------------------------------------
func _probe_lua_picker() -> void:
	if not _want_dialog:
		print("PROBE|lua: skipped (no --dialog)")
		return
	var lua = LuaState.new()
	lua.open_libraries()
	var G: LuaTable = lua.do_string("return {}")
	G["host_node"] = self
	G["screen_w"] = 1024
	G["screen_h"] = 768
	lua.globals["GODOT"] = G
	var code := """
		package.path = 'res://?.lua;res://?/init.lua;' .. package.path
		local bridge_mod = require('engine-godot.godot_bridge')
		local GODOT_TABLE = rawget(_G, 'GODOT')
		-- engine_godot 需要 Bridge；这里手工装配最小的一份
		local EA = require('engine-godot.engine_godot')
		rawset(_G, 'EngineAPI', EA)
		print('PROBE|lua: EngineAPI file.pickDirectory=' .. tostring(type(EA.file.pickDirectory)))
		if type(EA.file.pickDirectory) == 'function' then
			EA.file.pickDirectory(function(ok, path, err)
				print(string.format('PROBE|lua: picker callback ok=%s path=%s err=%s',
					tostring(ok), tostring(path), tostring(err)))
			end)
		end
	"""
	var r = lua.do_string(code)
	if r is LuaError:
		print("PROBE|lua: error=%s" % str(r))
	else:
		print("PROBE|lua: script done")
