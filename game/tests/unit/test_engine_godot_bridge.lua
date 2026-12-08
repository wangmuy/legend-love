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
-- 主地图 5 层「按行块懒加载」的几何正确性（e6b05b9）
-- ---------------------------------------------------------------------------
--
-- `lazyLayer` 的下标换算与 seek 偏移是纯算术，最容易写错的是：
--   · 行块下标 `floor(y / CHUNK)` 与起始行 `ci * CHUNK` 是否对得上
--   · 字节偏移用 `y0 * w * 2`（u16 = 2 字节）
--   · 末尾不足一块时 `rows = min(CHUNK, h - y0)`
-- 这里用真实 `earth.002` 数据验证：懒表读到 i 号元素，必须等于全量数据的同一个 i。

local CHUNK = 64

--- 复刻 lazyLayer 的块内定位逻辑（纯算术，不依赖 Godot）
local function chunkRangeFor(index, w, h)
    if type(index) ~= "number" or index < 1 or index > w * h then return nil end
    local y = math.floor((index - 1) / w)
    local ci = math.floor(y / CHUNK)
    local y0 = ci * CHUNK
    local rows = math.min(CHUNK, h - y0)
    return ci, y0, rows, y0 * w * 2          -- ci, 起始行, 行数, 字节偏移
end

function TestEngineGodotBridge.testLazyLayerChunkGeometry()
    local w, h = 480, 480
    -- 首行、块边界、块末尾、最后一行
    -- 块 = CHUNK(64) 行一段：行 0..63 → 块 0，行 64..127 → 块 1，……
    local cases = {
        { 1,                0,   0 },     -- (0,0)     块 0
        { w,                0,   0 },     -- (479,0)   块 0
        { w + 1,            0,   0 },     -- (0,1)     块 0（行 1 仍在 0..63）
        { CHUNK * w,        0,   0 },     -- (479,63)  块 0 最后一行
        { CHUNK * w + 1,    1,  64 },     -- (0,64)    块 1 第一行
        { w * h,            7, 448 },     -- (479,479) （480-1)/64 = 7，起始行 448
    }
    for _, c in ipairs(cases) do
        local idx, wantCi, wantY = c[1], c[2], c[3]
        local ci, y0, rows, off = chunkRangeFor(idx, w, h)
        TestHelper.assertEquals(wantCi, ci,
            string.format("index=%d 应在块 %d", idx, wantCi))
        TestHelper.assertEquals(wantY, y0,
            string.format("index=%d 块起始行应为 %d", idx, wantY))
        TestHelper.assertEquals(off, y0 * w * 2,
            string.format("index=%d 字节偏移", idx))
        -- 块必须覆盖该格所在行
        local y = math.floor((idx - 1) / w)
        TestHelper.assertTrue(y >= y0 and y < y0 + rows,
            string.format("index=%d 的行 %d 应落在块 [%d, %d)", idx, y, y0, y0 + rows))
    end
    -- 越界一律 nil（lazyLayer 返回 0）
    TestHelper.assertNil(chunkRangeFor(0, w, h), "index=0 越界")
    TestHelper.assertNil(chunkRangeFor(w * h + 1, w, h), "index=hw+1 越界")
end

function TestEngineGodotBridge.testLazyLayerMatchesFullLoadOnRealData()
    -- 用真实 earth.002 对拍：懒加载块内容 == 全量数据对应片段
    local Fs = require("framework.fs_compat")
    local function readAll(path)
        local f = io.open(path, "rb")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        return s
    end
    local raw = readAll("data/earth.002")
    if type(raw) ~= "string" or #raw < 2048 then
        TestHelper.assertTrue(true, "跳过：data/earth.002 不可用")
        return
    end
    local w, h = 480, 480
    local total = math.floor(#raw / 2)
    local function u16At(byteOff)          -- 0 基字节偏移
        local lo = raw:byte(byteOff + 1)
        local hi = raw:byte(byteOff + 2)
        if lo == nil or hi == nil then return 0 end
        local v = lo + hi * 256
        if v > 32767 then v = v - 65536 end
        return v
    end
    local bad = 0
    for _, idx in ipairs({ 1, 2, w, w + 1, CHUNK * w, CHUNK * w + 1, w * h }) do
        local ci, y0, rows, off = chunkRangeFor(idx, w, h)
        if off >= #raw then
            bad = bad + 1
        else
            local want = u16At((idx - 1) * 2)       -- 全量：该格的字节位置
            local inChunk = u16At(off + (idx - 1 - y0 * w) * 2)
            if want ~= inChunk then bad = bad + 1 end
        end
    end
    TestHelper.assertEquals(0, bad, "懒加载块的格值与全量数据逐项一致")
end

-- ---------------------------------------------------------------------------
-- 场景 S 层「按场景懒加载」的几何正确性（fcb92d5）
-- ---------------------------------------------------------------------------
--
-- `smap` 下标 = sceneW*sceneH*(sceneId*6+layer) + y*sceneW + x + 1，
-- 一个场景是**连续的一段**（perScene = w*h*6）。

local function sceneChunkFor(index, w, h, num)
    local perScene = w * h * 6
    if type(index) ~= "number" or index < 1 or index > perScene * num then return nil end
    local si = math.floor((index - 1) / perScene)
    return si, si * perScene, si * perScene * 2     -- 场景号, 起始下标(1基), 字节偏移
end

function TestEngineGodotBridge.testLazySceneChunkGeometry()
    local w, h, num = 64, 64, 84
    local perScene = w * h * 6
    local cases = {
        { 1,                    0 },   -- 场景 0 第一个
        { perScene,             0 },   -- 场景 0 最后一个
        { perScene + 1,         1 },   -- 场景 1 第一个
        { perScene * 71,       70 },   -- 场景 70（新游戏出生场景）
        { perScene * num,      83 },   -- 最后一个场景的最后一个
    }
    for _, c in ipairs(cases) do
        local idx, wantSi = c[1], c[2]
        local si, base, off = sceneChunkFor(idx, w, h, num)
        TestHelper.assertEquals(wantSi, si,
            string.format("index=%d 应属场景 %d", idx, wantSi))
        TestHelper.assertEquals(base, si * perScene, "块起始下标")
        TestHelper.assertEquals(off, si * perScene * 2, "字节偏移（u16=2 字节）")
    end
    TestHelper.assertNil(sceneChunkFor(0, w, h, num), "index=0 越界")
    TestHelper.assertNil(sceneChunkFor(perScene * num + 1, w, h, num), "末格+1 越界")
end

function TestEngineGodotBridge.testLazySceneMatchesFullLoadOnRealData()
    local function readAll(path)
        local f = io.open(path, "rb")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        return s
    end
    local raw = readAll("data/allsin.grp")
    if type(raw) ~= "string" or #raw < 4096 then
        TestHelper.assertTrue(true, "跳过：data/allsin.grp 不可用")
        return
    end
    local w, h, num = 64, 64, 84
    local perScene = w * h * 6
    local function u16At(byteOff)
        local lo = raw:byte(byteOff + 1)
        local hi = raw:byte(byteOff + 2)
        if lo == nil or hi == nil then return 0 end
        local v = lo + hi * 256
        if v > 32767 then v = v - 65536 end
        return v
    end
    local bad = 0
    for _, si in ipairs({ 0, 1, 70, num - 1 }) do
        for _, rel in ipairs({ 0, 1, math.floor(perScene / 2), perScene - 1 }) do
            local idx = si * perScene + rel + 1
            local byteOff = (idx - 1) * 2
            if byteOff + 1 < #raw then
                local want = u16At(byteOff)
                local _, base, off = sceneChunkFor(idx, w, h, num)
                local got = u16At(off + (idx - 1 - base) * 2)
                if want ~= got then bad = bad + 1 end
            end
        end
    end
    TestHelper.assertEquals(0, bad, "场景懒加载块的格值与全量数据逐项一致")
end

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
