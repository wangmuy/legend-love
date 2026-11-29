-- test_dialog_accept_guard.lua
-- 对话结束后「同一次物理按键」不得再触发同一 NPC（Bug A 的回归测试）
--
-- # 缺陷（用户实测，连按空格必然踩到）
--
-- 站在 NPC 面前按空格 → 对话开始 → 连按空格推进 → **最后一下把对话结束的
-- 同时，把同一个 NPC 事件又触发了一遍**，于是「翻完为止」永远翻不完。
--
-- # 根因（本套件逐步复现的就是这条时序）
--
-- 一次物理按键同时进**两条**队列（framework/input_manager.lua）：
--
--   键队列   eventQueue  ← scheduler 的 `_peekKeyInternal` / `_getKeyInternal`
--   动作队列 actionQueue ← 地图主循环的 `getActionEventKeyOnly`
--
-- 一帧内的顺序（framework/event_bridge.lua:145-176，注意两者次序）：
--
--   CoroutineScheduler:update   ← 对话协程在这里被唤醒、推进、甚至**结束**
--   StateMachine:update         ← GAME_SMAP.update 在这里才消费动作队列
--
-- 对话期间 `GAME_SMAP.update` 的闸门 `JY.CurrentD >= 0` 为真，所以动作队列
-- 里那条 `ui.accept` **每帧都被取出来又被丢弃**（不执行）。而最后一下按键
-- 在 scheduler 里被对话协程消费，协程随即结束并把 `CurrentD` 复位 -1 ——
-- 于是同一帧稍后 `GAME_SMAP.update` 看到 `CurrentD == -1`，把那条**同一次
-- 按键留下的陈旧动作**当成新按下的空格，取「面前一格」的 `GetS(...,3)` →
-- `EventExecuteSync(1)` → 同一个 NPC 再来一遍。
--
-- # 修法
--
-- 在 `GAME_SMAP.update` 里记住「上一帧事件是否在跑」，检测 `true → false`
-- 的那一帧，把这一帧取到的键盘 `ui.accept` **忽略一次**（不响应）——
-- 它对应的物理按键已经被事件自己消费掉了，语义上必须是「按键被事件吃掉」
-- 而不是「玩家又按了一次」。
--
-- 为什么只忽略一次而不是清空动作队列：事件执行期间本函数**每帧都在取**
-- 动作事件（闸门只拦"响应"不拦"取"），所以之前每页留下的 accept 早被取走，
-- 唯一残留的就是与"事件结束"同帧的那一条。清空整队还会连累同帧的方向键。
--
-- 与 `AutoMove` 的 drain 机制同一个思路（见 framework/auto_move.lua 的
-- `interruptByKey` / `shouldDrainKey`）：同一个键被两处消费时，后一处必须让位。

local TestHelper = require("tests.test_helper")

local TestDialogAcceptGuard = {}

-- ---------------------------------------------------------------------------
-- 最小运行环境：真实的 InputManager / CoroutineScheduler + 真实的
-- GAME_SMAP handler，只把「游戏数据」和「脚本层全局」换成本地桩。
-- ---------------------------------------------------------------------------

local function installEnv(opts)
    opts = opts or {}
    local saved = {
        JY = rawget(_G, "JY"),
        CC = rawget(_G, "CC"),
        CONFIG = rawget(_G, "CONFIG"),
        EngineAPI = rawget(_G, "EngineAPI"),
        InputActions = rawget(_G, "InputActions"),
        GetS = rawget(_G, "GetS"),
        GetD = rawget(_G, "GetD"),
        SetD = rawget(_G, "SetD"),
        SetS = rawget(_G, "SetS"),
        DtoSMap = rawget(_G, "DtoSMap"),
        EventExecuteSync = rawget(_G, "EventExecuteSync"),
        limitX = rawget(_G, "limitX"),
        GAME_MMAP = rawget(_G, "GAME_MMAP"),
        GAME_SMAP = rawget(_G, "GAME_SMAP"),
    }

    rawset(_G, "GAME_MMAP", 2)
    rawset(_G, "GAME_SMAP", 4)
    rawset(_G, "CC", {
        -- 与 script/jyconst.lua:396-397 逐字一致（上、右、左、下）
        DirectX = { 0, 1, -1, 0 },
        DirectY = { -1, 0, 0, 1 },
        SWidth = 64, SHeight = 64,
        XScale = 18, YScale = 9, Width = 1024, Height = 768,
        MWidth = 480, MHeight = 480,
    })

    local EngineAPI = {
        time = { getTime = function() return 0 end,
                 getTimeSeconds = function() return 0 end },
        debug = { log = function() end },
        render = { presentAndWait = function() end, setClip = function() end },
    }
    rawset(_G, "EngineAPI", EngineAPI)

    -- 面前那一格是 (19,19)（人站 (19,20)、面朝上 = 方向 0），挂着 D 记录 1
    rawset(_G, "GetS", function(scene, x, y, layer)
        if layer == 3 then
            if x == 19 and y == 19 then return 1 end
            return -1
        end
        return 0
    end)
    rawset(_G, "GetD", function(scene, d, i)
        -- D1：空格事件 = 5（可触发），其余 0
        if d == 1 and i == 2 then return 5 end
        return 0
    end)
    rawset(_G, "SetD", function() end)
    rawset(_G, "SetS", function() end)
    rawset(_G, "DtoSMap", function() end)

    local events = { started = 0, ids = {} }
    rawset(_G, "EventExecuteSync", function(id, flag)
        events.started = events.started + 1
        events.ids[#events.ids + 1] = id
    end)

    -- game_states 里 `limitX` 是脚本层全局（framework 复制了一份在 map_render）
    rawset(_G, "limitX", function(v, lo, hi)
        if v < lo then return lo end
        if v > hi then return hi end
        return v
    end)

    rawset(_G, "JY", {
        Status = 4,
        SubScene = 70,
        CurrentD = -1,
        MyPic = 2501,
        AnimationState = { active = false, currentFrame = 0 },
        Base = {
            ["人X1"] = 19, ["人Y1"] = 20,
            ["人X"] = 120, ["人Y"] = 180,
            ["人方向"] = 0, ["乘船"] = 0,
        },
        -- SMAP.update 会读出口/跳转配置
        Scene = { [70] = { ["出口X1"] = -1, ["出口Y1"] = -1,
                           ["出口X2"] = -1, ["出口Y2"] = -1,
                           ["出口X3"] = -1, ["出口Y3"] = -1,
                           ["跳转场景"] = -1 } },
    })

    -- 围栏：让 SMAP.update 里的可通行判定恒真、菜单恒无、对话恒无
    local GameHooks = require("framework.game_hooks")
    GameHooks.register({
        getMyPic = function() return 2501 end,
        sceneCanPass = function() return true end,
    })

    -- 清干净两条队列，避免上一个用例残留
    local IM = require("framework.input_manager")
    IM.init()
    IM.disableInput = false
    IM.getInstance():setKeyRepeat(false)

    -- **SMAP.update 的模态门控会读 ItemAsync / PersonStatusAsync 单例**
    -- （#3 的修复）：全量跑套件时前面的测试可能在这两个单例里留下
    -- 「页面开着」的残留状态 → 门控提前 return → 本套件的按键全被吞。
    -- 与 game_states 同样用 package.loaded 重载隔离。
    package.loaded["framework.item_async"] = nil
    package.loaded["framework.person_status_async"] = nil
    package.loaded["framework.menu_async"] = nil

    return saved, events
end

local function restoreEnv(saved)
    pcall(function() require("framework.game_hooks").clear() end)
    for k, v in pairs(saved) do rawset(_G, k, v) end
    package.loaded["framework.game_states"] = nil
    package.loaded["framework.item_async"] = nil
    package.loaded["framework.person_status_async"] = nil
    package.loaded["framework.menu_async"] = nil
end

-- 装一段「对话协程」：连续 5 页，每页等一次按键，最后一页结束时把
-- CurrentD 复位 -1 —— 与 `EventExecutor.EventExecuteCoroutine` 的收尾一致
-- （见 framework/event_executor.lua:31-41：开头 CurrentD=id，结束 CurrentD=-1）。
local function installDialogCoroutine(scheduler, pages)
    local state = { page = 0, finished = false, started = false }
    local id = scheduler:create(function()
        state.started = true
        local JY = rawget(_G, "JY")
        JY.CurrentD = 1                 -- 事件开始：闸门变真
        -- 每页等一次按键。**不插额外 yield**：真实对话翻页也是「一次按键
        -- 推进一页」，插一层普通 yield 会让一帧不消费按键，测试就变成
        -- 「按 5 次只翻 3 页」，掩盖掉真正的时序问题。
        for i = 1, pages do
            scheduler:waitForKey()
            state.page = i
        end
        JY.CurrentD = -1                -- 事件结束：闸门变假（同帧后续 update 会看到）
        state.finished = true
    end, "event_1")
    scheduler:start(id, "start")
    return state
end

-- 跑一帧：**严格按 EventBridge:update 的次序**（scheduler 先、状态机后）
local function runFrame(scheduler, handler, dt)
    scheduler:update(dt or 0.016)
    handler.update(dt or 0.016)
end

local function pressKey()
    local IM = require("framework.input_manager").getInstance()
    IM:onKeyPressed("space", nil, false)
    IM:onKeyReleased("space", nil)
end

-- ============================================================
-- 主用例：连按 5 次空格推进 5 页对话
-- ============================================================

function TestDialogAcceptGuard.testStaleAcceptDoesNotRetrigger()
    print("\n=== Test: 对话结束那一帧的陈旧 ui.accept 不得重触发同一 NPC ===")
    local saved, events = installEnv()

    local CoroutineScheduler = require("framework.coroutine_scheduler")
    local scheduler = CoroutineScheduler.getInstance()
    scheduler:init({ timeSource = function() return 0 end })

    package.loaded["framework.game_states"] = nil
    local GameStates = require("framework.game_states")
    local handler = GameStates.getHandler("GAME_SMAP")
    TestHelper.assertNotNil(handler, "GAME_SMAP 处理器应存在")

    local dlg = installDialogCoroutine(scheduler, 5)

    runFrame(scheduler, handler)        -- 让协程真正开始（CurrentD 变 1）
    TestHelper.assertEquals(1, rawget(_G, "JY").CurrentD, "事件开始后 CurrentD = 1")

    -- 连按 5 次空格：第 5 次把对话结束
    for i = 1, 5 do
        pressKey()
        runFrame(scheduler, handler)
    end

    TestHelper.assertEquals(5, dlg.page, "5 次按键推进了 5 页")
    TestHelper.assertTrue(dlg.finished, "对话已结束")
    TestHelper.assertEquals(-1, rawget(_G, "JY").CurrentD,
        "对话结束后 CurrentD 必须是 -1（闸门复位）")
    TestHelper.assertEquals(0, events.started,
        "结束那一帧的陈旧 ui.accept 不得触发新事件（修复前这里是 1，且会无限循环）")

    restoreEnv(saved)
end

-- 负向对照：对话结束**之后**再按一次空格是玩家真按键，必须照常触发
function TestDialogAcceptGuard.testFreshPressAfterDialogStillWorks()
    print("\n=== Test: 对话结束后的新按键仍能正常触发（不能过度屏蔽）===")
    local saved, events = installEnv()

    local CoroutineScheduler = require("framework.coroutine_scheduler")
    local scheduler = CoroutineScheduler.getInstance()
    scheduler:init({ timeSource = function() return 0 end })

    package.loaded["framework.game_states"] = nil
    local GameStates = require("framework.game_states")
    local handler = GameStates.getHandler("GAME_SMAP")
    local dlg = installDialogCoroutine(scheduler, 2)

    runFrame(scheduler, handler)
    for i = 1, 2 do
        pressKey()
        runFrame(scheduler, handler)
    end
    TestHelper.assertTrue(dlg.finished, "对话已结束")
    TestHelper.assertEquals(0, events.started, "结束时无重触发")

    -- 隔两帧再按（真实玩家的下一次按键）
    runFrame(scheduler, handler)
    runFrame(scheduler, handler)
    pressKey()
    runFrame(scheduler, handler)

    TestHelper.assertEquals(1, events.started,
        "隔帧后的新按键必须正常触发事件（修复不得把正常输入一起吃掉）")
    TestHelper.assertEquals(1, events.ids[1], "触发的正是面前格的 D 记录 1")

    restoreEnv(saved)
end

-- 队列里混着方向动作时，只丢 ui.accept，不能连带丢掉方向
function TestDialogAcceptGuard.testOnlyAcceptDropped()
    print("\n=== Test: 只丢 ui.accept，方向动作保留 ===")
    local saved, events = installEnv()

    local CoroutineScheduler = require("framework.coroutine_scheduler")
    local scheduler = CoroutineScheduler.getInstance()
    scheduler:init({ timeSource = function() return 0 end })

    package.loaded["framework.game_states"] = nil
    local GameStates = require("framework.game_states")
    local handler = GameStates.getHandler("GAME_SMAP")
    local dlg = installDialogCoroutine(scheduler, 1)
    runFrame(scheduler, handler)
    pressKey()                    -- 这一下结束对话（同时留下陈旧动作）
    runFrame(scheduler, handler)
    TestHelper.assertTrue(dlg.finished, "对话已结束")

    -- 玩家紧接着按「下」：这条必须还在队列里（不能被扫干净）
    local IM = require("framework.input_manager").getInstance()
    IM:onKeyPressed("down", nil, false)
    IM:onKeyReleased("down", nil)
    runFrame(scheduler, handler)

    local JY = rawget(_G, "JY")
    TestHelper.assertEquals(21, JY.Base["人Y1"],
        "按下之后人应该往下走一格（方向动作没被误删）")
    TestHelper.assertEquals(0, events.started, "全程没有误触发事件")

    restoreEnv(saved)
end

function TestDialogAcceptGuard.testTouchAcceptAfterDialogIsNotDropped()
    local saved, events = installEnv()
    local scheduler = require("framework.coroutine_scheduler").getInstance()
    scheduler:init({ timeSource = function() return 0 end })
    package.loaded["framework.game_states"] = nil
    local handler = require("framework.game_states").getHandler("GAME_SMAP")
    local dlg = installDialogCoroutine(scheduler, 1)

    runFrame(scheduler, handler)
    pressKey()
    scheduler:update(0.016)
    TestHelper.assertTrue(dlg.finished, "物理按键已结束对话")

    local IM = require("framework.input_manager")
    IM.enqueueAction({
        action = "ui.accept", source = "key", keyCode = 32,
        index = 1, fromTouchPad = true,
    })
    handler.update(0.016)

    TestHelper.assertEquals(1, events.started,
        "虚拟 A 键是新的玩家输入，不得套用物理键的陈旧确认过滤")
    restoreEnv(saved)
end

function TestDialogAcceptGuard.testHeldTouchRepeatDoesNotRetriggerDialog()
    local saved, events = installEnv()
    local scheduler = require("framework.coroutine_scheduler").getInstance()
    scheduler:init({ timeSource = function() return 0 end })
    package.loaded["framework.game_states"] = nil
    local handler = require("framework.game_states").getHandler("GAME_SMAP")
    local dlg = installDialogCoroutine(scheduler, 1)

    runFrame(scheduler, handler)
    pressKey()
    scheduler:update(0.016)
    TestHelper.assertTrue(dlg.finished, "对话已结束")

    local IM = require("framework.input_manager")
    IM.enqueueAction({
        action = "ui.accept", source = "key", keyCode = 32,
        index = 1, fromTouchPad = true, repeatEvent = true,
    })
    handler.update(0.016)
    TestHelper.assertEquals(0, events.started, "对话结束时仍按住 A 产生的 repeat 必须被吞掉")
    restoreEnv(saved)
end

function TestDialogAcceptGuard.runAll()
    TestDialogAcceptGuard.testStaleAcceptDoesNotRetrigger()
    TestDialogAcceptGuard.testFreshPressAfterDialogStillWorks()
    TestDialogAcceptGuard.testOnlyAcceptDropped()
    TestDialogAcceptGuard.testTouchAcceptAfterDialogIsNotDropped()
    TestDialogAcceptGuard.testHeldTouchRepeatDoesNotRetriggerDialog()
    return TestHelper.getStats().failed == 0
end

return TestDialogAcceptGuard
