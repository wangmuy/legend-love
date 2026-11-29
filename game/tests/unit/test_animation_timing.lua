local TestHelper = require("tests.test_helper")
local TestAnimationTiming = {}

local savedKeys = {
    "JY", "CC", "EngineAPI", "GAME_MMAP", "GAME_SMAP", "GetS", "GetD",
    "SetD", "SetS", "DtoSMap", "EventExecuteSync", "limitX",
}

local function setup()
    local saved = {}
    for _, key in ipairs(savedKeys) do saved[key] = rawget(_G, key) end

    rawset(_G, "GAME_MMAP", 2)
    rawset(_G, "GAME_SMAP", 4)
    rawset(_G, "CC", {
        DirectX = { 0, 1, -1, 0 }, DirectY = { -1, 0, 0, 1 },
        SWidth = 64, SHeight = 64, XScale = 18, YScale = 9,
        Width = 1024, Height = 768, MWidth = 480, MHeight = 480,
    })

    local ctx = { now = 1000, writes = {} }
    rawset(_G, "EngineAPI", {
        time = {
            getTime = function() return ctx.now end,
            getTimeSeconds = function() return ctx.now / 1000 end,
        },
        debug = { log = function() end },
        render = { presentAndWait = function() end, setClip = function() end },
    })
    rawset(_G, "GetS", function(_, _, _, layer)
        if layer == 3 then return -1 end
        return 0
    end)
    rawset(_G, "GetD", function() return 0 end)
    rawset(_G, "SetD", function(_, d, field, value)
        ctx.writes[#ctx.writes + 1] = { d = d, field = field, value = value }
    end)
    rawset(_G, "SetS", function() end)
    rawset(_G, "DtoSMap", function() end)
    rawset(_G, "EventExecuteSync", function() end)
    rawset(_G, "limitX", function(v, lo, hi)
        return math.max(lo, math.min(hi, v))
    end)
    rawset(_G, "JY", {
        Status = 4, SubScene = 70, CurrentD = -1, MyPic = 2501,
        AnimationState = {
            active = true, id = 1, startFrame = 4, endFrame = 10,
            frameDuration = 150, startTime = 1000, currentFrame = 0,
        },
        Base = {
            ["人X1"] = 19, ["人Y1"] = 20, ["人X"] = 120, ["人Y"] = 180,
            ["人方向"] = 0, ["乘船"] = 0,
        },
        Scene = { [70] = {
            ["出口X1"] = -1, ["出口Y1"] = -1, ["出口X2"] = -1,
            ["出口Y2"] = -1, ["出口X3"] = -1, ["出口Y3"] = -1,
            ["跳转场景"] = -1,
        } },
    })

    require("framework.game_hooks").register({
        getMyPic = function() return 2501 end,
        sceneCanPass = function() return true end,
    })
    local IM = require("framework.input_manager")
    IM.init()
    IM.disableInput = false
    IM.getInstance():setKeyRepeat(false)
    package.loaded["framework.item_async"] = nil
    package.loaded["framework.person_status_async"] = nil
    package.loaded["framework.menu_async"] = nil
    package.loaded["framework.game_states"] = nil
    ctx.handler = require("framework.game_states").getHandler("GAME_SMAP")
    ctx.anim = rawget(_G, "JY").AnimationState
    return saved, ctx
end

local function restore(saved)
    pcall(function() require("framework.game_hooks").clear() end)
    for _, key in ipairs(savedKeys) do rawset(_G, key, saved[key]) end
    package.loaded["framework.item_async"] = nil
    package.loaded["framework.person_status_async"] = nil
    package.loaded["framework.menu_async"] = nil
    package.loaded["framework.game_states"] = nil
end

function TestAnimationTiming.testFrameSelectionStillUsesElapsedTime()
    local saved, ctx = setup()
    ctx.handler.update(1 / 60)
    TestHelper.assertEquals(4, ctx.writes[1].value, "起始帧保持不变")
    ctx.now = 1150
    ctx.handler.update(1 / 60)
    TestHelper.assertEquals(6, ctx.writes[4].value, "150ms 后推进一帧")
    TestHelper.assertTrue(ctx.anim.active, "动画尚未结束")
    restore(saved)
end

function TestAnimationTiming.testSlowFramesDoNotSlowPlayback()
    local saved, ctx = setup()
    ctx.now = 1340
    ctx.handler.update(0.34)
    TestHelper.assertEquals(8, ctx.writes[#ctx.writes].value, "340ms 帧应推进约两帧")
    ctx.now = 1900
    ctx.handler.update(0.56)
    TestHelper.assertFalse(ctx.anim.active, "真实时间超过总时长后必须结束，不能按 host 帧数慢放")
    TestHelper.assertEquals(10, ctx.writes[#ctx.writes].value, "跳帧结束也必须先写末帧")
    restore(saved)
end

function TestAnimationTiming.testInvalidFrameDurationDoesNotCrash()
    local saved, ctx = setup()
    ctx.anim.frameDuration = 0
    ctx.now = 1200
    ctx.handler.update(1)
    TestHelper.assertEquals(10, ctx.writes[#ctx.writes].value, "无效帧时长应安全跳到末帧")
    TestHelper.assertFalse(ctx.anim.active, "无效帧时长不得让动画永久挂起")
    restore(saved)
end

function TestAnimationTiming.runAll()
    TestHelper.setup()
    TestHelper.resetCounts()
    TestAnimationTiming.testFrameSelectionStillUsesElapsedTime()
    TestAnimationTiming.testSlowFramesDoNotSlowPlayback()
    TestAnimationTiming.testInvalidFrameDurationDoesNotCrash()
    return TestHelper.printSummary()
end

if arg and arg[0]:match("test_animation_timing.lua$") then
    TestAnimationTiming.runAll()
end

return TestAnimationTiming
