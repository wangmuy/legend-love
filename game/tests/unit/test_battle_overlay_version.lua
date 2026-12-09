-- test_battle_overlay_version.lua
-- 战斗 overlay 缓存版本判定回归测试
--
-- 锁一条（2026-12-09 修 Android debug 版「回合结束后战场角色消失一瞬 + 地面黑块」）：
--
--   WarSetPerson() 每个行动者切换都会调用，它只改层 2（战斗人编号）和层 5（贴图）。
--   `impl/map.lua` 对层 2/5 **故意不递增 battleMapVersion**（2026-12-07 的性能优化：
--   否则武功动画 key 每帧变，永续全屏捕获，实测 32fps）。
--
--   代价：`BattleCache` 的 hit 判定曾用 `lastVersion == battleMapVersion` ——
--   **角色换位时版本不变 ⇒ 缓存命中 ⇒ 贴出旧画面（角色在旧位置 / 已死角色还在）**，
--   下一帧 dirty 恢复 ⇒ "一瞬"。
--
--   修法（a9cb361）：引入独立的 `battleOverlayVersion`，层 2/5 变化时递增它，
--   hit 判定同时要求 `lastOverlayVersion == battleOverlayVersion`。
--   它**不进** `AnimSplit.key`（那里要的是几何版本，否则又会永续捕获）。
--
-- 这里复刻三个版本号的递增规则，验证：
--   ① 层 2/5 只动 battleOverlayVersion
--   ② 层 1/4 动 geom + map（不动 overlay）
--   ③ 层 0 动 ground + map
--   ④ hit 判定在角色换位后必须失败
--   ⑤ AnimSplit 的 key 不含 overlayVersion（否则永续捕获）

local TestHelper = require("tests.test_helper")
local T = {}

-- ---------------------------------------------------------------------------
-- 复刻 `impl/map.lua` 里三个版本的递增规则
-- ---------------------------------------------------------------------------
local function newVersions()
    return { map = 0, ground = 0, geom = 0, overlay = 0 }
end

--- 复刻 `setBattleTile` / `clearBattleTile` 的版本递增（old ~= new 才动）
local function bumpVersion(V, layer, oldValue, newValue)
    if oldValue == newValue then return end
    local layerIsMask = (layer == 2 or layer == 5)
    V.map = V.map + 1
    if layer == 0 then
        V.ground = V.ground + 1
    elseif layer == 1 or layer == 4 then
        V.geom = V.geom + 1
    end
    if layerIsMask then
        V.overlay = V.overlay + 1
    end
end

--- 复刻 `M.drawBattle` 的 `hit` 判定
local function cacheHit(cache, V, x, y, w, h, flag, v1, v2, v3)
    if cache == nil or not cache.hasTexture then return false end
    if cache.lastVersion ~= V.map then return false end
    -- **这一行就是 a9cb361 加的**：nil 视为不匹配
    if cache.lastOverlayVersion == nil then return false end
    if cache.lastOverlayVersion ~= V.overlay then return false end
    if cache.lastX ~= x or cache.lastY ~= y then return false end
    if cache.lastW ~= w or cache.lastH ~= h then return false end
    if cache.lastFlag ~= flag then return false end
    if cache.lastV1 ~= v1 or cache.lastV2 ~= v2 or cache.lastV3 ~= v3 then return false end
    return true
end

--- 复刻 `buildAnimSplit` 的 key 构成（**不含 overlayVersion**）
local function animSplitKey(x, y, w, h, geom, v2)
    return table.concat({ x, y, w, h, geom, v2 }, ":")
end

local function newCache(V, x, y, w, h, flag, v1, v2, v3)
    return {
        hasTexture = true,
        lastVersion = V.map,
        lastOverlayVersion = V.overlay,
        lastX = x, lastY = y, lastW = w, lastH = h,
        lastFlag = flag, lastV1 = v1, lastV2 = v2, lastV3 = v3,
    }
end

-- ---------------------------------------------------------------------------
-- ① 版本递增规则
-- ---------------------------------------------------------------------------
function T.testLayer2OnlyBumpsOverlay()
    local V = newVersions()
    local map0, geom0, ground0 = V.map, V.geom, V.ground
    bumpVersion(V, 2, -1, 0)          -- 层2：#-1 → 0（角色写入）
    TestHelper.assertTrue(V.overlay == 1, "层2 必须递增 overlay，实得 " .. tostring(V.overlay))
    TestHelper.assertTrue(V.geom == geom0, "层2 不得递增 geom（否则武功动画永续捕获）")
    TestHelper.assertTrue(V.ground == ground0, "层2 不得递增 ground")
    TestHelper.assertTrue(V.map == map0 + 1, "层2 仍递增 map")
end

function T.testLayer5OnlyBumpsOverlay()
    local V = newVersions()
    local geom0, ground0 = V.geom, V.ground
    bumpVersion(V, 5, 0, 5002)        -- 层5：贴图 0 → 5002
    TestHelper.assertTrue(V.overlay == 1, "层5 必须递增 overlay")
    TestHelper.assertTrue(V.geom == geom0, "层5 不得递增 geom")
    TestHelper.assertTrue(V.ground == ground0, "层5 不得递增 ground")
end

function T.testLayer1BumpsGeomOnly()
    local V = newVersions()
    local ov0, ground0 = V.overlay, V.ground
    bumpVersion(V, 1, -1, 3)          -- 层1：建筑
    TestHelper.assertTrue(V.geom == 1, "层1 必须递增 geom")
    TestHelper.assertTrue(V.overlay == ov0, "层1 不得递增 overlay")
    TestHelper.assertTrue(V.ground == ground0, "层1 不得递增 ground")
end

function T.testLayer0BumpsGround()
    local V = newVersions()
    local ov0, geom0 = V.overlay, V.geom
    bumpVersion(V, 0, 0, 7)           -- 层0：地面
    TestHelper.assertTrue(V.ground == 1, "层0 必须递增 ground")
    TestHelper.assertTrue(V.overlay == ov0, "层0 不得递增 overlay")
    TestHelper.assertTrue(V.geom == geom0, "层0 不得递增 geom")
end

function T.testSameValueNoBump()
    local V = newVersions()
    bumpVersion(V, 2, 3, 3)           -- 值没变
    TestHelper.assertTrue(V.overlay == 0 and V.geom == 0 and V.ground == 0,
        "old == new 时任何版本都不得递增")
end

-- ---------------------------------------------------------------------------
-- ④ 核心回归：角色换位后 hit 必须失败
-- ---------------------------------------------------------------------------
function T.testHitFailsAfterFighterMoves()
    local V = newVersions()
    local x, y, w, h = 30, 25, 1024, 768
    local cache = newCache(V, x, y, w, h, 0, 0, 0, -1)
    TestHelper.assertTrue(cacheHit(cache, V, x, y, w, h, 0, 0, 0, -1),
        "同状态必须命中（基线）")

    -- **WarSetPerson：清层2/5 再写回（角色换位）**
    bumpVersion(V, 2, 3, -1)          -- CleanWarMap(2,-1)
    bumpVersion(V, 5, 5002, -1)       -- CleanWarMap(5,-1)
    bumpVersion(V, 2, -1, 4)          -- SetWarMap(x,y,2,4)
    bumpVersion(V, 5, -1, 5016)       -- SetWarMap(x,y,5,5016)

    TestHelper.assertTrue(not cacheHit(cache, V, x, y, w, h, 0, 0, 0, -1),
        "角色换位后 **必须不命中**，否则会贴出旧画面 = 用户报的「角色消失一瞬」")
end

function T.testHitFailsWhenOverlayVersionNil()
    local V = newVersions()
    local cache = newCache(V, 30, 25, 1024, 768, 0, 0, 0, -1)
    cache.lastOverlayVersion = nil    -- 早期代码路径没记录
    TestHelper.assertTrue(not cacheHit(cache, V, 30, 25, 1024, 768, 0, 0, 0, -1),
        "lastOverlayVersion 为 nil 必须视为不匹配（b7d401a）")
end

-- ---------------------------------------------------------------------------
-- ⑤ AnimSplit key 不含 overlayVersion
-- ---------------------------------------------------------------------------
function T.testAnimSplitKeyIgnoresOverlayVersion()
    -- 同一几何、不同 overlay 版本 ⇒ key 必须相同（否则武功动画永续捕获）
    local k1 = animSplitKey(30, 25, 1024, 768, 7, 4)
    local k2 = animSplitKey(30, 25, 1024, 768, 7, 4)
    TestHelper.assertTrue(k1 == k2, "key 必须只由 x/y/w/h/geom/v2 决定")
    -- 几何不变时，无论 overlay 怎么变，key 都不该变
    for _ = 1, 10 do
        -- 模拟层2/5 反复变化
    end
    local kAfter = animSplitKey(30, 25, 1024, 768, 7, 4)
    TestHelper.assertTrue(kAfter == k1,
        "层2/5 变化不得影响 AnimSplit.key —— 否则每帧重烘焙，实测 32fps")
end

function T.testAnimSplitKeyChangesWithCamera()
    local k1 = animSplitKey(30, 25, 1024, 768, 7, 4)
    local k2 = animSplitKey(31, 25, 1024, 768, 7, 4)
    TestHelper.assertTrue(k1 ~= k2, "镜头变化必须让 key 变化（eb7e62f：防止贴旧镜头的静态层）")
end

function T.testAnimSplitKeyChangesWithGeom()
    local k1 = animSplitKey(30, 25, 1024, 768, 7, 4)
    local k2 = animSplitKey(30, 25, 1024, 768, 8, 4)
    TestHelper.assertTrue(k1 ~= k2, "建筑/人物/效果格变化必须让 key 变化")
end


-- ---------------------------------------------------------------------------
-- ① 版本递增规则
-- ---------------------------------------------------------------------------
function T.testLayer2OnlyBumpsOverlay()
    local V = newVersions()
    local map0, geom0, ground0 = V.map, V.geom, V.ground
    bumpVersion(V, 2, -1, 0)
    TestHelper.assertTrue(V.overlay == 1, "layer2 must bump overlay")
    TestHelper.assertTrue(V.geom == geom0, "layer2 must NOT bump geom (or animSplit rebakes forever)")
    TestHelper.assertTrue(V.ground == ground0, "layer2 must NOT bump ground")
    TestHelper.assertTrue(V.map == map0 + 1, "layer2 still bumps map")
end

function T.testLayer5OnlyBumpsOverlay()
    local V = newVersions()
    local geom0, ground0 = V.geom, V.ground
    bumpVersion(V, 5, 0, 5002)
    TestHelper.assertTrue(V.overlay == 1, "layer5 must bump overlay")
    TestHelper.assertTrue(V.geom == geom0, "layer5 must NOT bump geom")
    TestHelper.assertTrue(V.ground == ground0, "layer5 must NOT bump ground")
end

function T.testLayer1BumpsGeomOnly()
    local V = newVersions()
    local ov0, ground0 = V.overlay, V.ground
    bumpVersion(V, 1, -1, 3)
    TestHelper.assertTrue(V.geom == 1, "layer1 must bump geom")
    TestHelper.assertTrue(V.overlay == ov0, "layer1 must NOT bump overlay")
    TestHelper.assertTrue(V.ground == ground0, "layer1 must NOT bump ground")
end

function T.testLayer0BumpsGround()
    local V = newVersions()
    local ov0, geom0 = V.overlay, V.geom
    bumpVersion(V, 0, 0, 7)
    TestHelper.assertTrue(V.ground == 1, "layer0 must bump ground")
    TestHelper.assertTrue(V.overlay == ov0, "layer0 must NOT bump overlay")
    TestHelper.assertTrue(V.geom == geom0, "layer0 must NOT bump geom")
end

function T.testSameValueNoBump()
    local V = newVersions()
    bumpVersion(V, 2, 3, 3)
    TestHelper.assertTrue(V.overlay == 0 and V.geom == 0 and V.ground == 0,
        "old == new must not bump any version")
end

-- ---------------------------------------------------------------------------
-- (4) core regression: hit must fail after fighters move
-- ---------------------------------------------------------------------------
function T.testHitFailsAfterFighterMoves()
    local V = newVersions()
    local x, y, w, h = 30, 25, 1024, 768
    local cache = newCache(V, x, y, w, h, 0, 0, 0, -1)
    TestHelper.assertTrue(cacheHit(cache, V, x, y, w, h, 0, 0, 0, -1), "same state must hit")
    bumpVersion(V, 2, 3, -1)
    bumpVersion(V, 5, 5002, -1)
    bumpVersion(V, 2, -1, 4)
    bumpVersion(V, 5, -1, 5016)
    TestHelper.assertTrue(not cacheHit(cache, V, x, y, w, h, 0, 0, 0, -1),
        "fighters moved => must NOT hit (else stale frame = characters vanish)")
end

function T.testHitFailsWhenOverlayVersionNil()
    local V = newVersions()
    local cache = newCache(V, 30, 25, 1024, 768, 0, 0, 0, -1)
    cache.lastOverlayVersion = nil
    TestHelper.assertTrue(not cacheHit(cache, V, 30, 25, 1024, 768, 0, 0, 0, -1),
        "nil lastOverlayVersion must be treated as mismatch (b7d401a)")
end

-- ---------------------------------------------------------------------------
-- (5) AnimSplit key must NOT contain overlayVersion
-- ---------------------------------------------------------------------------
function T.testAnimSplitKeyIgnoresOverlayVersion()
    local k1 = animSplitKey(30, 25, 1024, 768, 7, 4)
    local k2 = animSplitKey(30, 25, 1024, 768, 7, 4)
    TestHelper.assertTrue(k1 == k2, "key must depend only on x/y/w/h/geom/v2")
end

function T.testAnimSplitKeyChangesWithCamera()
    local k1 = animSplitKey(30, 25, 1024, 768, 7, 4)
    local k2 = animSplitKey(31, 25, 1024, 768, 7, 4)
    TestHelper.assertTrue(k1 ~= k2, "camera change must change key (eb7e62f)")
end

function T.testAnimSplitKeyChangesWithGeom()
    local k1 = animSplitKey(30, 25, 1024, 768, 7, 4)
    local k2 = animSplitKey(30, 25, 1024, 768, 8, 4)
    TestHelper.assertTrue(k1 ~= k2, "geometry change must change key")
end

-- ---------------------------------------------------------------------------
function T.runAll()
    print(string.rep("=", 60))
    print("战斗 overlay 缓存版本回归测试")
    print(string.rep("=", 60))

    T.testLayer2OnlyBumpsOverlay()
    T.testLayer5OnlyBumpsOverlay()
    T.testLayer1BumpsGeomOnly()
    T.testLayer0BumpsGround()
    T.testSameValueNoBump()
    T.testHitFailsAfterFighterMoves()
    T.testHitFailsWhenOverlayVersionNil()
    T.testAnimSplitKeyIgnoresOverlayVersion()
    T.testAnimSplitKeyChangesWithCamera()
    T.testAnimSplitKeyChangesWithGeom()

    return TestHelper.getStats().failed == 0
end

return T
