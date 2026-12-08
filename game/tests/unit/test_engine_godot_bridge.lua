-- test_engine_godot_bridge.lua
-- 锁定「同文件 local 先用后声明 → 名字被编译成全局」这类严格全局模式下的运行时雷。
--
-- 背景实测（2026-11-27，桌面 Godot 全量验证 + 大地图）：
--   ① godot_bridge.lua 的 B64_ENC：`B.b64encode` 定义在前、`local B64_ENC` 声明在后
--      → 函数体里的名字编译成**全局读** → 一进大地图（唯一走批量绘制的场景）即
--      "attempt read read to undeclared variable B64_ENC" → 整屏黑。
--   ② map_render.lua 的 spriteAtlas：`drawTileFrom` 在声明前调用 → 战斗一画
--      武功效果就 +2 条 FATAL（实测一场 56 条）。
--   ③ auto_move.lua 的 pendingEventCheck：`AutoMove.stop()` 在声明前赋值 → 全局写。
--
-- 三处都已改成「前向声明」。本测试在**真 _G 上临时装严格元表**来复现同类回归：
-- 严格模式下任何「解析成全局」的缺失名字读/写都会当场 error。
--
-- 注意：测试组里 test_mod_boot 之后 _G 可能已经被装上严格元表（不可逆），
-- 所以这里统一走 withStrict()：保存现有元表 → 换上已知严格元表 → 还原，
-- 无论前序测试处于什么状态，本测试的语义都一致。

local TestHelper = require("tests.test_helper")
local TestEngineGodotBridge = {}

local STRICT_MT = {
    __index = function(_, n)
        error("attempt read read to undeclared variable " .. tostring(n), 2)
    end,
    __newindex = function(_, n)
        error("attempt read write to undeclared variable " .. tostring(n), 2)
    end,
}

--- 在严格元表窗口里执行 fn。
-- @return ok(boolean), err(string|nil) —— 由调用方断言，保证失败信息可读
local function withStrict(fn)
    local savedMt = getmetatable(_G)
    setmetatable(_G, STRICT_MT)
    local ok, e = pcall(fn)
    setmetatable(_G, savedMt)
    if ok then return true, nil end   -- 丢弃 fn 的返回值：err 位只放真正的错误
    return false, e
end

-- ------------------------------------------------------------ base64 参照实现
-- 标准 base64（测试内自包含，不依赖被测代码）：
local B64CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function refB64(s)
    local out = {}
    for i = 1, #s, 3 do
        local b1, b2, b3 = s:byte(i, i + 2)
        local v = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
        local function ch(x) return B64CHARS:sub(x + 1, x + 1) end
        local c1 = ch(math.floor(v / 262144) % 64)
        local c2 = ch(math.floor(v / 4096) % 64)
        local c3, c4
        if b3 ~= nil then
            c3 = ch(math.floor(v / 64) % 64)
            c4 = ch(v % 64)
        elseif b2 ~= nil then
            c3 = ch(math.floor(v / 64) % 64)
            c4 = "="
        else
            c3, c4 = "=", "="
        end
        out[#out + 1] = c1 .. c2 .. c3 .. c4
    end
    return table.concat(out)
end

local function loadBridgeFresh()
    package.loaded["engine-godot.godot_bridge"] = nil
    return require("engine-godot.godot_bridge")
end

-- ------------------------------------------------------------ ① b64encode

function TestEngineGodotBridge.testB64encodeUnderStrictGlobals()
    print("\n=== Test: b64encode 在严格全局下不触雷（B64_ENC 前向声明回归）===")
    local B = loadBridgeFresh()

    -- 已知值（含上一次在真实引擎里验证过的 "hello world"）
    TestHelper.assertEquals("aGVsbG8gd29ybGQ=", B.b64encode("hello world"),
        "b64encode('hello world') 应与标准 base64 一致")
    TestHelper.assertEquals("", B.b64encode(""), "空串应返回空串")
    TestHelper.assertEquals("YQ==", B.b64encode("a"), "单字节补两位")
    TestHelper.assertEquals("YWI=", B.b64encode("ab"), "两字节补一位")
    TestHelper.assertEquals("YWJj", B.b64encode("abc"), "三字节不补")

    -- 二进制（含 0x00 与高位字节）与参照实现逐个比对 ——
    -- 0x00 是跨 VM 传输最容易出错的值（Godot String 是 NUL 结尾的）
    local samples = {
        string.char(66, 0, 66),
        string.char(66, 0, 66, 255, 254, 1),
        string.char(0, 0, 0, 0),
        string.rep("\3", 999),      -- 999 % 3 == 0，无填充
        string.rep("x", 37801),     -- 37801 % 3 == 1，补两位
    }
    for i, s in ipairs(samples) do
        local ok, err = withStrict(function() return B.b64encode(s) end)
        TestHelper.assertTrue(ok,
            "样本 " .. i .. " 在严格全局下不应报错: " .. tostring(err))
        if ok then
            local got = B.b64encode(s)
            TestHelper.assertEquals(refB64(s), got,
                "样本 " .. i .. " 应与参照实现一致（长度 " .. #s .. "）")
        end
    end
end

-- ------------------------------------------------------------ ② batchFlush

function TestEngineGodotBridge.testBatchFlushDirectCallPath()
    print("\n=== Test: batchFlush 走直接调用（Callable 的 :call 会段错误）===")
    -- 实测（2026-11-27 headless 探针）：对 sol2 Callable 用 `flush:call(...)`
    -- 在扩展原生层段错误（0 参也崩），pcall 兜不住 native crash。
    -- 修复后只允许 `flush(b64, texArr)` 直接调用形式。
    -- 这里用 Lua 函数冒充 Callable 验证「直接调用」这条路径的语义；
    -- `:call` 形式无法在纯 Lua 里安全复现（真机直接崩进程），靠源码断言兜底。
    local B = loadBridgeFresh()

    -- 源码断言：batchFlush 体内不得再出现 `:call(`（那会先炸进程）
    local f = io.open("engine-godot/godot_bridge.lua", "r")
    if not f then f = io.open("../game/engine-godot/godot_bridge.lua", "r") end
    TestHelper.assertNotNil(f, "应能读到 godot_bridge.lua")
    local src = f:read("*a")
    f:close()
    local st = src:find("function B.batchFlush", 1, true)
    TestHelper.assertNotNil(st, "应找到 batchFlush")
    local en = src:find("\nfunction ", st + 10) or (#src + 1)
    local body = src:sub(st, en - 1):gsub("%-%-[^\n]*", "")
    TestHelper.assertNil(body:match(":%s*call%s*%("),
        "batchFlush 不得用 `:call(...)`（sol2 Callable 上它段错误）")

    -- 行为断言：直接调用形式
    local savedGODOT = rawget(_G, "GODOT")
    local seen, seenArr, ret = nil, nil, nil
    rawset(_G, "GODOT", {
        batch_flush = function(b64, arr)
            seen, seenArr = b64, arr
            return true
        end,
    })

    local ok, err = withStrict(function()
        ret = B.batchFlush("bin\0ary", { fake = true })
    end)
    TestHelper.assertTrue(ok, "batchFlush 在严格全局下不应报错: " .. tostring(err))
    TestHelper.assertEquals(true, ret, "宿主画了应返回 true")
    TestHelper.assertEquals(refB64("bin\0ary"), seen,
        "flush 收到的应是 base64（且含 0x00 不截断）")
    TestHelper.assertNotNil(seenArr, "flush 应收到纹理表")

    -- 宿主返回 false → batchFlush false
    rawget(_G, "GODOT").batch_flush = function() return false end
    local ret2 = nil
    local ok1, err1 = withStrict(function() ret2 = B.batchFlush("abc", {}) end)
    TestHelper.assertTrue(ok1, "第二次 batchFlush 不应报错: " .. tostring(err1))
    TestHelper.assertEquals(false, ret2, "宿主没画应返回 false")

    -- 宿主抛 Lua error → pcall 兜住 → false（不能往外炸）
    rawget(_G, "GODOT").batch_flush = function() error("boom") end
    local ok2, v2 = pcall(function() return B.batchFlush("abc", {}) end)
    TestHelper.assertTrue(ok2, "宿主报错不应往外传（pcall 兜住）")
    TestHelper.assertEquals(false, v2, "宿主报错应返回 false")

    -- 空 payload → 不跨语言直接 false
    rawget(_G, "GODOT").batch_flush = function() return true end
    TestHelper.assertEquals(false, B.batchFlush("", {}), "空 payload 应返回 false")

    -- 还原 GODOT
    rawset(_G, "GODOT", savedGODOT)
end

-- ------------------------------------------------------------ ③ auto_move.stop

function TestEngineGodotBridge.testAutoMoveStopUnderStrictGlobals()
    print("\n=== Test: AutoMove.stop/watchEvent 在严格全局下不触雷（pendingEventCheck）===")
    package.loaded["framework.auto_move"] = nil
    local AM = require("framework.auto_move")

    local ok, err = withStrict(function()
        AM.watchEvent(70, 3)     -- 登记
        AM.stop({})              -- 清空（旧代码在这里是全局写 → 严格模式炸）
        AM.stop(nil)
    end)
    TestHelper.assertTrue(ok, "AutoMove.stop/watchEvent 在严格全局下不应报错: "
        .. tostring(err))
end

-- ------------------------------------------------------------ ④ drawBattle flag=4

function TestEngineGodotBridge.testDrawBattleFlag4UnderStrictGlobals()
    print("\n=== Test: drawBattle(4,...) 画武功效果/替身贴图不触雷（spriteAtlas）===")
    -- 实测：桌面全量验证的战斗场景一画武功效果，
    -- 每帧 +2 条 "attempt read read to undeclared variable spriteAtlas" FATAL。
    local tiles = nil

    -- 装 test_map_render 同款最小环境（桩引擎 + CONFIG/CC + 假 atlas）
    package.loaded["tests.engine_test"] = nil
    require("tests.engine_test")
    local EA = rawget(_G, "EngineAPI")

    rawset(_G, "CONFIG", {
        Width = 1024, Height = 768, XScale = 18, YScale = 9,
        MMapAddX = 0, MMapAddY = 0,
        SMapAddX = 0, SMapAddY = 0,
        WMapAddX = 0, WMapAddY = 0,
    })
    rawset(_G, "CC", { MWidth = 40, MHeight = 40 })

    -- 战斗全层都返回 1：地面/建筑/人可画，layer 4（特效）>0 触发 drawTileFrom(3,...)
    EA.map.getBattleTile = function(xx, yy, layer) return 1 end
    EA.map.getBattleSize = function() return { w = 40, h = 40 } end
    EA.render.getClip = function() return nil end   -- 走 CONFIG 默认值

    local draws = 0
    EA.sprite.drawHandle = function() draws = draws + 1 return true end

    package.loaded["framework.sprite_atlas"] = nil
    local SA = require("framework.sprite_atlas")
    SA.clear()
    if SA._injectForTest then
        local fake = { frameCount = 100, cache = {}, meta = {}, usage = "map" }
        for slot = 1, 100 do
            fake.cache[slot] = { img = true, xoff = 0, yoff = 0 }
            fake.meta[slot] = { w = 16, h = 16, xoff = 0, yoff = 0 }
        end
        SA._injectForTest(0, fake)   -- 地面/建筑/人
        SA._injectForTest(3, fake)   -- 武功特效档案
        SA._injectForTest(5, fake)   -- 替身贴图档案（v2=5）
    end

    local MR = require("framework.map_render")
    MR.reset()

    -- flag=4：主角格 (10,10) v2=5≠0 → 替身 drawTileFrom(5,...)；
    -- v3=9≥0 且特效层 >0 → 每格 drawTileFrom(3,...)。
    -- 旧代码在第一个 drawTileFrom 就触雷；新代码应跑完并有真实绘制。
    local ok, err = withStrict(function()
        MR.drawBattle(4, 10, 10, 7, 5, 9)
    end)
    TestHelper.assertTrue(ok, "drawBattle(4) 在严格全局下不应报错: " .. tostring(err))
    TestHelper.assertTrue(draws > 0,
        "应产生真实绘制（实测 " .. draws .. " 次；0 说明桩没驱动到绘制路径，测试无效）")
end

-- ------------------------------------------------------------ 套件入口


-- ---------------------------------------------------------------------------
function TestEngineGodotBridge.runAll()
    print("\n" .. string.rep("=", 60))
    print("engine-godot 桥接层 + 严格全局回归")
    print(string.rep("=", 60))
    TestHelper.setup()
    TestHelper.resetCounts()

    TestEngineGodotBridge.testB64encodeUnderStrictGlobals()
    TestEngineGodotBridge.testBatchFlushDirectCallPath()
    TestEngineGodotBridge.testAutoMoveStopUnderStrictGlobals()
    TestEngineGodotBridge.testDrawBattleFlag4UnderStrictGlobals()
    TestEngineGodotBridge.testLazyLayerChunkGeometry()
    TestEngineGodotBridge.testLazyLayerMatchesFullLoadOnRealData()
    TestEngineGodotBridge.testLazySceneChunkGeometry()
    TestEngineGodotBridge.testLazySceneMatchesFullLoadOnRealData()

    return TestHelper.printSummary()
end

if arg and arg[0]:match("test_engine_godot_bridge.lua$") then
    TestEngineGodotBridge.runAll()
end

return TestEngineGodotBridge
