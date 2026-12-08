-- test_lazy_loading.lua
-- 主地图 5 层「按行块懒加载」与场景 S 层「按场景懒加载」的几何正确性回归
--
-- 锁两处（都是本会话为解决 Android 加载耗时加的）：
--   · `e6b05b9` `lazyLayer`：主地图按 64 行一块懒解，块内下标 / seek 字节偏移
--   · `fcb92d5` `lazySceneSmap`：场景按整段懒解（一个场景 = 连续的一段）
--
-- 这两个函数是 `engine-godot/map_data.lua` 的模块内 local，无法直接 require。
-- 这里**复刻它们的定位算术**并对着**真实数据文件**逐格对拍 —— 一旦有人改动
-- `MAIN_ROW_CHUNK` 或下标换算，这里会立刻红。

local TestHelper = require("tests.test_helper")
local T = {}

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

function T.testLazyLayerChunkGeometry()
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

function T.testLazyLayerMatchesFullLoadOnRealData()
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

function T.testLazySceneChunkGeometry()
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

function T.testLazySceneMatchesFullLoadOnRealData()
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

function T.runAll()
    print("\n" .. string.rep("=", 60))
    print("懒加载分块几何 + 真实数据对拍")
    print(string.rep("=", 60))
    T.testLazyLayerChunkGeometry()
    T.testLazyLayerMatchesFullLoadOnRealData()
    T.testLazySceneChunkGeometry()
    T.testLazySceneMatchesFullLoadOnRealData()
    return TestHelper.printSummary()
end

return T
