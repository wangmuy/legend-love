extends Node2D

# ===========================================================================
# verify_desktop.gd —— 桌面 Godot 版「游戏内容验证」驱动脚本（可复用，保留）
#
# 用法：
#   godot --path . --main-scene res://verify_desktop.tscn             # 窗口（截图）
#   godot --path . --main-scene res://verify_desktop.tscn --headless  # 只测逻辑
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

const HOST_SCENE := "res://main.tscn"
const SHOT_DIR := "res://verify_shots"

var host: Node = null
var lua: LuaState = null
var headless := false
var shots: Array = []
var checks: Array = []
var frame := 0

# ===========================================================================
# 入口
# ===========================================================================

func _ready() -> void:
	headless = DisplayServer.get_name() == "headless"
	print("\n*[VERIFY]* ===== 桌面 Godot 内容验证开始 =====")
	print("*[VERIFY]* headless=%s viewport=%s renderer=%s" % [
		str(headless), str(get_viewport_rect().size),
		RenderingServer.get_current_rendering_method()])
	print("*[VERIFY]* OS=%s CPU=%s" % [
		OS.get_name(), OS.get_processor_name()])

	if not headless:
		DirAccess.make_dir_recursive_absolute(SHOT_DIR)

	host = load(HOST_SCENE).instantiate()
	add_child(host)
	lua = host.lua
	if lua == null:
		push_error("[verify] host.lua 是 null —— Boot 没起来")
		get_tree().quit(1)
		return

	install_lua_helpers()
	install_perf_patches()

	await wait(6)
	await run()
	finish()

func run() -> void:
	# 基线：开始菜单（轻负载）的 FPS，用来分离「引擎固定开销」与「地图开销」
	var baseline := await sample_frames(45)
	print("*[VERIFY]* 基线（开始菜单）：fps=%.1f process=%.2fms draw_calls=%.0f prim=%.0f" % [
		baseline.fps, baseline.proc_ms, baseline.draw_calls, baseline.primitives])

	await scenario_start_menu()
	await scenario_attr()
	await skip_intro()
	await scenario_smap()
	await scenario_mmap()
	await scenario_main_menu()
	await scenario_item()
	await scenario_status()
	await scenario_talk()
	await scenario_battle()
	await perf_main_map()

# ===========================================================================
# 场景 1：标题 + 开始菜单
# ===========================================================================

func scenario_start_menu() -> void:
	section("场景 1：标题 + 开始菜单")
	print("*[VERIFY]* state: ", lua_state_line())
	print("*[VERIFY]* 菜单: ", lua_str("return __VERIFY.menuInfo()"))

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

func scenario_attr() -> void:
	section("场景 2：人物属性生成（Enter → 重新开始）")
	await press(KEY_ENTER)
	await wait(30)
	print("*[VERIFY]* state: ", lua_state_line())
	print("*[VERIFY]* 属性: ", lua_str("return __VERIFY.attrTable()"))
	print("*[VERIFY]* 菜单: ", lua_str("return __VERIFY.menuInfo()"))

	check("属性画面弹出（是/否 2 项）", _menu_count() == 2, lua_str("return __VERIFY.menuText()"))
	check("内力已生成", _attr_ok("内力"), "内力=%s" % str(_attr("内力")))
	check("攻击力已生成", _attr_ok("攻击力"), "攻击力=%s" % str(_attr("攻击力")))
	check("轻功已生成", _attr_ok("轻功"), "轻功=%s" % str(_attr("轻功")))
	check("姓名=徐小侠", lua_str("return __VERIFY.personName()") == "徐小侠", lua_str("return __VERIFY.personName()"))
	# 光标预置在「否」：createMenu 会把 current 指到 [3]==2 的项
	print("*[VERIFY]* 属性菜单初光标=%d（预期 2 = 否）" % _menu_current())
	await shot("02_attr")

# ===========================================================================
# 开场剧情：真实玩家路径（连按空格推进对话 + 动画）
# ===========================================================================

func skip_intro() -> void:
	section("开场剧情（连按空格；5 段 instruct_27 动画）")
	# 光标在「否」→ 先 ↑ 到「是」再 Enter 确认
	await press(KEY_UP)
	await wait(3)
	check("属性菜单光标移到「是」", _menu_current() == 1, "current=%d" % _menu_current())
	await press(KEY_ENTER)
	await wait(20)
	print("*[VERIFY]* 确认后 state: ", lua_state_line())

	var budget_ms := 120000
	var t0 := Time.get_ticks_msec()
	var i := 0
	var talk_seen := 0
	var anim_seen := 0
	var idle_streak := 0
	while (Time.get_ticks_msec() - t0) < budget_ms:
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
		if busy:
			await press(KEY_SPACE)
		else:
			await wait(1)
		i += 1
		if i % 400 == 0:
			print("*[VERIFY]*   ...推进 i=%d state=%s" % [i, lua_state_line()])

	var elapsed := Time.get_ticks_msec() - t0
	print("*[VERIFY]* 开场用了 %.1fs / %d 次按键；对话帧=%d 动画帧=%d" % [elapsed / 1000.0, i, talk_seen, anim_seen])
	print("*[VERIFY]* 结束 state: ", lua_state_line())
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
	print("*[VERIFY]* 场景: ", lua_str("return __VERIFY.sceneInfo()"))
	print("*[VERIFY]* 出口: ", lua_str("return __VERIFY.sceneExits()"))
	print("*[VERIFY]* 主角: ", lua_str("return __VERIFY.heroXY()"))
	print("*[VERIFY]* MyPic=", lua_str("return tostring(JY.MyPic)"))

	check("处于 GAME_SMAP", lua_state_dict().get("status", -1) == 4, lua_state_line())
	check("SubScene = 70（新游戏场景）", lua_state_dict().get("sub", -1) == 70, lua_state_line())
	check("主角有站立贴图（MyPic > 0）", lua_num("return JY.MyPic or 0") > 0, lua_str("return tostring(JY.MyPic)"))

	var n: int = await count_draw_calls(1)
	print("*[VERIFY]* 场景 1 帧 drawHandle = %d" % n)
	check("场景有瓦片绘制（drawHandle > 300）", n > 300, "drawHandle=%d" % n)
	await shot("04_smap_indoor")

# ===========================================================================
# 场景 3：主地图（走到室外的出口）
# ===========================================================================

func scenario_mmap() -> void:
	section("场景 3：主地图（等距瓦片）")
	var ex := int(lua_num("local t = __VERIFY.firstExit() return t and t[1] or -1"))
	var ey := int(lua_num("local t = __VERIFY.firstExit() return t and t[2] or -1"))
	print("*[VERIFY]* 出口格 = (%d,%d)，用方向键走过去（真实玩家路径）" % [ex, ey])
	if ex > 0 and ey > 0:
		await walk_to(ex, ey, 900)
	print("*[VERIFY]* 走完 state: %s" % lua_state_line())

	if lua_state_dict().get("status", -1) != 2:
		print("*[VERIFY]* !! 方向键没能走到主地图，改用【把主角放到出口格】再等状态机切")
		lua_eval("return __VERIFY.teleportToExit()")
		mark_direct("场景 3 主地图：走到出口失败 → 直接把主角坐标放到出口格（出口判定仍走游戏自身逻辑）")
		for i in range(60):
			await wait(3)
			if lua_state_dict().get("status", -1) == 2:
				break

	check("进入 GAME_MMAP", lua_state_dict().get("status", -1) == 2, lua_state_line())
	await wait(10)
	print("*[VERIFY]* state: ", lua_state_line())
	print("*[VERIFY]* 主角: ", lua_str("return __VERIFY.heroXY()"))
	await shot("03_mmap")

	var n: int = await count_draw_calls(1)
	print("*[VERIFY]* 主地图 1 帧 drawHandle = %d" % n)
	check("主地图有等距瓦片绘制（drawHandle > 500）", n > 500, "drawHandle=%d" % n)

# ===========================================================================
# 场景 6：主菜单（ESC）
# ===========================================================================

func scenario_main_menu() -> void:
	section("场景 6：主菜单（地图上按 ESC）")
	await press(KEY_ESCAPE)
	await wait(8)
	print("*[VERIFY]* state: ", lua_state_line())
	print("*[VERIFY]* 菜单: ", lua_str("return __VERIFY.menuInfo()"))
	print("*[VERIFY]* 菜单项: ", lua_str("return __VERIFY.menuText()"))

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
	print("*[VERIFY]* 物品分类菜单: ", lua_str("return __VERIFY.menuText()"))
	check("物品分类菜单 6 项", _menu_count() == 6, lua_str("return __VERIFY.menuText()"))
	await shot("08a_item_category")
	await press(KEY_ENTER)

	var active := await wait_until("require('framework.item_async').isActive() == true", 600, 3)
	print("*[VERIFY]* 物品界面 state: ", lua_state_line())
	print("*[VERIFY]* 物品: ", lua_str("return __VERIFY.itemInfo()"))
	check("物品界面已打开（ItemAsync.isActive）", active, "isActive=%s" % lua_str("return tostring(require('framework.item_async').isActive())"))
	if active:
		await shot("08_item")
		# 物品界面里翻一格（↓）
		await press(KEY_DOWN)
		await wait(4)
		await shot("08b_item_sel")
		# ESC 关闭
		await press(KEY_ESCAPE)
		await wait_until("require('framework.item_async').isActive() ~= true", 300, 3)
	print("*[VERIFY]* 关闭物品后 state: ", lua_state_line())
	check("物品界面能关闭", not lua_state_dict().get("item", false), lua_state_line())
	await wait(6)

# ===========================================================================
# 场景 8b：人物状态界面
# ===========================================================================

func scenario_status() -> void:
	section("场景 8b：人物状态（主菜单 → 状态）")
	if _menu_count() == 0:
		await press(KEY_ESCAPE)
		await wait(8)
	print("*[VERIFY]* 菜单: ", lua_str("return __VERIFY.menuInfo()"))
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
	print("*[VERIFY]* 选人菜单: ", lua_str("return __VERIFY.menuText()"))
	check("状态选人菜单已出现", _menu_count() > 0, lua_str("return __VERIFY.menuText()"))
	await press(KEY_ENTER)

	var active := await wait_until("require('framework.person_status_async').isActive() == true", 300, 3)
	print("*[VERIFY]* 状态界面 state: ", lua_state_line())
	check("人物状态界面已打开（PersonStatusAsync.isActive）", active,
		"isActive=%s" % lua_str("return tostring(require('framework.person_status_async').isActive())"))
	if active:
		await shot("08c_person_status")
		await press(KEY_SPACE)     # 翻页
		await wait(6)
		await shot("08d_person_status_p2")
		await press(KEY_ESCAPE)
		await wait_until("require('framework.person_status_async').isActive() ~= true", 300, 3)
	print("*[VERIFY]* 关闭状态后 state: ", lua_state_line())
	await wait(6)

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
	print("*[VERIFY]* state: ", lua_state_line())

	var tx := int(lua_num("local t = __VERIFY.nearestInteract() return t and t[1] or -1"))
	var ty := int(lua_num("local t = __VERIFY.nearestInteract() return t and t[2] or -1"))
	print("*[VERIFY]* 最近可交互格 = (%d,%d)" % [tx, ty])
	var talked := false
	if tx > 0 and ty > 0:
		print("*[VERIFY]* 走向 (%d,%d) 的相邻可走格" % [tx, ty])
		await walk_adjacent(tx, ty, 900)
		# 面朝目标并按空格（= 键盘玩家的「对着 NPC 说话」）
		lua_eval("return __VERIFY.faceTile(%d, %d)" % [tx, ty])
		await wait(3)
		print("*[VERIFY]* 面向后 state: %s  %s" % [lua_state_line(), lua_str("return __VERIFY.heroXY()")])
		for k in range(6):
			await press(KEY_SPACE)
			await wait(8)
			if lua_state_dict().get("talk", false):
				talked = true
				break

	if not talked:
		print("*[VERIFY]* !! 空格没能触发对话，改用【直接调 TalkAsync.TalkExCoroutine】")
		lua_eval("return __VERIFY.forceTalk()")
		mark_direct("场景 5 对话：走到 NPC 旁按空格未触发 → 直接调 TalkAsync.TalkExCoroutine")
		talked = await wait_until("__VERIFY.stateDict().talk == true", 300, 3)

	check("对话框出现", talked, lua_state_line())
	print("*[VERIFY]* 对话文本: ", lua_str("return __VERIFY.talkText()"))
	if talked:
		await shot("05_talk")
		# 连按空格翻完对话
		for k in range(20):
			if not lua_state_dict().get("talk", false):
				break
			await press(KEY_SPACE)
			await wait(5)
	print("*[VERIFY]* 关对话后 state: ", lua_state_line())

# ===========================================================================
# 场景 7：战斗（直接调状态）
# ===========================================================================

func scenario_battle() -> void:
	section("场景 7：战斗（⚠ 直接起 WarMainCoroutine，非玩家路径）")
	print("*[VERIFY]* 说明：本游戏的战斗只能由事件脚本（instruct_6 / WarMain）触发，")
	print("*[VERIFY]*       地图上没有可直接走到的「战斗触发点」，故直接起战斗协程。")
	var warid := 20
	lua_eval("return __VERIFY.startBattle(%d)" % warid)
	mark_direct("场景 7 战斗：直接起 WarAsync.WarMainCoroutine(%d, 1)，非玩家路径" % warid)

	var in_battle := await wait_until("__VERIFY.stateDict().status == 5", 600, 3)
	print("*[VERIFY]* battle state: ", lua_state_line())
	check("进入 GAME_WMAP", in_battle, lua_state_line())
	if not in_battle:
		await shot("07_battle_failed")
		return

	await wait(20)
	print("*[VERIFY]* WAR: ", lua_str("return __VERIFY.warInfo()"))
	check("战斗人物已就位（PersonNum > 0）", _str_num_gt(lua_str("return tostring(WAR.PersonNum)"), 0),
		"PersonNum=%s" % lua_str("return tostring(WAR.PersonNum)"))
	check("战斗地图已载入（6 层，地图 id > 0）", _str_num_gt(lua_str("return tostring(WAR.Data and WAR.Data['地图'] or 0)"), 0),
		"地图=%s" % lua_str("return tostring(WAR.Data and WAR.Data['地图'])"))

	var n: int = await count_draw_calls(1)
	print("*[VERIFY]* 战斗 1 帧 drawHandle = %d" % n)
	check("战斗地图有绘制（drawHandle > 300）", n > 300, "drawHandle=%d" % n)
	await shot("07_battle")

	# 等一回合（战斗协程会 yield 等键；空格 = 确认/自动）
	for k in range(6):
		await press(KEY_SPACE)
		await wait(10)
	print("*[VERIFY]* 几帧后 WAR: ", lua_str("return __VERIFY.warInfo()"))
	await shot("07b_battle_later")

	# 退战斗：直接切回场景（战斗协程自己也会在结算后回 prevState）
	lua_eval("return __VERIFY.forceState(4)")
	await wait(60)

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
	print("*[VERIFY]* state: ", lua_state_line())

	for round in range(3):
		await wait(10)
		lua_eval("return __VERIFY.perfReset()")
		var s: Dictionary = await sample_frames(60)
		var upd_ms := lua_num("return __VERIFY.upd_us") / 1000.0
		var draw_ms := lua_num("return __VERIFY.draw_us") / 1000.0
		var upd_n := int(lua_num("return __VERIFY.upd_n"))
		var draw_n := int(lua_num("return __VERIFY.draw_n"))
		var dh := int(lua_num("return __VERIFY.drawHandle"))
		var wasted := int(lua_num("return __VERIFY.wasted"))
		print("*[VERIFY]* 采样%d: fps=%.1f  update=%.2fms/f(%d)  draw=%.2fms/f(%d)  drawHandle=%.1f/f  浪费(非_draw内)=%d  引擎draw_calls=%.0f prim=%.0f" % [
			round + 1, s.fps,
			upd_ms / max(1.0, float(upd_n)), upd_n,
			draw_ms / max(1.0, float(draw_n)), draw_n,
			float(dh) / 60.0, wasted,
			s.draw_calls, s.primitives])
	await shot("09_perf_mmap")

	# 对照：同一状态下的「最小负载」——看引擎自身开销
	print("*[VERIFY]* 对照 Engine.get_frames_per_second()=%d  max_fps=%d  vsync=%s" % [
		Engine.get_frames_per_second(), Engine.max_fps,
		str(DisplayServer.window_get_vsync_mode())])

# ===========================================================================
# 输入注入
# ===========================================================================

func wait(n: int) -> void:
	for i in range(n):
		await get_tree().process_frame
		frame += 1

func press(keycode: int) -> void:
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

const DIR_KEYS := {
	"up": KEY_UP, "down": KEY_DOWN, "left": KEY_LEFT, "right": KEY_RIGHT,
}

## 用方向键走到 (gx, gy)（真实玩家路径；每步都问游戏自己「这格能不能走」）
func walk_to(gx: int, gy: int, max_steps: int) -> bool:
	var steps := 0
	var stuck := 0
	while steps < max_steps:
		var st := lua_state_dict()
		if st.get("status", -1) != 4:
			return true     # 已经离开 SMAP（进/出场景都算到达）
		if st.get("talk", false) or st.get("anim", false) or st.get("curD", -1) >= 0:
			await press(KEY_SPACE)
			await wait(4)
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
				print("*[VERIFY]*   走不动了（%s 方向被挡），停在 %s" % [d, after])
				return false
		else:
			stuck = 0
		steps += 1
		if steps % 25 == 0:
			print("*[VERIFY]*   ...走 %d 步，%s" % [steps, after])
	var pos := lua_str("return __VERIFY.heroXY()")
	print("*[VERIFY]*   走满 %d 步，%s" % [max_steps, pos])
	return false

## 走到目标格的相邻格（对话用）
func walk_adjacent(tx: int, ty: int, max_steps: int) -> bool:
	var steps := 0
	while steps < max_steps:
		var st := lua_state_dict()
		if st.get("talk", false):
			return true
		var adj = lua_eval("return __VERIFY.isAdjacent(%d, %d)" % [tx, ty])
		if adj == true:
			return true
		var d = lua_str("return __VERIFY.stepTowardAdjacent(%d, %d)" % [tx, ty])
		if d == "nil" or d == "":
			print("*[VERIFY]*   找不到朝 (%d,%d) 的可走方向" % [tx, ty])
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
	var path := "%s/%s.png" % [SHOT_DIR, name]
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
	print("*[VERIFY]*   截图 %-22s → %s  非黑像素=%.1f%%" % [name, "OK" if ok else ("ERR%d" % err), pct])

func section(title: String) -> void:
	print("\n*[VERIFY]* ---- %s ----" % title)

func check(name: String, ok: bool, detail: String) -> void:
	checks.append({"name": name, "ok": ok, "detail": detail})
	print("*[VERIFY]*   [%s] %-40s %s" % ["PASS" if ok else "FAIL", name, detail])

func mark_direct(what: String) -> void:
	checks.append({"name": "⚠DIRECT: " + what, "ok": true, "detail": "非玩家路径"})
	print("*[VERIFY]*   [DIRECT] ⚠ %s" % what)

func finish() -> void:
	print("\n*[VERIFY]* ===== 汇总 =====")
	var pass_n := 0
	var fail_n := 0
	for c in checks:
		if c.name.begins_with("⚠DIRECT"):
			continue
		if c.ok: pass_n += 1
		else: fail_n += 1
	print("*[VERIFY]* 断言 PASS=%d FAIL=%d  截图=%d" % [pass_n, fail_n, shots.size()])
	for c in checks:
		if not c.ok:
			print("*[VERIFY]*   FAIL: %s  (%s)" % [c.name, c.detail])
	print("*[VERIFY]* SHOTS:")
	for s in shots:
		print("*[VERIFY]*   %-24s ok=%s ink=%.1f%%" % [s.name, str(s.ok), float(s.get("ink", 0.0))])
	get_tree().quit(0 if fail_n == 0 else 2)

# ===========================================================================
# 便捷封装
# ===========================================================================

func lua_eval(expr: String):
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
	var d := {}
	for k in ["status", "sub", "curD", "menu", "current"]:
		d[k] = int(lua_num("return __VERIFY.stateDict().%s" % k))
	for k in ["talk", "anim", "item", "pstatus"]:
		d[k] = lua_bool("return __VERIFY.stateDict().%s" % k)
	return d

func lua_bool(expr: String) -> bool:
	var r = lua_eval(expr)
	return r == true

func lua_state_line() -> String:
	return lua_str("return __VERIFY.stateLine()")

func _menu_count() -> int:
	return int(lua_num("return __VERIFY.stateDict().menu"))

func _menu_current() -> int:
	return int(lua_num("return __VERIFY.stateDict().current"))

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
	var n := max(10, frames)
	lua_eval("return __VERIFY.perfReset()")
	await wait(n)
	return int(lua_num("return __VERIFY.drawHandle") / n)

func sample_frames(n: int) -> Dictionary:
	var proc_sum := 0.0
	var fps_sum := 0.0
	var dc_sum := 0.0
	var prim_sum := 0.0
	for i in range(n):
		await get_tree().process_frame
		frame += 1
		proc_sum += Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
		fps_sum += Performance.get_monitor(Performance.TIME_FPS)
		dc_sum += Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)
		prim_sum += Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)
	return {
		"fps": fps_sum / float(n),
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

local function nowus()
	local ok, v = pcall(function() return Time.get_ticks_usec() end)
	if ok and type(v) == "number" then return v end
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
		local IM = REQ("framework.input_manager")
		if IM then
			d.disabled = IM.disableInput == true
			local ok, a = pcall(function() return IM.getInstance():_peekActionInternal() end)
			if ok and a ~= nil then d.akey = tostring(a) end
		end
	end)
	return d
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

-- 朝目标走一步：选「能走且让曼哈顿距离变小」的方向
function V.stepToward(gx, gy)
	local px, py, kind = heroPos()
	if px == nil then return nil end
	local best, bestd
	for name, d in pairs(DIRS) do
		local nx, ny = px + d[1], py + d[2]
		if walkable(kind, nx, ny) then
			local dist = math.abs(nx - gx) + math.abs(ny - gy)
			if dist < (bestd or 1e9) then best, bestd = name, dist end
		end
	end
	return best
end

function V.isAdjacent(tx, ty)
	local px, py = heroPos()
	if px == nil then return false end
	return (math.abs(px - tx) + math.abs(py - ty)) == 1
end

function V.stepTowardAdjacent(tx, ty)
	local px, py, kind = heroPos()
	if px == nil then return nil end
	local best, bestd
	for name, d in pairs(DIRS) do
		local nx, ny = px + d[1], py + d[2]
		if walkable(kind, nx, ny) then
			local dist = math.abs(nx - tx) + math.abs(ny - ty)
			if dist < (bestd or 1e9) then best, bestd = name, dist end
		end
	end
	return best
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

function V.talkText()
	local TA = REQ("framework.talk_async")
	if TA == nil then return "no TalkAsync" end
	local t = TA.getCurrentTalk()
	if t == nil then return "no current talk" end
	local s = (t.spec and t.spec.text) or "?"
	return string.sub(tostring(s), 1, 80)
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
