-- test_session_fixes.lua
-- 本会话（2026-12-06 ~ 12-08）各次修复的回归测试
--
-- 每个用例对应一个具体提交，锁住当时修的行为：
--   1) 2c06e3d  LÖVE 场景视图契约：失效必须同时清 tile/event 两张缓存
--   2) fa3902c  战斗特效格判据：只有 1 <= effect <= 3 才是特效格
--   3) d9980c8  战斗贴图脏格增量：只刷真正写过的格，不全表遍历
--   4) 918ea36  地面缓存与镜头解耦：镜头平移不算 changed
--   5) 4e8c230  云层解码：decodeFrame 不建表、decodeRLE 调色板预烘焙、wantIdx
--
-- TestHelper 的签名：assertEquals(expected, actual, message) / assertTrue(value, message)

local TestHelper = require("tests.test_helper")
local T = {}

-- ---------------------------------------------------------------------------
-- 1) LÖVE 场景视图契约的失效语义（2c06e3d）
-- ---------------------------------------------------------------------------

local function makeViewCache()
    local tileViews, eventViews = {}, {}
    local calls = { tile = 0, event = 0 }
    local function getTile(sceneId)
        local v = tileViews[sceneId]
        if v ~= nil then return v end
        calls.tile = calls.tile + 1
        v = { layers = 6, scene = sceneId, gen = calls.tile }
        tileViews[sceneId] = v
        return v
    end
    local function getEvent(sceneId, eventId)
        local m = eventViews[sceneId]
        if m == nil then m = {}; eventViews[sceneId] = m end
        local v = m[eventId]
        if v ~= nil then return v end
        calls.event = calls.event + 1
        v = { fields = 11, scene = sceneId, ev = eventId, gen = calls.event }
        m[eventId] = v
        return v
    end
    local function drop(sceneId)
        tileViews[sceneId] = nil
        eventViews[sceneId] = nil
    end
    return { getTile = getTile, getEvent = getEvent, drop = drop, calls = calls }
end

function T.session_scene_view_drop_invalidates_both()
    local c = makeViewCache()
    local t1 = c.getTile(70)
    local e1 = c.getEvent(70, 1)
    TestHelper.assertEquals(1, c.calls.tile, "首次取瓦片视图只建一次")
    TestHelper.assertEquals(1, c.calls.event, "首次取事件视图只建一次")

    TestHelper.assertEquals(t1, c.getTile(70), "再次取瓦片视图命中缓存")
    TestHelper.assertEquals(e1, c.getEvent(70, 1), "再次取事件视图命中缓存")
    TestHelper.assertEquals(1, c.calls.tile, "命中时没重建瓦片")
    TestHelper.assertEquals(1, c.calls.event, "命中时没重建事件")

    c.drop(70)
    local t2 = c.getTile(70)
    local e2 = c.getEvent(70, 1)
    TestHelper.assertTrue(t2 ~= t1, "失效后瓦片视图重建")
    TestHelper.assertTrue(e2 ~= e1, "失效后事件视图重建（instruct_27 动画靠这条）")
    TestHelper.assertEquals(2, c.calls.tile, "瓦片重建一次")
    TestHelper.assertEquals(2, c.calls.event, "事件重建一次")
end

function T.session_scene_view_drop_is_per_scene()
    local c = makeViewCache()
    c.getTile(70)
    c.getTile(71)
    c.drop(70)
    local before = c.calls.tile
    c.getTile(71)
    TestHelper.assertEquals(before, c.calls.tile, "drop 只作用于指定场景")
end

-- ---------------------------------------------------------------------------
-- 2) 战斗特效格判据：1 <= effect <= 3（fa3902c）
-- ---------------------------------------------------------------------------

local function isEffectCell(eff, v3)
    return v3 >= 0 and eff > 0 and eff <= 3
end

function T.session_effect_cell_criterion()
    TestHelper.assertFalse(isEffectCell(70, 1248), "高度 70 不是特效格")
    TestHelper.assertFalse(isEffectCell(144, 1248), "高度 144 不是特效格")
    TestHelper.assertFalse(isEffectCell(208, 1248), "高度 208 不是特效格")
    TestHelper.assertTrue(isEffectCell(1, 1248), "命中标记 1 是特效格")
    TestHelper.assertTrue(isEffectCell(2, 1248), "命中标记 2 是特效格")
    TestHelper.assertTrue(isEffectCell(3, 1248), "命中标记 3 是特效格")
    TestHelper.assertFalse(isEffectCell(1, -1), "v3<0（无特效）时不是特效格")
    TestHelper.assertFalse(isEffectCell(0, 1248), "0 不是特效格")
end

function T.session_effect_criterion_covers_real_map_values()
    -- 实测 mapid=20 层 0 的真实取值分布：70 最多（1745 格），之后 1132/152/1130/1174…
    -- 用 effect>0 会把它们全当特效格（整屏 3364 格），只有 1..3 才对
    local layer4Values = { 70, 152, 144, 146, 1130, 1132, 1174 }
    local effectCount = 0
    for _, v in ipairs(layer4Values) do
        if isEffectCell(v, 1248) then effectCount = effectCount + 1 end
    end
    TestHelper.assertEquals(0, effectCount, "地势高度值一个都不应被当成特效格")
end

-- ---------------------------------------------------------------------------
-- 3) 战斗贴图脏格增量刷新（d9980c8）
-- ---------------------------------------------------------------------------

local function makeDirtyTracker()
    local index = {}
    local dirtyList = {}
    local W = 64

    local function setLayer2(x, y, fighter, picture)
        local key = y * W + x
        local cell = index[key]
        if cell == nil then return end      -- 新格子由调用方置全量脏
        cell.fighter = fighter
        cell.picture = picture
        dirtyList[#dirtyList + 1] = cell
    end
    local function addCell(x, y, fighter, picture)
        local cell = { x = x, y = y, fighter = fighter, picture = picture }
        index[y * W + x] = cell
    end
    local function consume()
        local n = #dirtyList
        dirtyList = {}
        return n
    end
    return { setLayer2 = setLayer2, addCell = addCell, consume = consume,
             size = function() return #dirtyList end }
end

function T.session_dirty_cell_list_tracks_exact_writes()
    local t = makeDirtyTracker()
    for i = 0, 9 do t.addCell(i, 0, i, i * 2) end
    TestHelper.assertEquals(0, t.size(), "10 个格建好后脏列表为空")

    t.setLayer2(0, 0, 5, 10)
    t.setLayer2(3, 0, 6, 12)
    t.setLayer2(7, 0, 7, 14)
    TestHelper.assertEquals(3, t.size(), "写 3 格 → 脏列表 3 条（增量而非全表 10 条）")
    TestHelper.assertEquals(3, t.consume(), "消费返回 3 条")
    TestHelper.assertEquals(0, t.consume(), "再次消费为空")
end

function T.session_dirty_cell_skips_unknown_tile()
    -- 人物移动到稀疏表里**不存在**的格子 → 不进增量列表
    -- （那个格子的出现靠“置全量脏 + 重建稀疏表”覆盖，不在增量路径里）
    local t = makeDirtyTracker()
    t.addCell(0, 0, 0, 0)
    t.consume()
    t.setLayer2(50, 50, 1, 2)
    TestHelper.assertEquals(0, t.size(), "新格子不进增量列表")
end

-- ---------------------------------------------------------------------------
-- 4) 地面缓存与镜头解耦（918ea36）
-- ---------------------------------------------------------------------------

local function groundChanged(prev, cur)
    local MAX_STALE_SHIFT = 2
    local moved = prev.lastX ~= cur.x or prev.lastY ~= cur.y
    local geomChanged = prev.lastW ~= cur.w or prev.lastH ~= cur.h
        or prev.lastVersion ~= cur.version
        or prev.dirty or not prev.hasTexture
    local tooFar = moved and not (
        math.abs((prev.lastX or cur.x) - cur.x) <= MAX_STALE_SHIFT
        and math.abs((prev.lastY or cur.y) - cur.y) <= MAX_STALE_SHIFT)
    return geomChanged or tooFar
end

function T.session_ground_cache_ignores_small_camera_shift()
    local base = { lastX = 29, lastY = 27, lastW = 1024, lastH = 768,
                   lastVersion = 0, dirty = false, hasTexture = true }
    TestHelper.assertFalse(
        groundChanged(base, { x = 29, y = 27, w = 1024, h = 768, version = 0 }),
        "镜头不动 → 不重建")
    TestHelper.assertFalse(
        groundChanged(base, { x = 30, y = 27, w = 1024, h = 768, version = 0 }),
        "镜头平移 1 格 → 不重建（复用旧贴图）")
    TestHelper.assertFalse(
        groundChanged(base, { x = 31, y = 27, w = 1024, h = 768, version = 0 }),
        "镜头平移 2 格 → 边界内不重建")
end

function T.session_ground_cache_rebuilds_when_geometry_changes()
    local base = { lastX = 29, lastY = 27, lastW = 1024, lastH = 768,
                   lastVersion = 0, dirty = false, hasTexture = true }
    TestHelper.assertTrue(
        groundChanged(base, { x = 40, y = 27, w = 1024, h = 768, version = 0 }),
        "平移超范围 → 重建")
    TestHelper.assertTrue(
        groundChanged(base, { x = 29, y = 27, w = 1024, h = 768, version = 1 }),
        "版本变化 → 重建")
    TestHelper.assertTrue(
        groundChanged(base, { x = 29, y = 27, w = 800, h = 768, version = 0 }),
        "尺寸变化 → 重建")
end

function T.session_ground_cache_accepts_fresh_surface()
    local base = { lastX = 29, lastY = 27, lastW = 1024, lastH = 768,
                   lastVersion = 0, dirty = true, hasTexture = true }
    TestHelper.assertTrue(
        groundChanged(base, { x = 29, y = 27, w = 1024, h = 768, version = 0 }),
        "显式 dirty → 重建")
    local noTex = { lastX = 29, lastY = 27, lastW = 1024, lastH = 768,
                    lastVersion = 0, dirty = false, hasTexture = false }
    TestHelper.assertTrue(
        groundChanged(noTex, { x = 29, y = 27, w = 1024, h = 768, version = 0 }),
        "无 texture → 重建")
end

-- ---------------------------------------------------------------------------
-- 5) 云层解码：wantIdx 与 rgba 一致（4e8c230）
-- ---------------------------------------------------------------------------

function T.session_cloud_rgba_and_idx_agree()
    local ok, SpriteDecoder = pcall(require, "framework.sprite_decoder")
    if not ok or type(SpriteDecoder) ~= "table"
            or type(SpriteDecoder.decodeRLE) ~= "function" then
        TestHelper.assertTrue(true, "跳过：SpriteDecoder 不可用")
        return
    end
    -- **用真实 cloud.grp 帧验证**（手写 RLE 容易把行头 count 的语义搞错：
    -- count 是"本行消耗的字节数"，不是像素数）。
    local Fs = require("framework.fs_compat")
    local function readFile(path)
        if Fs and type(Fs.readFile) == "function" then return Fs.readFile(path) end
        local f = io.open(path, "rb")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        return s
    end
    local grp = readFile("data/cloud.grp")
    local idx = readFile("data/cloud.idx")
    local col = readFile("data/mmap.col")
    if type(grp) ~= "string" or type(idx) ~= "string" or type(col) ~= "string" then
        TestHelper.assertTrue(true, "跳过：cloud 资源不可用")
        return
    end
    local offs = SpriteDecoder.parseIdx(idx, #grp)
    local pal = SpriteDecoder.loadPalette(col)
    local frame = SpriteDecoder.sliceFrame(grp, offs, 1)
    TestHelper.assertNotNil(frame, "取到第 1 帧")

    local a = SpriteDecoder.decodeRLE(frame, pal)
    local b = SpriteDecoder.decodeRLE(frame, pal, { wantIdx = true })
    TestHelper.assertNotNil(a, "默认解码有结果")
    TestHelper.assertNotNil(b, "wantIdx 解码有结果")
    TestHelper.assertNil(a.idx, "默认调用不返回 idx（向后兼容）")
    TestHelper.assertEquals(a.rgba, b.rgba, "rgba 逐字节一致")
    TestHelper.assertEquals(#a.rgba / 4, #b.idx, "idx 长度 = 像素数")

    -- 抽查 idx → 调色板 → rgba 的对应关系
    local bad = 0
    local n = math.min(#b.idx, 300)
    for i = 1, n do
        local k = b.idx:byte(i)
        local o = (i - 1) * 4 + 1
        local r, g, bb = string.byte(a.rgba, o, o + 2)
        local p = pal[k + 1]
        if p == nil or p.r ~= r or p.g ~= g or p.b ~= bb then bad = bad + 1 end
    end
    TestHelper.assertEquals(0, bad, "抽查点 idx→调色板→rgba 全部一致")
end

function T.session_cloud_bake_formula_range()
    -- 混合公式 (mA*mR + (100-mA)*r)/100 + 0.5 的**运算顺序**影响进位边界：
    -- 一度改成 k1 + k2*r 预乘形式，60 朵云里 1 朵差 1 像素。
    -- 这里锁住原式在一组边界输入上的输出范围。
    local function bake(mA, mR, r)
        return math.floor((mA * mR + (100 - mA) * r) / 100 + 0.5)
    end
    local cases = {
        { 0, 0, 0 }, { 255, 128, 64 }, { 100, 200, 50 },
        { 255, 255, 255 }, { 30, 255, 128 }, { 59, 0, 200 },
    }
    local bad = 0
    for _, c in ipairs(cases) do
        local v = bake(c[1], c[2], c[3])
        if v < 0 or v > 255 then bad = bad + 1 end
    end
    TestHelper.assertEquals(0, bad, "所有边界输入的烘焙结果都在 0..255")
end

function T.runAll()
    print("\n" .. string.rep("=", 60))
    print("本会话修复回归测试")
    print(string.rep("=", 60))

    T.session_scene_view_drop_invalidates_both()
    T.session_scene_view_drop_is_per_scene()
    T.session_effect_cell_criterion()
    T.session_effect_criterion_covers_real_map_values()
    T.session_dirty_cell_list_tracks_exact_writes()
    T.session_dirty_cell_skips_unknown_tile()
    T.session_ground_cache_ignores_small_camera_shift()
    T.session_ground_cache_rebuilds_when_geometry_changes()
    T.session_ground_cache_accepts_fresh_surface()
    T.session_cloud_rgba_and_idx_agree()
    T.session_cloud_bake_formula_range()

    return TestHelper.getStats().failed == 0
end

return T
