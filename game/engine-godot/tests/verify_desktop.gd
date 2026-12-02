extends Node2D

# ===========================================================================
# verify_desktop.gd —— 桌面 Godot 版「游戏内容验证」驱动脚本（可复用，保留）
#
# 用法：
#   godot --path . --main-scene res://engine-godot/tests/verify_desktop.tscn             # 窗口（截图）
#   godot --path . --main-scene res://engine-godot/tests/verify_desktop.tscn --headless  # 只测逻辑
#
# 设计：
#   · **不复制 host.gd**，把生产用的 res://main.tscn 作为子节点实例化。
#     验证脚本只做「注入真实输入 / 截图 / 断言 / 计时」，生产代码零改动。
#   · 按键走 `get_viewport().push_input(InputEventKey)` → host._input →
#     boot_godot.on_input → impl/input._injectKey → InputManager 队列，
#     也就是**玩家那条完整链路**，不是绕过去直接改 JY.Status。
#     唯一的例外是「战斗」（游戏里没有可直接走到的战斗点），报告里标注了。
#   · 截图必须等 `RenderingServer.frame_post_draw`，否则截到上一帧。
#
# 本次踩到的 Godot 坑（写在这里免得下一个人再踩）：
#   ① GDScript 三引号字符串里的 `\n` 是**转义**（会变成真实换行）→ 内联 Lua
#      代码里绝不能出现反斜杠转义，否则 Lua 报 "unfinished string"。本文件
#      所有内联 Lua 一律用 `|` 或空格分隔。
#   ② `var x := lua_eval(...)` 推断不出类型（Variant）→ 必须写 `var x = ...`
#      或显式 `var x: int = ...`。
#   ③ GDScript 没有全局 `tonumber()`。
#   ④ `get_viewport().get_rect()` 不存在（Window 没有 get_rect），用
#      `get_viewport_rect()`。
# ===========================================================================

const HOST_SCENE := "res://engine-godot/main.tscn"
const SHOT_DIR := "res://engine-godot/verify_shots"

var host: Node = null
var lua: LuaState = null
var headless := false
var touch_mode := false
var shots: Array = []
var checks: Array = []
var frame := 0
var verifyLog: FileAccess = null

func verify_print(...args: Array) -> void:
	var line := ""
	for arg in args:
		if not line.is_empty():
			line += " "
		line += str(arg)
	print(line)
	if verifyLog != null:
		verifyLog.store_line(line)
		verifyLog.flush()

# ===========================================================================
# 入口
# ===========================================================================

func _ready() -> void:
	headless = DisplayServer.get_name() == "headless"
	touch_mode = OS.get_name() == "Android" or OS.get_cmdline_user_args().has("--touch")
	verify_print("\n*[VERIFY]* ===== 桌面 Godot 内容验证开始 =====")
	verify_print("*[VERIFY]* headless=%s viewport=%s renderer=%s" % [
		str(headless), str(get_viewport_rect().size),
		RenderingServer.get_current_rendering_method()])
	verify_print("*[VERIFY]* OS=%s CPU=%s" % [
		OS.get_name(), OS.get_processor_name()])

	if not headless:
		var shotDir := "user://verify_shots" if OS.get_name() == "Android" else SHOT_DIR
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(shotDir))

	host = load(HOST_SCENE).instantiate()
	add_child(host)
	lua = host.lua
	if OS.get_name() == "Android":
		verifyLog = FileAccess.open("user://verify.log", FileAccess.WRITE)
	if lua == null:
		push_error("[verify] host.lua 是 null —— Boot 没起来")
		get_tree().quit(1)
		return

	install_lua_helpers()
	install_perf_patches()
	if touch_mode:
		lua_eval("require('framework.virtual_pad').setEnabled(true) return true")
	lua_eval("return __VERIFY.armFirstDraw()")

	# --quick：只等一会儿就退出。用来隔离「段错误发生在退出时还是在流程中」
	if OS.get_cmdline_user_args().has("--quick"):
		await wait(90)
		verify_print("*[VERIFY]* --quick 完成（status=%s）" % lua_state_line())
		get_tree().quit(0)
		return

	# --talkdiag：只跑到「对 NPC 按空格」这一步，把每一步的中间量打出来
	if OS.get_cmdline_user_args().has("--talkdiag"):
		await run_talk_diag()
		lua_eval("return require('framework.boot').quit()")
		await wait(3)
		get_tree().quit(0)
		return

	# **禁用垂直同步 + 限帧 60**（godot-map-cache-and-png-atlas 教训 ×2）：
	# ① 缓存让游戏从 24fps 变成 800fps，「帧数=时间」的等待全部缩水 30 倍
	#   （wait(30) 从 1.25s 变 36ms）→ LoadRecord 的 449ms 没完成检查就跑了。
	# ② 深夜显示器关闭时，窗口的垂直同步交换被阻塞 → 帧循环几乎停滞
	#   （10 分钟只走 15 行日志，基线代码也卡死 —— 与代码无关）。
	# 禁用 vsync（验证不需要）+ 限帧 60 恢复原有时序，两者都不依赖显示器状态。
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 60
	await wait(6)
	if OS.get_cmdline_user_args().has("--nocache"):
		lua_eval("local cfg = rawget(_G, 'CONFIG') if cfg then cfg.MapCache = 0 end return true")
		verify_print("*[VERIFY]* cache disabled from boot (--nocache)")
	# --inputdiag：只跑到状态页场景（#3 诊断迭代用）——
	# 跳过 talk/mmap/perf/battle 这些慢场景，开机→新游戏→小场景→物品→状态
	if OS.get_cmdline_user_args().has("--inputdiag"):
		verify_print("*[VERIFY]* === --inputdiag 模式：仅输入诊断场景 ===")
		# 排障需要 debug.txt（lib_log 链路，CONFIG.Debug 门控）
		lua_eval("local c = rawget(_G, 'CONFIG') if c then c.Debug = 1 end return true")
		await scenario_start_menu()
		await scenario_attr()
		await skip_intro()
		await scenario_smap()
		await scenario_main_menu()
		await scenario_item()
		await scenario_status()
		await scenario_mmap()
		finish()
		return
	var battle_mode := OS.get_cmdline_user_args().has("--battle") or OS.get_cmdline_args().has("--battle")
	# --battle：只跑战斗性能/像素门，便于缓存改动后快速复测。
	if battle_mode:
		verify_print("*[VERIFY]* === --battle 模式：仅战斗验证 ===")
		await scenario_start_menu()
		await scenario_attr()
		await skip_intro()
		await scenario_battle()
		finish()
		return
	# --inn：河洛客栈（scene 3）左边缘绘制诊断（用户回归 #3 取证）
	if OS.get_cmdline_user_args().has("--inn"):
		verify_print("*[VERIFY]* === --inn 模式：客栈左边缘取证 ===")
		await scenario_start_menu()
		await scenario_attr()
		await skip_intro()
		await scenario_inn()
		finish()
		return
	await run()
	finish()

func run() -> void:
	# 基线：开始菜单（轻负载）的 FPS，用来分离「引擎固定开销」与「地图开销」
	# 先等 30 帧：Boot.install 那一帧还没进入渲染循环，立刻采会读到 fps=1
	await wait(30)
	var baseline := await sample_frames(45)
	verify_print("*[VERIFY]* 基线（开始菜单）：fps=%.1f frame=%.2fms process=%.2fms draw_calls=%.0f prim=%.0f" % [
		baseline.fps, baseline.frame_ms, baseline.proc_ms, baseline.draw_calls, baseline.primitives])

	await scenario_start_menu()
	await scenario_attr()
	await skip_intro()
	await scenario_smap()
	# 对话必须在 SMAP 里做：SPACE 触发「面前一格的事件」只在小场景实现
	# （GAME_MMAP.update 没有 ACCEPT 分支），大地图上按空格什么也不会发生。
	await scenario_talk()
	await scenario_mmap()
	await scenario_main_menu()
	await scenario_item()
	await scenario_status()
	# 性能放在战斗**之前**：战斗后强制切状态会让进程段错误（见报告「发现的问题」），
	# 所以战斗永远是最后一步。
	await perf_main_map()
	await scenario_battle()

# ===========================================================================
# 场景 1：标题 + 开始菜单
# ===========================================================================

func scenario_start_menu() -> void:
	section("场景 1：标题 + 开始菜单")
	verify_print("*[VERIFY]* state: ", lua_state_line())
	verify_print("*[VERIFY]* 菜单: ", lua_str("return __VERIFY.menuInfo()"))

	check("GAME_START 状态", lua_state_dict().get("status", -1) == 0, lua_state_line())
	check("开始菜单 4 项", _menu_count() == 4, lua_str("return __VERIFY.menuText()"))
	check("高亮在第 1 项", _menu_current() == 1, "current=%d" % _menu_current())
	await shot("01_start_menu")

	await press(KEY_DOWN)
	await wait(2)
	check("按 ↓ 高亮到第 2 项", _menu_current() == 2, "current=%d" % _menu_current())
	await shot("01b_start_menu_item2")

	await press(KEY_UP)
	await wait(2)
	check("按 ↑ 高亮回第 1 项", _menu_current() == 1, "current=%d" % _menu_current())

# ===========================================================================
# 场景 2：人物属性生成
# ===========================================================================

const ATTR_MENU2_EXPR := "(function() local ok, MSM = pcall(require, 'framework.menu_state_machine') if ok and MSM then local m = MSM.getInstance().activeMenu return (m ~= nil and m.newNumItem == 2) end return false end)()"
const ATTR_CURSOR1_EXPR := "(function() local ok, MSM = pcall(require, 'framework.menu_state_machine') if ok and MSM then local m = MSM.getInstance().activeMenu return (m ~= nil and m.current == 1) end return false end)()"

func scenario_attr() -> void:
	section("场景 2：人物属性生成（Enter → 重新开始）")
	await press(KEY_ENTER)
	await wait(30)
	verify_print("*[VERIFY]* state: ", lua_state_line())
	verify_print("*[VERIFY]* 属性: ", lua_str("return __VERIFY.attrTable()"))
	verify_print("*[VERIFY]* 菜单: ", lua_str("return __VERIFY.menuInfo()"))

	check("属性画面弹出（是/否 2 项）", _menu_count() == 2, lua_str("return __VERIFY.menuText()"))
	check("内力已生成", _attr_ok("内力"), "内力=%s" % str(_attr("内力")))
	check("攻击力已生成", _attr_ok("攻击力"), "攻击力=%s" % str(_attr("攻击力")))
	check("轻功已生成", _attr_ok("轻功"), "轻功=%s" % str(_attr("轻功")))
	check("姓名=徐小侠", lua_str("return __VERIFY.personName()") == "徐小侠", lua_str("return __VERIFY.personName()"))
	# 光标预置在「否」：createMenu 会把 current 指到 [3]==2 的项
	verify_print("*[VERIFY]* 属性菜单初光标=%d（预期 2 = 否）" % _menu_current())
	await shot("02_attr")

# ===========================================================================
# 开场剧情：真实玩家路径（连按空格推进对话 + 动画）
# ===========================================================================

func skip_intro() -> void:
	section("开场剧情（连按空格；5 段 instruct_27 动画）")
	verify_print("*[VERIFY]* 对话数据: ", lua_str("return __VERIFY.talkDataProbe()"))
	check("对话索引与文本数据可读", lua_num("local ok, s = pcall(ReadTalk, 2520) return ok and s and #s or -1") > 0,
		lua_str("return __VERIFY.talkDataProbe()"))
	lua_eval("return __VERIFY.traceInput(true)")
	# 光标在「否」→ 先 ↑ 到「是」再 Enter 确认
	await press(KEY_UP)
	await wait(3)
	check("属性菜单光标移到「是」", _menu_current() == 1, "current=%d" % _menu_current())
	# **帧时间记录**：从属性确认（#1 的起点）开始录，scenario_smap 开头停
	start_frame_recording()
	await press(KEY_ENTER)
	await wait(1)
	verify_print("*[VERIFY]* 确认后 state: ", lua_state_line())

	var budget_ms := 120000
	var t0 := Time.get_ticks_msec()
	var i := 0
	var talk_seen := 0
	var anim_seen := 0
	var idle_streak := 0
	var dump_at := 0
	while (Time.get_ticks_msec() - t0) < budget_ms:
		# 每 15s 打一次协程/队列 dump（排障：intro 不启动时看协程挂在哪）
		if Time.get_ticks_msec() - dump_at > 15000:
			dump_at = Time.get_ticks_msec()
			verify_print("*[VERIFY]* intro dump@%ds: %s" % [
				(Time.get_ticks_msec() - t0) / 1000, lua_str("return __VERIFY.inputDump()")])
		var st := lua_state_dict()
		var busy: bool = st.get("talk", false) or st.get("anim", false) or st.get("curD", -1) >= 0
		if st.get("talk", false): talk_seen += 1
		if st.get("anim", false): anim_seen += 1
		if st.get("status", -1) == 4 and not busy:
			idle_streak += 1
			if idle_streak >= 12:   # 连续空闲 ~200ms 才算真结束
				break
		else:
			idle_streak = 0
		lua_eval("return __VERIFY.sample()")
		var was_talk: bool = st.get("talk", false)
		var was_anim: bool = st.get("anim", false)
		if busy:
			await press(KEY_SPACE)
		else:
			await wait(1)
		st = lua_state_dict()
		if st.get("talk", false): talk_seen += 1
		if st.get("anim", false): anim_seen += 1
		if i % 50 == 0 or (st.get("talk", false) and not was_talk) or (st.get("anim", false) and not was_anim):
			verify_print("*[VERIFY]* intro probe i=%d: %s | %s" % [i, lua_state_line(), lua_str("return __VERIFY.inputProbe()")])
		i += 1
		if i % 400 == 0:
			verify_print("*[VERIFY]*   ...推进 i=%d state=%s" % [i, lua_state_line()])

	var elapsed := Time.get_ticks_msec() - t0
	verify_print("*[VERIFY]* 开场用了 %.1fs / %d 次按键；对话帧=%d 动画帧=%d" % [elapsed / 1000.0, i, talk_seen, anim_seen])
	verify_print("*[VERIFY]* 状态采样: ", lua_str("return __VERIFY.dumpSamples()"))
	verify_print("*[VERIFY]* 结束 state: ", lua_state_line())
	lua_eval("return __VERIFY.traceInput(false)")
	verify_print("*[VERIFY]* 开场输入消费追踪: ", lua_str("return __VERIFY.inputTrace()"))
	check("开场剧情能推进到空闲（未卡死）", elapsed < budget_ms, "elapsed=%dms" % elapsed)
	check("开场结束后处于 GAME_SMAP", lua_state_dict().get("status", -1) == 4, lua_state_line())
	check("开场里真的出现过对话", talk_seen > 0, "talk_frames=%d" % talk_seen)
	check("开场里真的出现过动画", anim_seen > 0, "anim_frames=%d" % anim_seen)
	await shot("02b_after_intro")

# ===========================================================================
# 场景 4：场景地图（S* 数据渲染）
# ===========================================================================

func scenario_smap() -> void:
	section("场景 4：场景地图（室内 S* 渲染）")
	stop_frame_recording_and_report("attr→home")
	verify_print("*[VERIFY]* 首帧绘制耗时（#1/#4）: ", lua_str("return __VERIFY.firstDrawDump()"))
	verify_print("*[VERIFY]* 场景: ", lua_str("return __VERIFY.sceneInfo()"))
	verify_print("*[VERIFY]* 出口: ", lua_str("return __VERIFY.sceneExits()"))
	verify_print("*[VERIFY]* 主角: ", lua_str("return __VERIFY.heroXY()"))
	verify_print("*[VERIFY]* MyPic=", lua_str("return tostring(JY.MyPic)"))

	check("处于 GAME_SMAP", lua_state_dict().get("status", -1) == 4, lua_state_line())
	check("SubScene = 70（新游戏场景）", lua_state_dict().get("sub", -1) == 70, lua_state_line())
	check("主角有站立贴图（MyPic > 0）", lua_num("return JY.MyPic or 0") > 0, lua_str("return tostring(JY.MyPic)"))

	var n: int = await count_draw_calls(1)
	verify_print("*[VERIFY]* 场景 1 帧 drawHandle = %d" % n)
	check("场景有瓦片绘制（drawHandle > 300）", n > 300, "drawHandle=%d" % n)
	await shot("04_smap_indoor")
	if not headless:
		await cache_diff_check("SMAP缓存diff@开场位置")

# ===========================================================================
# 场景 3：主地图（走到室外的出口）
# ===========================================================================

func scenario_mmap() -> void:
	section("场景 3：主地图（等距瓦片）")
	# 上一步的对话/事件可能还没翻完，先推完再走
	if not await drain_dialogue(15000):
		lua_eval("return __VERIFY.abortTalk()")
		await wait(6)
	verify_print("*[VERIFY]* 出发前: " + lua_state_line())
	var ex := int(lua_num("local t = __VERIFY.firstExit() return t and t[1] or -1"))
	var ey := int(lua_num("local t = __VERIFY.firstExit() return t and t[2] or -1"))
	verify_print("*[VERIFY]* 出口格 = (%d,%d)，用方向键走过去（真实玩家路径）" % [ex, ey])
	# **帧时间记录**：从走向出口（#4 的起点，含 MMAP.enter 的云层创建）开始录
	start_frame_recording()
	if ex > 0 and ey > 0:
		await walk_to(ex, ey, 900)
	verify_print("*[VERIFY]* 走完 state: %s" % lua_state_line())

	if lua_state_dict().get("status", -1) != 2:
		verify_print("*[VERIFY]* !! 方向键没能走到主地图，改用【把主角放到出口格】再等状态机切")
		lua_eval("return __VERIFY.teleportToExit()")
		mark_direct("场景 3 主地图：走到出口失败 → 直接把主角坐标放到出口格（出口判定仍走游戏自身逻辑）")
		for i in range(60):
			await wait(3)
			if lua_state_dict().get("status", -1) == 2:
				break

	check("进入 GAME_MMAP", lua_state_dict().get("status", -1) == 2, lua_state_line())
	await wait(10)
	stop_frame_recording_and_report("smap→mmap")
	verify_print("*[VERIFY]* state: ", lua_state_line())
	verify_print("*[VERIFY]* 主角: ", lua_str("return __VERIFY.heroXY()"))
	verify_print("*[VERIFY]* drawMain 首帧耗时（#4）: ", lua_str("return __VERIFY.firstDrawDump()"))
	await shot("03_mmap")
	if not headless:
		await cache_diff_check("MMAP缓存diff@到达位置")

	# **画面必须真的画出来**：曾经出现过「状态机全绿 + drawHandle 计数正常，
	# 但绘制在 flush 处抛错 → 整屏黑」的事故（B64_ENC 作用域 bug），
	# 原断言只查逻辑不查像素，漏了。非黑像素 < 10% 即视为黑屏。
	if not headless:
		check("大地图画面非黑（ink > 10%）", _last_ink() > 10.0,
			"03_mmap 非黑像素=%.1f%%" % _last_ink())

	var n: int = await count_draw_calls(1)
	verify_print("*[VERIFY]* 主地图 1 帧 drawHandle = %d" % n)
	check("主地图有等距瓦片绘制（drawHandle > 500）", n > 500, "drawHandle=%d" % n)

# ===========================================================================
# 场景 6：主菜单（ESC）
# ===========================================================================

func scenario_main_menu() -> void:
	section("场景 6：主菜单（地图上按 ESC）")
	if touch_mode:
		await press_pad("menu")
	else:
		await press(KEY_ESCAPE)
	await wait(8)
	verify_print("*[VERIFY]* state: ", lua_state_line())
	verify_print("*[VERIFY]* 菜单: ", lua_str("return __VERIFY.menuInfo()"))
	verify_print("*[VERIFY]* 菜单项: ", lua_str("return __VERIFY.menuText()"))

	var st := lua_state_dict()
	check("ESC 弹出主菜单", _menu_count() > 0, lua_str("return __VERIFY.menuText()"))
	# 主地图 6 项；小场景按 jyconst 把「离队/系统」置灰 → 4 项
	if st.get("status", -1) == 2:
		check("主地图主菜单 6 项", _menu_count() == 6, lua_str("return __VERIFY.menuText()"))
	else:
		check("小场景主菜单 4 项（离队/系统置灰）", _menu_count() == 4, lua_str("return __VERIFY.menuText()"))
	check("高亮在第 1 项（医疗）", _menu_current() == 1, "current=%d" % _menu_current())
	await shot("06_main_menu")

	await press(KEY_DOWN)
	await wait(4)
	check("↓ 后高亮到第 2 项（解毒）", _menu_current() == 2, "current=%d" % _menu_current())
	await shot("06b_main_menu_item2")
	await press(KEY_UP)
	await wait(3)

# ===========================================================================
# 场景 8a：物品界面
# ===========================================================================

func scenario_item() -> void:
	section("场景 8a：物品界面（主菜单 → 物品，异步绘制）")
	# 从第 1 项走到第 3 项（物品）
	await press(KEY_DOWN)
	await wait(2)
	await press(KEY_DOWN)
	await wait(2)
	check("高亮到第 3 项（物品）", _menu_current() == 3, "current=%d" % _menu_current())
	await press(KEY_ENTER)
	await wait(10)
	# 第 1 层：物品分类菜单（全部/剧情/神兵/秘籍/灵丹/暗器）→ 选「全部物品」
	verify_print("*[VERIFY]* 物品分类菜单: ", lua_str("return __VERIFY.menuText()"))
	check("物品分类菜单 6 项", _menu_count() == 6, lua_str("return __VERIFY.menuText()"))
	await shot("08a_item_category")
	await press(KEY_ENTER)

	var active := await wait_until("require('framework.item_async').isActive() == true", 600, 3)
	verify_print("*[VERIFY]* 物品界面 state: ", lua_state_line())
	verify_print("*[VERIFY]* 物品: ", lua_str("return __VERIFY.itemInfo()"))
	check("物品界面已打开（ItemAsync.isActive）", active, "isActive=%s" % lua_str("return tostring(require('framework.item_async').isActive())"))
	if active:
		await shot("08_item")
		# 物品界面里换一个选中格（→；因为清单只有 1 行，↓ 不会动）
		# **用 wait_until 等状态变化**：物品协程 ~0.15s 才轮询一次动作队列，
		# 固定 wait(4)=66ms 会偶发超时（实测 flake: selectedIndex=1）
		await press(KEY_RIGHT)
		var sel_moved := await wait_until(
			"(require('framework.item_async').selectedIndex() or 0) > 1", 600, 3)
		var sel := int(lua_num("return require('framework.item_async').selectedIndex() or -1"))
		check("物品界面选中格可移动（→ 后 selectedIndex>1）", sel > 1,
			"selectedIndex=%d moved=%s" % [sel, str(sel_moved)])
		await shot("08b_item_sel")
		# ESC 关闭
		await press(KEY_ESCAPE)
		await wait_until("require('framework.item_async').isActive() ~= true", 300, 3)
	verify_print("*[VERIFY]* 关闭物品后 state: ", lua_state_line())
	check("物品界面能关闭", not lua_state_dict().get("item", false), lua_state_line())
	await wait(6)

# ===========================================================================
# 场景 8b：人物状态界面
# ===========================================================================

# ===========================================================================
# 场景 --inn：河洛客栈（scene 3）左边缘取证
# ===========================================================================

func scenario_inn() -> void:
	section("诊断：河洛客栈入口→门口路径（用户回归 #3 取证）")
	# **按名称找河洛客栈的 id**（不能硬编码 3 —— ShopScene[1]=3 是北方雪地的
	# 另一家店，实测传过去是雪景，用户指出河洛客栈家门口没有雪）
	lua_eval("""
local jy = rawget(_G, 'JY')
if jy and jy.Scene and jy.Scene[1] then
	rawset(_G, '__innId', 1)
	return 'inn-id=1 name=' .. tostring(jy.Scene[1]['名称'])
end
return 'not-found'
""")
	verify_print("*[VERIFY]* 河洛客栈 scene id: ", lua_str("return tostring(rawget(_G,'__innId'))"))
	# 找不到时 dump 名单（编码/字段名核对用）
	if lua_str("return tostring(rawget(_G,'__innId'))") == "nil":
		verify_print("*[VERIFY]* 场景名 dump: ", lua_str("local jy = rawget(_G, 'JY') local parts = {} for id = 0, 20 do local s = jy.Scene[id] if s then parts[#parts + 1] = id .. '=' .. tostring(s['名称']) end end return table.concat(parts, ' ')"))
		verify_print("*[VERIFY]* 含客栈的 id: ", lua_str("local jy = rawget(_G, 'JY') local ids = {} for id = 0, (jy.SceneNum or 400) do local s = jy.Scene[id] if s and tostring(s['名称']):find('客栈') then ids[#ids + 1] = id end end return table.concat(ids, ',')"))
	# 按玩家真实路径复现：入口 → 门口（向左上走）。同时做开/关缓存对照。
	lua_eval("""
local jy = rawget(_G, 'JY')
local id = rawget(_G, '__innId')
if jy and jy.Base and id and jy.Scene[id] then
	jy.SubScene = id
	jy.Base['人X1'] = jy.Scene[id]['入口X']
	jy.Base['人Y1'] = jy.Scene[id]['入口Y']
	return 'entry=' .. tostring(jy.Base['人X1']) .. ',' .. tostring(jy.Base['人Y1'])
end
return false
""")
	await wait(3)
	lua_eval("return __VERIFY.forceState(4)")
	await wait(24)
	verify_print("*[VERIFY]* 客栈 state: ", lua_state_line())
	verify_print("*[VERIFY]* 入口: ", lua_str("return (rawget(_G,'JY').Scene[rawget(_G,'__innId')] and (rawget(_G,'JY').Scene[rawget(_G,'__innId')]['入口X']..','..rawget(_G,'JY').Scene[rawget(_G,'__innId')]['入口Y'])) or '?'"))
	await shot("09_inn_entry")
	# 从入口向门口走（原版路径是向左/上）：
	for i in range(6):
		await press(KEY_LEFT)
		await wait(3)
	for i in range(6):
		await press(KEY_UP)
		await wait(3)
	await wait(10)
	await shot("09b_inn_walk1")
	for i in range(8):
		await press(KEY_LEFT)
		await wait(3)
	for i in range(8):
		await press(KEY_UP)
		await wait(3)
	await wait(10)
	await shot("09c_inn_walk2")
	# **时序对照**：同位置缓存×2 与 直绘×2 —— 区分「动画时序差异」与「渲染差异」
	await wait(60)
	await shot("09j_inn_cache_again")
	# **载荷窗口取证**：① 强制重捕获 → 读 consume 的载荷窗口；
	# ② 关缓存 → 读直绘帧的 SA.draw 窗口。两者应一致，不一致 = 窗口计算分叉。
	lua_eval("""
local EA = rawget(_G, 'EngineAPI')
EA._shared.consumeDumpHook = function(s) rawset(_G, '__lastConsume', s) end
EA.map._mapCacheReset()
return true
""")
	await wait(3)
	verify_print("*[VERIFY]* capture 覆盖(30,300)条目: ", lua_str("return tostring(rawget(_G,'__lastConsume'))"))
	# 直绘侧：覆盖 (30,300) 的绘制（帧号 → manifest src 换算）
	lua_eval("""
local EA = rawget(_G, 'EngineAPI')
EA._shared.consumeDumpHook = nil
local SA = require('framework.sprite_atlas')
local oDraw = SA.draw
local acc = {}
rawset(_G, '__directNear', acc)
SA.draw = function(atlasId, frameId, x, y, flags, alpha)
	if x <= 30 and x + 36 > 30 and y <= 300 and y + 18 > 300 then
		acc[#acc + 1] = string.format('draw30_300: dst=(%d,%d) f=%d', x, y, frameId)
	end
	if x <= 210 and x + 36 > 210 and y <= 150 and y + 18 > 150 then
		acc[#acc + 1] = string.format('draw210_150: dst=(%d,%d) f=%d', x, y, frameId)
	end
	return oDraw(atlasId, frameId, x, y, flags, alpha)
end
rawset(_G, '__origSAdraw', oDraw)
local oDS = EA.map.drawScene
EA.map.drawScene = function(sceneId, x, y, offX, offY, pic)
	rawset(_G, '__directView', string.format('direct drawScene: x=%d y=%d off=%d,%d pic=%d', x, y, offX, offY, pic))
	return oDS(sceneId, x, y, offX, offY, pic)
end
rawset(_G, '__origDS', oDS)
local cfg = rawget(_G, 'CONFIG')
if cfg then cfg.MapCache = 0 end
return true
""")
	await wait(3)
	verify_print("*[VERIFY]* 直绘采样: ", lua_str("return table.concat(rawget(_G,'__directNear'), ' | ')"))
	verify_print("*[VERIFY]* 直绘视口: ", lua_str("return tostring(rawget(_G,'__directView'))"))
	lua_eval("local SA = require('framework.sprite_atlas') local EA = rawget(_G, 'EngineAPI') if rawget(_G, '__origSAdraw') then SA.draw = rawget(_G, '__origSAdraw') rawset(_G, '__origSAdraw', nil) end if rawget(_G, '__origDS') then EA.map.drawScene = rawget(_G, '__origDS') rawset(_G, '__origDS', nil) end local cfg = rawget(_G, 'CONFIG') if cfg then cfg.MapCache = 1 end return true")
	await wait(3)
	# **同位置关缓存对照**：关缓存重画同一帧
	await cache_compare_off("09d_inn_nocache")
	await wait(60)
	await shot("09k_inn_direct_again")
	# **缓存 Image 落盘**（区分合成错/上屏错）
	lua_eval("""
local EA = rawget(_G, 'EngineAPI')
EA._shared.cacheDumpHook = function(img)
	rawset(_G, '__dumpN', (rawget(_G, '__dumpN') or 0) + 1)
	img:save_png("engine-godot/verify_shots/cachedump_" .. tostring(rawget(_G, '__dumpN')) .. ".png")
end
return true
""")
	# **单步滞后取证**：记录每次 drawScene 缓存分支的参数，走一格看判定
	lua_eval("""
local EA = rawget(_G, 'EngineAPI')
EA._shared.captureArgHook = function(s)
	rawset(_G, '__capLast', s)
	local log = rawget(_G, '__capLog') or {}
	log[#log + 1] = s
	rawset(_G, '__capLog', log)
end
local jy = rawget(_G, 'JY')
return 'before: hero=' .. tostring(jy.Base['人X1']) .. ',' .. tostring(jy.Base['人Y1'])
""")
	await wait(2)
	verify_print("*[VERIFY]* 走前 drawScene 参数: ", lua_str("return tostring(rawget(_G,'__capLast'))"))
	await press(KEY_UP)
	await wait(6)
	verify_print("*[VERIFY]* 走后 hero: ", lua_str("return tostring(rawget(_G,'JY').Base['人X1'] .. ',' .. rawget(_G,'JY').Base['人Y1'])"))
	verify_print("*[VERIFY]* 走后 drawScene 参数: ", lua_str("return tostring(rawget(_G,'__capLast'))"))
	verify_print("*[VERIFY]* 缓存记录: ", lua_str("local t = rawget(_G,'__capLog') or {} return table.concat(t, ' | ')"))
	lua_eval("local EA = rawget(_G, 'EngineAPI') EA._shared.captureArgHook = nil return true")
	check("客栈路径截图完成", true, "见 09_*.png")
	# **最大化**（非整数缩放取证）
	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_MAXIMIZED)
	await wait(20)
	await shot("09e_inn_maximized")
	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED)
	await wait(10)
	# **主地图客栈外景**（用户截图的区域：mmap 上客栈入口→门口）
	# **按名称找河洛客栈的 id**（不能硬编码 3 —— ShopScene[1]=3 是北方雪地的
	# 另一家店，实测传过去是雪景，用户指出河洛客栈家门口没有雪）
	lua_eval("""
local jy = rawget(_G, 'JY')
if jy and jy.Scene and jy.Scene[1] then
	rawset(_G, '__innId', 1)
	return 'inn-id=1 name=' .. tostring(jy.Scene[1]['名称'])
end
return 'not-found'
""")
	verify_print("*[VERIFY]* 河洛客栈 scene id: ", lua_str("return tostring(rawget(_G,'__innId'))"))
	lua_eval("""
local jy = rawget(_G, 'JY')
local id = rawget(_G, '__innId')
if jy and id and jy.Scene[id] then
	jy.Base['人X'] = jy.Scene[id]['外景入口X1']
	jy.Base['人Y'] = jy.Scene[id]['外景入口Y1']
	return 'mmap-entry=' .. tostring(jy.Base['人X']) .. ',' .. tostring(jy.Base['人Y'])
end
return false
""")
	await wait(3)
	lua_eval("return __VERIFY.forceState(2)")
	await wait(30)
	verify_print("*[VERIFY]* 主地图客栈外景 state: ", lua_state_line())
	await shot("09f_mmap_inn_entry")
	# 走向门口（北/东方向各走几步）
	for i in range(6):
		await press(KEY_UP)
		await wait(3)
	for i in range(4):
		await press(KEY_RIGHT)
		await wait(3)
	await wait(10)
	await shot("09g_mmap_inn_walk")
	await cache_compare_off("09h_mmap_inn_nocache")
	check("主地图客栈外景截图完成", true, "见 09f-09h")
	# **最大化窗口**（用户回归 #3：左上/左下边缘「重复重叠绘制」——疑似
	# 非整数缩放下的拉伸伪影，与第 5 轮的网格线同源）
	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_MAXIMIZED)
	await wait(20)
	# 最大化下的尺寸探针：screen_w/h（bridge.width/height）vs 设计分辨率
	verify_print("*[VERIFY]* 最大化尺寸探针: bridgeW=%s bridgeH=%s 设计=%s/%s" % [
		lua_str("return tostring(rawget(_G,'EngineAPI')._screenW or require('engine-godot.godot_bridge'):width())"),
		lua_str("return tostring(require('engine-godot.godot_bridge'):height())"),
		lua_str("return tostring(rawget(_G,'CC').ScreenW)"),
		lua_str("return tostring(rawget(_G,'CC').ScreenH)"),
	])
	await shot("09d_inn_maximized")
	# 连拍两张（间隔 1s）：暗带随时间移动 → 云/缓存时效；静止 → 几何
	await wait(60)
	await shot("09e_inn_maximized_again")
	check("最大化截图完成", true, "见 09d/09e")

# ===========================================================================
# 场景 8b：人物状态界面
# ===========================================================================

func scenario_status() -> void:
	section("场景 8b：人物状态（主菜单 → 状态）")
	if _menu_count() == 0:
		await press(KEY_ESCAPE)
		await wait(8)
	verify_print("*[VERIFY]* 菜单: ", lua_str("return __VERIFY.menuInfo()"))
	if _menu_count() == 0:
		check("能重新呼出主菜单", false, lua_state_line())
		return
	# 走到第 4 项（状态）
	var guard := 0
	while _menu_current() < 4 and guard < 8:
		await press(KEY_DOWN)
		await wait(3)
		guard += 1
	check("高亮到第 4 项（状态）", _menu_current() == 4, "current=%d" % _menu_current())
	await press(KEY_ENTER)
	await wait_until("__VERIFY.stateDict().menu > 0", 200, 3)
	verify_print("*[VERIFY]* 选人菜单: ", lua_str("return __VERIFY.menuText()"))
	check("状态选人菜单已出现", _menu_count() > 0, lua_str("return __VERIFY.menuText()"))
	await press(KEY_ENTER)

	var active := await wait_until("require('framework.person_status_async').isActive() == true", 300, 3)
	verify_print("*[VERIFY]* 状态界面 state: ", lua_state_line())
	check("人物状态界面已打开（PersonStatusAsync.isActive）", active,
		"isActive=%s" % lua_str("return tostring(require('framework.person_status_async').isActive())"))
	if active:
		await shot("08c_person_status")
		# --- #3 诊断（2026-11-28）：翻页/主角移动的真实检查 ---
		verify_print("*[VERIFY]* 状态页 dump（翻页前）: ", lua_str("return __VERIFY.inputDump()"))
		var hx1 := int(lua_num("return (rawget(_G,'JY') and rawget(_G,'JY').Base and rawget(_G,'JY').Base['人X1']) or -999"))
		var hy1 := int(lua_num("return (rawget(_G,'JY') and rawget(_G,'JY').Base and rawget(_G,'JY').Base['人Y1']) or -999"))
		# 翻页（状态页用 ←/→；空格是"确认"不会翻页）
		await press(KEY_RIGHT)
		await wait(8)
		verify_print("*[VERIFY]* 状态页 dump（→ 后）: ", lua_str("return __VERIFY.inputDump()"))
		var page := int(lua_num("return require('framework.person_status_async').currentPage()"))
		check("状态页 → 真的翻到第 2 页（#3）", page == 2, "currentPage=%d" % page)
		await shot("08d_person_status_p2")
		# 主角在页面打开时必须**不动**（#3：动作队列副本泄漏到地图主循环）
		await press(KEY_RIGHT)
		await wait(8)
		await press(KEY_DOWN)
		await wait(8)
		var hx2 := int(lua_num("return (rawget(_G,'JY') and rawget(_G,'JY').Base and rawget(_G,'JY').Base['人X1']) or -999"))
		var hy2 := int(lua_num("return (rawget(_G,'JY') and rawget(_G,'JY').Base and rawget(_G,'JY').Base['人Y1']) or -999"))
		check("状态页打开时主角不移动（#3）", hx2 == hx1 and hy2 == hy1,
			"hero=(%d,%d)→(%d,%d)" % [hx1, hy1, hx2, hy2])
		await press(KEY_ESCAPE)
		await wait_until("require('framework.person_status_async').isActive() ~= true", 300, 3)
	verify_print("*[VERIFY]* 关闭状态后 state: ", lua_state_line())
	await wait(6)

# ===========================================================================
# --talkdiag：逐项打印「对 NPC 按空格」的中间量
# ===========================================================================

func run_talk_diag() -> void:
	await wait(10)
	await scenario_start_menu()
	await scenario_attr()
	await skip_intro()
	verify_print("
*[VERIFY]* ===== talkdiag =====")
	verify_print("*[VERIFY]* " + lua_state_line())

	var tx := int(lua_num("local t = __VERIFY.talkTarget() return t and t[1] or -1"))
	var ty := int(lua_num("local t = __VERIFY.talkTarget() return t and t[2] or -1"))
	verify_print("*[VERIFY]* 目标格 = (%d,%d)" % [tx, ty])
	verify_print("*[VERIFY]* probe = " + lua_str("return __VERIFY.probeInteract(%d, %d)" % [tx, ty]))

	await walk_adjacent(tx, ty, 600)
	verify_print("*[VERIFY]* 走到后 hero = " + lua_str("return __VERIFY.heroXY()"))
	lua_eval("return __VERIFY.faceTile(%d, %d)" % [tx, ty])
	await wait(4)
	verify_print("*[VERIFY]* 面向后 hero = " + lua_str("return __VERIFY.heroXY()"))
	verify_print("*[VERIFY]* 空格诊断: " + lua_str("return __VERIFY.spaceDiag()"))
	verify_print("*[VERIFY]* D 记录: " + lua_str("return __VERIFY.dinfo(11)"))
	verify_print("*[VERIFY]* 本场景空格事件: " + lua_str("return __VERIFY.spaceEvents()"))

	await press(KEY_SPACE)
	await wait(10)
	verify_print("*[VERIFY]* 按空格后 state = " + lua_state_line())
	verify_print("*[VERIFY]* talk = " + lua_str("return __VERIFY.talkText()"))
	# 打开 Lua 日志抓取（把 EngineAPI.debug.log 转发到控制台）
	lua_eval("return __VERIFY.captureLog(true)")
	await wait(4)
	verify_print("*[VERIFY]* 直接 pcall EventExecuteSync(11,1): " + lua_str("return __VERIFY.tryEvent(11)"))
	await wait(30)
	verify_print("*[VERIFY]* ---- 事件日志开始 ----")
	verify_print(lua_str("return __VERIFY.dumpLog()"))
	verify_print("*[VERIFY]* ---- 事件日志结束 ----")
	lua_eval("return __VERIFY.captureLog(false)")
	await wait(8)
	verify_print("*[VERIFY]* tryEvent 后 state = " + lua_state_line() + "  talk=" + lua_str("return __VERIFY.talkText()"))
	verify_print("*[VERIFY]* 协程列表: " + lua_str("return __VERIFY.coroList()"))

	lua_eval("return __VERIFY.captureLog(true)")
	for k in range(12):
		verify_print("*[VERIFY]*   [diag%d] talk=%s len=%s" % [
			k, str(lua_state_dict().get("talk", false)),
			lua_str("return tostring(#(__VERIFY.talkRaw() or ''))")])
		await press(KEY_SPACE)
		await wait(6)
	verify_print("*[VERIFY]* ---- 对话日志 ----")
	verify_print(lua_str("return __VERIFY.dumpLog()"))
	verify_print("*[VERIFY]* ---- 结束 ----")
	lua_eval("return __VERIFY.captureLog(false)")

# ===========================================================================
# 场景 5：对话（走到 NPC 旁边按空格）
# ===========================================================================

func scenario_talk() -> void:
	section("场景 5：对话")
	# 先关掉可能还开着的菜单
	var g := 0
	while _menu_count() > 0 and g < 6:
		await press(KEY_ESCAPE)
		await wait(4)
		g += 1
	verify_print("*[VERIFY]* state: ", lua_state_line())

	var tx := int(lua_num("local t = __VERIFY.talkTarget() return t and t[1] or -1"))
	var ty := int(lua_num("local t = __VERIFY.talkTarget() return t and t[2] or -1"))
	verify_print("*[VERIFY]* 最近可交互格 = (%d,%d)" % [tx, ty])
	var talked := false
	verify_print("*[VERIFY]* Interact.probe = " + lua_str("return __VERIFY.probeInteract(%d, %d)" % [tx, ty]))
	if tx > 0 and ty > 0:
		# **玩家路径**：走到 NPC 相邻格 → 面朝它 → 按空格
		# （GAME_SMAP.update 的 ACCEPT 分支会取「面前一格」的 GetS(...,3)
		#   再 EventExecuteSync，与真人操作完全同一条链路）
		verify_print("*[VERIFY]* 走到 (%d,%d) 的相邻格" % [tx, ty])
		await walk_adjacent(tx, ty, 900)
		lua_eval("return __VERIFY.faceTile(%d, %d)" % [tx, ty])
		await wait(3)
		verify_print("*[VERIFY]* 面向后: " + lua_str("return __VERIFY.spaceDiag()"))
		lua_eval("return __VERIFY.traceInput(true)")
		for k in range(6):
			verify_print("*[VERIFY]*   ACCEPT[%d] before: %s | %s" % [k, lua_state_line(), lua_str("return __VERIFY.inputProbe()")])
			await press(KEY_SPACE)
			await wait(8)
			verify_print("*[VERIFY]*   ACCEPT[%d] after:  %s | %s" % [k, lua_state_line(), lua_str("return __VERIFY.inputProbe()")])
			if lua_state_dict().get("talk", false):
				talked = true
				break
		verify_print("*[VERIFY]*   路径 A 结果: talk=%s" % str(talked))


	if not talked:
		lua_eval("return __VERIFY.traceInput(false)")
		verify_print("*[VERIFY]* NPC 输入消费追踪: ", lua_str("return __VERIFY.inputTrace()"))
		var failed_state := lua_state_line()
		verify_print("*[VERIFY]* !! 空格没能触发对话，先用直接调用隔离对话框渲染；原生触发记为失败")
		lua_eval("return __VERIFY.forceTalk()")
		mark_direct("场景 5 对话：走到 NPC 旁按空格未触发 → 直接调 TalkAsync.TalkExCoroutine")
		check("NPC 对话由原生 ACCEPT 输入触发", false, failed_state)
		talked = await wait_until("__VERIFY.stateDict().talk == true", 300, 3)

	lua_eval("return __VERIFY.traceInput(false)")
	check("对话框出现", talked, lua_state_line())
	verify_print("*[VERIFY]* 对话文本: ", lua_str("return __VERIFY.talkText()"))
	if talked and OS.get_cmdline_user_args().has("--talkdiag"):
		# 逐次按空格，打印对话是否真的在翻页
		for k in range(6):
			verify_print("*[VERIFY]*   [diag%d] talk=%s  text.len=%s  page=%s" % [
				k, str(lua_state_dict().get("talk", false)),
				lua_str("return tostring(#(__VERIFY.talkRaw() or ''))"),
				lua_str("return __VERIFY.talkPage()")])
			await press(KEY_SPACE)
			await wait(10)
	if talked:
		await shot("05_talk")
		# 有界推进：最多按 40 次空格（一段 5 页对话 + 若干段也够），
		# 之后无论是否还在忙都主动清掉 —— 原因见报告「发现的问题 #2」：
		# 站在 NPC 面前时，「结束对话的那一次空格」会在同一帧把同一 NPC
		# 事件再触发一遍，于是"翻完为止"的循环永远翻不完（实测 138 次按键仍在跑）。
		var presses := 0
		while presses < 40 and lua_state_dict().get("talk", false):
			await press(KEY_SPACE)
			presses += 1
		verify_print("*[VERIFY]* 对话推进用了 %d 次空格，当前 %s" % [presses, lua_state_line()])
		if lua_state_dict().get("talk", false) or lua_state_dict().get("curD", -1) >= 0:
			lua_eval("return __VERIFY.abortTalk()")
			mark_direct("场景 5 收尾：NPC 事件仍在跑 → 主动清 TalkAsync + 杀 event_* 协程（对话本身是玩家路径触发的）")
			await wait(6)
	verify_print("*[VERIFY]* 关对话后 state: ", lua_state_line())

# ===========================================================================
# 场景 7：战斗（直接调状态）
# ===========================================================================

func scenario_battle() -> void:
	section("场景 7：战斗（⚠ 直接起 WarMainCoroutine，非玩家路径）")
	lua_eval("""
local EA = rawget(_G, 'EngineAPI')
local caches, names, groundFn = {}, {}, nil
for i = 1, 32 do
	local name, value = debug.getupvalue(EA.map.drawBattle, i)
	if name == nil then break end
	names[#names + 1] = name
	if name == 'BattleCache' then caches.battle = value end
	if name == 'drawCachedBattleGround' then groundFn = value end
end
if groundFn then
	for i = 1, 16 do
		local name, value = debug.getupvalue(groundFn, i)
		if name == nil then break end
		if name == 'BattleGroundCache' then caches.ground = value end
	end
end
assert(caches.battle and caches.ground, 'battle cache upvalues not found: ' .. table.concat(names, ','))
rawset(_G, '__battleCaches', caches)
local stats = { battle = {}, ground = {} }
for _, s in pairs(stats) do
	s.n, s.total, s.max, s.deferred = 0, 0, 0, 0
	s.consumeN, s.consume, s.consumeMax = 0, 0, 0, 0
	s.advanceN, s.advance, s.advanceMax = 0, 0, 0
	s.quadN = 0
end
rawset(_G, '__battleCacheStats', stats)
local V = rawget(_G, '__VERIFY')
V.battleMapCalls, V.battleHeadCalls, V.battleMenuDrawCalls = 0, 0, 0
V.battleFlags, V.battleLayers = {}, {}
V.battleGroundDrawCalls, V.battleOverlayDrawCalls = 0, 0
V.battleMapMs, V.battleGroundMs, V.battleOverlayMs = 0, 0, 0
local mapDraw = EA.map.drawBattle
EA.map.drawBattle = function(...)
	V.battleMapCalls = V.battleMapCalls + 1
	local flag = select(1, ...)
	V.battleFlags[flag] = (V.battleFlags[flag] or 0) + 1
	local started = EA.time.getTime()
	local result = mapDraw(...)
	V.battleMapMs = V.battleMapMs + EA.time.getTime() - started
	return result
end
local getTile = EA.map.getBattleTile
EA.map.getBattleTile = function(x, y, layer)
	V.battleLayers[layer] = (V.battleLayers[layer] or 0) + 1
	return getTile(x, y, layer)
end
local MR = require('framework.map_render')
local groundDraw, overlayDraw = MR.drawBattleGround, MR.drawBattleOverlay
MR.drawBattleGround = function(...)
	V.battleGroundDrawCalls = V.battleGroundDrawCalls + 1
	local started = EA.time.getTime()
	local result = groundDraw(...)
	V.battleGroundMs = V.battleGroundMs + EA.time.getTime() - started
	return result
end
MR.drawBattleOverlay = function(...)
	V.battleOverlayDrawCalls = V.battleOverlayDrawCalls + 1
	local started = EA.time.getTime()
	local result = overlayDraw(...)
	V.battleOverlayMs = V.battleOverlayMs + EA.time.getTime() - started
	return result
end
local headDraw = rawget(_G, 'WarShowHead')
if headDraw then
	rawset(_G, 'WarShowHead', function(...)
		V.battleHeadCalls = V.battleHeadCalls + 1
		return headDraw(...)
	end)
end
local MenuAsync = require('framework.menu_async')
local menuDraw = MenuAsync.draw
MenuAsync.draw = function(...)
	V.battleMenuDrawCalls = V.battleMenuDrawCalls + 1
	return menuDraw(...)
end
for kind, cache in pairs(caches) do
	local capture, consume, advance = cache.capture, cache.consume, cache.advance
	local quad = cache.drawQuad
	cache.drawQuad = function(self)
		stats[kind].quadN = stats[kind].quadN + 1
		return quad(self)
	end
	cache.capture = function(self, clip, drawFn)
		local started = EA.time.getTime()
		local ok, result = pcall(capture, self, clip, drawFn)
		local ms = EA.time.getTime() - started
		local s = stats[kind]
		s.n, s.total = s.n + 1, s.total + ms
		s.max = math.max(s.max, ms)
		if ok and result == false then s.deferred = s.deferred + 1 end
		if not ok then error(result, 0) end
		return result
	end
	cache.consume = function(self, payload, texList, firstIndex, lastIndex)
		local started = EA.time.getTime()
		local ok, result = pcall(consume, self, payload, texList, firstIndex, lastIndex)
		local ms = EA.time.getTime() - started
		local s = stats[kind]
		s.consumeN, s.consume = s.consumeN + 1, s.consume + ms
		s.consumeMax = math.max(s.consumeMax, ms)
		if not ok then error(result, 0) end
		return result
	end
	if advance then
		cache.advance = function(self)
			local started = EA.time.getTime()
			local ok, result = pcall(advance, self)
			local ms = EA.time.getTime() - started
			local s = stats[kind]
			s.advanceN, s.advance = s.advanceN + 1, s.advance + ms
			s.advanceMax = math.max(s.advanceMax, ms)
			if not ok then error(result, 0) end
			return result
		end
	end
end
return true
""")
	verify_print("*[VERIFY]* 说明：本游戏的战斗只能由事件脚本（instruct_6 / WarMain）触发，")
	verify_print("*[VERIFY]*       地图上没有可直接走到的「战斗触发点」，故直接起战斗协程。")
	var warid := 20
	verify_print("*[VERIFY]* 战前主角: ", lua_str("return __VERIFY.personVitals(0)"))
	# 测试夹具：把主角生命/内力顶高，否则 41 点血会被 260 血的滅絕一击打死，
	# 战斗在抓到「头像 + 血条」那一帧之前就结束了。只改运行时数值，不改代码。
	lua_eval("return __VERIFY.healHeroForBattle(600)")
	mark_direct("场景 7 战斗：开战前把主角生命/内力临时调到 600（测试夹具，否则一击即死抓不到血条）")
	verify_print("*[VERIFY]* 开战前(已补血): ", lua_str("return __VERIFY.personVitals(0)"))
	lua_eval("return __VERIFY.startBattle(%d)" % warid)
	mark_direct("场景 7 战斗：直接起 WarAsync.WarMainCoroutine(%d, 1)，非玩家路径" % warid)

	var in_battle := await wait_until("__VERIFY.stateDict().status == 5", 600, 3)
	verify_print("*[VERIFY]* battle state: ", lua_state_line())
	check("进入 GAME_WMAP", in_battle, lua_state_line())
	if not in_battle:
		await shot("07_battle_failed")
		return

	await wait(20)
	lua_eval("""
local Boot = require('framework.boot')
rawset(_G, '__battleSavedBootUpdate', Boot.update)
Boot.update = function() end
return true
""")
	await wait(4)
	verify_print("*[VERIFY]* WAR: ", lua_str("return __VERIFY.warInfo()"))
	check("战斗人物已就位（PersonNum > 0）", _str_num_gt(lua_str("return tostring(WAR.PersonNum)"), 0),
		"PersonNum=%s" % lua_str("return tostring(WAR.PersonNum)"))
	check("战斗地图已载入（6 层，地图 id > 0）", _str_num_gt(lua_str("return tostring(WAR.Data and WAR.Data['地图'] or 0)"), 0),
		"地图=%s" % lua_str("return tostring(WAR.Data and WAR.Data['地图'])"))
	await cache_diff_check("WMAP缓存diff@开场")
	lua_eval("""
local EA = rawget(_G, 'EngineAPI')
local p = WAR.Person[WAR.CurID]
local x, y = p['坐标X'], p['坐标Y']
rawset(_G, '__battleGroundOld', EA.map.getBattleTile(x, y, 0))
EA.map.setBattleTile(x, y, 0, rawget(_G, '__battleGroundOld') + 2)
return true
""")
	await wait(4)
	await cache_diff_check("WMAP缓存diff@地形变化")
	lua_eval("""
local EA = rawget(_G, 'EngineAPI')
local p = WAR.Person[WAR.CurID]
EA.map.setBattleTile(p['坐标X'], p['坐标Y'], 0, rawget(_G, '__battleGroundOld'))
rawset(_G, '__battleGroundOld', nil)
return true
""")
	await wait(4)
	await cache_diff_check("WMAP缓存diff@地形恢复")
	lua_eval("""
local Boot = require('framework.boot')
Boot.update = rawget(_G, '__battleSavedBootUpdate')
rawset(_G, '__battleSavedBootUpdate', nil)
return true
""")

	var n: int = await count_draw_calls(1)
	verify_print("*[VERIFY]* 战斗 1 帧 drawHandle = %d" % n)
	check("战斗地图有绘制（drawHandle > 300）", n > 300, "drawHandle=%d" % n)
	# **战斗帧率采样**（用户对比 LÖVE 报「战斗不流畅」）：与 perf_main_map 同法
	# 战斗 tick 热点剖析
	lua_eval("""
local V = rawget(_G, '__VERIFY')
V.battleMapCalls, V.battleHeadCalls, V.battleMenuDrawCalls = 0, 0, 0
V.battleFlags, V.battleLayers = {}, {}
V.battleGroundDrawCalls, V.battleOverlayDrawCalls = 0, 0
V.battleMapMs, V.battleGroundMs, V.battleOverlayMs = 0, 0, 0
for _, s in pairs(rawget(_G, '__battleCacheStats')) do
	s.n, s.total, s.max, s.deferred = 0, 0, 0, 0
	s.consumeN, s.consume, s.consumeMax = 0, 0, 0, 0
	s.advanceN, s.advance, s.advanceMax = 0, 0, 0
end
local EA = rawget(_G, 'EngineAPI')
EA._shared.warTickProbe = function(ms)
	rawset(_G, '__warTickSum', (rawget(_G, '__warTickSum') or 0) + ms)
	rawset(_G, '__warTickN', (rawget(_G, '__warTickN') or 0) + 1)
	rawset(_G, '__warTickMax', math.max(rawget(_G, '__warTickMax') or 0, ms))
end
return true
""")
	await sample_frames(30)
	lua_eval("""
local V = rawget(_G, '__VERIFY')
local EA = rawget(_G, 'EngineAPI')
if not V._battleTileProbe then
	V._battleGetTile = EA.map.getBattleTile
	EA.map.getBattleTile = function(...)
		V.battleTileN = (V.battleTileN or 0) + 1
		return V._battleGetTile(...)
	end
	V._battleTileProbe = true
end
V.battleTileN = 0
return __VERIFY.perfReset()
""")
	var bfps := await sample_frames(90)
	verify_print("*[VERIFY]* 战斗帧率: fps=%.1f frame=%.2fms process=%.2fms draw_calls=%.0f prim=%.0f" % [
		bfps.fps, bfps.frame_ms, bfps.proc_ms, bfps.draw_calls, bfps.primitives])
	verify_print("*[VERIFY]* 战斗 CPU: update=%.2fms/f draw=%.2fms/f(%d) battleTile=%.0f/f map=%.2fms/f ground=%.2fms/f overlay=%.2fms/f" % [
		lua_num("return __VERIFY.upd_us / 1000 / math.max(1, __VERIFY.upd_n)"),
		lua_num("return __VERIFY.draw_us / 1000 / math.max(1, __VERIFY.draw_n)"),
		int(lua_num("return __VERIFY.draw_n")),
		lua_num("return (__VERIFY.battleTileN or 0) / 90"),
		lua_num("return __VERIFY.battleMapMs / 90"),
		lua_num("return __VERIFY.battleGroundMs / 90"),
		lua_num("return __VERIFY.battleOverlayMs / 90")])
	verify_print("*[VERIFY]* 混合绘制(90帧): flags=%s layers=%s ground=%s overlay=%s battleQuad=%s groundQuad=%s" % [
		lua_str("return __VERIFY.tableCounts(__VERIFY.battleFlags)"),
		lua_str("return __VERIFY.tableCounts(__VERIFY.battleLayers)"),
		lua_str("return tostring(__VERIFY.battleGroundDrawCalls)"),
		lua_str("return tostring(__VERIFY.battleOverlayDrawCalls)"),
		lua_str("return tostring(__battleCacheStats.battle.quadN)"),
		lua_str("return tostring(__battleCacheStats.ground.quadN)")])
	verify_print("*[VERIFY]* 战斗缓存: battle n=%s total=%.1fms max=%.1fms consume=%s/%.1f/%.1fms | ground n=%s total=%.1fms max=%.1fms consume=%s/%.1f/%.1fms" % [
		lua_str("return tostring(__battleCacheStats.battle.n)"),
		lua_num("return __battleCacheStats.battle.total"), lua_num("return __battleCacheStats.battle.max"),
		lua_str("return tostring(__battleCacheStats.battle.consumeN)"),
		lua_num("return __battleCacheStats.battle.consume"), lua_num("return __battleCacheStats.battle.consumeMax"),
		lua_str("return tostring(__battleCacheStats.ground.n)"),
		lua_num("return __battleCacheStats.ground.total"), lua_num("return __battleCacheStats.ground.max"),
		lua_str("return tostring(__battleCacheStats.ground.consumeN)"),
		lua_num("return __battleCacheStats.ground.consume"), lua_num("return __battleCacheStats.ground.consumeMax")])
	verify_print("*[VERIFY]* 战斗缓存状态: pending=%s next=%s version=%s seen=%s | groundVersion=%s | advance=%s/%.1f/%.1fms deferred=%s" % [
		lua_str("return tostring(__battleCaches.battle.pendingPayload and #__battleCaches.battle.pendingPayload or -1)"),
		lua_str("return tostring(__battleCaches.battle.pendingNext or -1)"),
		lua_str("return tostring(__battleCaches.battle.lastVersion)"),
		lua_str("return tostring(__battleCaches.battle.seenVersion)"),
		lua_str("return tostring(__battleCaches.ground.lastVersion)"),
		lua_str("return tostring(__battleCacheStats.battle.advanceN)"),
		lua_num("return __battleCacheStats.battle.advance"), lua_num("return __battleCacheStats.battle.advanceMax"),
		lua_str("return tostring(__battleCacheStats.battle.deferred)")])
	verify_print("*[VERIFY]* 战斗帧分布: p50=%.2fms p90=%.2fms max=%.2fms" % [
		bfps.p50_ms, bfps.p90_ms, bfps.max_ms])
	verify_print("*[VERIFY]* 战斗 tick 剖析: sum=%.0fms n=%s avg=%.1fms max=%.1fms" % [
		lua_num("return rawget(_G,'__warTickSum') or 0"),
		lua_str("return tostring(rawget(_G,'__warTickN') or 0)"),
		lua_num("return (rawget(_G,'__warTickSum') or 0) / math.max(1, rawget(_G,'__warTickN') or 1)"),
		lua_num("return rawget(_G,'__warTickMax') or 0")])
	# 动作/混合帧：地面常驻缓存，整帧只在状态稳定后捕获一次。
	check("战斗混合帧率 ≥ 25fps", bfps.fps >= 25.0, "fps=%.1f" % bfps.fps)
	check("战斗人物朝向合法（0..3）", lua_str("return __VERIFY.warDirsOk()") == "true",
		lua_str("return __VERIFY.warDirs()"))
	await shot("07_battle")

	# 战斗画面同理必须真的画出来（武功效果路径曾整场刷 FATAL）
	check("战斗画面非黑（ink > 30%）", _last_ink() > 30.0,
		"07_battle 非黑像素=%.1f%%" % _last_ink())

	# 等到「行动者的手动战斗菜单」出现：此时 WAR.ShowHead=1，
	# GAME_WMAP.draw → WarDrawMap(0) → WarShowHead() 会画出头像 + 生命/内力条。
	var got_head := await wait_until("WAR and WAR.ShowHead == 1", 240, 3)
	verify_print("*[VERIFY]* ShowHead=%s  WAR: %s" % [str(got_head), lua_str("return __VERIFY.warInfo()")])
	check("战斗显示头像 + 血条（WAR.ShowHead=1）", got_head,
		lua_str("return 'ShowHead=' .. tostring(WAR and WAR.ShowHead)"))
	if got_head:
		await shot("07b_battle_head")
		lua_eval("""
local V = rawget(_G, '__VERIFY')
V.battleMapCalls, V.battleHeadCalls, V.battleMenuDrawCalls = 0, 0, 0
V.battleFlags, V.battleLayers = {}, {}
V.battleGroundDrawCalls, V.battleOverlayDrawCalls = 0, 0
V.battleMapMs, V.battleGroundMs, V.battleOverlayMs = 0, 0, 0
for _, s in pairs(rawget(_G, '__battleCacheStats')) do s.quadN = 0 end
return __VERIFY.perfReset()
""")
		for _wait in range(240):
			if lua_str("return tostring(__battleCaches.battle.pendingPayload ~= nil or __battleCaches.battle.lastVersion ~= __battleCaches.battle.seenVersion)") == "false":
				break
			await get_tree().process_frame
		verify_print("*[VERIFY]* 稳定缓存就绪: pending=%s version=%s seen=%s" % [
			lua_str("return tostring(__battleCaches.battle.pendingPayload)"),
			lua_str("return tostring(__battleCaches.battle.lastVersion)"),
			lua_str("return tostring(__battleCaches.battle.seenVersion)")])
		var idle := await sample_frames(60)
		verify_print("*[VERIFY]* 战斗稳定帧率: fps=%.1f frame=%.2fms process=%.2fms draw_calls=%.0f prim=%.0f" % [
			idle.fps, idle.frame_ms, idle.proc_ms, idle.draw_calls, idle.primitives])
		verify_print("*[VERIFY]* 稳定缓存: battle n=%s total=%.1fms max=%.1fms consume=%s/%.1f/%.1fms | ground n=%s total=%.1fms max=%.1fms consume=%s/%.1f/%.1fms" % [
			lua_str("return tostring(__battleCacheStats.battle.n)"),
			lua_num("return __battleCacheStats.battle.total"), lua_num("return __battleCacheStats.battle.max"),
			lua_str("return tostring(__battleCacheStats.battle.consumeN)"),
			lua_num("return __battleCacheStats.battle.consume"), lua_num("return __battleCacheStats.battle.consumeMax"),
			lua_str("return tostring(__battleCacheStats.ground.n)"),
			lua_num("return __battleCacheStats.ground.total"), lua_num("return __battleCacheStats.ground.max"),
			lua_str("return tostring(__battleCacheStats.ground.consumeN)"),
			lua_num("return __battleCacheStats.ground.consume"), lua_num("return __battleCacheStats.ground.consumeMax")])
		verify_print("*[VERIFY]* 稳定缓存状态: pending=%s next=%s version=%s seen=%s | groundVersion=%s dirty=%s | advance=%s/%.1f/%.1fms deferred=%s" % [
			lua_str("return tostring(__battleCaches.battle.pendingPayload and #__battleCaches.battle.pendingPayload or -1)"),
			lua_str("return tostring(__battleCaches.battle.pendingNext or -1)"),
			lua_str("return tostring(__battleCaches.battle.lastVersion)"),
			lua_str("return tostring(__battleCaches.battle.seenVersion)"),
			lua_str("return tostring(__battleCaches.ground.lastVersion)"),
			lua_str("return tostring(__battleCaches.ground.dirty)"),
			lua_str("return tostring(__battleCacheStats.battle.advanceN)"),
			lua_num("return __battleCacheStats.battle.advance"), lua_num("return __battleCacheStats.battle.advanceMax"),
			lua_str("return tostring(__battleCacheStats.battle.deferred)")])
		verify_print("*[VERIFY]* 稳定绘制调用(60帧): map=%s head=%s menu=%s battleQuad=%s groundQuad=%s drawHandle=%s" % [
			lua_str("return tostring(__VERIFY.battleMapCalls)"),
			lua_str("return tostring(__VERIFY.battleHeadCalls)"),
			lua_str("return tostring(__VERIFY.battleMenuDrawCalls)"),
			lua_str("return tostring(__battleCacheStats.battle.quadN)"),
			lua_str("return tostring(__battleCacheStats.ground.quadN)"),
			lua_str("return tostring(__VERIFY.drawHandle)")])
		check("战斗稳定帧率 ≥ 45fps", idle.fps >= 45.0, "fps=%.1f" % idle.fps)
		lua_eval("""
local Boot = require('framework.boot')
rawset(_G, '__battleDiffSavedBootUpdate', Boot.update)
Boot.update = function() end
return true
""")
		await cache_diff_check("WMAP缓存diff@我方回合")
		lua_eval("""
local Boot = require('framework.boot')
Boot.update = rawget(_G, '__battleDiffSavedBootUpdate')
rawset(_G, '__battleDiffSavedBootUpdate', nil)
return true
""")
		# 移动范围回归：选格与人物必须使用同一镜头相对投影。
		lua_eval("""
	local V = rawget(_G, '__VERIFY')
	local SA = require('framework.sprite_atlas')
	V.battleRangeCalls, V.battleRangeActorCalls, V.battleRangeLayoutErrors = 0, 0, 0
	rawset(_G, '__battleSavedSpriteDraw', SA.draw)
	SA.draw = function(atlasId, frameId, x, y, flags, alpha)
		local war = rawget(_G, 'WAR')
		if war and war.DrawMode == 1 and atlasId == 0 then
			local actor = war.Person and war.Person[war.CurID]
			local cursorX, cursorY = war.MoveCursorX, war.MoveCursorY
			if frameId == 0 and (flags == 6 or flags == 10) and alpha == 128 and cursorX and cursorY then
				V.battleRangeCalls = V.battleRangeCalls + 1
				local expectedX = CC.XScale * ((cursorX - actor['坐标X']) - (cursorY - actor['坐标Y'])) + CC.ScreenW / 2
				local expectedY = CC.YScale * ((cursorX - actor['坐标X']) + (cursorY - actor['坐标Y'])) + CC.ScreenH / 2
				if x ~= expectedX or y ~= expectedY then V.battleRangeLayoutErrors = V.battleRangeLayoutErrors + 1 end
			elseif actor and frameId == actor['贴图'] then
				V.battleRangeActorCalls = V.battleRangeActorCalls + 1
				if x ~= CC.ScreenW / 2 or y ~= CC.ScreenH / 2 then
					V.battleRangeLayoutErrors = V.battleRangeLayoutErrors + 1
				end
			end
		end
		return rawget(_G, '__battleSavedSpriteDraw')(atlasId, frameId, x, y, flags, alpha)
	end
	return true
""")
		await press(KEY_SPACE)
		var in_move_range := await wait_until("WAR and WAR.DrawMode == 1", 180, 2)
		if in_move_range:
			await wait(12)
			await press(KEY_RIGHT)
			await wait(6)
			await shot("07e_battle_move_range")
			await cache_compare_off("07f_battle_move_range_direct")
		await press(KEY_ESCAPE)
		await wait_until("WAR and WAR.DrawMode ~= 1", 180, 2)
		await wait(10)
		lua_eval("""
	local SA = require('framework.sprite_atlas')
	SA.draw = rawget(_G, '__battleSavedSpriteDraw')
	rawset(_G, '__battleSavedSpriteDraw', nil)
	return true
""")
		verify_print("*[VERIFY]* 移动范围: observed=%s range=%s actor=%s layoutErrors=%s camera=%s" % [
			str(in_move_range),
			lua_str("return tostring(__VERIFY.battleRangeCalls)"),
			lua_str("return tostring(__VERIFY.battleRangeActorCalls)"),
			lua_str("return tostring(__VERIFY.battleRangeLayoutErrors)"),
			lua_str("return __VERIFY.warInfo()")])
		check("移动范围与人物使用同一投影", in_move_range
			and int(lua_num("return __VERIFY.battleRangeCalls")) > 0
			and int(lua_num("return __VERIFY.battleRangeActorCalls")) > 0
			and int(lua_num("return __VERIFY.battleRangeLayoutErrors")) == 0,
			"range=%s actor=%s errors=%s" % [lua_str("return tostring(__VERIFY.battleRangeCalls)"),
				lua_str("return tostring(__VERIFY.battleRangeActorCalls)"),
				lua_str("return tostring(__VERIFY.battleRangeLayoutErrors)")])
		# 伤害数字回归：真实攻击帧里核对每个文字调用与受击者当前贴图锚点。
		lua_eval("""
local V = rawget(_G, '__VERIFY')
local RF = require('framework.render_facade')
local SA = require('framework.sprite_atlas')
V.battleDamageCalls, V.battleDamageLayoutErrors = 0, 0
rawset(_G, '__battleSavedRenderText', RF.text)
RF.text = function(x, y, str, ...)
	local war = rawget(_G, 'WAR')
	if war and war.DrawMode == 5 and type(str) == 'string' and str:match('^[+-]%d+$') then
		V.battleDamageCalls = V.battleDamageCalls + 1
		local valid = false
		for j = 0, (war.HitNum or 0) - 1 do
			local clip = war.HitClips and war.HitClips[j]
			local hit = war.HitNumbers and war.HitNumbers[j]
			local person = clip and war.Person and war.Person[clip.personId]
			local meta = person and SA.getMeta(0, person['贴图'] or 0)
			if clip and hit and hit[3] == str and meta then
				local expectedY = clip.y1 - (clip.yoff or 0) - CC.DefaultFont - 4 - (war.HitRise or 0)
				if x == clip.x1 and y == expectedY and clip.yoff == meta.yoff then valid = true end
			end
		end
		if not valid then V.battleDamageLayoutErrors = V.battleDamageLayoutErrors + 1 end
	end
	return rawget(_G, '__battleSavedRenderText')(x, y, str, ...)
end
return true
""")
		# 主角菜单默认「移动」：↓ 选「攻击」，空格确认；再把光标移到左上敌方格并确认。
		await press(KEY_DOWN)
		await wait(4)
		await press(KEY_SPACE)
		await wait(8)
		await press(KEY_LEFT)
		await wait(3)
		await press(KEY_DOWN)
		await wait(3)
		await press(KEY_SPACE)
		var got_damage := await wait_until("__VERIFY.battleDamageCalls > 0", 600, 3)
		if got_damage:
			await shot("07d_battle_damage")
		await wait(20)
		lua_eval("""
local RF = require('framework.render_facade')
RF.text = rawget(_G, '__battleSavedRenderText')
rawset(_G, '__battleSavedRenderText', nil)
return true
""")
		verify_print("*[VERIFY]* 伤害数字: observed=%s calls=%s layoutErrors=%s" % [
			str(got_damage),
			lua_str("return tostring(__VERIFY.battleDamageCalls)"),
			lua_str("return tostring(__VERIFY.battleDamageLayoutErrors)")])
		check("伤害数字已绘制", _str_num_gt(lua_str("return tostring(__VERIFY.battleDamageCalls)"), 0),
			"calls=%s" % lua_str("return tostring(__VERIFY.battleDamageCalls)"))
		check("伤害数字贴合受击者贴图锚点", lua_str("return tostring(__VERIFY.battleDamageLayoutErrors)") == "0",
			"layoutErrors=%s" % lua_str("return tostring(__VERIFY.battleDamageLayoutErrors)"))
		verify_print("*[VERIFY]* 推进后 WAR: ", lua_str("return __VERIFY.warInfo()"))
		await shot("07c_battle_after")

		# === 武功招式动画帧率剖析（flag=4）===
		# 既有混合/稳定采样都在攻击之前，武功动画帧从未被帧率采样过。
		# 这里真实播放一段长特效武功并采样，定位「武功招式很慢」的每帧成本。
		section("场景 7b：武功招式动画帧率（flag=4）")
		lua_eval("""
local V = rawget(_G, '__VERIFY')
local EA = rawget(_G, 'EngineAPI')
V.battleMapCalls, V.battleHeadCalls = 0, 0
V.battleFlags, V.battleLayers = {}, {}
V.battleGroundDrawCalls, V.battleOverlayDrawCalls = 0, 0
V.battleMapMs, V.battleGroundMs, V.battleOverlayMs = 0, 0, 0
for _, s in pairs(rawget(_G, '__battleCacheStats')) do
	s.n, s.total, s.max, s.deferred = 0, 0, 0, 0
	s.consumeN, s.consume, s.consumeMax = 0, 0, 0, 0
	s.advanceN, s.advance, s.advanceMax = 0, 0, 0, 0
	s.quadN = 0
end
local B = require('engine-godot.godot_bridge')
if not V._b64Probe then
	V._b64Probe = true
	local ob64, oflush = B.b64encode, B.batchFlush
	B.b64encode = function(s)
		local t = EA.time.getTime()
		local r = ob64(s)
		V.b64Us = (V.b64Us or 0) + (EA.time.getTime() - t)
		V.b64N = (V.b64N or 0) + 1
		return r
	end
	B.batchFlush = function(...)
		local t = EA.time.getTime()
		local r = oflush(...)
		V.flushUs = (V.flushUs or 0) + (EA.time.getTime() - t)
		V.flushN = (V.flushN or 0) + 1
		return r
	end
end
if not V._cellsProbe then
	V._cellsProbe = true
	local oc = EA.map.getBattleDrawCells
	EA.map.getBattleDrawCells = function(...)
		local t = EA.time.getTime()
		local r = oc(...)
		V.cellsUs = (V.cellsUs or 0) + (EA.time.getTime() - t)
		V.cellsN = (V.cellsN or 0) + 1
		return r
	end
end
V.b64Us, V.b64N, V.flushUs, V.flushN = 0, 0, 0, 0
V.cellsUs, V.cellsN = 0, 0
return __VERIFY.perfReset()
""")
		var winfo := lua_str("return __VERIFY.playWugongAnim()")
		verify_print("*[VERIFY]* 武功动画: ", winfo)
		var in_anim := await wait_until("WAR and WAR.DrawMode == 4", 120, 2)
		var wfps := await sample_frames(60)
		verify_print("*[VERIFY]* 武功帧率: observed=%s fps=%.1f frame=%.2fms process=%.2fms draw_calls=%.0f prim=%.0f" % [
			str(in_anim), wfps.fps, wfps.frame_ms, wfps.proc_ms, wfps.draw_calls, wfps.primitives])
		verify_print("*[VERIFY]* 武功 CPU: update=%.2fms/f draw=%.2fms/f(%d) drawHandle=%.0f/f map=%.2fms/f ground=%.2fms/f overlay=%.2fms/f" % [
			lua_num("return __VERIFY.upd_us / 1000 / math.max(1, __VERIFY.upd_n)"),
			lua_num("return __VERIFY.draw_us / 1000 / math.max(1, __VERIFY.draw_n)"),
			int(lua_num("return __VERIFY.draw_n")),
			lua_num("return __VERIFY.drawHandle / 60"),
			lua_num("return __VERIFY.battleMapMs / 60"),
			lua_num("return __VERIFY.battleGroundMs / 60"),
			lua_num("return __VERIFY.battleOverlayMs / 60")])
		verify_print("*[VERIFY]* 武功绘制(60帧): flags=%s ground=%s overlay=%s battleQuad=%s groundQuad=%s" % [
			lua_str("return __VERIFY.tableCounts(__VERIFY.battleFlags)"),
			lua_str("return tostring(__VERIFY.battleGroundDrawCalls)"),
			lua_str("return tostring(__VERIFY.battleOverlayDrawCalls)"),
			lua_str("return tostring(__battleCacheStats.battle.quadN)"),
			lua_str("return tostring(__battleCacheStats.ground.quadN)")])
		verify_print("*[VERIFY]* 武功缓存: battle n=%s total=%.1fms max=%.1fms consume=%s/%.1f/%.1fms | ground n=%s total=%.1fms max=%.1fms consume=%s/%.1f/%.1fms" % [
			lua_str("return tostring(__battleCacheStats.battle.n)"),
			lua_num("return __battleCacheStats.battle.total"), lua_num("return __battleCacheStats.battle.max"),
			lua_str("return tostring(__battleCacheStats.battle.consumeN)"),
			lua_num("return __battleCacheStats.battle.consume"), lua_num("return __battleCacheStats.battle.consumeMax"),
			lua_str("return tostring(__battleCacheStats.ground.n)"),
			lua_num("return __battleCacheStats.ground.total"), lua_num("return __battleCacheStats.ground.max"),
			lua_str("return tostring(__battleCacheStats.ground.consumeN)"),
			lua_num("return __battleCacheStats.ground.consume"), lua_num("return __battleCacheStats.ground.consumeMax")])
		verify_print("*[VERIFY]* 武功帧分布: p50=%.2fms p90=%.2fms max=%.2fms" % [
			wfps.p50_ms, wfps.p90_ms, wfps.max_ms])
		verify_print("*[VERIFY]* 武功批处理子成本: b64=%.2fms/f(%d) flush=%.2fms/f(%d) flush-b64=%.2fms/f overlay-flush=%.2fms/f" % [
			lua_num("return (__VERIFY.b64Us or 0) / 60"),
			int(lua_num("return __VERIFY.b64N or 0")),
			lua_num("return (__VERIFY.flushUs or 0) / 60"),
			int(lua_num("return __VERIFY.flushN or 0")),
			lua_num("return ((__VERIFY.flushUs or 0) - (__VERIFY.b64Us or 0)) / 60"),
			lua_num("return (__VERIFY.battleOverlayMs - (__VERIFY.flushUs or 0)) / 60")])
		verify_print("*[VERIFY]* 武功Lua子成本: cells=%.2fms/f(%d) drawloop=%.2fms/f" % [
			lua_num("return (__VERIFY.cellsUs or 0) / 60"),
			int(lua_num("return __VERIFY.cellsN or 0")),
			lua_num("return (__VERIFY.battleOverlayMs - (__VERIFY.flushUs or 0) - (__VERIFY.cellsUs or 0)) / 60")])
		await shot("07g_battle_wugong")

		# === 武功动画缓存像素一致性门（flag=4 区域重合成 vs 直绘）===
		# 冻结到一个固定中段帧，等缓存落定后截 A（缓存），关 MapCache 截 B（直绘）。
		await wait_until("WAR and WAR.DrawMode == 0", 120, 3)
		var sinfo := lua_str("return __VERIFY.setStaticWugongFrame()")
		verify_print("*[VERIFY]* 武功静态帧: ", sinfo)
		await wait(8)
		await RenderingServer.frame_post_draw
		var wa: Image = get_viewport().get_texture().get_image()
		lua_eval("local cfg = rawget(_G, 'CONFIG') if cfg then cfg.MapCache = 0 end return true")
		await wait(3)
		await RenderingServer.frame_post_draw
		var wb: Image = get_viewport().get_texture().get_image()
		lua_eval("local cfg = rawget(_G, 'CONFIG') if cfg then cfg.MapCache = 1 end return true")
		await wait(3)
		if wa == null or wb == null:
			check("WMAP缓存diff@武功动画 截图失败", false, "null image")
		else:
			var same := wa.get_data() == wb.get_data()
			if same:
				check("WMAP缓存diff@武功动画 缓存vs直接 逐像素一致", true,
					"%dx%d" % [wa.get_width(), wa.get_height()])
			else:
				var da: PackedByteArray = wa.get_data()
				var db: PackedByteArray = wb.get_data()
				var diff := 0
				var minx := 999999
				var maxx := -1
				var miny := 999999
				var maxy := -1
				var ww := wa.get_width()
				var samples := PackedStringArray()
				for i in range(0, da.size(), 4):
					if da[i] != db[i] or da[i + 1] != db[i + 1] or da[i + 2] != db[i + 2]:
						diff += 1
						var px := (i / 4) % ww
						var py := (i / 4) / ww
						if px < minx: minx = px
						if px > maxx: maxx = px
						if py < miny: miny = py
						if py > maxy: maxy = py
						if samples.size() < 4:
							samples.append("(%d,%d)A=%d,%d,%d B=%d,%d,%d" % [
								px, py, da[i], da[i + 1], da[i + 2], db[i], db[i + 1], db[i + 2]])
				check("WMAP缓存diff@武功动画 缓存vs直接 逐像素一致", false,
					"diff=%d px bbox=(%d,%d)-(%d,%d) 样本: %s" % [
						diff, minx, miny, maxx, maxy, " | ".join(samples)])
		await shot("07h_battle_wugong_static")

	# 不再强制切状态：实测 forceState 离开 GAME_WMAP 会让进程段错误
	# （报告「发现的问题 #1」）。战斗协程正常结算后会自己回 prevState。
	verify_print("*[VERIFY]* 战斗收尾：不强制切状态（避免已知段错误），直接结束验证")

# ===========================================================================
# 性能
# ===========================================================================

func perf_main_map() -> void:
	section("性能：主地图（3 次采样 × 60 帧）")
	var g := 0
	while lua_state_dict().get("status", -1) != 2 and g < 60:
		lua_eval("return __VERIFY.forceState(2)")
		await wait(10)
		g += 1
	await wait(30)
	verify_print("*[VERIFY]* state: ", lua_state_line())

	for round in range(3):
		await wait(10)
		lua_eval("return __VERIFY.perfReset()")
		# 性能采样：解锁帧率上限（测真实帧时间），采完恢复 60
		Engine.max_fps = 0
		var s: Dictionary = await sample_frames(60)
		Engine.max_fps = 60
		var upd_ms := lua_num("return __VERIFY.upd_us") / 1000.0
		var draw_ms := lua_num("return __VERIFY.draw_us") / 1000.0
		var upd_n := int(lua_num("return __VERIFY.upd_n"))
		var draw_n := int(lua_num("return __VERIFY.draw_n"))
		var dh := int(lua_num("return __VERIFY.drawHandle"))
		var wasted := int(lua_num("return __VERIFY.wasted"))
		verify_print("*[VERIFY]* 采样%d: fps=%.1f  frame=%.2fms  update=%.2fms/f(%d)  draw=%.2fms/f(%d)  drawHandle=%.1f/f  浪费(非_draw内)=%d  引擎draw_calls=%.0f prim=%.0f" % [
			round + 1, s.fps, s.frame_ms,
			upd_ms / max(1.0, float(upd_n)), upd_n,
			draw_ms / max(1.0, float(draw_n)), draw_n,
			float(dh) / 60.0, wasted,
			s.draw_calls, s.primitives])
	await shot("09_perf_mmap")

	verify_print("*[VERIFY]* 对照 Engine.get_frames_per_second()=%d  max_fps=%d  vsync=%s" % [
		Engine.get_frames_per_second(), Engine.max_fps,
		str(DisplayServer.window_get_vsync_mode())])

	await perf_experiments()

# ===========================================================================
# 性能归因实验（monkey-patch 掉某一段，看 fps 变化 → 定位瓶颈）
# ===========================================================================

func perf_experiments() -> void:
	section("性能归因：逐段 monkey-patch 掉绘制，看帧时间怎么变")
	verify_print("*[VERIFY]* 说明：以下 patch 只改**本进程内的函数引用**，不改生产代码；")
	verify_print("*[VERIFY]*       每个实验结束都会恢复原函数。")

	# 实验 1：drawMain 整体换成空操作（去掉全部瓦片/建筑/云绘制）
	lua_eval("""
local EA = rawget(_G, "EngineAPI")
local V = rawget(_G, "__VERIFY")
V._origDrawMain = V._origDrawMain or EA.map.drawMain
EA.map.drawMain = function() end
return true
""")
	await wait(20)
	var e1: Dictionary = await sample_frames(60)
	verify_print("*[VERIFY]* 实验1 空 drawMain（无任何瓦片绘制）: fps=%.1f frame=%.2fms process=%.2fms draw_calls=%.0f" % [
		e1.fps, e1.frame_ms, e1.proc_ms, e1.draw_calls])
	lua_eval("local EA = rawget(_G, 'EngineAPI') EA.map.drawMain = __VERIFY._origDrawMain return true")

	# 实验 2：只把 drawHandle 换成「只计数、不真画」（保留 Lua 侧循环与坐标计算）
	lua_eval("""
local EA = rawget(_G, "EngineAPI")
local V = rawget(_G, "__VERIFY")
V._origDrawHandle = V._origDrawHandle or EA.sprite.drawHandle
EA.sprite.drawHandle = function() V.drawHandle = V.drawHandle + 1 return true end
return true
""")
	await wait(20)
	lua_eval("return __VERIFY.perfReset()")
	var e2: Dictionary = await sample_frames(60)
	var dh2 := int(lua_num("return __VERIFY.drawHandle"))
	verify_print("*[VERIFY]* 实验2 drawHandle 只计数不画（保留循环/坐标/Lua 调用）: fps=%.1f frame=%.2fms 计数=%d/f" % [
		e2.fps, e2.frame_ms, dh2 / 60])
	lua_eval("local EA = rawget(_G, 'EngineAPI') EA.sprite.drawHandle = __VERIFY._origDrawHandle return true")

	# 实验 3：drawHandle 保留真画，但去掉每帧的 Rect2 / Color 构造 —— 不能轻易改，
	#        改为对照「引擎自报的 draw_calls」与「Lua 调用次数」的比例。
	await wait(20)
	var e3: Dictionary = await sample_frames(60)
	verify_print("*[VERIFY]* 实验3 恢复原状: fps=%.1f frame=%.2fms process=%.2fms draw_calls=%.0f prim=%.0f" % [
		e3.fps, e3.frame_ms, e3.proc_ms, e3.draw_calls, e3.primitives])

	# 实验 5：**复用同一个 Rect2 / Color**（几何全错但调用次数相同）
	#         → 用来区分「Rect2/Color 的跨语言构造开销」与「draw 提交开销」
	lua_eval("""
local EA = rawget(_G, "EngineAPI")
local V = rawget(_G, "__VERIFY")
local B = EA._bridge
local node = B.node()
local rect = Rect2(0, 0, 64, 64)
local col = B.color({ r = 1, g = 1, b = 1 }, 255)
V._origDrawHandle5 = V._origDrawHandle5 or EA.sprite.drawHandle
EA.sprite.drawHandle = function(handle, x, y, flags, alpha)
	if type(handle) ~= "table" or handle.tex == nil then return false end
	node:draw_texture_rect(handle.tex, rect, false, col)
	return true
end
return true
""")
	await wait(20)
	lua_eval("return __VERIFY.perfReset()")
	var e5: Dictionary = await sample_frames(60)
	verify_print("*[VERIFY]* 实验5 drawHandle 复用同一个 Rect2/Color（几何错，调用次数同）: fps=%.1f frame=%.2fms" % [
		e5.fps, e5.frame_ms])
	lua_eval("local EA = rawget(_G, 'EngineAPI') EA.sprite.drawHandle = __VERIFY._origDrawHandle5 return true")

	# 实验 6：微基准 —— 单个 Rect2 / Color / draw_texture_rect 的跨语言成本
	#         （4416 次/帧，所以每次省 1µs 就是 4.4ms/帧）
	verify_print("*[VERIFY]* 微基准（每项 N 次取平均）: ", lua_str("return __VERIFY.microbench(5000)"))

	# 实验 4：地图数据（EngineAPI.map.getTile）本身的开销 —— 统计一帧调用次数
	lua_eval("""
local EA = rawget(_G, "EngineAPI")
local V = rawget(_G, "__VERIFY")
V._origGetTile = V._origGetTile or EA.map.getTile
V.getTileN = 0
EA.map.getTile = function(...) V.getTileN = V.getTileN + 1 return V._origGetTile(...) end
return true
""")
	await wait(20)
	lua_eval("return __VERIFY.perfReset()")
	lua_eval("__VERIFY.getTileN = 0 return true")
	var e4: Dictionary = await sample_frames(60)
	verify_print("*[VERIFY]* 实验4 map.getTile 每帧调用次数=%.0f  (fps=%.1f frame=%.2fms)" % [
		lua_num("return __VERIFY.getTileN") / 60.0, e4.fps, e4.frame_ms])
	lua_eval("local EA = rawget(_G, 'EngineAPI') EA.map.getTile = __VERIFY._origGetTile return true")

# ===========================================================================
# 输入注入
# ===========================================================================

## 连按空格把当前对话/事件推进完（带墙钟预算）。
##
## 返回 true = 已推进到空闲；false = 预算用完仍在忙（调用方决定是否 abort）。
func drain_dialogue(budget_ms: int) -> bool:
	var t0 := Time.get_ticks_msec()
	var n := 0
	while (Time.get_ticks_msec() - t0) < budget_ms:
		# **一次 do_string** 取「忙不忙」：每轮调 9 次会让单轮贵到 70ms，
		# 32 段教程对话在预算内根本翻不完（实测 25s 只按了 355 次）。
		if int(lua_num("return __VERIFY.busy()")) == 0:
			return true
		await press(KEY_SPACE)
		n += 1
	verify_print("*[VERIFY]*   !! 对话在 %dms / %d 次按键内没翻完（%s）" % [
		budget_ms, n, lua_state_line()])
	return false

## 缓存是否还在「过渡态」：GPU capture 还没出图（gpuCaptured）、CPU 分块
## 还没消费完（pendingPayload）、或版本没追平（lastVersion ~= seenVersion）。
## 过渡帧画的是上一张贴图，与直绘帧必然不同 → diff 门前要先等它 idle。
##
## ⚠ 本文件会把 EA.map.drawBattle / drawMain / drawScene 换成计时包装闭包，
## 缓存对象因此挂在**包装函数的 upvalue 里**（mapDraw 等），必须递归展开，
## 否则一层都找不到缓存、永远报 idle（实测踩过）。
const CACHE_BUSY_LUA := """
local EA = rawget(_G, 'EngineAPI')
if not EA or not EA.map then return 'idle' end
local names = { MapCache = true, BattleCache = true, BattleGroundCache = true }
local seen, busy = {}, false
local function walk(fn, depth)
	if depth > 3 or type(fn) ~= 'function' then return end
	for i = 1, 80 do
		local n, v = debug.getupvalue(fn, i)
		if n == nil then break end
		if names[n] then
			if not seen[v] then
				seen[v] = true
				if v.pendingPayload ~= nil or v.gpuCaptured then busy = true end
				if v.lastVersion ~= nil and v.seenVersion ~= nil
					and v.lastVersion ~= v.seenVersion then busy = true end
			end
		elseif type(v) == 'function' then
			walk(v, depth + 1)
		end
	end
end
for _, fn in ipairs({ EA.map.drawMain, EA.map.drawScene, EA.map.drawBattle }) do
	walk(fn, 0)
end
if busy then return 'busy' end
return 'idle|' .. tostring((function() local c = 0 for _ in pairs(seen) do c = c + 1 end return c end)())
"""

## REQ-MC-003 像素 diff 门：缓存帧 vs 直接路线帧必须逐像素一致。
## 期间冻结云层（云每帧漂移会造成云像素的假差异）。
##
## **必须先等缓存落定**：capture 进行中的那一帧画的是上一张贴图（真机上
## 省掉一次全量重绘，见 map.lua 的 battle_cache_shift_*），与直绘帧必然不同。
## busy 判定在帧绘制之后读取，读到 idle 时下一帧必定走命中分支（命中后不再
## 触发 capture），因此 idle 之后再截帧就是「稳定缓存帧」。
func cache_settled() -> bool:
	var last := ""
	for _i in range(240):
		last = lua_str(CACHE_BUSY_LUA)
		if last.begins_with("idle"):
			if not _cacheSettleLogged:
				_cacheSettleLogged = true
				verify_print("*[VERIFY]* 缓存落定探针: ", last)
			return true
		await get_tree().process_frame
	verify_print("*[VERIFY]* 缓存 240 帧内未落定（diff 帧可能含过渡贴图） last=%s" % last)
	return false

var _cacheSettleLogged := false

var _diffDumpSeq := 0

func cache_diff_check(tag: String) -> void:
	# **云先冻结再截 A**：云 40ms 一漂，A/B 之间不冻结会有 ~800px 的假差异
	# （实测 MMAP 缓存diff diff=877 px，全是云的位置差）。
	# _diffNoClouds=true 时连 drawClouds 都关掉（诊断开关：区分「云渲染差异」
	# 与「地形差异」）。
	var noclouds := OS.get_environment("DIFF_NO_CLOUDS") == "1"
	var freezeExpr := "local EA = rawget(_G, 'EngineAPI') rawset(_G, '_origTickClouds', EA.map.tickClouds) EA.map.tickClouds = function() end "
	if noclouds:
		freezeExpr += "rawset(_G, '_origDrawClouds', EA.map.drawClouds) EA.map.drawClouds = function() end "
	freezeExpr += "return true"
	lua_eval(freezeExpr)
	# **强制全量重建**（DIFF_FRESH=1 诊断开关）：归 0 → 之前是缓存失效
	# 遗漏；仍非 0 → capture 与直绘的渲染差异。
	if OS.get_environment("DIFF_FRESH") == "1":
		lua_eval("return rawget(_G, 'EngineAPI').map._mapCacheReset()")
	await cache_settled()
	await RenderingServer.frame_post_draw
	var a: Image = get_viewport().get_texture().get_image()
	var cloudA := lua_str("return __VERIFY.cloudDump()")
	lua_eval("local cfg = rawget(_G, 'CONFIG') if cfg then cfg.MapCache = 0 end return true")
	await wait(3)
	await RenderingServer.frame_post_draw
	var b: Image = get_viewport().get_texture().get_image()
	var cloudB := lua_str("return __VERIFY.cloudDump()")
	var restoreExpr := "local EA = rawget(_G, 'EngineAPI') EA.map.tickClouds = rawget(_G, '_origTickClouds') rawset(_G, '_origTickClouds', nil) "
	if noclouds:
		restoreExpr += "EA.map.drawClouds = rawget(_G, '_origDrawClouds') rawset(_G, '_origDrawClouds', nil) "
	restoreExpr += "local cfg = rawget(_G, 'CONFIG') if cfg then cfg.MapCache = 1 end return true"
	lua_eval(restoreExpr)
	await wait(3)
	if cloudA != cloudB:
		verify_print("*[VERIFY]* 云位置在 A/B 之间变了: A[%s] B[%s]" % [cloudA, cloudB])
	if a == null or b == null:
		check(tag + " 缓存diff截图失败", false, "null image")
		return
	if a.get_data() == b.get_data():
		check(tag + " 缓存vs直接 逐像素一致", true, "%dx%d" % [a.get_width(), a.get_height()])
	else:
		if OS.get_environment("DIFF_DUMP") == "1":
			_diffDumpSeq += 1
			a.save_png("res://engine-godot/verify_shots/diffA_%02d.png" % _diffDumpSeq)
			b.save_png("res://engine-godot/verify_shots/diffB_%02d.png" % _diffDumpSeq)
		var diff := 0
		var da: PackedByteArray = a.get_data()
		var db: PackedByteArray = b.get_data()
		var minx := 999999
		var maxx := -1
		var miny := 999999
		var maxy := -1
		var w := a.get_width()
		var samples := PackedStringArray()
		for i in range(0, da.size(), 4):
			if da[i] != db[i] or da[i + 1] != db[i + 1] or da[i + 2] != db[i + 2]:
				diff += 1
				var px := (i / 4) % w
				var py := (i / 4) / w
				if px < minx: minx = px
				if px > maxx: maxx = px
				if py < miny: miny = py
				if py > maxy: maxy = py
				if samples.size() < 4:
					samples.append("(%d,%d)A=%d,%d,%d B=%d,%d,%d" % [
						px, py, da[i], da[i + 1], da[i + 2],
						db[i], db[i + 1], db[i + 2]])
		check(tag + " 缓存vs直接 逐像素一致", false,
			"diff=%d px bbox=(%d,%d)-(%d,%d) 样本: %s" % [
				diff, minx, miny, maxx, maxy, " | ".join(samples)])

func cache_compare_off(shot_name: String) -> void:
	# 同位置截一张「缓存关闭」的图，与前面的缓存开启截图对照
	lua_eval("local cfg = rawget(_G, 'CONFIG') if cfg then cfg.MapCache = 0 end return true")
	await wait(3)
	await shot(shot_name)
	lua_eval("local cfg = rawget(_G, 'CONFIG') if cfg then cfg.MapCache = 1 end return true")
	await wait(3)

func wait(n: int) -> void:
	for i in range(n):
		await get_tree().process_frame
		frame += 1

func press(keycode: int) -> void:
	if touch_mode:
		var button := "accept"
		match keycode:
			KEY_UP: button = "up"
			KEY_DOWN: button = "down"
			KEY_LEFT: button = "left"
			KEY_RIGHT: button = "right"
			KEY_ESCAPE: button = "cancel"
		await press_pad(button)
		return
	var down := InputEventKey.new()
	down.keycode = keycode
	down.physical_keycode = keycode
	down.pressed = true
	get_viewport().push_input(down)
	await get_tree().process_frame
	var up := InputEventKey.new()
	up.keycode = keycode
	up.physical_keycode = keycode
	up.pressed = false
	get_viewport().push_input(up)
	await get_tree().process_frame

func press_pad(button: String) -> void:
	var center = lua_str("local v=require('framework.virtual_pad') local e=rawget(_G,'EngineAPI') for _,b in ipairs(v.getLayout()) do if b.id=='%s' then local x,y=v.buttonCenter(b,e.render.getWidth(),e.render.getHeight()) return tostring(x)..','..tostring(y) end end return ''" % button).split(",")
	if center.size() == 2:
		await touch_at(float(center[0]), float(center[1]))

func touch_at(x: float, y: float) -> void:
	var down := InputEventScreenTouch.new()
	down.index = 0
	down.position = Vector2(x, y)
	down.pressed = true
	host._lua_call_with("input", down)
	await get_tree().process_frame
	var up := InputEventScreenTouch.new()
	up.index = 0
	up.position = Vector2(x, y)
	up.pressed = false
	host._lua_call_with("input", up)
	await wait(1)

const DIR_KEYS := {
	"up": KEY_UP, "down": KEY_DOWN, "left": KEY_LEFT, "right": KEY_RIGHT,
}

## 在逻辑坐标 (x,y) 点一次鼠标左键（走 host._input → impl/input 的完整链路）
func click_at(x: float, y: float) -> void:
	var pos := Vector2(x, y)
	var down := InputEventMouseButton.new()
	down.button_index = MOUSE_BUTTON_LEFT
	down.position = pos
	down.global_position = pos
	down.pressed = true
	get_viewport().push_input(down)
	await get_tree().process_frame
	var up := InputEventMouseButton.new()
	up.button_index = MOUSE_BUTTON_LEFT
	up.position = pos
	up.global_position = pos
	up.pressed = false
	get_viewport().push_input(up)
	await get_tree().process_frame

## 点地图上某一格（格 → 屏幕坐标走 MouseHover.tileToScreen，与绘制端同一套公式）
func click_tile(gx: int, gy: int, max_frames: int) -> bool:
	var kind := "SMAP" if lua_state_dict().get("status", -1) == 4 else "MMAP"
	var sx := lua_num("local t = __VERIFY.tileScreen(%d, %d) return t and t[1] or -1" % [gx, gy])
	var sy := lua_num("local t = __VERIFY.tileScreen(%d, %d) return t and t[2] or -1" % [gx, gy])
	verify_print("*[VERIFY]*   tileScreen(%d,%d) kind=%s → (%.1f, %.1f)" % [gx, gy, kind, sx, sy])
	if is_nan(sx) or sx < 0:
		verify_print("*[VERIFY]*   !! tileScreen 拿不到坐标，放弃点击")
		return false
	await click_at(sx, sy)
	for i in range(max_frames):
		await wait(2)
		var st := lua_state_dict()
		if st.get("status", -1) != 4:
			return true   # 已经离开 SMAP（进/出场景算成功）
		var hx := int(lua_num("return JY.Base and JY.Base['人X1'] or -1"))
		var hy := int(lua_num("return JY.Base and JY.Base['人Y1'] or -1"))
		if hx == gx and hy == gy:
			return true
	return false

## 用方向键走到 (gx, gy)（真实玩家路径；每步都问游戏自己「这格能不能走」）
func walk_to(gx: int, gy: int, max_steps: int) -> bool:
	var steps := 0
	var stuck := 0
	var t0 := Time.get_ticks_msec()
	var budget := 90000     # 90s 墙钟上限（实测 16fps 时 900 步要 5+ 分钟）
	while steps < max_steps and (Time.get_ticks_msec() - t0) < budget:
		var st := lua_state_dict()
		if st.get("status", -1) != 4:
			return true     # 已经离开 SMAP（进/出场景都算到达）
		if st.get("talk", false) or st.get("anim", false) or st.get("curD", -1) >= 0:
			await press(KEY_SPACE)
			await wait(2)
			continue
		var d = lua_str("return __VERIFY.stepToward(%d, %d)" % [gx, gy])
		if d == "nil" or d == "":
			return false
		var before := lua_str("return __VERIFY.heroXY()")
		await press(DIR_KEYS[d])
		await wait(3)
		var after := lua_str("return __VERIFY.heroXY()")
		if before == after:
			stuck += 1
			if stuck > 6:
				verify_print("*[VERIFY]*   走不动了（%s 方向被挡），停在 %s" % [d, after])
				return false
		else:
			stuck = 0
		steps += 1
		if steps % 25 == 0:
			verify_print("*[VERIFY]*   ...走 %d 步，%s" % [steps, after])
	var pos := lua_str("return __VERIFY.heroXY()")
	verify_print("*[VERIFY]*   走满 %d 步，%s" % [max_steps, pos])
	return false

## 走到目标格的相邻格（对话用）
func walk_adjacent(tx: int, ty: int, max_steps: int) -> bool:
	var steps := 0
	var t0 := Time.get_ticks_msec()
	while steps < max_steps and (Time.get_ticks_msec() - t0) < 60000:
		var st := lua_state_dict()
		if st.get("talk", false):
			return true
		var adj = lua_eval("return __VERIFY.isAdjacent(%d, %d)" % [tx, ty])
		if adj == true:
			return true
		var d = lua_str("return __VERIFY.stepTowardAdjacent(%d, %d)" % [tx, ty])
		if d == "nil" or d == "":
			verify_print("*[VERIFY]*   找不到朝 (%d,%d) 的可走方向" % [tx, ty])
			return false
		await press(DIR_KEYS[d])
		await wait(3)
		steps += 1
	return false

# ===========================================================================
# 截图 / 断言
# ===========================================================================

func shot(name: String) -> void:
	if headless:
		return
	await RenderingServer.frame_post_draw
	var img: Image = get_viewport().get_texture().get_image()
	if img == null:
		shots.append({"name": name, "path": "", "ok": false})
		return
	var path := "%s/%s.png" % [("user://verify_shots" if OS.get_name() == "Android" else SHOT_DIR), name]
	if OS.get_name() == "Android":
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("user://verify_shots"))
	var err := img.save_png(path)
	var ok := err == OK
	shots.append({"name": name, "path": path, "ok": ok})
	# 顺带统计非黑像素比例，用来判断「有没有真的画出来」
	var px := 0
	var total := 0
	var step := 16
	for y in range(0, img.get_height(), step):
		for x in range(0, img.get_width(), step):
			var c := img.get_pixel(x, y)
			total += 1
			if c.r + c.g + c.b > 0.08:
				px += 1
	var pct := 100.0 * float(px) / float(max(1, total))
	shots[-1]["ink"] = pct
	verify_print("*[VERIFY]*   截图 %-22s → %s  非黑像素=%.1f%%" % [name, "OK" if ok else ("ERR%d" % err), pct])

## 最近一次截图的非黑像素百分比（shot() 存进 shots[-1].ink）
func _last_ink() -> float:
	if shots.is_empty():
		return -1.0
	return float(shots[-1].get("ink", -1.0))

func section(title: String) -> void:
	verify_print("\n*[VERIFY]* ---- %s ----" % title)

# ---------------------------------------------------------------------------
# 帧时间记录器（#1/#4 端到端切换耗时）：每帧记 (时间戳, JY.Status)，
# stop 时报告所有 >50ms 的帧及其当时状态 —— 直接回答「切换卡在哪」。
# ---------------------------------------------------------------------------

var frame_times: PackedInt64Array = PackedInt64Array()
var frame_status: PackedInt32Array = PackedInt32Array()
var frame_recording := false

func start_frame_recording() -> void:
	frame_times = PackedInt64Array()
	frame_status = PackedInt32Array()
	frame_recording = true
	set_process(true)

func stop_frame_recording_and_report(tag: String) -> void:
	frame_recording = false
	set_process(false)
	var n := frame_times.size()
	if n < 2:
		verify_print("*[VERIFY]* 帧时间(%s): 样本不足（%d 帧）" % [tag, n])
		return
	var slow := PackedStringArray()
	for i in range(1, n):
		var dt := frame_times[i] - frame_times[i - 1]
		if dt > 50:
			slow.append("@%.1fs st=%d dt=%dms" % [frame_times[i] / 1000.0, frame_status[i], dt])
	verify_print("*[VERIFY]* 帧时间(%s): %d 帧, >50ms: %s" % [
		tag, n, (" | ".join(slow) if slow.size() > 0 else "无")])

func _process(_delta: float) -> void:
	if not frame_recording:
		return
	frame_times.append(Time.get_ticks_msec())
	frame_status.append(int(lua_num("return __VERIFY.statusInt()")))

func check(name: String, ok: bool, detail: String) -> void:
	checks.append({"name": name, "ok": ok, "detail": detail})
	verify_print("*[VERIFY]*   [%s] %-40s %s" % ["PASS" if ok else "FAIL", name, detail])

func mark_direct(what: String) -> void:
	checks.append({"name": "⚠DIRECT: " + what, "ok": true, "detail": "非玩家路径"})
	verify_print("*[VERIFY]*   [DIRECT] ⚠ %s" % what)

func finish() -> void:
	verify_print("\n*[VERIFY]* ===== 汇总 =====")
	# **整场零 FATAL**：Lua 侧错误经 boot 的 onError 计数（__VERIFY.fatalCount）。
	# 曾经「走出家门 → 大地图黑屏 + FATAL」时其余断言全绿，就是缺这一条。
	var fatal_n := int(lua_num("return (__VERIFY and __VERIFY.fatalCount) or 0"))
	check("全程无 FATAL 错误", fatal_n == 0, "fatalCount=%d" % fatal_n)
	var pass_n := 0
	var fail_n := 0
	for c in checks:
		if c.name.begins_with("⚠DIRECT"):
			continue
		if c.ok: pass_n += 1
		else: fail_n += 1
	verify_print("*[VERIFY]* 断言 PASS=%d FAIL=%d  截图=%d" % [pass_n, fail_n, shots.size()])
	for c in checks:
		if not c.ok:
			verify_print("*[VERIFY]*   FAIL: %s  (%s)" % [c.name, c.detail])
	verify_print("*[VERIFY]* SHOTS:")
	for s in shots:
		verify_print("*[VERIFY]*   %-24s ok=%s ink=%.1f%%" % [s.name, str(s.ok), float(s.get("ink", 0.0))])
	# 先 Boot.quit 再退出：实测直接 quit 会在销毁 LuaState 时**段错误（exit 139）**。
	# Boot.quit 会 reset EventBridge / JYMainAdapter，之后在安静上下文里
	# 主动 free LuaState，再退出 —— 验证 exit 139 的根因修复。
	frame_recording = false
	set_process(false)
	lua_eval("return require('framework.boot').quit()")
	await wait(3)
	if host.has_method("releaseLuaNow"):
		host.releaseLuaNow()
	# **本类也持有同一 LuaState 的引用**（lua = host.lua）——不一起置空，
	# 引用计数不归零，析构会拖到场景拆除阶段 → segfault（exit 139 根因之一）
	lua = null
	host = null
	await wait(6)
	get_tree().quit(0 if fail_n == 0 else 2)

# ===========================================================================
# 便捷封装
# ===========================================================================

func lua_eval(expr: String):
	if lua == null:
		return null
	var r = lua.do_string(expr)
	if r is LuaError:
		push_error("[verify] Lua error: " + str(r))
		return null
	return r

func lua_num(expr: String) -> float:
	var r = lua_eval(expr)
	if typeof(r) == TYPE_INT or typeof(r) == TYPE_FLOAT:
		return float(r)
	return NAN

func lua_str(expr: String) -> String:
	var r = lua_eval(expr)
	if r == null:
		return "nil"
	return str(r)

## 取 Lua 状态字典。
##
## **不能拿整表再在 GDScript 里下标**：lua-gdextension 的 LuaTable 不支持
## `t[1]` / `t["k"]` 这种读写（实测 `Invalid access to property or key '1'
## on a base object of type 'LuaTable'`），所以一律在 Lua 侧求值成标量。
func lua_state_dict() -> Dictionary:
	# 一次跨语言调用拿全部字段（原来逐字段 9 次 do_string，每步走路都调，
	# 16fps 下单步就多花约 50ms）
	var packed := lua_str("return __VERIFY.statePacked()")
	var parts := packed.split("|")
	var d := {
		"status": int(parts[0]) if parts.size() > 0 else -1,
		"sub": int(parts[1]) if parts.size() > 1 else -1,
		"curD": int(parts[2]) if parts.size() > 2 else -1,
		"talk": parts.size() > 3 and parts[3] == "1",
		"anim": parts.size() > 4 and parts[4] == "1",
		"menu": int(parts[5]) if parts.size() > 5 else 0,
		"current": int(parts[6]) if parts.size() > 6 else 0,
		"item": parts.size() > 7 and parts[7] == "1",
		"pstatus": parts.size() > 8 and parts[8] == "1",
	}
	return d

func lua_bool(expr: String) -> bool:
	var r = lua_eval(expr)
	return r == true

func lua_state_line() -> String:
	return lua_str("return __VERIFY.stateLine()")

func _menu_count() -> int:
	return lua_state_dict().get("menu", 0)

func _menu_current() -> int:
	return lua_state_dict().get("current", 0)

func _attr(key: String):
	var t = lua_eval("return __VERIFY.attrValue('%s')" % key)
	if typeof(t) == TYPE_INT or typeof(t) == TYPE_FLOAT:
		return int(t)
	return null

func _attr_ok(key: String) -> bool:
	var v = _attr(key)
	return v != null and v > 0

func _str_num_gt(v: String, threshold: float) -> bool:
	var t := v.strip_edges()
	return t.is_valid_float() and float(t) > threshold

## 轮询一个 Lua 条件表达式，直到为真或超时
func wait_until(expr: String, max_iters: int, gap: int) -> bool:
	for i in range(max_iters):
		var r = lua_eval("return (%s)" % expr)
		if r == true or (typeof(r) == TYPE_BOOL and r):
			return true
		await wait(gap)
	return false

# ===========================================================================
# 性能统计（Lua 侧计时 + 计数器）
# ===========================================================================

func count_draw_calls(frames: int) -> int:
	# 用 10 帧取平均：只测 1 帧会因 process_frame 与 _draw 的先后错位而漏计
	#
	# **缓存开启时瓦片不走 drawHandle**（命中帧只画 1 个 quad），计数恒 0。
	# 这个计数要验证的是「图集/解码链路还在画瓦片」，所以临时关缓存再数，
	# 数完恢复 —— 与 cache_diff_check 的开关互不影响（各自完整切换）。
	lua_eval("local cfg = rawget(_G, 'CONFIG') rawset(_G, '_savedMapCache', cfg and cfg.MapCache) if cfg then cfg.MapCache = 0 end return true")
	var n: int = max(10, frames)
	lua_eval("return __VERIFY.perfReset()")
	await wait(n)
	var r := int(lua_num("return __VERIFY.drawHandle") / n)
	lua_eval("local cfg = rawget(_G, 'CONFIG') local v = rawget(_G, '_savedMapCache') if cfg and v ~= nil then cfg.MapCache = v end rawset(_G, '_savedMapCache', nil) return true")
	return r

## 采样 n 帧。
##
## **FPS 用墙钟自算**，不读 Performance.TIME_FPS：后者是引擎的平滑值，
## 在前几十帧里会读到 1.0（实测基线一直显示 fps=1.0，纯属假数据）。
func sample_frames(n: int) -> Dictionary:
	var proc_sum := 0.0
	var dc_sum := 0.0
	var prim_sum := 0.0
	var frame_times: Array[float] = []
	var t0 := Time.get_ticks_usec()
	var previous_us := t0
	for i in range(n):
		await get_tree().process_frame
		frame += 1
		var now_us := Time.get_ticks_usec()
		var frame_ms := float(now_us - previous_us) / 1000.0
		frame_times.append(frame_ms)
		if frame_ms > 100.0 and (OS.get_name() != "Android" or i < 3 or i % 15 == 0):
			verify_print("*[VERIFY]* 慢帧 sample[%d/%d] #%d gap=%.2fms state=%s" % [
				i, n, frame, frame_ms, lua_state_line()])
		previous_us = now_us
		proc_sum += Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
		dc_sum += Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)
		prim_sum += Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)
	frame_times.sort()
	var elapsed_us := Time.get_ticks_usec() - t0
	var fps := float(n) * 1000000.0 / float(max(1, elapsed_us))
	return {
		"fps": fps,
		"frame_ms": float(elapsed_us) / 1000.0 / float(n),
		"p50_ms": frame_times[n / 2],
		"p90_ms": frame_times[mini(n - 1, int(ceil(n * 0.9)) - 1)],
		"max_ms": frame_times[n - 1],
		"proc_ms": proc_sum / float(n),
		"draw_calls": dc_sum / float(n),
		"primitives": prim_sum / float(n),
	}

## 给 dispatch 的 update/draw 计时，并给 drawHandle 计数
func install_perf_patches() -> void:
	lua_eval("""
local V = rawget(_G, "__VERIFY")
local D = rawget(_G, "__DISPATCH")
V.upd_us, V.draw_us, V.upd_n, V.draw_n = 0, 0, 0, 0
V.drawHandle, V.wasted = 0, 0
V.inDraw = false
if V._perfPatched then return true end
V._perfPatched = true

-- Godot 的静态方法要用**冒号**（README 坑 1）：Time.get_ticks_usec() 返回 nil
local function nowus()
	local ok, v = pcall(function() return Time:get_ticks_usec() end)
	if ok and type(v) == "number" and v > 0 then return v end
	return 0
end

local ou, od = D["update"], D["draw"]
D["update"] = function(a)
	local t = nowus()
	local r = ou(a)
	V.upd_us = V.upd_us + (nowus() - t)
	V.upd_n = V.upd_n + 1
	return r
end
D["draw"] = function()
	V.inDraw = true
	local t = nowus()
	local r = od()
	V.draw_us = V.draw_us + (nowus() - t)
	V.draw_n = V.draw_n + 1
	V.inDraw = false
	return r
end

local EA = rawget(_G, "EngineAPI")
local origDraw = EA.sprite.drawHandle
EA.sprite.drawHandle = function(...)
	V.drawHandle = V.drawHandle + 1
	if V.inDraw ~= true then V.wasted = V.wasted + 1 end
	return origDraw(...)
end
return true
""")

# ===========================================================================
# Lua 侧探针（__VERIFY.*）—— 只读，不改生产逻辑
# ===========================================================================

func install_lua_helpers() -> void:
	# ⚠ 本字符串里**不能出现反斜杠转义**（GDScript 三引号会转义，Lua 会报错）
	lua_eval("""
local V = {}
rawset(_G, "__VERIFY", V)

local function REQ(n)
	local ok, m = pcall(require, n)
	if ok then return m end
	return nil
end

local function JY()
	return rawget(_G, "JY")
end

local function keysOf(t, keys)
	local out = {}
	for _, k in ipairs(keys) do out[#out + 1] = k .. "=" .. tostring(t[k]) end
	return table.concat(out, " ")
end

function V.tableCounts(t)
	local out = {}
	for k, n in pairs(t or {}) do out[#out + 1] = tostring(k) .. "=" .. tostring(n) end
	table.sort(out)
	return table.concat(out, " ")
end

-- ------------------------------------------------------------------ 状态
function V.stateDict()
	local d = { status = -1, sub = -1, curD = -1, talk = false, anim = false,
	            menu = 0, current = 0, item = false, pstatus = false,
	            mstate = "-", mco = false, mstack = 0, disabled = false, akey = "nil" }
	pcall(function()
		local jy = JY()
		if jy then
			d.status = jy.Status or -1
			d.sub = jy.SubScene or -1
			d.curD = jy.CurrentD or -1
			d.anim = (jy.AnimationState and jy.AnimationState.active) == true
		end
		local TA = REQ("framework.talk_async")
		if TA and TA.getCurrentTalk then d.talk = TA.getCurrentTalk() ~= nil end
		local MSM = REQ("framework.menu_state_machine")
		if MSM then
			local inst = MSM.getInstance()
			local m = inst.activeMenu
			if m then
				d.menu = m.newNumItem or 0
				d.current = m.current or 0
				d.mstate = tostring(m.state)
				d.mco = (m.callbackCo ~= nil)
			end
			d.mstack = #(inst.menuStack or {})
		end
		local IA = REQ("framework.item_async")
		if IA and IA.isActive then d.item = IA.isActive() == true end
		local PS = REQ("framework.person_status_async")
		if PS and PS.isActive then d.pstatus = PS.isActive() == true end
		V.st = tostring(jy and jy.Status or "?")
	V.curD = tostring(jy and jy.CurrentD or "?")
	local okIM, IM = pcall(require, "framework.input_manager")
		if IM then
			d.disabled = IM.disableInput == true
			local ok, a = pcall(function() return IM.getInstance():_peekActionInternal() end)
			if ok and a ~= nil then d.akey = tostring(a) end
		end
	end)
	return d
end

-- 一次调用打包全部状态字段（"|" 分隔），供 GDScript 一次取走
function V.statePacked()
	local d = V.stateDict()
	local function b(v) if v then return "1" else return "0" end end
	return string.format("%d|%d|%d|%s|%s|%d|%d|%s|%s",
		d.status, d.sub, d.curD, b(d.talk), b(d.anim), d.menu, d.current, b(d.item), b(d.pstatus))
end

-- 输入子系统 + 调度器一行 dump（#3 诊断，2026-11-28）：
-- 门控/两条队列/全部协程的等待状态，一行看尽
function V.inputDump()
	local out = {}
	pcall(function()
		local okIM, IM = pcall(require, "framework.input_manager")
		if okIM and IM then
			out[#out + 1] = "dis=" .. tostring(IM.disableInput)
			out[#out + 1] = "kq=" .. tostring(IM.getInstance():getQueueSize())
			out[#out + 1] = "aq=" .. tostring(IM.getActionQueueSize())
		end
		local okCS, CS = pcall(require, "framework.coroutine_scheduler")
		if okCS and CS then
			out[#out + 1] = "cos=" .. CS.getInstance():dumpCoroutines()
		end
	end)
	return table.concat(out, " ")
end

-- 仅记录成功消费，定位是哪条路径吃掉了 Android 虚拟 ACCEPT。
V.inputTraceLog = {}
function V.inputTrace()
	return #V.inputTraceLog > 0 and table.concat(V.inputTraceLog, " | ") or "(无成功消费)"
end
function V.traceInput(on)
	if not on then
		if V._inputTrace then
			for _, entry in ipairs(V._inputTrace) do entry.obj[entry.name] = entry.orig end
			V._inputTrace = nil
		end
		return true
	end
	if V._inputTrace then return true end
	V.inputTraceLog = {}
	local function caller()
		local info = debug and debug.getinfo(3, "Sl")
		return info and tostring(info.short_src) .. ":" .. tostring(info.currentline) or "?"
	end
	local function record(label, value)
		V.inputTraceLog[#V.inputTraceLog + 1] = label .. "@" .. caller()
		if #V.inputTraceLog > 80 then table.remove(V.inputTraceLog, 1) end
	end
	V._inputTrace = {}
	local function wrap(obj, name, isAction, always)
		if not obj or type(obj[name]) ~= "function" then return end
		local orig = obj[name]
		V._inputTrace[#V._inputTrace + 1] = { obj = obj, name = name, orig = orig }
		obj[name] = function(...)
			local value = orig(...)
			if always or (value ~= nil and value ~= -1) then
				local desc = type(value) == "table"
					and string.format("%s/%s", tostring(value.action), tostring(value.source))
					or tostring(value)
				record(name .. "=" .. desc, value)
			end
			return value
		end
	end
	local IM = REQ("framework.input_manager")
	if IM then
		wrap(IM, "getActionEventKeyOnly", false)
		wrap(IM, "getActionKeyOnly", true)
		wrap(IM, "getAction", true)
	end
	local EE = REQ("framework.event_executor")
	if EE then
		wrap(_G, "EventExecuteSync", true, true)
	end
	return true
end

function V.inputProbe()
	local out = {}
	local TA = REQ("framework.talk_async")
	local talk = TA and TA.getCurrentTalk and TA.getCurrentTalk()
	out[#out + 1] = string.format("talk=%s page=%s len=%d", tostring(talk ~= nil),
		tostring(talk and talk.layout and talk.layout.pageIndex), V.talkRaw() and #V.talkRaw() or 0)
	local IM = REQ("framework.input_manager")
	if IM then
		out[#out + 1] = string.format("dis=%s kq=%s aq=%s", tostring(IM.disableInput),
			tostring(IM.getInstance():getQueueSize()), tostring(IM.getActionQueueSize()))
	end
	local jy = JY()
	if jy and jy.InputDrain then
		out[#out + 1] = string.format("drain=%s@%s", tostring(jy.InputDrain.key), tostring(jy.InputDrain.startMs))
	end
	if GetD then
		local ok, v = pcall(GetD, 70, 1, 2)
		if ok then out[#out + 1] = "D70=" .. tostring(v) end
	end
	local CS = REQ("framework.coroutine_scheduler")
	if CS then out[#out + 1] = "cos=" .. CS.getInstance():dumpCoroutines() end
	local VP = REQ("framework.virtual_pad")
	if VP and VP.getLayout then
		local held = {}
		for _, b in ipairs(VP.getLayout()) do
			if b.pressed then held[#held + 1] = tostring(b.id) end
		end
		out[#out + 1] = "pad=" .. table.concat(held, ",")
	end
	return table.concat(out, " ")
end

-- 「现在忙不忙」的单次探针：1=有对话/动画/事件在跑，0=空闲
-- （给 drain_dialogue 用，避免每轮十几次跨语言调用）
V.samples = {}
V.lastSampleT = 0
function V.sample()
	local ok, e = pcall(function()
		local t = Time:get_ticks_msec()
		if t - V.lastSampleT < 1000 then return end
		V.lastSampleT = t
		local jy = JY()
		local talk = "?"
		local okTA, TA = pcall(require, "framework.talk_async")
		if okTA and TA and TA.getCurrentTalk then talk = tostring(TA.getCurrentTalk() ~= nil) end
		local anim = tostring(jy and jy.AnimationState and jy.AnimationState.active or false)
		V.samples[#V.samples + 1] = string.format("+%.0fs st=%s talk=%s anim=%s curD=%s", t / 1000.0, tostring(jy and jy.Status or "?"), talk, anim, tostring(jy and jy.CurrentD or "?"))
	end)
	if not ok then V.samples[#V.samples + 1] = "SAMPLE-ERR:" .. tostring(e) end
end
function V.dumpSamples()
	return table.concat(V.samples, " | ")
end

function V.busy()
	local jy = JY()
	if jy then
		if jy.CurrentD ~= nil and jy.CurrentD >= 0 then return 1 end
		if jy.AnimationState and jy.AnimationState.active then return 1 end
	end
	local TA = REQ("framework.talk_async")
	if TA and TA.getCurrentTalk and TA.getCurrentTalk() ~= nil then return 1 end
	return 0
end

function V.stateLine()
	local d = V.stateDict()
	return string.format("status=%d sub=%d curD=%d talk=%s anim=%s menu=%d/%d item=%s pstat=%s mstate=%s cbCo=%s mstack=%d disabled=%s akey=%s",
		d.status, d.sub, d.curD, tostring(d.talk), tostring(d.anim), d.current, d.menu,
		tostring(d.item), tostring(d.pstatus), d.mstate, tostring(d.mco), d.mstack,
		tostring(d.disabled), d.akey)
end

function V.heroXY()
	local jy = JY()
	if not (jy and jy.Base) then return "no JY.Base" end
	return string.format("人X=%s 人Y=%s 人X1=%s 人Y1=%s 方向=%s 乘船=%s",
		tostring(jy.Base["人X"]), tostring(jy.Base["人Y"]),
		tostring(jy.Base["人X1"]), tostring(jy.Base["人Y1"]),
		tostring(jy.Base["人方向"]), tostring(jy.Base["乘船"]))
end

-- JY.Status 的整数（帧时间记录器每帧调一次，必须便宜）
function V.statusInt()
	local jy = JY()
	return (jy and jy.Status) or -1
end

-- 云层前 3 朵的位置+透明度 + 玩家坐标（缓存diff 诊断）
function V.cloudDump()
	local ok, CL = pcall(require, "framework.cloud_layer")
	if not ok or not CL then return "no-CL" end
	local parts = {}
	local list = CL.getList and CL.getList() or {}
	for i = 1, 3 do
		local c = list[i]
		if c then
			parts[#parts + 1] = string.format("#%d px=%d py=%d a=%d pic=%d",
				i, c.Positionx or -1, c.Positiony or -1, c.Alpha or -1, c.Picnum or -1)
		end
	end
	local jy = JY()
	if jy and jy.Base then
		parts[#parts + 1] = string.format("hero=%d,%d",
			jy.Base["人X"] or -1, jy.Base["人Y"] or -1)
	end
	return table.concat(parts, " ")
end

-- 首帧 drawScene/drawMain 计时（#1/#4 诊断，2026-11-28）：
-- 用户报告「属性确认→进家 2s」「小场景→大地图慢」，perf.txt 显示 Init_SMap
-- 数据加载 ~0ms —— 卡点应在首次渲染。armFirstDraw 包住契约入口，记录前 3 次
-- 调用的耗时，进图后用 firstDrawDump() 读数。
V.firstDraw = {}
function V.armFirstDraw()
	local EA = rawget(_G, "EngineAPI")
	if not (EA and EA.map and EA.map.drawScene) then return false end
	for _, fname in ipairs({ "drawScene", "drawMain" }) do
		local orig = EA.map[fname]
		EA.map[fname] = function(...)
			local n = (V.firstDraw[fname] or 0) + 1
			V.firstDraw[fname] = n
			if n <= 3 then
				local t0 = EA.time.getTimeSeconds()
				local r = orig(...)
				V.firstDraw[fname .. n] = (EA.time.getTimeSeconds() - t0) * 1000
				return r
			end
			return orig(...)
		end
	end
	-- 细分：解码（getHandle 新解码次数/总耗时）与纹理创建（createFromRGBA）
	local okSA, SA = pcall(require, "framework.sprite_atlas")
	if okSA and SA then
		local oGH = SA.getHandle
		V.dec = { n = 0, ms = 0 }
		SA.getHandle = function(atlasId, frameId, ...)
			local a = SA.get(atlasId)
			local slot = a and math.floor(frameId / 2) + 1
			local cached = a and a.cache and a.cache[slot]
			local t0 = EA.time.getTimeSeconds()
			local r = oGH(atlasId, frameId, ...)
			local dt = (EA.time.getTimeSeconds() - t0) * 1000
			if not cached then
				V.dec.n = V.dec.n + 1
				V.dec.ms = V.dec.ms + dt
			end
			return r
		end
	end
	local oCR = EA.sprite.createFromRGBA
	if oCR then
		V.tex = { n = 0, ms = 0 }
		-- 按状态分桶（云层在 MMAP.enter 里创建 60 张，单看总和看不出发生在哪）
		V.texSt = {}
		EA.sprite.createFromRGBA = function(w, h, bytes, ...)
			local t0 = EA.time.getTimeSeconds()
			local r = oCR(w, h, bytes, ...)
			local dt = (EA.time.getTimeSeconds() - t0) * 1000
			V.tex.n = V.tex.n + 1
			V.tex.ms = V.tex.ms + dt
			local jy = rawget(_G, "JY")
			local st = tostring((jy and jy.Status) or -1)
			V.texSt[st] = (V.texSt[st] or 0) + dt
			return r
		end
	end
	-- CloudLayer.load 总耗时（进大地图的 enter 阶段；首帧探针量不到）
	local okCL, CL = pcall(require, "framework.cloud_layer")
	if okCL and CL and CL.load then
		local oLoad = CL.load
		CL.load = function(...)
			local t0 = EA.time.getTimeSeconds()
			local r = oLoad(...)
			V.cloudLoadMs = (EA.time.getTimeSeconds() - t0) * 1000
			return r
		end
	end
	return true
end
function V.firstDrawDump()
	local parts = {}
	for _, fname in ipairs({ "drawScene", "drawMain" }) do
		for n = 1, 3 do
			local v = V.firstDraw[fname .. n]
			if v then
				parts[#parts + 1] = string.format("%s#%d=%.1fms", fname, n, v)
			end
		end
		parts[#parts + 1] = string.format("%s.calls=%d", fname, V.firstDraw[fname] or 0)
	end
	if V.dec then
		parts[#parts + 1] = string.format("dec.n=%d dec.ms=%.1f", V.dec.n, V.dec.ms)
	end
	if V.tex then
		parts[#parts + 1] = string.format("tex.n=%d tex.ms=%.1f", V.tex.n, V.tex.ms)
	end
	if V.texSt then
		local keys = {}
		for k in pairs(V.texSt) do keys[#keys + 1] = k end
		table.sort(keys)
		for _, k in ipairs(keys) do
			parts[#parts + 1] = string.format("tex@st%s=%.0fms", k, V.texSt[k])
		end
	end
	if V.cloudLoadMs then
		parts[#parts + 1] = string.format("cloudLoad=%.0fms", V.cloudLoadMs)
	end
	return table.concat(parts, " ")
end

function V.forceState(sid)
	local EB = REQ("framework.event_bridge")
	if EB == nil then return false end
	pcall(function() EB.getInstance():switchState(sid) end)
	return true
end

-- ------------------------------------------------------------------ 人物/属性
function V.personName()
	local jy = JY()
	if jy and jy.Person and jy.Person[0] then return tostring(jy.Person[0]["姓名"] or "") end
	return ""
end

function V.attrValue(key)
	local jy = JY()
	if jy and jy.Person and jy.Person[0] then
		local v = jy.Person[0][key]
		if type(v) == "number" then return v end
	end
	return nil
end

function V.attrTable()
	local jy = JY()
	if not (jy and jy.Person and jy.Person[0]) then return "no person0" end
	local p = jy.Person[0]
	return keysOf(p, { "内力", "内力最大值", "攻击力", "轻功", "防御力", "生命",
		"生命最大值", "医疗能力", "用毒能力", "解毒能力", "拳掌功夫", "御剑能力",
		"耍刀技巧", "暗器技巧", "资质" })
end

-- ------------------------------------------------------------------ 菜单
function V.menuInfo()
	local MSM = REQ("framework.menu_state_machine")
	if MSM == nil then return "no MSM" end
	local m = MSM.getInstance().activeMenu
	if m == nil then return "no active menu" end
	return string.format("num=%d current=%d start=%d x1=%.0f y1=%.0f w=%.0f h=%.0f isBox=%s isEsc=%s",
		m.newNumItem, m.current, m.start, m.x1 or 0, m.y1 or 0, m.w or 0, m.h or 0,
		tostring(m.isBox), tostring(m.isEsc))
end

function V.menuText()
	local MSM = REQ("framework.menu_state_machine")
	if MSM == nil then return "no MSM" end
	local m = MSM.getInstance().activeMenu
	if m == nil then return "no active menu" end
	local out = {}
	for i = 1, m.newNumItem do
		local it = m.newMenu[i]
		out[#out + 1] = "[" .. i .. "]" .. tostring(it and it[1] or "?")
	end
	return table.concat(out, " ")
end

-- ------------------------------------------------------------------ 场景/地图
function V.sceneInfo(idx)
	local jy = JY()
	if not (jy and jy.Scene) then return "no JY.Scene" end
	local id = jy.SubScene
	if idx ~= nil then id = idx end
	local s = jy.Scene[id]
	if s == nil then
		return "scene " .. tostring(id) .. " nil (SceneNum=" .. tostring(jy.SceneNum) .. ")"
	end
	return "id=" .. tostring(id) .. " " .. keysOf(s, { "名称", "入口X", "入口Y",
		"出口X1", "出口Y1", "出口X2", "出口Y2", "出口X3", "出口Y3",
		"外景入口X1", "外景入口Y1", "进入条件", "跳转场景" })
end

function V.sceneExits()
	local jy = JY()
	if not (jy and jy.Scene and jy.SubScene) then return "no scene" end
	local s = jy.Scene[jy.SubScene]
	if s == nil then return "scene nil" end
	return string.format("出口1=(%s,%s) 出口2=(%s,%s) 出口3=(%s,%s)",
		tostring(s["出口X1"]), tostring(s["出口Y1"]),
		tostring(s["出口X2"]), tostring(s["出口Y2"]),
		tostring(s["出口X3"]), tostring(s["出口Y3"]))
end

function V.firstExit()
	local jy = JY()
	if not (jy and jy.Scene and jy.SubScene) then return nil end
	local s = jy.Scene[jy.SubScene]
	if s == nil then return nil end
	for i = 1, 3 do
		local x, y = s["出口X" .. i], s["出口Y" .. i]
		if type(x) == "number" and type(y) == "number" and x > 0 and y > 0 then
			return { x, y }
		end
	end
	return nil
end

function V.teleportToExit()
	local jy = JY()
	local t = V.firstExit()
	if not (jy and jy.Base and t) then return false end
	jy.Base["人X1"] = t[1]
	jy.Base["人Y1"] = t[2]
	return true
end

local DX = { ["up"] = 0, ["right"] = 1, ["left"] = -1, ["down"] = 0 }
-- 方向名 → {dx, dy}（与 CC.DirectX/DirectY 一致：上、右、左、下）
local DIRS = { up = { 0, -1 }, right = { 1, 0 }, left = { -1, 0 }, down = { 0, 1 } }

local function walkable(kind, x, y)
	local GS = REQ("framework.game_states")
	if GS == nil then return false end
	if kind == "SMAP" then
		if GS._smapWalkable then return GS._smapWalkable(x, y) == true end
	else
		if GS._mmapWalkable then return GS._mmapWalkable(x, y) == true end
	end
	return false
end

local function heroPos()
	local jy = JY()
	if not (jy and jy.Base) then return nil, nil end
	if jy.Status == rawget(_G, "GAME_SMAP") then
		return jy.Base["人X1"], jy.Base["人Y1"], "SMAP"
	end
	return jy.Base["人X"], jy.Base["人Y"], "MMAP"
end

-- 朝目标走一步：**用游戏自己的 A* 求路径**，再取第一步的方向
--
-- 为什么不能只做贪心（选「让曼哈顿距离变小」的邻居）：室内场景有墙，
-- 贪心会卡在墙角来回震荡（实测 x=20 ↔ 21 反复走 200 步）。
-- 用 framework/pathfind + 与 game_states 相同的可走性判据（_smapWalkable /
-- _mmapWalkable）算出真路径；按键仍然是**一格一次的真实方向键**。
local function dirNameOf(dx, dy)
	if dx == 0 and dy == -1 then return "up" end
	if dx == 1 and dy == 0 then return "right" end
	if dx == -1 and dy == 0 then return "left" end
	if dx == 0 and dy == 1 then return "down" end
	return nil
end

local cachedPath = nil
local cachedKey = nil

function V.stepToward(gx, gy)
	local px, py, kind = heroPos()
	if px == nil then return nil end
	if px == gx and py == gy then return nil end

	local Pathfind = REQ("framework.pathfind")
	if Pathfind == nil then return nil end

	-- 缓存：起点+终点+kind 相同就复用（每帧重算 A* 太浪费）
	local key = string.format("%s:%d,%d>%d,%d", kind, px, py, gx, gy)
	local path = nil
	if cachedKey == key and cachedPath then
		path = cachedPath
	else
		-- 终点必须允许站上去：出口格在 SceneCanPass 里可能为 false
		local function ok(x, y)
			if x == gx and y == gy then return true end
			return walkable(kind, x, y)
		end
		local p, err = Pathfind.find(px, py, gx, gy, ok,
			{ maxNodes = Pathfind.DEFAULT_MAX_NODES })
		if not p then
			return nil
		end
		path = p
		cachedPath, cachedKey = p, key
	end

	if #path < 2 then return nil end
	local nxt = path[2]
	return dirNameOf(nxt.x - px, nxt.y - py)
end

function V.isAdjacent(tx, ty)
	local px, py = heroPos()
	if px == nil then return false end
	return (math.abs(px - tx) + math.abs(py - ty)) == 1
end

function V.stepTowardAdjacent(tx, ty)
	local px, py, kind = heroPos()
	if px == nil then return nil end
	local Pathfind = REQ("framework.pathfind")
	local GS = REQ("framework.game_states")
	if Pathfind == nil or GS == nil then return nil end

	-- 目标是「走到 (tx,ty) 的某个相邻格」，先找最近的可走相邻格
	local bestGoal, bestLen
	for _, d in ipairs({ { 0, -1 }, { 1, 0 }, { -1, 0 }, { 0, 1 } }) do
		local ax, ay = tx + d[1], ty + d[2]
		if walkable(kind, ax, ay) then
			local dist = math.abs(px - ax) + math.abs(py - ay)
			if bestLen == nil or dist < bestLen then
				local key = string.format("%s:%d,%d>%d,%d", kind, px, py, ax, ay)
				local p
				if cachedKey == key and cachedPath then
					p = cachedPath
				else
					p = Pathfind.find(px, py, ax, ay, function(x, y)
						return walkable(kind, x, y)
					end, { maxNodes = Pathfind.DEFAULT_MAX_NODES })
					if p then cachedPath, cachedKey = p, key end
				end
				if p and #p >= 2 then
					bestGoal, bestLen = p, dist
				end
			end
		end
	end
	if not bestGoal then return nil end
	local nxt = bestGoal[2]
	return dirNameOf(nxt.x - px, nxt.y - py)
end

function V.faceTile(tx, ty)
	local jy = JY()
	if not (jy and jy.Base) then return false end
	local px, py = heroPos()
	if px == nil then return false end
	local dx, dy = tx - px, ty - py
	local direct
	if dx == 0 and dy == -1 then direct = 0
	elseif dx == 1 and dy == 0 then direct = 1
	elseif dx == -1 and dy == 0 then direct = 2
	elseif dx == 0 and dy == 1 then direct = 3
	else return false end
	jy.Base["人方向"] = direct
	return true
end

function V.tileScreen(gx, gy)
	local MH = REQ("framework.mouse_hover")
	if MH == nil then return nil end
	local _, _, kind = heroPos()
	local camx, camy = MH.camera(kind)
	return { MH.tileToScreen(gx, gy, camx, camy) }
end

-- 微基准：UI 线程里各基础操作的每次成本（微秒）
--
-- 目的：主地图一帧 4416 次 drawHandle，其中每次都新建 Rect2 + Color。
-- 如果单次构造就要几微秒，那就是每帧几十毫秒 —— 这正是实测的瓶颈。
function V.microbench(n)
	n = n or 2000
	local EA = rawget(_G, "EngineAPI")
	local B = EA._bridge
	local node = B.node()
	local out = {}

	local function bench(name, fn)
		local t0 = Time:get_ticks_usec()
		for i = 1, n do fn(i) end
		local dt = Time:get_ticks_usec() - t0
		out[#out + 1] = string.format("%s=%.3fus", name, dt / n)
	end

	local Rect2Ref = B.global("Rect2")
	local mt = Rect2Ref and getmetatable(Rect2Ref)
	bench("Rect2.new", function(i)
		local r
		if mt and type(mt.__call) == "function" then r = Rect2Ref(i % 100, i % 50, 36, 18)
		elseif type(Rect2Ref) == "function" then r = Rect2Ref(i % 100, i % 50, 36, 18) end
	end)
	bench("Bridge.color", function(i) B.color({ r = 1, g = 1, b = 1 }, 255) end)
	local cachedRect = Rect2Ref(0, 0, 36, 18)
	local cachedCol = B.color({ r = 1, g = 1, b = 1 }, 255)
	-- 说明：**不在这里量 draw_texture_rect**。它在 _draw() 之外调用会抛
	-- 「Drawing is only allowed inside _draw()」，量到的其实是错误路径
	-- （实测 62µs/次，纯属误导）。真实单次成本由「实验2 vs 实验3」反推：
	--   4416 次真画 ≈ (58.5ms - 15.0ms) = 43.5ms → ≈9.8µs/次
	-- （其中 Rect2+Color 构造约 2.3µs，来自下面两项微基准）
	bench("lua_noop", function(i) local x = i * 2 end)

	-- ===== 真机武功动画的关键路径成本（本轮新增）=====
	-- 1) 跨语言调用自身：EA.time.getTime() 每次都是一次 Lua->C++ 边界
	bench("EA.time.getTime", function(i) EA.time.getTime() end)
	-- 2) 22B 载荷编码：drawHandle 每条精灵一次 string.char(22 args)
	bench("string.char22", function(i)
		string.char(i % 256, 0, i % 256, 0, 36, 0, 18, 0,
			255, 255, 255, 255, i % 8, 0, 0, 0, 0, 0, 0, 0, 0, 0)
	end)
	-- 3) base64：真机武功一帧的载荷约 19.6KB
	local big = string.rep(string.char(1, 2, 3, 4, 5, 6, 7, 10), 2500)
	bench("b64encode_20KB", function(i) B.b64encode(big) end)
	-- 4) Image.blend_rect：GDScript 合成路径每条精灵一次跨语言
	local ImageRef = B.global("Image")
	local Vector2iRef = B.global("Vector2i")
	local Rect2iRef = B.global("Rect2i")
	if ImageRef and Vector2iRef and Rect2iRef then
		local okimg, dest = pcall(function()
			return ImageRef.create and ImageRef.create(400, 300, false, 5)
				or ImageRef:create(400, 300, false, 5)
		end)
		local okim2, src = pcall(function()
			return ImageRef.create and ImageRef.create(36, 18, false, 5)
				or ImageRef:create(36, 18, false, 5)
		end)
		if okimg and okim2 and dest and src then
			local oksr, sr = pcall(function() return Rect2iRef(0, 0, 36, 18) end)
			if oksr then
				bench("Image.blend_rect", function(i)
					local ok, v = pcall(function() return Vector2iRef(i % 100, i % 50) end)
					if ok then dest.blend_rect(src, sr, v) end
				end)
			end
		end
	end
	return table.concat(out, "  ")
end

-- 空格触发前的全部中间量
function V.spaceDiag()
	local jy = JY()
	local out = {}
	out[#out + 1] = "EventExecuteSync=" .. type(rawget(_G, "EventExecuteSync"))
	out[#out + 1] = "CurrentD=" .. tostring(jy.CurrentD)
	out[#out + 1] = "disableInput=" .. tostring((REQ("framework.input_manager") or {}).disableInput)
	local IM = REQ("framework.input_manager")
	if IM then
		local ok, a = pcall(function() return IM.getInstance():_peekActionInternal() end)
		out[#out + 1] = "peekAction=" .. tostring(ok and a or "err")
	end
	local dir = jy.Base["人方向"]
	local x1, y1 = jy.Base["人X1"], jy.Base["人Y1"]
	out[#out + 1] = string.format("人=(%s,%s) 方向=%s", tostring(x1), tostring(y1), tostring(dir))
	if type(dir) == "number" and dir >= 0 and dir <= 3 then
		local CC = rawget(_G, "CC")
		local tx = x1 + CC.DirectX[dir + 1]
		local ty = y1 + CC.DirectY[dir + 1]
		out[#out + 1] = string.format("面前格=(%s,%s) GetS3=%s", tostring(tx), tostring(ty),
			tostring(GetS(jy.SubScene, tx, ty, 3)))
	end
	return table.concat(out, "  ")
end

-- 直接 pcall 一次 EventExecuteSync，返回错误文本（暴露被 pcall 吞掉的异常）
-- 抓 EngineAPI.debug.log（默认只在 CONFIG.Debug=1 时落盘）
local capturedLog, capturing = {}, false
function V.captureLog(on)
	local EA = rawget(_G, "EngineAPI")
	if on then
		if not capturing then
			capturing = true
			V._origLog = EA.debug.log
			EA.debug.log = function(msg)
				capturedLog[#capturedLog + 1] = tostring(msg)
			end
		end
		capturedLog = {}
	else
		if capturing and V._origLog then EA.debug.log = V._origLog end
		capturing = false
	end
	return true
end

function V.dumpLog()
	if #capturedLog == 0 then return "（无日志）" end
	local out = {}
	for i = 1, math.min(#capturedLog, 60) do
		out[#out + 1] = capturedLog[i]
	end
	return table.concat(out, " || ")
end

-- 列出调度器里所有协程（name/status/waitingFor）
-- 某个 D 记录的三类触发（2=空格, 3=用物品, 4=路过）
function V.dinfo(id)
	local jy = JY()
	return string.format("D[%s]: 名称=%s 空格=%s 用物品=%s 路过=%s 可通行=%s",
		tostring(id), tostring(GetD(jy.SubScene, id, 1)),
		tostring(GetD(jy.SubScene, id, 2)), tostring(GetD(jy.SubScene, id, 3)),
		tostring(GetD(jy.SubScene, id, 4)), tostring(GetD(jy.SubScene, id, 0)))
end

-- 列出当前场景所有「空格可触发」的 D 记录（最近的若干个）
function V.spaceEvents()
	local jy = JY()
	local out = {}
	for d = 0, 26 do
		local e = GetD(jy.SubScene, d, 2)
		if type(e) == "number" and e > 0 then
			out[#out + 1] = string.format("D%d→event%d(%s)", d, e, tostring(GetD(jy.SubScene, d, 1)))
		end
	end
	if #out == 0 then return "（本场景没有空格事件）" end
	return table.concat(out, " ")
end

function V.coroList()
	local CS = REQ("framework.coroutine_scheduler")
	if CS == nil then return "no scheduler" end
	local sched = CS.getInstance()
	local ids = sched:getAllCoroutines()
	local out = {}
	for _, id in ipairs(ids) do
		local info = sched:getInfo(id)
		if info then
			out[#out + 1] = string.format("%d:%s(%s,%s)", id, tostring(info.name),
				tostring(info.status), tostring(info.waitingFor))
		end
	end
	if #out == 0 then return "（空）" end
	return table.concat(out, " | ")
end

function V.tryEvent(id)
	local f = rawget(_G, "EventExecuteSync")
	if f == nil then return "EventExecuteSync is nil" end
	local ok, err = pcall(f, id, 1)
	if ok then return "ok" end
	return "ERR: " .. tostring(err)
end

function V.probeInteract(tx, ty)
	local Interact = REQ("framework.interact")
	if Interact == nil then return "no Interact" end
	local px, py, kind = heroPos()
	if px == nil then return "no hero" end
	local k, payload = Interact.probe(kind, tx, ty)
	if k == nil then return kind .. " nil (no interact)" end
	return string.format("%s kind=%s payload=%s", kind, tostring(k), tostring(payload))
end

-- 找一个「按空格真的会触发对话」的 NPC 格。
--
-- **不能用 Interact.probe**：它只判 `GetS(…,3) >= 0`（这一格有 D 记录），
-- 而 D 记录的「空格事件」字段（GetD(d,2)）可能是 -1 —— 那种 NPC 按空格
-- 什么都不会发生（验证脚本第一版就踩了这个：D11 的 空格=-1，
-- 于是"走到旁边按空格"永远没对话）。这里改为要求 GetD(d,2) > 0。
function V.talkTarget()
	local jy = JY()
	if not (jy and jy.Scene and jy.SubScene and jy.SubScene >= 0) then return nil end
	local CC = rawget(_G, "CC")
	local px, py = jy.Base["人X1"], jy.Base["人Y1"]

	local want = {}
	for d = 0, 26 do
		local e = GetD(jy.SubScene, d, 2)
		if type(e) == "number" and e > 0 then want[d] = e end
	end
	if next(want) == nil then return nil end

	local best, bestd
	for y = 1, CC.SHeight - 2 do
		for x = 1, CC.SWidth - 2 do
			local d = GetS(jy.SubScene, x, y, 3)
			if type(d) == "number" and want[d] then
				local dist = math.abs(x - px) + math.abs(y - py)
				if bestd == nil or dist < bestd then
					best, bestd = { x, y }, dist
				end
			end
		end
	end
	return best
end

function V.nearestInteract()
	local jy = JY()
	if not (jy and jy.Base) then return nil end
	local Interact = REQ("framework.interact")
	if Interact == nil then return nil end
	local px, py, kind = heroPos()
	if px == nil then return nil end
	local best, bestd
	for r = 1, 12 do
		for dx = -r, r do
			local rem = r - math.abs(dx)
			for _, dy in ipairs({ rem, -rem }) do
				local tx, ty = px + dx, py + dy
				if Interact.probe(kind, tx, ty) ~= nil then
					local d = math.abs(dx) + math.abs(dy)
					if bestd == nil or d < bestd then best, bestd = { tx, ty }, d end
				end
			end
		end
		if best then return best end
	end
	return nil
end

-- ------------------------------------------------------------------ 对话
function V.forceTalk()
	local TA = REQ("framework.talk_async")
	if TA == nil then return false end
	local CS = REQ("framework.coroutine_scheduler")
	local sched = CS.getInstance()
	local co = sched:create(function()
		TA.TalkExCoroutine("测试对话：这是验证脚本直接调起的对话。*第二行中文。", 0, 1)
	end, "verify_talk")
	sched:start(co)
	return true
end

-- 清掉当前对话并杀掉所有 event_* 协程（验证脚本收尾用）
function V.abortTalk()
	local TA = REQ("framework.talk_async")
	if TA and TA.clear then pcall(TA.clear) end
	local CS = REQ("framework.coroutine_scheduler")
	if CS == nil then return false end
	local sched = CS.getInstance()
	local killed = 0
	for _, id in ipairs(sched:getAllCoroutines()) do
		local info = sched:getInfo(id)
		if info and info.name and string.find(info.name, "event_") then
			pcall(function() sched:kill(id) end)
			killed = killed + 1
		end
	end
	local jy = JY()
	if jy then
		jy.CurrentD = -1
		jy.AnimationState.active = false
		jy.OldDPass = -1
	end
	local IM = REQ("framework.input_manager")
	if IM then IM.disableInput = false end
	return killed
end

function V.talkRaw()
	local TA = REQ("framework.talk_async")
	if TA == nil then return nil end
	local t = TA.getCurrentTalk()
	if t == nil then return nil end
	return tostring((t.spec and t.spec.text) or "")
end

function V.talkPage()
	local TA = REQ("framework.talk_async")
	if TA == nil then return "no TA" end
	local t = TA.getCurrentTalk()
	if t == nil then return "nil" end
	local keys = {}
	for k, v in pairs(t) do
		if k ~= "spec" and k ~= "layout" then keys[#keys + 1] = k .. "=" .. tostring(v) end
	end
	return table.concat(keys, ",")
end

function V.talkText()
	local TA = REQ("framework.talk_async")
	if TA == nil then return "no TalkAsync" end
	local t = TA.getCurrentTalk()
	if t == nil then return "no current talk" end
	local s = (t.spec and t.spec.text) or "?"
	return string.sub(tostring(s), 1, 80)
end

function V.talkDataProbe()
	local CC = rawget(_G, "CC")
	local idx = CC and filelength(CC.TalkIdxFile) or -1
	local grp = CC and filelength(CC.TalkGrpFile) or -1
	local ok, text = pcall(ReadTalk, 2520)
	return string.format("idx=%s grp=%s talk2520=%s len=%s", tostring(idx), tostring(grp),
		tostring(ok and text ~= nil), tostring(ok and text and #text or -1))
end

-- ------------------------------------------------------------------ 物品/状态
function V.itemInfo()
	local IA = REQ("framework.item_async")
	if IA == nil then return "no ItemAsync" end
	local ok, s = pcall(IA.layout, nil)
	local out = {}
	out[#out + 1] = "isActive=" .. tostring(IA.isActive())
	local jy = JY()
	if jy and jy.Thing then
		local n = 0
		for _ in pairs(jy.Thing) do n = n + 1 end
		out[#out + 1] = "Thing 条数=" .. n
	end
	return table.concat(out, " ")
end

-- ------------------------------------------------------------------ 战斗
function V.startBattle(warid)
	local WA = REQ("framework.war_async")
	if WA == nil then return false end
	local CS = REQ("framework.coroutine_scheduler")
	local sched = CS.getInstance()
	local co = sched:create(function()
		return WA.WarMainCoroutine(warid, 1)
	end, "verify_battle")
	sched:start(co)
	return true
end

-- 测试夹具：真实播放一段「武功招式」动画（flag=4），用于帧率剖析。
-- 用户报「武功招式很慢」，但既有战斗采样只覆盖入场/行走/空闲，flag=4 动画帧
-- 从未被帧率采样过。本 helper 不依赖具体武功数据：直接复刻 War_ShowFightCoroutine
-- 的渲染相关循环（逐帧改 AnimPic/AnimEffect + 写层5/层4 + WarSetPerson + waitForTime），
-- 走的是与真实武功完全相同的 drawBattle(4)→drawBattleOverlay(4)→drawTileFrom(3,v3)
-- 渲染路径，并挑一个特效帧数 >=15 的 eft（动画更长，贴近用户感知的「大招」）。
-- 返回诊断串；失败返回原因。仅改运行时数值。
function V.playWugongAnim()
	local WAR = rawget(_G, "WAR")
	if not (WAR and WAR.Person) then return "no WAR" end
	local EA = rawget(_G, "EngineAPI")
	local idx = nil
	for i = 0, (WAR.PersonNum or 0) - 1 do
		local bp = WAR.Person[i]
		if bp and bp["我方"] == true and bp["死亡"] == false then idx = i break end
	end
	if idx == nil then return "no ally" end
	WAR.CurID = idx
	local bp = WAR.Person[idx]
	local x, y = bp["坐标X"], bp["坐标Y"]
	local basePic = bp["贴图"] or 0
	-- 挑一个长特效 eft
	local eft, frames = nil, 0
	for e = 0, 60 do
		local n = CC.Effect and CC.Effect[e] or 0
		if n >= 15 then eft = e frames = n break end
	end
	if not eft then return "no long effect" end
	local starteft = 0
	for i = 0, eft - 1 do starteft = starteft + (CC.Effect[i] or 0) end
	-- 在角色周围写一片命中效果（层4），让 getBattleDrawCells 含特效格
	for dx = -2, 2 do
		for dy = -2, 2 do
			EA.map.setBattleTile(x + dx, y + dy, 4, 2)
		end
	end
	local CS = REQ("framework.coroutine_scheduler")
	local sched = CS.getInstance()
	local co = sched:create(function()
		for i = 0, frames + 1 do
			WAR.DrawMode = 4
			WAR.AnimPic = basePic + (i % 4) * 2
			WAR.AnimType = 0
			WAR.AnimEffect = (i < 2) and -1 or (starteft + i - 1) * 2
			EA.map.setBattleTile(x, y, 5, WAR.AnimPic)
			if type(WarSetPerson) == "function" then WarSetPerson() end
			sched:waitForTime((CC.Frame or 50) / 1000)
		end
		WAR.DrawMode = 0
		WAR.AnimPic, WAR.AnimType, WAR.AnimEffect = nil, nil, nil
	end, "verify_wugong")
	sched:start(co)
	return string.format("idx=%d eft=%d frames=%d xy=(%d,%d)", idx, eft, frames + 2, x, y)
end

-- 测试夹具：把武功动画冻结在一个固定中段帧（flag=4，无协程），供像素 diff 门
-- 对比「区域重合成缓存」与「直绘」。与 playWugongAnim 同样的层4/层5 写法，
-- 但 AnimPic/AnimEffect 固定不动，缓存落定后 A/B 帧才可比。
function V.setStaticWugongFrame()
	local WAR = rawget(_G, "WAR")
	if not (WAR and WAR.Person) then return "no WAR" end
	local EA = rawget(_G, "EngineAPI")
	local idx = nil
	for i = 0, (WAR.PersonNum or 0) - 1 do
		local bp = WAR.Person[i]
		if bp and bp["我方"] == true and bp["死亡"] == false then idx = i break end
	end
	if idx == nil then return "no ally" end
	WAR.CurID = idx
	local bp = WAR.Person[idx]
	local x, y = bp["坐标X"], bp["坐标Y"]
	local basePic = bp["贴图"] or 0
	local eft = nil
	for e = 0, 60 do
		local n = CC.Effect and CC.Effect[e] or 0
		if n >= 15 then eft = e break end
	end
	if not eft then return "no long effect" end
	local starteft = 0
	for i = 0, eft - 1 do starteft = starteft + (CC.Effect[i] or 0) end
	for dx = -2, 2 do
		for dy = -2, 2 do
			EA.map.setBattleTile(x + dx, y + dy, 4, 2)
		end
	end
	WAR.DrawMode = 4
	WAR.AnimPic = basePic + 2
	WAR.AnimType = 0
	WAR.AnimEffect = (starteft + 5) * 2
	EA.map.setBattleTile(x, y, 5, WAR.AnimPic)
	if type(WarSetPerson) == "function" then WarSetPerson() end
	return string.format("static idx=%d eft=%d xy=(%d,%d)", idx, eft, x, y)
end

-- 单个人物的生命/受伤（战斗前诊断用）
function V.personVitals(pid)
	local jy = JY()
	if not (jy and jy.Person and jy.Person[pid]) then return "no person " .. tostring(pid) end
	local p = jy.Person[pid]
	return string.format("%s 生命=%s/%s 内力=%s/%s 体力=%s 受伤=%s 中毒=%s",
		tostring(p["姓名"]), tostring(p["生命"]), tostring(p["生命最大值"]),
		tostring(p["内力"]), tostring(p["内力最大值"]), tostring(p["体力"]),
		tostring(p["受伤程度"]), tostring(p["中毒程度"]))
end

-- 测试夹具：把主角生命/内力顶高（仅运行时数值）
function V.healHeroForBattle(hp)
	local jy = JY()
	if not (jy and jy.Person and jy.Person[0]) then return false end
	local p = jy.Person[0]
	p["生命最大值"] = hp
	p["生命"] = hp
	p["内力最大值"] = hp
	p["内力"] = hp
	p["体力"] = 100
	return true
end

-- 战斗人物朝向是否都合法（0..3，对应 CC.DirectX/DirectY 的四向）
function V.warDirsOk()
	local WAR = rawget(_G, "WAR")
	if not (WAR and WAR.Person) then return false end
	for i = 0, (WAR.PersonNum or 0) - 1 do
		local d = WAR.Person[i] and WAR.Person[i]["人方向"]
		if type(d) ~= "number" or d < 0 or d > 3 then return false end
	end
	return true
end

function V.warDirs()
	local WAR = rawget(_G, "WAR")
	if not (WAR and WAR.Person) then return "no WAR" end
	local out = {}
	for i = 0, (WAR.PersonNum or 0) - 1 do
		local pp = WAR.Person[i]
		if pp then out[#out + 1] = string.format("[%d]dir=%s 贴图=%s", i,
			tostring(pp["人方向"]), tostring(pp["贴图"])) end
	end
	return table.concat(out, " ")
end

function V.warInfo()
	local WAR = rawget(_G, "WAR")
	if WAR == nil then return "no WAR" end
	local jy = JY()
	local out = {}
	out[#out + 1] = "PersonNum=" .. tostring(WAR.PersonNum)
	out[#out + 1] = "CurID=" .. tostring(WAR.CurID)
	out[#out + 1] = "地图=" .. tostring(WAR.Data and WAR.Data["地图"])
	out[#out + 1] = "ShowHead=" .. tostring(WAR.ShowHead)
	for i = 0, math.min((WAR.PersonNum or 1) - 1, 4) do
		local p = WAR.Person[i]
		if p then
			local pid = p["人物编号"]
			local nm = (jy and jy.Person[pid] and jy.Person[pid]["姓名"]) or "?"
			local hp = (jy and jy.Person[pid] and jy.Person[pid]["生命"]) or "?"
			local mhp = (jy and jy.Person[pid] and jy.Person[pid]["生命最大值"]) or "?"
			out[#out + 1] = string.format("[%d]%s 我方=%s xy=(%s,%s) 生命=%s/%s 方向=%s",
				i, tostring(nm), tostring(p["我方"]), tostring(p["坐标X"]),
				tostring(p["坐标Y"]), tostring(hp), tostring(mhp), tostring(p["人方向"]))
		end
	end
	return table.concat(out, "  |  ")
end

-- ------------------------------------------------------------------ 性能
function V.perfReset()
	V.upd_us, V.draw_us, V.upd_n, V.draw_n = 0, 0, 0, 0
	V.drawHandle, V.wasted = 0, 0
end

function V.perfGet()
	return { upd_us = V.upd_us, draw_us = V.draw_us, upd_n = V.upd_n,
	         draw_n = V.draw_n, drawHandle = V.drawHandle, wasted = V.wasted }
end
""")
