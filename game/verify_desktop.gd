extends Node2D

# ===========================================================================
# verify_desktop.gd —— 桌面 Godot 版「游戏内容验证」驱动脚本（可复用，保留）
#
# 设计（为什么是现在这样）：
#   · 不复制 host.gd，而是把生产用的 res://main.tscn **作为子节点**实例化，
#     验证脚本只做「注入按键 / 截图 / 断言」。生产代码零改动。
#   · 按键走 Godot 真实输入通道（Input.parse_input_event → host._input），
#     所以走的是玩家那条从 InputEvent 到 InputManager 的完整链路，
#     而不是绕过输入层直接改 JY.Status。
#   · 截图用 get_viewport().get_texture().get_image().save_png()，
#     必须等 RenderingServer.frame_post_draw，否则截到上一帧。
#
# 用法：
#   godot --path . --main-scene res://verify_desktop.tscn             # 窗口模式（截图）
#   godot --path . --main-scene res://verify_desktop.tscn --headless  # 只测逻辑（跳过截图）
#
# 结果：控制台 *[VERIFY]* 行 + 可选 verify_shots/*.png
#
# Godot 坑（本次实测踩到的，写在这里免得下一个人再踩）：
#   ① draw_* 只在 _draw() 内有效 —— 本脚本不直接画，全部交给 host 的 _draw。
#   ② GDScript 三引号字符串里 \n 是转义 —— 所以内联的 Lua 代码里**不允许**
#      出现反斜杠转义（会变成真实换行，Lua 报 unfinished string）。
#      本文件所有内联 Lua 一律用 "|" / "  " 分隔，不写 \n。
#   ③ LuaFunction 不能从 GDScript 直接 call → 统一走 lua.do_string("...")。
# ===========================================================================

const HOST_SCENE := "res://main.tscn"
const SHOT_DIR := "res://verify_shots"

# ---- 全局状态 ----
var host: Node = null
var lua: LuaState = null
var headless := false
var shots: Array = []          # [{name, path, ok}]
var checks: Array = []         # [{name, ok, detail}]
var frame := 0

# ===========================================================================
# 入口
# ===========================================================================

func _ready() -> void:
	headless = DisplayServer.get_name() == "headless"
	print("")
	print("*[VERIFY]* ===== 桌面 Godot 内容验证开始 =====")
	print("*[VERIFY]* headless=%s  viewport=%s  renderer=%s" % [
		str(headless), str(get_viewport_rect().size),
		RenderingServer.get_current_rendering_method()])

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

	# 等 Boot.install + JYMainAdapter.init 协程跑起来（开始菜单出现）
	await wait(6)
	await run()
	finish()

# ===========================================================================
# 场景编排
# ===========================================================================

func run() -> void:
	# ---- 1. 标题 + 开始菜单 ----
	await scenario_start_menu()

	# ---- 2. 人物属性生成 ----
	await scenario_attr()

	# ---- 2b. 开场剧情（真实玩家路径：连按空格推进对话/动画）----
	await skip_intro()

	# ---- 4. 场景地图（主角居内）----
	await scenario_smap_indoor()

	# ---- 3. 主地图（走到屋外）----
	await scenario_mmap()

	# ---- 6. 主菜单（ESC）----
	await scenario_main_menu()

	# ---- 8. 物品 / 人物状态（主菜单里选）----
	await scenario_item()

	# ---- 5. 对话（找 NPC / 用鼠标点 NPC 走过去说话）----
	await scenario_talk()

	# ---- 7. 战斗（直接调状态，见报告标注）----
	await scenario_battle()

	# ---- 性能采样（主地图）----
	await perf_main_map()

# ===========================================================================
# 场景 1：标题 + 开始菜单
# ===========================================================================

func scenario_start_menu() -> void:
	print("\n*[VERIFY]* ---- 场景 1：标题 + 开始菜单 ----")
	print("*[VERIFY]* state: ", lua_state_line())
	await wait(4)

	var m = lua_eval("return __VERIFY.menuInfo()")
	print("*[VERIFY]* 菜单信息: ", str(m))
	check("开始菜单有 4 项", _menu_count() == 4, "count=%s" % str(_menu_count()))
	check("开始菜单高亮在第 1 项", _menu_current() == 1, "current=%s" % str(_menu_current()))
	await shot("01_start_menu")

	# 高亮跟随：按一次 DOWN，current 应变 2
	await press(KEY_DOWN)
	await wait(2)
	check("按 ↓ 后高亮到第 2 项", _menu_current() == 2, "current=%s" % str(_menu_current()))
	await shot("01b_start_menu_item2")

	# 回到第 1 项（Enter 选「重新开始」）
	await press(KEY_UP)
	await wait(2)
	check("按 ↑ 后高亮回第 1 项", _menu_current() == 1, "current=%s" % str(_menu_current()))

# ===========================================================================
# 场景 2：人物属性生成
# ===========================================================================

func scenario_attr() -> void:
	print("\n*[VERIFY]* ---- 场景 2：人物属性生成 ----")
	# Enter 选「重新开始」→ LoadRecord(0) → generateRandomAttributes → 属性菜单
	await press(KEY_ENTER)
	await wait(30)

	print("*[VERIFY]* state: ", lua_state_line())
	print("*[VERIFY]* 属性: ", str(lua_eval("return __VERIFY.attrLine()")))

	var attrs = lua_eval("return __VERIFY.attrTable()")
	print("*[VERIFY]* 属性表: ", str(attrs))

	check("属性画面有 2 个选项（是/否）", _menu_count() == 2, "count=%s" % str(_menu_count()))
	# 属性菜单的两项标志位是 1(是) / 2(否)，createMenu 遇到 [3]==2 会把光标预置到
	# 「否」—— 直接按 Enter 会重新随机（不是确认）。所以先 ↑ 再 Enter。
	print("*[VERIFY]* 属性菜单初光标: %d（预期 2=否，按 ↑ 到「是」）" % _menu_current())
	check("内力已生成", _attr_ok("内力"), "内力=%s" % str(_attr("内力")))
	check("攻击已生成", _attr_ok("攻击力"), "攻击力=%s" % str(_attr("攻击力")))
	check("姓名已生成", str(lua_eval("return __VERIFY.personName()")) != "", "name=%s" % str(lua_eval("return __VERIFY.personName()")))
	await shot("02_attr")

# ===========================================================================
# 开场剧情推进（真实玩家路径：连按空格）
# ===========================================================================

func skip_intro() -> void:
	print("\n*[VERIFY]* ---- 开场剧情（连按空格推进；含 5 段 instruct_27 动画）----")
	# 先选「是」确认属性（光标默认在「否」，必须先 ↑）
	await press(KEY_UP)
	await wait(3)
	print("*[VERIFY]* 属性菜单光标移到: %d" % _menu_current())
	await press(KEY_ENTER)
	await wait(20)
	print("*[VERIFY]* 确认属性后 state: ", lua_state_line())

	var budget_ms := 90000          # 时间预算（动画是真实计时：5 段共 ~13s）
	var t0 := Time.get_ticks_msec()
	var max_frames := 30000
	var i := 0
	var talk_seen := 0
	var anim_seen := 0
	var idle_streak := 0
	while i < max_frames and (Time.get_ticks_msec() - t0) < budget_ms:
		var st := lua_state_dict()
		var busy: bool = st.get("talk", false) or st.get("anim", false) or st.get("curD", -1) >= 0
		if st.get("talk", false): talk_seen += 1
		if st.get("anim", false): anim_seen += 1
		if st.get("status", -1) == 4 and not busy:
			idle_streak += 1
			# 连续 12 帧空闲（~200ms）才判定结束，避开两次对话之间的假空闲
			if idle_streak >= 12:
				break
		else:
			idle_streak = 0
		if busy:
			await press(KEY_SPACE)
		else:
			await wait(1)
		i += 1
		if i % 300 == 0:
			print("*[VERIFY]*   ...推进中 i=%d state=%s" % [i, lua_state_line()])

	print("*[VERIFY]* 开场推进用了 %d 次按键；出现对话帧=%d 动画帧=%d" % [i, talk_seen, anim_seen])
	print("*[VERIFY]* 开场结束 state: ", lua_state_line())
	check("开场剧情能正常推进完（未卡死）", (Time.get_ticks_msec() - t0) < budget_ms, "elapsed=%dms" % (Time.get_ticks_msec() - t0))
	check("开场结束后处于 GAME_SMAP", lua_state_dict().get("status", -1) == 4, lua_state_line())
	await shot("02b_after_intro")

# ===========================================================================
# 场景 4：场景地图（主角居内部）
# ===========================================================================

func scenario_smap_indoor() -> void:
	print("\n*[VERIFY]* ---- 场景 4：场景地图（室内 S* 渲染）----")
	print("*[VERIFY]* state: ", lua_state_line())
	print("*[VERIFY]* 场景信息: ", str(lua_eval("return __VERIFY.sceneInfo(0)")))
	print("*[VERIFY]* 出口: ", str(lua_eval("return __VERIFY.sceneExits()")))

	check("当前在 GAME_SMAP", lua_state_dict().get("status", -1) == 4, lua_state_line())
	check("SubScene >= 0", lua_state_dict().get("sub", -1) >= 0, lua_state_line())
	# 主角在场景里可见：贴图编号非 0
	print("*[VERIFY]* MyPic=%s" % str(lua_eval("return tostring(JY.MyPic)")))
	await shot("04_smap_indoor")

# ===========================================================================
# 场景 3：主地图（走出屋子）
# ===========================================================================

func scenario_mmap() -> void:
	print("\n*[VERIFY]* ---- 场景 3：主地图（等距瓦片）----")
	# 先尝试「走到出口」这一真实玩家路径：读出口坐标，用鼠标点过去
	var exit_xy = lua_eval("return __VERIFY.firstExit()")
	print("*[VERIFY]* 出口坐标: ", str(exit_xy))

	var ok_walk := false
	if exit_xy is LuaTable:
		var ex := int(exit_xy[1])
		var ey := int(exit_xy[2])
		if ex > 0 and ey > 0:
			ok_walk = await click_tile(ex, ey, 260)
			print("*[VERIFY]* 点出口 (%d,%d) 后 state: %s walk_ok=%s" % [ex, ey, lua_state_line(), str(ok_walk)])

	# 出口不通（被墙/坐标不在可达区）：退化为按方向键硬走，再退化为直接切状态
	if lua_state_dict().get("status", -1) != 2:
		print("*[VERIFY]* 出口未触发，改为连按方向键尝试走出室内")
		for i in range(40):
			await press(KEY_DOWN)
			await wait(6)
			if lua_state_dict().get("status", -1) == 2:
				break

	var reached_mmap: bool = lua_state_dict().get("status", -1) == 2
	if not reached_mmap:
		print("*[VERIFY]* !! 注意：玩家路径没能走到主地图，改用【直接调状态】")
		lua_eval("return __VERIFY.forceState(2)")
		await wait(6)
		mark_direct("场景 3 主地图：直接 switchState(GAME_MMAP)，非玩家路径")
		reached_mmap = lua_state_dict().get("status", -1) == 2

	check("进入 GAME_MMAP", reached_mmap, lua_state_line())
	await wait(10)
	print("*[VERIFY]* MMAP state: ", lua_state_line())
	print("*[VERIFY]* 主角: ", str(lua_eval("return __VERIFY.heroXY()")))
	await shot("03_mmap")

	# 等距瓦片渲染断言：一帧 drawHandle 次数应远大于 0（视野内每格 0/1 两层 + 建筑）
	var n: int = await count_draw_calls(1)
	print("*[VERIFY]* 主地图 1 帧 drawHandle 次数 = %d" % n)
	check("主地图有等距瓦片绘制（drawHandle > 500）", n > 500, "drawHandle=%d" % n)

# ===========================================================================
# 场景 6：主菜单（ESC）
# ===========================================================================

func scenario_main_menu() -> void:
	print("\n*[VERIFY]* ---- 场景 6：主菜单（地图上按 ESC）----")
	await press(KEY_ESCAPE)
	await wait(8)
	print("*[VERIFY]* state: ", lua_state_line())
	print("*[VERIFY]* 菜单: ", str(lua_eval("return __VERIFY.menuInfo()")))

	check("ESC 弹出主菜单", _menu_count() > 0, "count=%s" % str(_menu_count()))
	var n := _menu_count()
	check("主菜单有 6 项", n == 6, "count=%d" % n)
	check("主菜单高亮在第 1 项", _menu_current() == 1, "current=%s" % str(_menu_current()))
	await shot("06_main_menu")

	await press(KEY_DOWN)
	await wait(4)
	check("主菜单 ↓ 后高亮到第 2 项", _menu_current() == 2, "current=%s" % str(_menu_current()))
	await shot("06b_main_menu_item2")

	# 回到第 1 项，接着往下走到「物品」(第 3 项)
	await press(KEY_UP)
	await wait(3)

# ===========================================================================
# 场景 8：物品 / 人物状态（主菜单里选）
# ===========================================================================

func scenario_item() -> void:
	print("\n*[VERIFY]* ---- 场景 8：物品 / 人物状态（异步界面）----")
	# 当前高亮第 1 项「医疗」，走到第 3 项「物品」
	await press(KEY_DOWN)
	await wait(3)
	await press(KEY_DOWN)
	await wait(3)
	check("主菜单高亮到第 3 项（物品）", _menu_current() == 3, "current=%s" % str(_menu_current()))
	await press(KEY_ENTER)
	await wait(30)
	print("*[VERIFY]* 物品界面 state: ", lua_state_line())
	print("*[VERIFY]* ItemAsync.isActive=%s" % str(lua_eval("return tostring(require('framework.item_async').isActive())")))
	var item_active = lua_eval("return tostring(require('framework.item_async').isActive())")
	check("物品界面已打开（异步绘制）", str(item_active) == "true", "isActive=%s" % str(item_active))
	await shot("08_item")

	# ESC 关掉物品界面
	await press(KEY_SPACE)
	await wait(8)
	await press(KEY_ESCAPE)
	await wait(8)
	print("*[VERIFY]* 关闭物品后 state: ", lua_state_line())

	# 人物状态：ESC 打开主菜单 → 第 4 项「状态」
	await press(KEY_ESCAPE)
	await wait(8)
	if _menu_count() == 6:
		for i in range(3):
			await press(KEY_DOWN)
			await wait(3)
		check("主菜单高亮到第 4 项（状态）", _menu_current() == 4, "current=%s" % str(_menu_current()))
		await press(KEY_ENTER)
		await wait(20)
		print("*[VERIFY]* 状态菜单: ", str(lua_eval("return __VERIFY.menuInfo()")))
		# 「要查阅谁的状态」菜单：选第 1 个队员
		await press(KEY_ENTER)
		await wait(30)
		print("*[VERIFY]* 状态界面 state: ", lua_state_line())
		var ps = lua_eval("return tostring(require('framework.person_status_async').isActive())")
		print("*[VERIFY]* PersonStatusAsync.isActive=%s" % str(ps))
		check("人物状态界面已打开（异步绘制）", str(ps) == "true", "isActive=%s" % str(ps))
		await shot("08b_person_status")
		await press(KEY_ESCAPE)
		await wait(6)
		await press(KEY_ESCAPE)
		await wait(6)
	else:
		check("主菜单可重新打开", false, "count=%s" % str(_menu_count()))
	await wait(4)

# ===========================================================================
# 场景 5：对话
# ===========================================================================

func scenario_talk() -> void:
	print("\n*[VERIFY]* ---- 场景 5：对话 ----")
	# 回主地图（若还在菜单里先关掉）
	var i := 0
	while _menu_count() > 0 and i < 6:
		await press(KEY_ESCAPE)
		await wait(4)
		i += 1
	print("*[VERIFY]* 当前 state: ", lua_state_line())

	# 玩家路径：鼠标点最近的「可交互格」（NPC / 箱子），走过去自动触发对话
	var target = lua_eval("return __VERIFY.nearestInteract()")
	print("*[VERIFY]* 最近可交互格: ", str(target))
	var talked := false
	if target is LuaTable:
		var tx := int(target[1])
		var ty := int(target[2])
		print("*[VERIFY]* 点 (%d,%d) 走过去交互" % [tx, ty])
		await click_tile(tx, ty, 120)
		# 交互后等对话出现（最多 ~8 秒）
		for k in range(120):
			await wait(4)
			var st := lua_state_dict()
			if st.get("talk", false):
				talked = true
				break
		print("*[VERIFY]* 交互后 state: ", lua_state_line())

	if not talked:
		# 兜底：直接调 TalkEx 协程（标注为「直接调」）
		print("*[VERIFY]* !! 鼠标点 NPC 没触发对话，改用【直接调 TalkAsync】")
		lua_eval("return __VERIFY.forceTalk()")
		await wait(20)
		mark_direct("场景 5 对话：直接调 TalkAsync.TalkExCoroutine，非玩家路径")
		talked = lua_state_dict().get("talk", false)

	check("对话框出现", talked, lua_state_line())
	print("*[VERIFY]* 对话内容: ", str(lua_eval("return __VERIFY.talkText()")))
	await shot("05_talk")

	# 关掉对话
	for k in range(10):
		if not lua_state_dict().get("talk", false):
			break
		await press(KEY_SPACE)
		await wait(5)
	print("*[VERIFY]* 关对话后 state: ", lua_state_line())

# ===========================================================================
# 场景 7：战斗（直接调状态）
# ===========================================================================

func scenario_battle() -> void:
	print("\n*[VERIFY]* ---- 场景 7：战斗 ----")
	print("*[VERIFY]* 说明：金庸的战斗由事件脚本触发（instruct_6 / WarMain），")
	print("*[VERIFY]*       没有可直接走到的「战斗触发点」，故用直接调状态。")
	var warid := 20    # war.sta 第 20 条：自动选择参战人1=0（主角），地图 20
	lua_eval("return __VERIFY.startBattle(%d)" % warid)
	mark_direct("场景 7 战斗：直接起 WarAsync.WarMainCoroutine(%d, 1) 子协程，非玩家路径" % warid)

	var in_battle := false
	for k in range(180):
		await wait(4)
		var st := lua_state_dict()
		if st.get("status", -1) == 5:
			in_battle = true
			break
	print("*[VERIFY]* 战斗 state: ", lua_state_line())
	check("进入 GAME_WMAP", in_battle, lua_state_line())

	if in_battle:
		await wait(30)
		print("*[VERIFY]* WAR: ", str(lua_eval("return __VERIFY.warInfo()")))
		var war_person = lua_eval("return tostring(WAR.PersonNum)")
		check("战斗人物已就位（PersonNum > 0）", _str_num_gt(war_person, 0), "PersonNum=%s" % str(war_person))
		var n: int = await count_draw_calls(1)
		print("*[VERIFY]* 战斗 1 帧 drawHandle 次数 = %d" % n)
		check("战斗地图有绘制（drawHandle > 300）", n > 300, "drawHandle=%d" % n)
		# 血条：头像框（WarShowHead）只有在行动者回合才画，先截一张主画面
		await shot("07_battle")
		await wait(60)
		await shot("07b_battle_later")
	else:
		await shot("07_battle_failed")

# ===========================================================================
# 性能：主地图 3 次采样
# ===========================================================================

func perf_main_map() -> void:
	print("\n*[VERIFY]* ---- 性能：主地图 ----")
	# 退出战斗回地图（战斗协程自己会回 prevState；再兜底切一次）
	var k := 0
	while lua_state_dict().get("status", -1) != 2 and k < 40:
		lua_eval("return __VERIFY.forceState(2)")
		await wait(10)
		k += 1
	await wait(30)
	print("*[VERIFY]* state: ", lua_state_line())

	for round in range(3):
		# 预热
		await wait(10)
		var samples: Dictionary = await sample_frames(60)
		print("*[VERIFY]* 采样%d: fps=%.1f  drawHandle/帧=%.1f  process_ms=%.3f  draw_calls=%.1f  primitives=%.0f" % [
			round + 1, samples.fps, samples.draw, samples.proc_ms,
			samples.draw_calls, samples.primitives])
	await shot("09_perf_mmap")

# ===========================================================================
# 基础设施：输入注入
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

func click_at(x: float, y: float) -> void:
	var down := InputEventMouseButton.new()
	down.button_index = MOUSE_BUTTON_LEFT
	down.position = Vector2(x, y)
	down.global_position = Vector2(x, y)
	down.pressed = true
	get_viewport().push_input(down)
	await get_tree().process_frame
	var up := InputEventMouseButton.new()
	up.button_index = MOUSE_BUTTON_LEFT
	up.position = Vector2(x, y)
	up.global_position = Vector2(x, y)
	up.pressed = false
	get_viewport().push_input(up)
	await get_tree().process_frame

## 点地图上某一格（格 → 屏幕坐标走 MouseHover.tileToScreen，与绘制端同一套公式）
func click_tile(gx: int, gy: int, max_frames: int) -> bool:
	var scr = lua_eval("return __VERIFY.tileScreen(%d, %d)" % [gx, gy])
	if not (scr is LuaTable):
		return false
	var sx := float(scr[1])
	var sy := float(scr[2])
	print("*[VERIFY]*   tile(%d,%d) → screen(%.1f, %.1f)" % [gx, gy, sx, sy])
	await click_at(sx, sy)
	for i in range(max_frames):
		await wait(2)
		var st := lua_state_dict()
		# 走到就停（人坐标 == 目标）
		var hx := int(await lua_num("return JY.Base and JY.Base['人X1'] or -1"))
		var hy := int(await lua_num("return JY.Base and JY.Base['人Y1'] or -1"))
		if hx == gx and hy == gy:
			return true
	return false

# ===========================================================================
# 基础设施：截图 / 断言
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
	print("*[VERIFY]*   截图 %s → %s (%s) %dx%d" % [
		name, path, "OK" if ok else ("ERR%d" % err), img.get_width(), img.get_height()])

func check(name: String, ok: bool, detail: String) -> void:
	checks.append({"name": name, "ok": ok, "detail": detail})
	print("*[VERIFY]*   [%s] %s   (%s)" % ["PASS" if ok else "FAIL", name, detail])

func mark_direct(what: String) -> void:
	checks.append({"name": "⚠ 直接调状态：" + what, "ok": true, "detail": "非玩家路径"})
	print("*[VERIFY]*   [DIRECT] ⚠ %s" % what)

func finish() -> void:
	print("\n*[VERIFY]* ===== 汇总 =====")
	var pass_n := 0
	var fail_n := 0
	for c in checks:
		if c.name.begins_with("⚠"):
			continue
		if c.ok: pass_n += 1
		else: fail_n += 1
	print("*[VERIFY]* 断言: PASS=%d FAIL=%d  截图=%d" % [pass_n, fail_n, shots.size()])
	for c in checks:
		if not c.ok:
			print("*[VERIFY]*   FAIL: %s (%s)" % [c.name, c.detail])
	print("*[VERIFY]* SHOTS:")
	for s in shots:
		print("*[VERIFY]*   %s ok=%s" % [s.name, str(s.ok)])
	get_tree().quit(0 if fail_n == 0 else 2)

# ===========================================================================
# 基础设施：Lua 侧只读探针（__VERIFY.*）
# ===========================================================================

func install_lua_helpers() -> void:
	# 注意：本字符串里**不能有反斜杠转义**（见文件头坑 ②）
	lua_eval("""
local V = {}
rawset(_G, "__VERIFY", V)

local function REQ(n)
	local ok, m = pcall(require, n)
	if ok then return m end
	return nil
end

function V.forceState(sid)
	local EB = REQ("framework.event_bridge")
	if EB == nil then return false end
	pcall(function() EB.getInstance():switchState(sid) end)
	return true
end

function V.stateDict()
	local d = { status = -1, sub = -1, curD = -1, talk = false, anim = false,
	            menu = 0, current = 0, item = false, pstatus = false,
	            mstate = "-", mco = false, mstack = 0, disabled = false, akey = "nil" }
	local ok = pcall(function()
		local JY = rawget(_G, "JY")
		if JY == nil then return end
		d.status = JY.Status or -1
		d.sub = JY.SubScene or -1
		d.curD = JY.CurrentD or -1
		d.anim = (JY.AnimationState and JY.AnimationState.active) == true
		local TA = REQ("framework.talk_async")
		if TA and TA.getCurrentTalk then d.talk = TA.getCurrentTalk() ~= nil end
		local MSM = REQ("framework.menu_state_machine")
		if MSM then
			local m = MSM.getInstance().activeMenu
			if m then
				d.menu = m.newNumItem or 0
				d.current = m.current or 0
				d.mstate = tostring(m.state)
				d.mco = (m.callbackCo ~= nil)
				d.mstack = #(MSM.getInstance().menuStack or {})
			end
		end
		local IM = REQ("framework.input_manager")
		if IM then
			local im = IM.getInstance()
			d.disabled = IM.disableInput == true
			d.akey = tostring(im:_peekActionInternal())
		end
		local IA = REQ("framework.item_async")
		if IA and IA.isActive then d.item = IA.isActive() == true end
		local PS = REQ("framework.person_status_async")
		if PS and PS.isActive then d.pstatus = PS.isActive() == true end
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
	local JY = rawget(_G, "JY")
	if not (JY and JY.Base) then return "no JY.Base" end
	return string.format("人X=%s 人Y=%s 人X1=%s 人Y1=%s 人方向=%s 乘船=%s",
		tostring(JY.Base["人X"]), tostring(JY.Base["人Y"]),
		tostring(JY.Base["人X1"]), tostring(JY.Base["人Y1"]),
		tostring(JY.Base["人方向"]), tostring(JY.Base["乘船"]))
end

function V.personName()
	local JY = rawget(_G, "JY")
	if JY and JY.Person and JY.Person[0] then
		return tostring(JY.Person[0]["姓名"] or "")
	end
	return ""
end

function V.attrTable()
	local JY = rawget(_G, "JY")
	if not (JY and JY.Person and JY.Person[0]) then return "no person0" end
	local p = JY.Person[0]
	local keys = { "内力", "攻击力", "轻功", "防御力", "生命", "生命最大值",
	               "医疗能力", "用毒能力", "解毒能力", "拳掌功夫", "御剑能力",
	               "耍刀技巧", "暗器技巧", "资质", "内力最大值" }
	local out = {}
	for _, k in ipairs(keys) do
		out[#out + 1] = k .. "=" .. tostring(p[k])
	end
	return table.concat(out, " ")
end

function V.attrLine()
	return V.attrTable()
end

function V.attrValue(key)
	local JY = rawget(_G, "JY")
	if JY and JY.Person and JY.Person[0] then
		local v = JY.Person[0][key]
		if type(v) == "number" then return v end
	end
	return nil
end

function V.menuInfo()
	local MSM = REQ("framework.menu_state_machine")
	if MSM == nil then return "no MSM" end
	local m = MSM.getInstance().activeMenu
	if m == nil then return "no active menu" end
	local out = {}
	for i = 1, m.newNumItem do
		local item = m.newMenu[i]
		out[#out + 1] = string.format("[%d]%s", i, tostring(item and item[1] or "?"))
	end
	return string.format("num=%d current=%d start=%d x1=%.0f y1=%.0f w=%.0f h=%.0f items=%s",
		m.newNumItem, m.current, m.start, m.x1 or 0, m.y1 or 0, m.w or 0, m.h or 0,
		table.concat(out, " "))
end

function V.sceneInfo(idx)
	local JY = rawget(_G, "JY")
	if not (JY and JY.Scene) then return "no JY.Scene" end
	local id = JY.SubScene
	if type(idx) == "number" then id = idx end
	local s = JY.Scene[id]
	if s == nil then return "scene " .. tostring(id) .. " nil (SceneNum=" .. tostring(JY.SceneNum) .. ")" end
	local keys = { "名称", "入口X", "入口Y", "出口X1", "出口Y1", "出口X2", "出口Y2",
	               "出口X3", "出口Y3", "外景入口X1", "外景入口Y1", "外景入口X2", "外景入口Y2",
	               "进入条件", "跳转场景", "跳转口X1", "跳转口Y1" }
	local out = {}
	for _, k in ipairs(keys) do
		out[#out + 1] = k .. "=" .. tostring(s[k])
	end
	return "id=" .. tostring(id) .. " " .. table.concat(out, " ")
end

function V.sceneExits()
	local JY = rawget(_G, "JY")
	if not (JY and JY.Scene and JY.SubScene) then return "no scene" end
	local s = JY.Scene[JY.SubScene]
	if s == nil then return "scene nil" end
	return string.format("出口1=(%s,%s) 出口2=(%s,%s) 出口3=(%s,%s)",
		tostring(s["出口X1"]), tostring(s["出口Y1"]),
		tostring(s["出口X2"]), tostring(s["出口Y2"]),
		tostring(s["出口X3"]), tostring(s["出口Y3"]))
end

function V.firstExit()
	local JY = rawget(_G, "JY")
	if not (JY and JY.Scene and JY.SubScene) then return nil end
	local s = JY.Scene[JY.SubScene]
	if s == nil then return nil end
	for i = 1, 3 do
		local x = s["出口X" .. i]
		local y = s["出口Y" .. i]
		if type(x) == "number" and type(y) == "number" and x > 0 and y > 0 then
			return { x, y }
		end
	end
	return nil
end

function V.tileScreen(gx, gy)
	local MH = REQ("framework.mouse_hover")
	if MH == nil then return nil end
	local kind = "MMAP"
	local JY = rawget(_G, "JY")
	if JY and JY.Status == rawget(_G, "GAME_SMAP") then kind = "SMAP" end
	local camx, camy = MH.camera(kind)
	return { MH.tileToScreen(gx, gy, camx, camy) }
end

function V.nearestInteract()
	local JY = rawget(_G, "JY")
	if not (JY and JY.Base) then return nil end
	local Interact = REQ("framework.interact")
	if Interact == nil then return nil end
	local kind, px, py
	if JY.Status == rawget(_G, "GAME_SMAP") then
		kind = "SMAP"; px = JY.Base["人X1"]; py = JY.Base["人Y1"]
	else
		kind = "MMAP"; px = JY.Base["人X"]; py = JY.Base["人Y"]
	end
	local best, bestd
	for r = 1, 12 do
		for dx = -r, r do
			for _, dy in ipairs({ r - math.abs(dx), -(r - math.abs(dx)) }) do
				local tx, ty = px + dx, py + dy
				local k = Interact.probe(kind, tx, ty)
				if k ~= nil then
					local d = math.abs(dx) + math.abs(dy)
					if bestd == nil or d < bestd then best, bestd = { tx, ty }, d end
				end
			end
		end
		if best then return best end
	end
	return nil
end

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
	local s = t.spec and t.spec.text or "?"
	return string.sub(tostring(s), 1, 120)
end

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
	local out = {}
	out[#out + 1] = "PersonNum=" .. tostring(WAR.PersonNum)
	out[#out + 1] = "CurID=" .. tostring(WAR.CurID)
	out[#out + 1] = "地图=" .. tostring(WAR.Data and WAR.Data["地图"])
	out[#out + 1] = "ShowHead=" .. tostring(WAR.ShowHead)
	out[#out + 1] = "AutoFight=" .. tostring(WAR.AutoFight)
	for i = 0, math.min((WAR.PersonNum or 1) - 1, 5) do
		local p = WAR.Person[i]
		if p then
			local pid = p["人物编号"]
			local nm = (JY.Person[pid] and JY.Person[pid]["姓名"]) or "?"
			local hp = (JY.Person[pid] and JY.Person[pid]["生命"]) or "?"
			local mhp = (JY.Person[pid] and JY.Person[pid]["生命最大值"]) or "?"
			out[#out + 1] = string.format("[%d]%s 我方=%s xy=(%s,%s) 生命=%s/%s 方向=%s 贴图=%s",
				i, tostring(nm), tostring(p["我方"]), tostring(p["坐标X"]), tostring(p["坐标Y"]),
				tostring(hp), tostring(mhp), tostring(p["人方向"]), tostring(p["贴图"]))
		end
	end
	return table.concat(out, "  |  ")
end

function V.drawStats()
	local EA = rawget(_G, "EngineAPI")
	if EA == nil then return "no EngineAPI" end
	local out = {}
	for _, k in ipairs({ "drawHandle", "drawHandleTinted", "drawPictureFile", "text", "fillRect" }) do
		out[#out + 1] = k .. "=" .. tostring(V["c_" .. k] or 0)
	end
	return table.concat(out, " ")
end

function V.resetCounters()
	for _, k in ipairs({ "drawHandle", "drawHandleTinted", "text", "fillRect" }) do
		V["c_" .. k] = 0
	end
end
""")

	# 计数器 monkey-patch（**不改生产代码**，只在本进程里替换函数引用）
	lua_eval("""
local V = rawget(_G, "__VERIFY")
local EA = rawget(_G, "EngineAPI")
if V._patched then return true end
V._patched = true
for _, k in ipairs({ "drawHandle", "drawHandleTinted", "text", "fillRect" }) do
	V["c_" .. k] = 0
	local orig = EA.sprite[k] or EA.render[k]
	if type(orig) == "function" then
		local wrapped = function(...)
			local cur = V["c_" .. k] or 0
			V["c_" .. k] = cur + 1
			return orig(...)
		end
		if EA.sprite[k] then EA.sprite[k] = wrapped else EA.render[k] = wrapped end
	end
end
return true
""")

# ===========================================================================
# 基础设施：Lua 求值封装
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

func lua_state_dict() -> Dictionary:
	var t = lua_eval("return __VERIFY.stateDict()")
	var d := {}
	if t is LuaTable:
		for k in ["status", "sub", "curD", "menu", "current"]:
			var v = t[k]
			d[k] = int(v) if (typeof(v) == TYPE_INT or typeof(v) == TYPE_FLOAT) else -1
		for k in ["talk", "anim", "item", "pstatus"]:
			d[k] = (t[k] == true)
	return d

func lua_state_line() -> String:
	return str(lua_eval("return __VERIFY.stateLine()"))


## 字符串转数字比较（GDScript 没有全局 tonumber）
func _str_num_gt(v, threshold: float) -> bool:
	var t := str(v).strip_edges()
	return t.is_valid_float() and float(t) > threshold

func _menu_count() -> int:
	var t = lua_eval("return __VERIFY.stateDict()")
	if t is LuaTable:
		var v = t["menu"]
		if typeof(v) == TYPE_INT or typeof(v) == TYPE_FLOAT:
			return int(v)
	return 0

func _menu_current() -> int:
	var t = lua_eval("return __VERIFY.stateDict()")
	if t is LuaTable:
		var v = t["current"]
		if typeof(v) == TYPE_INT or typeof(v) == TYPE_FLOAT:
			return int(v)
	return 0

func _attr(key: String):
	var t = lua_eval("return __VERIFY.attrValue('%s')" % key)
	if typeof(t) == TYPE_INT or typeof(t) == TYPE_FLOAT:
		return int(t)
	return null

func _attr_ok(key: String) -> bool:
	var v = _attr(key)
	return v != null and v > 0

# ===========================================================================
# 基础设施：性能
# ===========================================================================

## 统计 1 帧内 drawHandle 调用次数（monkey-patch 计数器的前后差）
func count_draw_calls(frames: int) -> int:
	lua_eval("return __VERIFY.resetCounters()")
	await wait(frames)
	return int(lua_num("return __VERIFY.c_drawHandle or 0"))

## 采样 n 帧的渲染统计
func sample_frames(n: int) -> Dictionary:
	var dh0 := int(lua_num("return __VERIFY.c_drawHandle or 0"))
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
	var dh1 := int(lua_num("return __VERIFY.c_drawHandle or 0"))
	return {
		"fps": fps_sum / float(n),
		"draw": float(dh1 - dh0) / float(n),
		"proc_ms": proc_sum / float(n),
		"draw_calls": dc_sum / float(n),
		"primitives": prim_sum / float(n),
	}
