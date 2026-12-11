-- impl/map.lua
-- map 模块（22 个契约）—— Godot 实现
--
-- 契约定义：engine-love2d/engine_api.lua:490-682
-- LÖVE 实现：engine-love2d/engine_love2d.lua:348-503
-- 数据逻辑：engine-godot/map_data.lua（从 lib_love.lua:511-881 逐字移植）
-- 模块形态：../IMPL_CONTRACT.md（`local Bridge, shared = ...`，不 require 其他 impl）
--
-- ## 本文件为什么只有「转发」，几乎没有逻辑
--
--   22 条契约按职责可以干净地分成三组，三组的实现**都不属于引擎**：
--
--     数据读写（14 条）→ engine-godot/map_data.lua
--         loadMain / loadScene / saveScene / loadBattle / unload
--         getTile / setTile / getSceneTile / setSceneTile
--         getSceneEventData / setSceneEventData
--         getBattleTile / setBattleTile / clearBattleTile
--       全是「按索引查表」，只碰 EngineAPI.file 与 Byte。放引擎里意味着
--       每换一个引擎都要重新对一遍越界判据与索引公式 —— 那是数据格式，
--       不是宿主能力。
--
--     云层（3 条）→ framework/cloud_layer.lua
--         loadClouds / drawClouds / tickClouds
--       解码、逐像素烘焙、40ms 漂移全在 framework；引擎只负责
--       sprite.createFromRGBA 上传字节、sprite.drawHandle 画纹理。
--
--     绘制（3 条）→ framework/map_render.lua
--         drawMain / drawScene / drawBattle
--       等距投影、建筑深度排序、裁剪循环范围共 601 行全在 framework。
--
--   所以本文件的价值不是「实现」，而是**把 22 个契约钉在正确的边界上**：
--   任何一条走错层（比如在这里自己算投影），换引擎时就会变成新的技术债。
--
-- ## 模块形态：为什么返回「可调用表」而不是直接返回 M
--
--   engine_godot.lua 的组装写法是
--       EA.map = require("engine-godot.impl.map")(Bridge, EA._shared)
--   即 **require 的结果必须是可调用的**。本仓库其它 impl（app/audio/file/
--   input/misc/script/system/time）都返回 `setmetatable({}, {__call=...})`；
--   而 render/sprite/font/color 目前直接返回 M（与 engine_godot 的调用写法
--   不一致，属并行开发中的遗留，不在本文件的职责范围）。
--
--   本文件**两种约定都支持**（与 impl/app.lua 同款，理由也相同）：
--
--     A（IMPL_CONTRACT.md）：loadfile(path)(Bridge, shared) → 顶层 vararg 是表
--     B（engine_godot.lua 现状）：require(path) 后得到表，再 (Bridge, shared) 调用
--
--   **只写 A 会静默坏掉**：require 时顶层 `...` 得到的是**模块名字符串**
--   + 文件路径（实测 `"engine-godot.impl.map"`）。若直接把它当 Bridge，
--   所有 `Bridge.xxx()` 都变成索引字符串 → 全走兜底分支，堆栈全指向 impl
--   内部，表现为「模块加载成功、逻辑全错」，极难定位。
--
--   所以顶层用 `local Bridge, shared = ...` 拿到参数后**判类型**：
--   是表 → 走 A；否则返回可调用表，等 engine_godot 的 (Bridge, shared) 触发 build。
--   两种路径都经同一个 build()，每次调用各自捕获自己的 shared —— 同一份模块
--   被 require 多次、传入不同 shared（离线单测会这么做）不会互相污染。
--
-- ## 与 LÖVE 版的语义差异：只有一处，且是**更严格**
--
--   LÖVE 的 getSceneSize / getBattleSize 在访问器缺失时才退回 CC.SWidth；
--   这里在「从未 load 过」（尺寸为 0）时也退回 CC —— 因为 map_render 的
--   循环边界直接用这两个数，返回 0 会让 `drawScene` 静默画一整屏空白
--   （0 不是 nil，`x or 0` 的兜底不会触发）。宁可退回调用方传的参数值。

-- 装配约定（两种都支持，理由见文件头「模块形态」）：
--   A（IMPL_CONTRACT.md）：loadfile(path)(Bridge, shared) → 顶层 vararg 是表
--   B（engine_godot.lua 现状）：require(path) 得到可调用表，再 (Bridge, shared)
local Bridge, shared = ...

-- ---------------------------------------------------------------------------
-- 内部工具（不依赖 Bridge/shared，可在 build 之外定义）
-- ---------------------------------------------------------------------------
--- 日志（不 require impl 的 debug 模块，避免模块间循环依赖）
-- @param msg string
local function logLine(msg)
    local api = rawget(_G, "EngineAPI")
    local dbg = api and api.debug
    if dbg and type(dbg.log) == "function" then
        local ok = pcall(dbg.log, tostring(msg))
        if ok then return end
    end
    pcall(print, "[engine-godot/map] " .. tostring(msg))
end

--- 取游戏常量表 CC（每次现查：framework/boot 会在 jymain 里替换它）
-- @return table|nil
local function CC()
    local cc = rawget(_G, "CC")
    if type(cc) == "table" then return cc end
    return nil
end

--- 取 map_data 模块（懒加载 + 缓存）
--
-- **为什么不用顶层 require**：
--   ① impl 模块会被 engine_godot.lua 在组装时 require，那一刻 package.path
--      可能还没覆盖 game/（离线单测尤其如此）。顶层 require 失败会让整个
--      引擎组装不出来，而失败原因看起来像「Godot 绑定问题」，方向跑偏。
--   ② 但**也不能静默降级**：map_data 缺失是打包 bug（漏了文件），
--      静默返回 0 会表现为「地图全空但游戏在跑」，比崩溃难查得多。
--      所以第一次真正用到时显式 error（与 mapRender() 的策略一致）。
--
-- 成功一次后缓存：getTile 一帧约 2900 次（engine_api.lua:289 有实测记录），
-- 每次 pcall(require) 虽然命中 package.loaded，仍是不必要的调用开销。
--
-- **缓存要能被 package.loaded 失效**：测试会 `package.loaded[...] = nil` 再
-- require 拿一份干净状态；若这里死缓存旧表，测到的仍是上一个用例的数据
-- （表现为「单独跑通过、全量跑失败」）。所以每次多比一次引用是否还是
-- 同一个 —— 一次表比较换掉每帧几千次 pcall，划算。
-- @return table
local cachedData = nil
local function data()
    if cachedData ~= nil and package.loaded["engine-godot.map_data"] == cachedData then
        return cachedData
    end
    local ok, mod = pcall(require, "engine-godot.map_data")
    if ok and type(mod) == "table" then
        cachedData = mod
        return cachedData
    end
    cachedData = nil
    local msg = "engine-godot.map_data missing (packaging bug?): " .. tostring(mod)
    logLine("map.data: " .. msg)
    error(msg, 2)
end

--- 取 framework/map_render（**逐字照抄 engine_love2d.lua:469-477 的策略**）
--
-- 缺模块时 error 而不是回退到任何「引擎内旧实现」：
-- 旧 `lib.DrawMMap` 的 flag 位语义与新 `drawHandle` 不同（见
-- test_map_render_missing.lua 的注释），静默回退会画出「有点不对但不崩」的
-- 画面。这个 fallback 掩盖的真问题是「打包漏了 map_render.lua」—— 应该立刻报错。
-- @return table
local function mapRender()
    local ok, MR = pcall(require, "framework.map_render")
    if ok and MR then return MR end
    local msg = "framework.map_render missing (packaging bug?): " .. tostring(MR)
    logLine("map.draw*: " .. msg)
    error(msg, 2)
end

--- 取 framework/cloud_layer（**沿用 LÖVE 的语义：缺失时静默降级**）
--
-- 与绘制契约不同，云层缺失时 LÖVE 是 no-op（engine_love2d.lua:381-390/400-406）。
-- 保持一致的核心理由：云是纯装饰，打包里漏了 cloud_layer 的最坏结果是
-- 「没有天气效果」，游戏可玩；而 map_render 缺失会让**整个地图不画**。
-- 两者对玩家的后果不同，所以容错策略也不同。日志仍会留一条（只记一次），
-- 让打包问题不至于完全隐身。
-- @return table|nil
local cloudWarned = false
local function cloudLayer()
    local ok, CL = pcall(require, "framework.cloud_layer")
    if ok and type(CL) == "table" then return CL end
    if not cloudWarned then
        cloudWarned = true
        logLine("map.cloud*: framework.cloud_layer missing, 云层已禁用: " .. tostring(CL))
    end
    return nil
end

--- 尺寸是否可用（> 0）
local function usable(size)
    return type(size) == "table"
        and type(size.w) == "number" and size.w > 0
        and type(size.h) == "number" and size.h > 0
end

--- 用 CC 的字段兜底（CC 也取不到时用 64，与 LÖVE 的哨兵一致）
-- @param ccW, ccH string CC 上的字段名
-- @return table {w=, h=}
local function ccFallback(ccW, ccH)
    local cc = CC() or {}
    local w = cc[ccW]
    local h = cc[ccH]
    if type(w) ~= "number" or w <= 0 then w = 64 end
    if type(h) ~= "number" or h <= 0 then h = 64 end
    return { w = w, h = h }
end

-- ---------------------------------------------------------------------------
-- 组装：捕获本次的 Bridge / shared
-- ---------------------------------------------------------------------------

--- 构造本模块的 22 条契约
-- @param bridge table 本次组装的 Bridge（契约里用不到，但签名要与组装点一致）
-- @param sh table 跨模块共享状态
-- @return table
local function build(bridge, sh)
    -- engine_godot.lua 一定会传 _shared；离线单测可能只传 Bridge。
    -- 缺省空表让「拿不到 shared」退化成「尺寸记录了但没人读」，而不是崩。
    local shared = type(sh) == "table" and sh or {}

    local M = {}

    local function gpuCall(name, ...)
        local g = rawget(_G, "GODOT")
        local fn = g and g[name]
        if fn == nil then return nil end
        local ok, result = pcall(fn, ...)
        if ok then return result end
        print("[map-cache] host call failed: " .. name .. ": " .. tostring(result))
        return nil
    end

    -- **前向声明**：MapCache 定义在文件后段（build 内 ~408 行），但前面的
    -- loadMain/loadScene/unload/reset 调用点就要 `MapCache:reset()`。
    -- 不先声明的话这里编译成全局读，严格全局模式（jymain_adapter 给 _G
    -- 装的元表）抛 "attempt read read to undeclared variable MapCache"
    -- （2026-11-28 实测：--inputdiag 冻结在 init 协程，boot 即死）。
    -- 定义处必须写 `MapCache = {...}` 而不是 `local MapCache = {...}`。
    local MapCache, BattleCache, BattleGroundCache, BattleAnimCache
    local BattleAnimDynCache, BattleAnimFrontCache
    local battleMapVersion, battleGroundVersion = 0, 0
    -- **overlay 内容版本**（2026-12-09）：层 2（战斗人编号）/ 层 5（战斗人贴图）
    -- 变化时递增。与 `battleMapVersion` 的区别：
    --   · battleMapVersion 只管「几何」—— 进 `AnimSplit.key`，**不能**含层 2/5
    --     （否则 WarSetPerson 每帧清写让武功动画永续全屏捕获，实测 32fps）
    --   · battleOverlayVersion 只管「overlay 内容」—— 角色换位/换贴图必须让
    --     `BattleCache.texture` 失效，否则贴出旧画面（**回合结束后角色
    --     消失一瞬**的根因，2026-12-09 用户实测）
    local battleOverlayVersion = 0
    local AnimSplit = { key = nil }
    -- 几何版本：只在建筑/人物/效果格（层 1/2/4）变化时递增，**不含层 5 姿态**。
    -- 武功动画（flag=4）每帧只改层 5 姿态与全局特效帧 v3，几何不变 ——
    -- 据此判定动画缓存可复用，仅重合成动态区域（见 drawBattleAnimCached）。
    local battleGeomVersion = 0
    local sceneTileViews, sceneEventViews, battleTileView = {}, {}, nil
    -- **不要在这里再加一个 `battleDrawCells` 缓存**（2026-12-09）：
    -- 历史上曾有 `local battleDrawCells = nil`，在 4 处被赋 nil，但
    -- `M.getBattleDrawCells()` 直接转发给 `data().getBattleDrawCells()`，
    -- **那个变量从未被读取**。真正的稀疏表重建由 `map_data` 的
    -- `battleDrawCellsDirty` / `battleDrawCellsPicDirty` 两个标志负责
    -- （层 2/5 落在已有格子只刷该格，落新格子才全量重建）。
    -- 两套同名机制并存极易让人误判「这里清了 sparse 表」，实为死代码。
    local mainTileView = nil
    local prewarmMainLastX, prewarmMainLastY = nil, nil

    -- **云抑制开关**（capture 专用）：true 时 M.drawClouds 直通返回，
    -- 让 MR.drawMain 的云绘制不进瓦片缓存的 CPU 合成（半透明像素在
    -- blend_rect 与 GPU 正规合成下结果不同 —— 见 drawMain 内的注释）。
    local cloudsSuppressed = false

    --- 把尺寸记进 shared（新增字段已登记在 IMPL_CONTRACT.md 的 shared 表）
    --
    -- 为什么引擎侧要用共享表记一份：getSceneSize / getBattleSize 本身可以
    -- 每次查 map_data，但 map 之外的模块（未来的调试面板、日志）不该再去
    -- require 引擎私有模块 —— shared 是 IMPL_CONTRACT 规定的唯一跨模块交换点。
    -- @param key string "main"|"scene"|"battle"
    -- @param size table {w=, h=}
    local function recordSize(key, size)
        if type(size) ~= "table" then return end
        local sizes = shared.mapSize
        if type(sizes) ~= "table" then
            sizes = {}
            shared.mapSize = sizes
        end
        sizes[key] = { w = size.w or 0, h = size.h or 0 }
    end

    -- -----------------------------------------------------------------------
    -- 数据读写（14 条 → map_data）
    -- -----------------------------------------------------------------------

    --- 载入主地图 5 层
    --
    -- `x, y` 是契约里的初始坐标，原版 LoadMMap 就没用它（lib_love.lua:522-523
    -- 把 CC.MWidth 的赋值注释掉了，坐标是 GetMMapOffset 之外的事）——
    -- 这里原样透传，不做任何「按坐标裁剪」的聪明事。
    function M.loadMain(earthFile, surfaceFile, buildingFile, buildXFile, buildYFile,
                        width, height, x, y)
        MapCache:reset()
        mainTileView = nil
        local D = data()
        D.loadMain(earthFile, surfaceFile, buildingFile, buildXFile, buildYFile,
                   width, height, x, y)
        recordSize("main", D.getMainSize and D.getMainSize())
    end

    --- 载入场景 S* / D*
    function M.loadScene(sFile, tmpFile, num, width, height, dFile, dNum1, dNum2)
        MapCache:reset()
        sceneTileViews, sceneEventViews = {}, {}
        local D = data()
        D.loadScene(sFile, tmpFile, num, width, height, dFile, dNum1, dNum2)
        recordSize("scene", D.getSceneSize and D.getSceneSize())
    end

    --- 保存场景 S* / D*（改过的事件与瓦片落盘）
    function M.saveScene(sFile, dFile)
        data().saveScene(sFile, dFile)
    end

    --- 载入战斗地图
    function M.loadBattle(idxFile, grpFile, mapId, num, width, height)
        MapCache:reset()
        BattleCache:reset()
        BattleGroundCache:reset()
        BattleAnimCache:reset()
        BattleAnimDynCache:reset()
        AnimSplit.key, AnimSplit.underTex = nil, nil
        BattleAnimFrontCache:reset()
        battleMapVersion = 0
        battleGroundVersion = 0
        battleGeomVersion = 0
        battleOverlayVersion = 0
        battleTileView = nil
        local D = data()
        D.loadBattle(idxFile, grpFile, mapId, num, width, height)
        recordSize("battle", D.getBattleSize and D.getBattleSize())
    end

    --- 卸载主地图（释放 5 层数组）
    function M.unload()
        MapCache:reset()
        BattleCache:reset()
        BattleGroundCache:reset()
        BattleAnimCache:reset()
        BattleAnimDynCache:reset()
        AnimSplit.key, AnimSplit.underTex = nil, nil
        BattleAnimFrontCache:reset()
        sceneTileViews, sceneEventViews, battleTileView = {}, {}, nil
        mainTileView = nil
        data().unload()
    end

    --- 读主地图瓦片（layer 0..4）。越界 = 0（不是 nil）
    function M.getTile(x, y, layer)
        return data().getTile(x, y, layer)
    end

    --- 写主地图瓦片（buildingSort 的临时占用 + 立即恢复）
    function M.setTile(x, y, layer, value)
        local result = data().setTile(x, y, layer, value)
        local rows = mainTileView and mainTileView[layer + 1]
        if rows ~= nil then
            local row = rows[y + 1]
            if row == nil then
                row = {}
                rows[y + 1] = row
            end
            row[x + 1] = value
        end
        return result
    end

    --- **只读诊断**：战斗缓存的内部状态（排障用，不影响任何绘制行为）
    -- @return table { battle = {...}, ground = {...} }
    function M._cacheStats()
        local function snap(c)
            if c == nil then return nil end
            return {
                pending   = c.pendingPayload ~= nil,
                pendingNext = c.pendingNext,
                stable    = c.stableFrames,
                hasTexture = c.texture ~= nil,
                gpuActive = c.gpuActive,
                gpuReady  = c.gpuReady,
                dirty     = c.dirty,
                lastX = c.lastX, lastY = c.lastY,
                lastFlag = c.lastFlag,
                lastOverlayVersion = c.lastOverlayVersion,
                pendingPayload = c.pendingPayload ~= nil,
                stableFrames = c.stableFrames,
            }
        end
        return { map = snap(MapCache),
                 battle = snap(BattleCache), ground = snap(BattleGroundCache),
                 anim = snap(BattleAnimCache),
                 -- **拦截计数**：这两个数 > 0 就说明用户遇到的正是这两类窗口
                 blockedPending = shared.cacheBlockedPending or 0,
                 overlayVersion = battleOverlayVersion,
                 mapVersion = battleMapVersion,
                 blockedGpu     = shared.cacheBlockedGpu or 0 }
    end

    function M._getMainTileView()
        if mainTileView == nil then mainTileView = {} end
        return mainTileView
    end

    --- 读场景瓦片（layer 0..5；sceneId < 0 静默返回 0）
    function M.getSceneTile(sceneId, x, y, layer)
        return data().getSceneTile(sceneId, x, y, layer)
    end

    --- 写场景瓦片（layer 0..5）
    function M.setSceneTile(sceneId, x, y, layer, value)
        sceneTileViews[sceneId] = nil
        -- 事件动画（instruct_27 的 SetD）会改场景瓦片 → 缓存脏标记
        -- （REQ-MC-004；下一帧 drawScene 全量重合成）
        MapCache.dirty = true
        return data().setSceneTile(sceneId, x, y, layer, value)
    end

    --- 读场景事件字段（D 数组，field 0..10）
    function M.getSceneEventData(sceneId, eventId, field)
        return data().getSceneEventData(sceneId, eventId, field)
    end

    --- 写场景事件字段（改完要 saveScene 才落盘）
    function M.setSceneEventData(sceneId, eventId, field, value)
        sceneEventViews[sceneId] = nil
        -- **事件数据写入 → 缓存脏标记**（用户实测：客栈外景左侧横条带）：
        -- DtoSMap 每 4 帧对动态事件调 SetD(i,7,p3)（事件精灵图号随动画帧变），
        -- 事件精灵在 drawScene 的事件层按 D 数据绘制 —— 数据变了缓存不失效，
        -- 旧图号的精灵就烘焙在缓存里继续显示（与每帧直绘错位成条带）。
        -- field 7 = 精灵图号；其余字段的写入频率低，一并标脏成本可忽略。
        MapCache.dirty = true
        return data().setSceneEventData(sceneId, eventId, field, value)
    end

    --- 读战斗地图瓦片（layer 0..5）
    function M.getBattleTile(x, y, layer)
        return data().getBattleTile(x, y, layer)
    end

    --- 建筑/人物/效果稀疏格（Godot 绘制加速用）
    function M.getBattleDrawCells()
        return data().getBattleDrawCells()
    end

    --- 战斗格子集合版本（非契约）：角色落到新格子时递增
    function M._getBattleCellSetVersion()
        local D = data()
        if type(D.getBattleCellSetVersion) ~= "function" then return 0 end
        return D.getBattleCellSetVersion()
    end

    --- 写战斗地图瓦片（layer 0..5）
    --
    -- **这里不能像 clearBattleTile 那样跳过 picOnly**（实测：跳过会让
    -- 「我方回合」像素门挂 885px，缓存里人物的贴图/位置停在旧值）：
    --
    --   clearBattleTile(2/5) 是 `WarSetPerson` 每帧的**清**，清完立刻写回，
    --   中间态不该让缓存失效 —— 那条跳过是安全的。
    --
    --   setBattleTile(2/5) 是**写**，写进去的值就是缓存里要画的东西。
    --   它的版本递增本来就受 `旧值 ~= 新值` 保护，只有真变化才触发，
    --   所以不需要也不应该跳过。
    function M.setBattleTile(x, y, layer, value)
        local layerIsMask = (layer == 2 or layer == 5)
        if not layerIsMask then
            battleTileView = nil
        end
        local D = data()
        if D.getBattleTile(x, y, layer) ~= value then
            battleMapVersion = battleMapVersion + 1
            if layer == 0 then
                battleGroundVersion = battleGroundVersion + 1
            end
            -- 层2（战斗人编号）不是几何：WarSetPerson 每帧清层2 再写回同一批
            -- 格子，ID 变但格子集合/建筑/特效不变。把它算进几何版本会让武功
            -- 动画缓存 key 每帧变 → 永续全屏捕获（实测 32fps 的根因）。
            -- 层2 写入落在新格子时 map_data 会置全量脏并重建稀疏表，
            -- 那时若要刷缓存，flag=0/5 仍有 battleMapVersion 兜底。
            if layer == 1 or layer == 4 then
                battleGeomVersion = battleGeomVersion + 1
            end
            -- **overlay 内容变了**：角色编号(2)或贴图(5)变化必须让
            -- BattleCache.texture 失效（但它不进 AnimSplit.key，见变量注释）
            if layerIsMask then
                battleOverlayVersion = battleOverlayVersion + 1
            end
        end
        return D.setBattleTile(x, y, layer, value)
    end

    --- 把战斗地图某层整层填成给定值（回合开始清移动范围/命中效果）
    --
    -- ### 为什么层 2/5 不清 `battleMapVersion`（真机战斗待机 36fps 的根因）
    --
    -- `WarSetPerson()` 每帧都调 `CleanWarMap(2,-1)` + `CleanWarMap(5,-1)` 再
    -- 写回同一批格子。原来这里**无条件** `battleMapVersion = battleMapVersion + 1`
    -- 并 `battleTileView = nil`，于是：
    --
    --   · `BattleCache` 的 `lastVersion == version` 命中判定**永远失败**
    --     → 待机帧每帧走整屏直绘（真机 prim=3612、p90 36fps）
    --   · `battleTileView` 每帧被清空 → 内层循环退化成逐格调契约函数
    --
    -- 层 2（fighter id）/ 层 5（picture）的语义是「同一个格子上挂谁、用什么贴图」，
    -- **不改变格子集合**，也不改变地面层。而 `battleMapVersion` 是地面+overlay
    -- 整个缓存的失效信号 —— 人物换贴图不该让整屏缓存作废。
    --
    -- `map_data.clearBattleTile` 已经用 `battleDrawCellsPicDirty` 单独标了
    -- 「人物/贴图变了」，`getBattleDrawCells` 会据此重建稀疏表，粒度正确。
    -- 真正的「人走到新格子」由紧随其后的 `setBattleTile` 发现（它比对旧值，
    -- 值不同才递增版本），那条路径不受影响。
    function M.clearBattleTile(layer, value)
        local picOnly = (layer == 2 or layer == 5)
        if not picOnly then
            battleTileView = nil
            battleMapVersion = battleMapVersion + 1
        end
        if layer == 0 then
            battleGroundVersion = battleGroundVersion + 1
        end
        -- 同 setBattleTile：层2 清写只是人物 ID 变更，不算几何变化
        -- （WarSetPerson 每帧都做，否则武功动画缓存永远落不到区域复用）。
        if layer == 1 or layer == 4 then
            battleGeomVersion = battleGeomVersion + 1
        end
        -- 同 setBattleTile：overlay 内容版本（不进 AnimSplit.key）
        if picOnly then
            battleOverlayVersion = battleOverlayVersion + 1
        end
        return data().clearBattleTile(layer, value)
    end

    function M._getSceneTileView(sceneId)
        local view = sceneTileViews[sceneId]
        if view ~= nil then return view end
        local D = data()
        local size = D.getSceneSize and D.getSceneSize() or { w = 64, h = 64 }
        view = {}
        for layer = 0, 5 do
            local rows = {}
            for y = 0, (size.h or 64) - 1 do
                local row = {}
                for x = 0, (size.w or 64) - 1 do
                    row[x + 1] = D.getSceneTile(sceneId, x, y, layer)
                end
                rows[y + 1] = row
            end
            view[layer + 1] = rows
        end
        sceneTileViews[sceneId] = view
        return view
    end

    function M._getSceneEventView(sceneId, eventId)
        local events = sceneEventViews[sceneId]
        if events == nil then
            events = {}
            sceneEventViews[sceneId] = events
        end
        local view = events[eventId]
        if view == nil then
            local D = data()
            view = {}
            for field = 0, 10 do
                view[field + 1] = D.getSceneEventData(sceneId, eventId, field)
            end
            events[eventId] = view
        end
        return view
    end

    function M._getBattleTileView()
        if battleTileView ~= nil then return battleTileView end
        local D = data()
        local size = D.getBattleSize and D.getBattleSize() or { w = 64, h = 64 }
        local view = {}
        for layer = 0, 5 do
            local rows = {}
            for y = 0, (size.h or 64) - 1 do
                local row = {}
                for x = 0, (size.w or 64) - 1 do
                    row[x + 1] = D.getBattleTile(x, y, layer)
                end
                rows[y + 1] = row
            end
            view[layer + 1] = rows
        end
        battleTileView = view
        return view
    end

    -- **必须委托给 map_data 的缓存版**：本文件前面（约 366 行）已有一个同名
    -- 定义委托给 data().getBattleDrawCells()，但 Lua 后定义覆盖前定义 —— 此处
    -- 旧实现每次都从 _getBattleTileView() 全量重建 6 层视图 + 排序。而
    -- WarSetPerson 每帧清/写层2/5 → battleTileView 置 nil → 每帧全量重建
    -- （真机 ~6ms/帧，武功动画 32fps 的主因）。map_data 版对层2/5 走
    -- 「就地刷新 fighter/picture」快路径，几何不变时零重建。
    function M.getBattleDrawCells()
        return data().getBattleDrawCells()
    end

    --- 场景地图尺寸（map_render 的循环边界）
    -- @return table {w=, h=}
    function M.getSceneSize()
        local D = data()
        local size = D.getSceneSize and D.getSceneSize()
        if usable(size) then return size end
        -- 未 load 过：退回调用方会传的参数值（CC.SWidth/SHeight），
        -- 而不是让 map_render 用一个 0 宽的世界画出满屏空白。
        logLine("map.getSceneSize: 场景地图尚未载入，退回 CC.SWidth/SHeight")
        return ccFallback("SWidth", "SHeight")
    end

    --- 战斗地图尺寸
    -- @return table {w=, h=}
    function M.getBattleSize()
        local D = data()
        local size = D.getBattleSize and D.getBattleSize()
        if usable(size) then return size end
        logLine("map.getBattleSize: 战斗地图尚未载入，退回 CC.WarWidth/WarHeight")
        return ccFallback("WarWidth", "WarHeight")
    end

    -- -----------------------------------------------------------------------
    -- 云层（3 条 → framework/cloud_layer）
    -- -----------------------------------------------------------------------

    --- 载入云贴图并初始化 60 朵云（Init_MMap 之后调一次）
    --
    -- **调色板必须显式传**：cloud_layer.load 的第三个参数缺省时才去读
    -- CC.PaletteFile，但 LÖVE 版（engine_love2d.lua:400-406）是显式取的。
    -- 保持显式有两个好处：
    --   ① 调用方一眼看到「云也要调色板」这个隐性依赖；
    --   ② 将来 MOD 换调色板时，这里的取值点就是唯一需要改的地方。
    function M.loadClouds(idxFile, grpFile)
        -- **`CONFIG.CloudEnabled = 0` 时整层不加载**（2026-12-08 用户要求 Android 不显示云）
        --
        -- 云是纯装饰，但 `CL.load` 在真机 MI MAX 2 上要 **1349ms**
        -- （createFromRGBA 910 + bake 436），全部算在「小场景→大地图」的等待里。
        -- 关掉这层，该耗时直接归零。
        local CFG = rawget(_G, "CONFIG")
        if CFG ~= nil and CFG.CloudEnabled == 0 then return 0 end
        local CL = cloudLayer()
        if CL == nil then return 0 end
        local cc = CC()
        local palette = cc and cc.PaletteFile or nil
        local ok, n = pcall(CL.load, idxFile, grpFile, palette)
        if not ok then
            logLine("map.loadClouds 失败（云层保持空）: " .. tostring(n))
            return 0
        end
        return n
    end

    --- 绘制云层（天空层，在地面/建筑之上；只在 _draw 调用栈内有效）
    function M.drawClouds(mx, my)
        if cloudsSuppressed then return 0 end   -- capture 期间云不进缓存
        local CL = cloudLayer()
        if CL == nil then return 0 end
        local ok, n = pcall(CL.draw, mx, my)
        if not ok then
            logLine("map.drawClouds 失败: " .. tostring(n))
            return 0
        end
        return n
    end

    --- 推进云层漂移（每帧调；内部按 40ms 窗口与 CC.MMapAmi 门控）
    function M.tickClouds()
        local CL = cloudLayer()
        if CL == nil then return 0 end
        local ok, n = pcall(CL.tick)
        if not ok then
            logLine("map.tickClouds 失败: " .. tostring(n))
            return 0
        end
        return n
    end

    -- -----------------------------------------------------------------------
    -- 绘制（3 条 → framework/map_render）
    -- -----------------------------------------------------------------------
    --
    -- **Bridge 在这三条里一次都不出现**，是刻意的：Godot 的绘制只能经
    -- sprite.drawHandle，而 map_render 正是通过 EngineAPI.sprite.drawHandle
    -- 画的。若这里改用 Bridge 自绘，framework 的裁剪循环与建筑排序就白算了。
    -- 所以 Bridge 参数在本模块里保留但未使用（组装点要求签名一致）。

    -- -----------------------------------------------------------------------
    -- 视口瓦片缓存（godot-map-cache-and-png-atlas Stage A）
    -- -----------------------------------------------------------------------
    --
    -- 主地图/SMAP 的静态地形一次合成到**屏幕尺寸的 CPU Image**，命中帧只画
    -- 1 个 quad。路线有两条：
    --
    --   全量合成（进图 / 每步镜头移动 / 脏标记）：
    --     setClip(全屏) → shared.batchCapture = self → MR.drawMain(...) →
    --     endBatch 把绘制清单交给 consume() → Image.blend_rect 逐条合成 →
    --     texture:update()。**绘制清单与直接路线逐条相同** —— 这是缓存与
    --     逐条渲染逐像素一致的根基（开关一关就是原路线，diff 门可证）。
    --
    --   主角区域合成（仅主角贴图帧变化，镜头没动）：
    --     clip 圈定主角屏幕区域（主角固定在屏幕 (W/2, H/2)），南向多扩
    --     ~370px —— 精灵只向上延伸，南侧建筑会向下探入主角区域，不扩会
    --     被区域重合成抹掉（实测踩过）。
    --
    -- 关键取舍：主角**合成进缓存**而不是每帧另画 —— 原版 BuildingSort 把
    -- 主角与建筑一起深度排序（主角要被南侧建筑遮挡），另画会破坏遮挡；
    -- 合成进缓存 + 区域重合成则与逐条渲染逐像素一致。
    --
    -- 回退保险：CONFIG.MapCache = 0 或 EngineAPI.map._mapCacheEnabled = false
    -- 即回到现行逐条路线（缓存只是 drawMain 合约的一种实现方式）。
    -- 注意：赋值给 build 顶部的前向声明，不能写 local（会断开作用域链接）。
    MapCache = {
        lastX = nil, lastY = nil, lastPic = nil,
        lastScene = nil, lastOffX = nil, lastOffY = nil,
        dirty = false, image = nil, texture = nil, w = 0, h = 0,
        nativeGpu = true, gpuKey = "main_map",
    }

    --- 缓存是否启用（CONFIG.MapCache = 0 可关；默认开）
    --- **缓存是否可以安全贴出**（2026-12-09，四处漏判的统一收敛）
    --
    -- 背景：本次排查发现 4 个「贴缓存前漏判据」的缺陷，都是同一类问题：
    --   1) eb7e62f  flag=0/5 的 AnimSplit 快路径没有校验镜头 key
    --   2) 5e8efbf  flag=0/5 的 hit 分支没有看 gpuReady
    --   3) 1689499  capture + deferCapture 窗口内 image 已填黑但 texture 未更新
    --   4) 3a87665  drawBattleAnimCached 贴烘焙图没有校验 AnimSplit.key
    --
    -- **根因不是某一条判据写错，而是「判据分散在每个调用点手写」** ——
    -- 每加一条新绘制路径就可能漏一个。所以收敛到这一个函数：
    -- 任何 `X:drawQuad()` 之前都先问它。
    --
    -- @param cache table MapCache / BattleCache / BattleGroundCache / ...
    -- @return boolean true = 贴出来的内容与当前画面一致
    local function cacheSafeToDraw(cache)
        if cache == nil or cache.texture == nil then return false end
        -- 分批消费未完成：image 可能已被 capture 填黑，texture 还是旧内容
        if cache.pendingPayload ~= nil then
            shared.cacheBlockedPending = (shared.cacheBlockedPending or 0) + 1
            return false
        end
        -- GPU 路线：capture 只提交清单，真正的渲染要等本帧结束（gpuReady 下一帧才真）
        if cache.gpuActive and not cache.gpuReady then
            shared.cacheBlockedGpu = (shared.cacheBlockedGpu or 0) + 1
            return false
        end
        return true
    end

    local function cacheEnabled()
        local cfg = rawget(_G, "CONFIG")
        return cfg == nil or cfg.MapCache ~= 0
    end

    --- 重置缓存（进图 / 卸载 / 场景切换 / 数据重载时）
    function MapCache:reset()
        self.image = nil
        self.texture = nil
        self.lastX, self.lastY, self.lastPic = nil, nil, nil
        self.lastScene, self.lastOffX, self.lastOffY = nil, nil, nil
        self.dirty = false
        self.deferCapture = false
        self.gpuActive = false
        self.gpuReady = false
        self.gpuCaptured = false
        self.gpuRetries = 0
        self.pendingPayload = nil
        self.pendingTexList = nil
        self.pendingKey = nil
        self.pendingNext = nil
        self.dynamicSignature = nil
    end

    function MapCache:advanceGpu()
        if self.gpuCaptured then
            self.gpuReady = true
            self.gpuCaptured = false
        elseif self.nativeGpu and not self.gpuActive and self.texture ~= nil then
            self.gpuRetries = (self.gpuRetries or 0) + 1
            self.texture, self.image = nil, nil
            if self.gpuRetries > 2 then self.nativeGpu = false end
        end
    end

    --- 缓存纹理边距（像素）
    --
    -- 缓存纹理 = 屏幕 + 四周各 PAD。内容随玩家视野滚动 ——
    -- 走一格时只需给新露出的一条边补画，不必重画整屏。
    MapCache.PAD_X = 36
    MapCache.PAD_Y = 18

    --- 确保缓存表面（屏幕 + 边距）
    function MapCache:ensureSurface()
        local baseW, baseH = bridge.width(), bridge.height()
        local w = baseW + (self.PAD_X or 0) * 2
        local h = baseH + (self.PAD_Y or 0) * 2
        if self.nativeGpu then
            local texture = gpuCall("cache_surface", self.gpuKey, w, h)
            if texture ~= nil then
                self.w, self.h = w, h
                self.texture = texture
                self.gpuActive = true
                return true
            end
        end
        self.gpuActive = false
        if self.image == nil or self.w ~= w or self.h ~= h then
            self.w, self.h = w, h
            self.image = Image:create(w, h, false, Image.FORMAT_RGBA8)
            self.image:fill(Color(0, 0, 0, 1))
            self.texture = ImageTexture:create_from_image(self.image)
        end
        return self.image ~= nil and self.texture ~= nil
    end

    --- 消费一批绘制清单（sprite.endBatch 捕获模式回调）
    --
    -- payload：22 字节/条（i16 x, i16 y, u16 w, u16 h, u8 r,g,b,a, u16 slot,
    -- u16 sx, sy, sw, sh），与 host.gd 的 _batch_flush 解码同构。逐条
    -- blend_rect —— 顺序即绘制顺序，二值 alpha（RLE 帧：实心 255 / 透明 0）
    -- 下 CPU 与 GPU 合成逐像素一致。
    --
    -- **必须按 capture 的 clip 剪裁**（2026-11-28，MMAP 缓存diff 877px）：
    -- GPU 直绘时 clip 会裁掉区域外的像素，而本回调拿到的是**完整载荷** ——
    -- 主角区域的部分重建（picChanged）里，扫描范围内的**全部建筑**都在载荷
    -- 里，不剪裁就会把区域外的建筑像素也 blend 进缓存。那些像素与上次全量
    -- 捕获「看起来相同」，但**瓦片接缝处的归属**随窗口起点变化 —— 实测表现为
    -- 缓存画面沿等距对角线整体错半格（B(x,y)=A(x+2,y-1)），877 个接缝像素。
    function MapCache:consume(payload, texList, firstIndex, lastIndex)
        local img = self.image
        if self.gpuActive and self.texture ~= nil and payload ~= nil then
            local textures = Array()
            for i = 1, #texList do textures:append(texList[i]) end
            if gpuCall("cache_render", self.gpuKey, bridge.b64encode(payload), textures, self.opaque ~= false) == true then
                return
            end
            self.gpuActive = false
            self.nativeGpu = false
            self:ensureSurface()
            img = self.image
        end
        if img == nil or payload == nil then return end
        if self.deferCapture then
            self.pendingPayload = payload
            self.pendingTexList = texList
            return
        end
        local n = math.floor(#payload / 22)
        local first = firstIndex or 0
        local last = lastIndex or (n - 1)
        local byte = string.byte
        -- **排障 dump**（#3 条带取证）：载荷摘要存 shared，harness 可读
        if shared.consumeDumpHook and first == 0 and last == n - 1 then
            local minx, maxx, miny, maxy = 999999, -999999, 999999, -999999
            local near = {}
            for i = 0, n - 1 do
                local o = i * 22
                local x = byte(payload, o + 1) + byte(payload, o + 2) * 256
                if x >= 32768 then x = x - 65536 end
                local y = byte(payload, o + 3) + byte(payload, o + 4) * 256
                if y >= 32768 then y = y - 65536 end
                local w = byte(payload, o + 5) + byte(payload, o + 6) * 256
                local h = byte(payload, o + 7) + byte(payload, o + 8) * 256
                -- **局部声明**（此前引用了主循环里才声明的 r/g/b/al → 全局 nil
                -- → string.format 抛错 → consume 整体被 endBatch 的 pcall 吞掉
                -- → 缓存从不合成，"consume failed" ×1，画面退化为黑底+旧内容）
                local r = byte(payload, o + 9)
                local g = byte(payload, o + 10)
                local b = byte(payload, o + 11)
                local al = byte(payload, o + 12)
                local slot = byte(payload, o + 13) + byte(payload, o + 14) * 256
                if x < minx then minx = x end
                if x > maxx then maxx = x end
                if y < miny then miny = y end
                if y > maxy then maxy = y end
                -- 条带区采样：覆盖设计坐标 (30,300) 与树区 (210,150) 的条目（含 src）
                -- **sx/sy/sw/sh 必须在此自解码**：主循环的同名 local 声明在
                -- 本块之后，这里的裸引用是全局 nil → format 抛错 → consume
                -- 被整体吞掉（实测 "consume failed"，缓存退化为黑底）
                local dsx = byte(payload, o + 15) + byte(payload, o + 16) * 256
                local dsy = byte(payload, o + 17) + byte(payload, o + 18) * 256
                local dsw = byte(payload, o + 19) + byte(payload, o + 20) * 256
                local dsh = byte(payload, o + 21) + byte(payload, o + 22) * 256
                if x <= 30 and x + w > 30 and y <= 300 and y + h > 300 then
                    near[#near + 1] = string.format("cover30_300: dst=(%d,%d %dx%d) src=(%d,%d %dx%d) c=%d,%d,%d,%d s=%d",
                        x, y, w, h, dsx, dsy, dsw, dsh, r, g, b, al, slot)
                end
                if x <= 210 and x + w > 210 and y <= 150 and y + h > 150 then
                    near[#near + 1] = string.format("cover210_150: dst=(%d,%d %dx%d) src=(%d,%d %dx%d) s=%d",
                        x, y, w, h, dsx, dsy, dsw, dsh, slot)
                end
            end
            pcall(shared.consumeDumpHook, string.format(
                "n=%d x=[%d..%d] y=[%d..%d] clip=[%d,%d-%d,%d] near60_320=%s",
                n, minx, maxx, miny, maxy,
                self.clipX1 or -1, self.clipY1 or -1,
                self.clipX2 or -1, self.clipY2 or -1,
                table.concat(near, " ")))
        end
        local cx1, cy1, cx2, cy2 = self.clipX1 or 0, self.clipY1 or 0,
            self.clipX2 or 0, self.clipY2 or 0
        -- 22B/条：14B 旧格式 + 8B 子区域 u16 sx, sy, sw, sh（0xFFFF = 无 src）。
        -- 图集句柄的 tex 是**整张 sheet 纹理**，CPU 合成必须用 src 子区域，
        -- 否则会把整张图集糊进缓存（frameImageOf 返回的是 sheet Image）。
        local frameImageOf = shared.frameImageOf
        local frameImages = {}
        local ox = self.originX or 0
        local oy = self.originY or 0
        if self.nativeBlend and type(Bridge.cacheBlend) == "function" then
            local sources = {}
            for slot, tex in pairs(texList) do
                sources[slot + 1] = frameImageOf(tex)
            end
            -- 整批留在 GDScript 合成，避免每个瓦片跨 Lua/C++ 边界。
            if Bridge.cacheBlend(img, payload, sources, first, last, cx1, cy1, cx2, cy2,
                    self.maskBinary == true, ox, oy) then
                return
            end
        end
        for i = first, last do
            local o = i * 22
            -- 一次 C 调用取完 22 字节，避免每条精灵 22 次 string.byte 调用。
            local b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12,
                b13, b14, b15, b16, b17, b18, b19, b20, b21, b22 =
                string.byte(payload, o + 1, o + 22)
            local x = b1 + b2 * 256
            if x >= 32768 then x = x - 65536 end
            local y = b3 + b4 * 256
            if y >= 32768 then y = y - 65536 end
            local w = b5 + b6 * 256
            local h = b7 + b8 * 256
            local r, g, b, a = b9, b10, b11, b12
            local slot = b13 + b14 * 256
            local sx = b15 + b16 * 256
            local sy = b17 + b18 * 256
            local sw = b19 + b20 * 256
            local sh = b21 + b22 * 256
            if sw == 0xFFFF or sh == 0xFFFF then
                sx, sy, sw, sh = 0, 0, w, h
            end
            local tex = texList[slot]
            if tex ~= nil and sw > 0 and sh > 0 then
                -- **与 clip 求交**：完全在区域外的条目直接跳过；相交的把
                -- 目标矩形与源矩形同时收进交集（等比裁剪，像素一一对应）
                local dx1 = x
                local dy1 = y
                if dx1 < cx1 then dx1 = cx1 end
                if dy1 < cy1 then dy1 = cy1 end
                local dx2 = x + w
                if dx2 > cx2 then dx2 = cx2 end
                local dy2 = y + h
                if dy2 > cy2 then dy2 = cy2 end
                if dx2 > dx1 and dy2 > dy1 then
                    local frameImg = frameImages[slot]
                    if frameImg == nil then
                        frameImg = frameImageOf(tex)
                        frameImages[slot] = frameImg
                    end
                    if frameImg then
                        local offx = dx1 - x
                        local offy = dy1 - y
                        local srcRect = Rect2i(sx + offx, sy + offy, dx2 - dx1, dy2 - dy1)
                        local source = frameImg
                        if r ~= 255 or g ~= 255 or b ~= 255 or a ~= 255 then
                            source = frameImg:get_region(srcRect)
                            for py = 0, source.get_height() - 1 do
                                for px = 0, source.get_width() - 1 do
                                    local p = source.get_pixel(px, py)
                                    source.set_pixel(px, py, Color(
                                        p.r * r / 255, p.g * g / 255, p.b * b / 255,
                                        p.a * a / 255))
                                end
                            end
                            srcRect = Rect2i(0, 0, source.get_width(), source.get_height())
                        end
                        img:blend_rect(source, srcRect, Vector2i(dx1 - ox, dy1 - oy))
                    end
                end
            end
        end
    end

    --- 按给定 clip 捕获一帧绘制清单到缓存
    -- clip = { x1, y1, x2, y2 }（setClip 契约的两角形式）
    -- drawFn = 绘制闭包（内部调 MR.drawMain / MR.drawScene）
    function MapCache:capture(clip, drawFn)
        local EA = rawget(_G, "EngineAPI")
        if not EA or not EA.render then return false end
        if not self:ensureSurface() then return false end
        self.gpuReady = false
        -- 记下本次捕获的 clip（consume 按它剪裁 —— 见 consume 的注释）
        self.clipX1 = clip[1]
        self.clipY1 = clip[2]
        self.clipX2 = clip[3]
        self.clipY2 = clip[4]
        -- **先把 clip 区域填成不透明黑**（用户实测：河洛客栈左半屏横条带）：
        -- 瓦片精灵是 36×18 的**菱形**（四角透明），capture 只 blend 瓦片本体，
        -- 直绘路线在瓦片之前有 `fillRect(0,0,0,0)` 打黑底（map_render.lua），
        -- 缓存路线若不补这一步，**上一个场景的旧内容会从菱形缝隙里透出来**
        -- —— 场景切换后首次捕获（sceneId 变化触发全量）就是旧图+新图混贴，
        -- 表现为旧地形行以横带状重复。部分重建（主角区域）同理：只清本次
        -- clip 区域，区域外保留。
        if not self.gpuActive then
            if self.opaque ~= false then
                self.image:fill_rect(
                    Rect2i(self.clipX1, self.clipY1,
                        self.clipX2 - self.clipX1, self.clipY2 - self.clipY1),
                    Color(0, 0, 0, 1))
            else
                self.image:fill_rect(
                    Rect2i(self.clipX1, self.clipY1,
                        self.clipX2 - self.clipX1, self.clipY2 - self.clipY1),
                    Color(0, 0, 0, 0))
            end
        end
        shared.batchCapture = self
        local oldClip = EA.render.getClip()
        EA.render.setClip(clip[1], clip[2], clip[3], clip[4])
        drawFn()
        -- 恢复进入前的 clip（下游 drawClouds/UI 可能依赖）
        if oldClip then
            EA.render.setClip(oldClip.x, oldClip.y,
                oldClip.x + oldClip.w, oldClip.y + oldClip.h)
        else
            EA.render.setClip(0, 0, 0, 0)
        end
        shared.batchCapture = nil
        if self.gpuActive then
            self.gpuCaptured = true
            self.gpuFrame = shared.drawSerial or 0
            return true
        end
        if self.deferCapture and self.pendingPayload ~= nil then
            self.pendingNext = 0
            return false
        end
        self.texture:update(self.image)
        -- **排障**：落盘缓存 Image 本体（区分「合成错」与「上屏错」）
        if shared.cacheDumpHook then
            pcall(shared.cacheDumpHook, self.image)
        end
        return true
    end

    --- 把缓存贴到屏幕（只显示中央屏幕大小的一块）
    --
    -- @param srcDX, srcDY number 源区域额外偏移（屏幕像素）：画面右移/下移用负值
    function MapCache:drawQuad(srcDX, srcDY)
        local node = bridge.node()
        if node == nil or self.texture == nil then return end
        local px, py = self.PAD_X or 0, self.PAD_Y or 0
        local dx, dy = srcDX or 0, srcDY or 0
        local sw, sh = self.w - 2 * px, self.h - 2 * py
        if px ~= 0 or py ~= 0 then
            local fn = node.draw_texture_rect_region
            if fn == nil then return end
            fn(node, self.texture,
                Rect2(0, 0, sw, sh),
                Rect2(px + dx, py + dy, sw, sh),
                Color(1, 1, 1, 1))
        else
            node:draw_texture_rect(self.texture, Rect2(dx, dy, self.w, self.h),
                false, Color(1, 1, 1, 1))
        end
    end

    BattleGroundCache = setmetatable({
        nativeGpu = true, gpuKey = "battle_ground",
        nativeBlend = true,
        maskBinary = true,
        lastVersion = nil, lastW = nil, lastH = nil,
    }, { __index = MapCache })

    -- **诊断出口**（只读）：把三个缓存对象挂到 shared 上，供探针检查
    -- image/texture/lastX/lastY 等状态。不影响任何绘制行为。
    shared.caches = {
        map = MapCache, battle = BattleCache, battleGround = BattleGroundCache,
    }

    BattleCache = setmetatable({
        opaque = false,
        nativeGpu = true, gpuKey = "battle_overlay",
        nativeBlend = true,
        maskBinary = true,
        lastFlag = nil, lastV1 = nil, lastV2 = nil, lastV3 = nil,
        lastVersion = nil, seenVersion = nil, lastW = nil, lastH = nil,
    }, { __index = MapCache })

    function BattleCache:reset()
        MapCache.reset(self)
        self.lastFlag = nil
        self.lastV1, self.lastV2, self.lastV3 = nil, nil, nil
        self.lastVersion = nil
        self.lastOverlayVersion = nil
        self.seenVersion = nil
        self.lastDrawSignature = nil
        self.stableFrames = 0
        self.lastW, self.lastH = nil, nil
        self.slideFrames = 0
    end

    function BattleCache:advance()
        local payload = self.pendingPayload
        if payload == nil then return false end
        local n = math.floor(#payload / 22)
        local nextIndex = self.pendingNext or 0
        local lastIndex = math.min(n - 1, nextIndex + 127)
        MapCache.consume(self, payload, self.pendingTexList, nextIndex, lastIndex)
        self.pendingNext = lastIndex + 1
        if lastIndex < n - 1 then return false end
        self.pendingPayload = nil
        self.pendingTexList = nil
        self.pendingNext = nil
        self.texture:update(self.image)
        if shared.cacheDumpHook then
            pcall(shared.cacheDumpHook, self.image)
        end
        return true
    end

    -- 武功动画（flag=4）覆盖层缓存：**强制 CPU 合成**（nativeGpu=false）。
    -- GPU MultiMesh 是 UPDATE_ONCE，每次渲染清空整张缓存，无法做区域重合成；
    -- CPU 路线 capture 只清 clip 区域再 blend 区域命令，可逐帧只重合成动态区。
    -- 武功动画的两层缓存（真机 11fps → 60fps 的关键）：
    --   BattleAnimCache    = 整屏静态层，只在「几何/区域变化」时捕获并上传一次；
    --                         捕获后把动态区域抹成透明，交给动态层覆盖。
    --   BattleAnimDynCache = 区域尺寸动态层，每帧只重合成十几个动态格，
    --                         上传 ~0.4MB 而非整屏 3MB（Adreno 整屏上传 100ms+）。
    -- 两层叠加 = 逐像素等价于整屏立即模式（静态区来自静态层，动态区来自动态层）。
    BattleAnimCache = setmetatable({
        opaque = false,
        -- **GPU 缓存**（SubViewport + MultiMesh）：后层/前层是静态内容，
        -- 走 GPU 就没有「整屏 CPU 合成 + 3MB texture:update」这一步 ——
        -- 真机上那一步是 200ms 级尖峰（实测 p90=155ms）。
        nativeGpu = true, gpuKey = "battle_anim_back",
        nativeBlend = true,
        maskBinary = true,
        lastKey = nil,
    }, { __index = MapCache })

    function BattleAnimCache:reset()
        MapCache.reset(self)
        self.lastKey = nil
    end

    -- 前层（深度 > band.dmax 的格子）：整屏、只在 full 时捕获一次
    BattleAnimFrontCache = setmetatable({
        opaque = false,
        nativeGpu = true, gpuKey = "battle_anim_front",
        nativeBlend = true,
        maskBinary = true,
    }, { __index = MapCache })

    function BattleAnimFrontCache:reset()
        MapCache.reset(self)
    end

    BattleAnimDynCache = setmetatable({
        opaque = false,
        -- CPU 路径：每帧重合成深度带内的全部格。实测 GPU 路径（MultiMesh
        -- 每帧重建实例数组）在真机反而更慢（8fps vs 12fps），因为 890 次
        -- cache_render 命令解码 + 实例重建比 GDScript 侧 blend 更贵。
        nativeGpu = false, gpuKey = "battle_anim_dyn",
        nativeBlend = true,
        maskBinary = true,
        smallSurface = true,
        originX = 0, originY = 0,
    }, { __index = MapCache })

    function BattleAnimDynCache:reset()
        MapCache.reset(self)
        self.originX, self.originY = 0, 0
    end

    function BattleAnimDynCache:ensureSurface()
        local w = self.surfaceW or bridge.width()
        local h = self.surfaceH or bridge.height()
        if self.image == nil or self.w ~= w or self.h ~= h then
            self.w, self.h = w, h
            self.image = Image:create(w, h, false, Image.FORMAT_RGBA8)
            self.image:fill(Color(0, 0, 0, 0))
            self.texture = ImageTexture:create_from_image(self.image)
        end
        return self.image ~= nil and self.texture ~= nil
    end

    function BattleAnimDynCache:capture(clip, drawFn)
        self.surfaceW = math.max(1, clip[3] - clip[1])
        self.surfaceH = math.max(1, clip[4] - clip[2])
        self.originX, self.originY = clip[1], clip[2]
        return MapCache.capture(self, clip, drawFn)
    end

    --- 绘制主地图（地面 + 表层 + 建筑深度排序 + 云）
    function M.drawMain(playerX, playerY, playerPic)
        -- **MR 必须在函数顶部声明**：缓存块里声明的 local 作用域只到那个
        -- `if` 的 end，函数尾部的 `MR.drawMain(...)`（capture 失败的回退
        -- 路线）会编译成全局读 —— 严格全局模式下抛 "undeclared variable
        -- MR"（2026-11-28 实测 fatalCount=1089 的三处错误之一）。
        local MR = mapRender()
        MapCache:advanceGpu()
        -- 视口缓存路线（REQ-MC-001）：命中帧 1 个 quad；镜头移动全量重合成；
        -- 仅主角贴图帧变化时只重合成主角区域。CONFIG.MapCache=0 走原路线。
        --
        -- **_draw() 之外直接静默丢弃**（实测，2026-11-28）：update/协程路径的
        -- 旧式 DrawMMap 调用（jymain.lua:973/992）在缓存开启时会触发捕获 +
        -- drawQuad，而 drawQuad 在 _draw 之外被 Godot 丢弃并打 6 行错误 ——
        -- 每帧的旧式调用 × 6 行控制台 I/O 把游戏整个拖死（全量验证的
        -- 开场流程因此 120s 超时）。这些绘制本来就是冗余的（帧绘制每帧
        -- 完整重画），静默丢弃即可。
        if cacheEnabled() then
            if shared.drawLoop ~= true then return end
            if type(MR.drawMain) ~= "function" then
                error("map_render.drawMain missing", 2)
            end
            local moved = (playerX ~= MapCache.lastX) or (playerY ~= MapCache.lastY)
            local picChanged = (playerPic ~= MapCache.lastPic)
            local w, h = bridge.width(), bridge.height()
            -- **走动时直接走立即模式，跳过 capture**（2026-12-11 真机实测）
            --
            -- 实测数据（MI MAX 2，走 56 步）：
            --   缓存路线：521ms/步（其中 capture 174ms，其余 347ms）
            --   立即路线：152ms/步
            -- **立即模式快 3.4 倍** —— 因为走路时画面几乎全变（整屏平移），
            -- 缓存每格都要完整重建，反而多重了「清屏 + 合成 + 上传纹理」的开销。
            --
            -- 所以：镜头移动的帧**不建缓存**，直接把当前画面画出来（立即模式）；
            -- 停下后（下一帧 moved=false）再建一次缓存，之后的静帧全部命中。
            --
            -- 这也顺带修掉「走路时人物消失」：旧实现在 capture 期间把绘制录进
            -- 清单、当帧不上屏，主角被"吞"进纹理里 —— 走一格闪一次。
            -- **单格平移复用**（2026-12-12 round 11）
            --
            -- 走路 = 画面整体平移一个格步长（等距投影下恒为 XS*dy, ... 整数）。
            -- 之前直接跳缓存走立即绘制（3884 次瓦片）—— 这是 146ms 的来源。
            --
            -- 正确做法：**旧缓存按偏移贴一遍**（1 次全屏 quad，GPU 几乎免费），
            -- 然后在 clip 里**只重画新露出的 L 形边缘**（~200 次瓦片）。
            --
            -- 为什么这次不会闪黑（上次失败的原因）：没有再调 `capture()` ——
            -- capture 会清空整块纹理。这里直接用**已存在的** texture 贴出，
            -- 再补边到**新纹理**上，两步都不清屏。
            --
            -- 实现：
            --   ① `MapCache:drawQuad(offX, offY)` 贴旧内容（Godot 自动裁掉屏外）
            --   ② 只重画「露出」的条带（clip 限定），画在屏幕上层
            --   ③ 标记 dirty，让停下那帧重建一次完整、干净的缓存
            local slideOK = false
            local sOffX, sOffY = 0, 0
            if moved and not picChanged and not MapCache.dirty
                    and MapCache.texture ~= nil and MapCache.lastX ~= nil
                    and MapCache.w == w and MapCache.h == h then
                local cfg2 = rawget(_G, "CONFIG") or {}
                local XS2, YS2 = cfg2.XScale or 18, cfg2.YScale or 9
                local ddx = playerX - MapCache.lastX
                local ddy = playerY - MapCache.lastY
                if math.abs(ddx) + math.abs(ddy) == 1 then
                    sOffX = XS2 * (-ddx + ddy)
                    sOffY = YS2 * (-ddx - ddy)
                    slideOK = true
                end
            end
            if slideOK then
                -- ① 旧画面平移贴出（只画与屏幕相交的部分，Godot 自己裁）
                MapCache:drawQuad(sOffX, sOffY)
                MapCache.lastX, MapCache.lastY, MapCache.lastPic =
                    playerX, playerY, playerPic
                MapCache.dirty = true   -- 停下那帧重建干净缓存
                -- ② 只补露出的条带：把 clip 设到那条带，再跑完整 drawMain
                --    （drawMain 自己按 clip 算循环范围，正好只画那条带）
                local strips = {}
                if sOffX ~= 0 then
                    if sOffX > 0 then
                        strips[#strips + 1] = { 0, 0, sOffX, h }
                    else
                        strips[#strips + 1] = { w + sOffX, 0, w, h }
                    end
                end
                if sOffY ~= 0 then
                    if sOffY > 0 then
                        strips[#strips + 1] = { 0, 0, w, sOffY }
                    else
                        strips[#strips + 1] = { 0, h + sOffY, w, h }
                    end
                end
                for _, s in ipairs(strips) do
                    if s[3] > s[1] and s[4] > s[2] then
                        EngineAPI.render.setClip(s[1], s[2], s[3], s[4])
                        MR.drawMain(playerX, playerY, playerPic)
                    end
                end
                EngineAPI.render.setClip(0, 0, 0, 0)
                M.drawClouds(playerX, playerY)
                return
            end

            -- **累计平移复用**（2026-12-12 round 23 最终设计）
            --
            -- 缓存纹理比屏幕大 PAD，内容以「捕获时的玩家视野」为中心。
            -- 之后每走一格：
            --   ① 累计偏移 accX/accY 增加格步长
            --   ② 从纹理里取 (PAD + accX, PAD + accY) 处的 WxH 子区域贴出
            --   ③ 只有当 |acc| 超过 PAD 时才重建整屏缓存
            --
            -- **为什么可行**：纹理里的内容**不会移动**，只是我们取的位置在移动。
            -- PAD=2 格 ⇒ 连续走 2 格才重建一次，中间每格只花 1 次 draw_region。
            --
            -- 主角：贴图每步都变（走路动画）+ 位置在屏幕中央恒定，
            -- 所以**主角单独实时画在当前屏幕中心**，不进平移。
            -- 但旧缓存里已经有主角（捕获时画的）—— 需要把主角周围一小块
            -- 从缓存里"抠掉"再重画。做法：把主角区加入重建判定
            -- （picChanged 时重建，走路恰好每步都变 ⇒ 退化为立即模式）。
            --
            -- **结论**：走路时主角贴图在变 ⇒ 这条路只在**主角不动**时生效
            -- （自动寻路/传送/镜头平移）。走路本身仍走立即模式。
            -- 这与当前实现等价 —— 不再引入复杂度，保持 83a293e 的行为。
            -- **走动期间不重建缓存；停下 N 帧后才重建**（2026-12-12 round 34）
            --
            -- 真机实测（首次采到大地图行走数据）：
            --   走动帧(56) 平均 125ms   ← 立即模式全量绘制
            --   非走动帧(144) 平均 165ms, **p50 = 245ms** ← 缓存全量重建
            --
            -- ⇒ **走一步 = 1 个 125ms 帧 + 2~3 个 245ms 帧**。
            -- 玩家按住方向键时 `moved` 只在「真的走了新格」时为真（约每 3.6 帧），
            -- 其余帧 `moved=false` 但上一格设了 `dirty=true` ⇒ 每格都触发一次
            -- 245ms 全量重建 —— **重建比走动帧还慢一倍**，这就是「每格一卡」。
            --
            -- 修法：走动帧只画立即模式、**不标脏**；累计 idleFrames，
            -- 连续 N 帧没动（真的停下了）才做一次重建。
            -- 停下来那一刻重建 245ms 是**一次性**的，之后全部命中 0.2ms。
            local IDLE_FRAMES_BEFORE_CAPTURE = 30
            if moved then
                MapCache.idleFrames = 0
            else
                MapCache.idleFrames = (MapCache.idleFrames or 0) + 1
            end
            local walking = MapCache.texture ~= nil
                and MapCache.idleFrames <= IDLE_FRAMES_BEFORE_CAPTURE
            local __wk = rawget(_G, '__WK')
            if __wk then
                __wk.n = (__wk.n or 0) + 1
                if walking then __wk.w = (__wk.w or 0) + 1 end
                if moved then __wk.m = (__wk.m or 0) + 1 end
            end
            if walking and moved and MapCache.walkAccX ~= nil then
                -- **走动时平移缓存纹理**（2026-12-12 round 40）
                --
                -- 缓存纹理由 SubViewport 保存，**内容固定不动**（这是它与主节点
                -- 的本质区别：主节点 `_draw()` 每帧清空命令，SubViewport 不会）。
                -- 所以走一格只需改变「从纹理里取哪一块」：
                --   accX/accY 累加格步长；drawQuad 取 (PAD - accX) 处的 WxH。
                -- 只有当 |acc| 超过 PAD 才重建一次（PAD=2 格 ⇒ 走 2 格重建 1 次）。
                --
                -- **主角**：缓存里画的是捕获时的主角。平移后它会漂移，
                -- 所以额外把屏幕中央一小块重画（含新旧主角位置）——
                -- 这块只有 ~192x192 像素，代价远小于整屏。
                local cfg4 = rawget(_G, "CONFIG") or {}
                local XS4, YS4 = cfg4.XScale or 18, cfg4.YScale or 9
                local ddx = playerX - MapCache.lastX
                local ddy = playerY - MapCache.lastY
                local offX = XS4 * (-ddx + ddy)
                local offY = YS4 * (-ddx - ddy)
                local nAccX = (MapCache.walkAccX or 0) + offX
                local nAccY = (MapCache.walkAccY or 0) + offY
                local padX2, padY2 = MapCache.PAD_X or 0, MapCache.PAD_Y or 0
                if math.abs(nAccX) <= padX2 and math.abs(nAccY) <= padY2 then
                    MapCache.walkAccX, MapCache.walkAccY = nAccX, nAccY
                    MapCache:drawQuad(-nAccX, -nAccY)
                    -- 主角区：重画屏幕中央（含主角）
                    local sw2, sh2 = w - 2 * padX2, h - 2 * padY2
                    local cx2, cy2 = math.floor(sw2 / 2), math.floor(sh2 / 2)
                    local node2 = bridge.node()
                    if node2 and MapCache.texture and node2.draw_texture_rect_region then
                        local rx1, ry1 = cx2 - 110, cy2 - 130
                        local rx2, ry2 = cx2 + 110, cy2 + 70
                        if rx1 < 0 then rx1 = 0 end
                        if ry1 < 0 then ry1 = 0 end
                        if rx2 > sw2 then rx2 = sw2 end
                        if ry2 > sh2 then ry2 = sh2 end
                        if rx2 > rx1 and ry2 > ry1 then
                            node2:draw_texture_rect_region(MapCache.texture,
                                Rect2(rx1, ry1, rx2 - rx1, ry2 - ry1),
                                Rect2(rx1 + padX2 + nAccX, ry1 + padY2 + nAccY,
                                    rx2 - rx1, ry2 - ry1),
                                Color(1, 1, 1, 1))
                        end
                    end
                    MapCache.lastX, MapCache.lastY, MapCache.lastPic =
                        playerX, playerY, playerPic
                    M.drawClouds(playerX, playerY)
                    return
                end
                -- 超界：重建成新中心
                MapCache.walkAccX, MapCache.walkAccY = 0, 0
            end
            if walking then
                -- 走动中（或刚停下不久）：立即模式画一帧，**不动缓存**
                MapCache.lastX, MapCache.lastY, MapCache.lastPic =
                    playerX, playerY, playerPic
                MR.drawMain(playerX, playerY, playerPic)
                M.drawClouds(playerX, playerY)
                return
            end
            local needFull = moved or MapCache.dirty or not MapCache.texture
            -- **云不进缓存**（2026-11-28 实测 MMAP 缓存diff diff=3957px）：
            -- 云帧有大量**半透明**像素（软边），capture 的 CPU 合成走
            -- blend_rect（按 src alpha 过合成），而 GPU 直绘是
            -- 「draw alpha × 纹理 alpha」的正规合成 —— 两者对半透明像素
            -- 结果不同。所以 capture 期间抑制云，缓存帧把云画在 quad 之上
            -- （每帧实时，与直绘路线的视觉一致；云本就是天空装饰层）。
            local function withCloudsSuppressed(fn)
                cloudsSuppressed = true
                local ok, r = pcall(fn)
                cloudsSuppressed = false
                if not ok then error(r, 0) end
            end
            -- **捕获时把绘制坐标偏移 PAD**（2026-12-12 round 23）
            --
            -- 缓存纹理 = 屏幕 + 四周 PAD。以 (PAD,PAD) 为屏幕左上角画进去，
            -- 于是纹理中央的 W×H 就是「玩家当前视野」，四周的 PAD 圈是
            -- 未来栈动时要显示的内容 —— **已预先画好**。
            --
            -- 走一格时只需：从纹理里取偏移后的 WxH 子区域贴一次（1 次绘制），
            -- 并给新露出的那条边补画（一行/一列瓦片）。
            --
            -- pad 必须在 finally 恢复：它是模块级状态，忘了恢复会让之后的
            -- UI/战斗绘制整体偏移（比崩溃更难查）。
            local padX, padY = MapCache.PAD_X or 0, MapCache.PAD_Y or 0
            local function captureFull()
                local captured = false
                withCloudsSuppressed(function()
                    MR.setDrawPad(padX, padY)
                    local okCap, r = pcall(MapCache.capture, MapCache,
                        { 0, 0, w, h }, function()
                            MR.drawMain(playerX, playerY, playerPic)
                        end)
                    MR.setDrawPad(0, 0)
                    if okCap then captured = r end
                end)
                return captured
            end
            if needFull then
                local captured = captureFull()
                if captured then
                    MapCache.walkAccX, MapCache.walkAccY = 0, 0
                    MapCache.dirty = false
                    MapCache.lastX, MapCache.lastY, MapCache.lastPic =
                        playerX, playerY, playerPic
                    MapCache:drawQuad()
                    if MapCache.gpuActive and not MapCache.gpuReady then
                        MR.drawMain(playerX, playerY, playerPic)
                    end
                    M.drawClouds(playerX, playerY)   -- 云实时画在缓存之上
                    return
                end
            elseif picChanged then
                -- GPU 的 UPDATE_ONCE 会清空整张缓存，不能沿用 CPU 的区域重合成。
                local captured = captureFull()
                if captured then
                    MapCache.lastPic = playerPic
                    MapCache:drawQuad()
                    if MapCache.gpuActive and not MapCache.gpuReady then
                        MR.drawMain(playerX, playerY, playerPic)
                    end
                    M.drawClouds(playerX, playerY)
                    return
                end
            else
                MapCache:drawQuad()
                M.drawClouds(playerX, playerY)       -- 命中帧同样实时画云
                return
            end
            -- capture 失败（极端情况）→ 落到下面的原路线，不黑屏
        end
        MR.drawMain(playerX, playerY, playerPic)
    end

    --- 绘制场景地图（地面层 → 建筑/空中/事件/主角，两趟循环）
    function M.drawScene(sceneId, x, y, offX, offY, playerPic)
        local MR = mapRender()
        MapCache:advanceGpu()
        if type(MR.drawScene) ~= "function" then
            error("map_render.drawScene missing", 2)
        end
        -- 视口缓存路线（SMAP 整场景一次合成；SetD 脏标记 / 位置 / 贴图变化
        -- 时重建）。SMAP 的主角屏幕位置随 offX/offY 滚动，任何变化都全量
        -- 重合成（场景小，≈5ms）。
        -- _draw 之外静默丢弃（同 drawMain 的守卫，jymain.lua:1570 的旧式调用）
        if cacheEnabled() and shared.drawLoop ~= true then return end
        if cacheEnabled() then
            local changed = (sceneId ~= MapCache.lastScene)
                or (x ~= MapCache.lastX) or (y ~= MapCache.lastY)
                or (offX ~= MapCache.lastOffX) or (offY ~= MapCache.lastOffY)
                or (playerPic ~= MapCache.lastPic) or MapCache.dirty
            local w, h = bridge.width(), bridge.height()
            -- **排障 hook**（#3 一步滞后取证）：记录每次 drawScene 到达缓存
            -- 分支时的参数与判定结果
            if shared.captureArgHook then
                pcall(shared.captureArgHook, string.format(
                    "scene=%d x=%d y=%d off=%d,%d pic=%d changed=%s",
                    sceneId, x, y, offX, offY, playerPic, tostring(changed)))
            end
            if changed or not MapCache.texture then
                local dynamicOnly = MapCache.texture ~= nil and sceneId == MapCache.lastScene
                    and not MapCache.dirty
                    and (rawget(_G, "CONFIG") or {}).SMapDynamicDirect ~= false
                local signature = table.concat({ x, y, offX, offY, playerPic }, ":")
                if dynamicOnly and MapCache.dynamicSignature ~= signature then
                    MapCache.dynamicSignature = signature
                    MR.drawScene(sceneId, x, y, offX, offY, playerPic)
                    return
                end
                MapCache.dynamicSignature = nil
                if MapCache:capture({ 0, 0, w, h }, function()
                    MR.drawScene(sceneId, x, y, offX, offY, playerPic)
                end) then
                    MapCache.dirty = false
                    MapCache.lastScene = sceneId
                    MapCache.lastX, MapCache.lastY = x, y
                    MapCache.lastOffX, MapCache.lastOffY = offX, offY
                    MapCache.lastPic = playerPic
                    MapCache:drawQuad()
                    if MapCache.gpuActive and not MapCache.gpuReady then
                        MR.drawScene(sceneId, x, y, offX, offY, playerPic)
                    end
                    return
                end
            else
                MapCache:drawQuad()
                return
            end
        end
        MR.drawScene(sceneId, x, y, offX, offY, playerPic)
    end

    local function battle_cache_shift_offset(oldX, oldY, x, y)
        local dx = (oldX or x) - x
        local dy = (oldY or y) - y
        local cfg = rawget(_G, "CONFIG") or {}
        return (cfg.XScale or 32) * (dx - dy), (cfg.YScale or 18) * (dx + dy)
    end

    --- 平移复用旧贴图的安全上限（格数）：缓存只覆盖上一帧的可视区，
    --- 镜头跳太远会在屏幕边缘露出没画过的黑边。超过就老实重画。
    local MAX_STALE_SHIFT = 2
    local function battle_cache_shift_ok(oldX, oldY, x, y)
        if oldX == nil or oldY == nil then return x == nil or y == nil end
        return math.abs(oldX - x) <= MAX_STALE_SHIFT
            and math.abs(oldY - y) <= MAX_STALE_SHIFT
    end

    local function drawCachedBattleGround(MR, x, y)
        local version = battleGroundVersion
        local w, h = bridge.width(), bridge.height()
        -- **镜头平移不算 changed**（2026-12-06 真机定位）
        --
        -- 战斗地面是**静态**的：行动者走一步只是镜头中心变了，格子内容完全没变。
        -- 原来 `lastX ~= x or lastY ~= y` 也算 changed ⇒ 每次移动都重新
        -- `capture()`（遍历全场 + cache_blend CPU 合成，真机实测 ~100ms）。
        --
        -- 正确做法与 `drawBattle`（flag 0/5）一致：镜头只在 `MAX_STALE_SHIFT`
        -- 范围内平移时，**复用旧贴图 + 按投影偏移 drawQuad**（`had_ground` 分支
        -- 已经实现了这个机制），不必重合成。只有几何/尺寸/版本真变了才重建。
        local moved = BattleGroundCache.lastX ~= x or BattleGroundCache.lastY ~= y
        local geomChanged = BattleGroundCache.lastW ~= w or BattleGroundCache.lastH ~= h
            or BattleGroundCache.lastVersion ~= version
            or BattleGroundCache.dirty or not BattleGroundCache.texture
        -- 移动但超出可复用范围 → 仍然要重建（否则贴图平移不够覆盖屏幕）
        local tooFar = moved and not battle_cache_shift_ok(
            BattleGroundCache.lastX, BattleGroundCache.lastY, x, y)
        local changed = geomChanged or moved
        local cacheHit = not changed
        local oldGroundX, oldGroundY = BattleGroundCache.lastX, BattleGroundCache.lastY
        local had_ground = BattleGroundCache.texture ~= nil
            and BattleGroundCache.lastVersion == version
            and BattleGroundCache.lastW == w and BattleGroundCache.lastH == h
            and battle_cache_shift_ok(oldGroundX, oldGroundY, x, y)
        if changed then
            -- **`capture()` 必须在真正的 `_draw()` 调用栈里跑**（2026-12-07 定位）
            --
            -- 预热（`M.warmup("battle", ...)`）在开战准备阶段调到这里，那时
            -- `shared.drawLoop == false`：`drawBattleGround` 里所有 `draw_*` 都被
            -- **静默丢弃** ⇒ 载荷为空 ⇒ SubViewport 的 `CacheCanvas` 拿到 0 条
            -- 命令。但 `cacheHit` 仍然返回 true、`lastVersion/lastX/...` 全被写上，
            -- 于是**这张空纹理被当成有效缓存长期复用** ⇒ 屏幕上一块块地面变黑。
            --
            -- 实测：`debug_cache_image("battle_ground")` → 1024×768 非黑 0.0%，
            -- 而 `battle_overlay`（没被预热过）非黑 78.8%；`CacheCanvas` 的状态是
            -- `{ nodes: 0, commands: 0 }`。
            --
            -- 修法：不在 drawLoop 内就**不建缓存**，直接直绘（预热的意义是加载
            -- 贴图/texture，直绘同样会做），并保持 `changed` 状态留给下一帧真建。
            if shared.drawLoop ~= true then
                MR.drawBattleGround(x, y)
                return
            end
            cacheHit = BattleGroundCache:capture({ 0, 0, w, h }, function()
                MR.drawBattleGround(x, y)
            end)
            if cacheHit then
                BattleGroundCache.dirty = false
                BattleGroundCache.lastX, BattleGroundCache.lastY = x, y
                BattleGroundCache.lastW, BattleGroundCache.lastH = w, h
                BattleGroundCache.lastVersion = version
            end
        end
        -- **缓存命中且镜头没动 → 直接贴；镜头动了 → 必须重画**
        --
        -- 2026-12-07 定位（用户截图：战斗中角色移动时个别地面格变黑）：
        --
        -- 原来这里有一个「平移复用」分支：镜头在 `MAX_STALE_SHIFT`(2 格) 内
        -- 移动时，把旧缓存纹理按 `(ox, oy)` 偏移 `drawQuad` 贴上，省一次重画。
        -- 但**缓存纹理是「以旧镜头为中心」渲染的一整屏内容**，按 (ox,oy) 平移后
        -- 屏幕边缘必然露出**没有内容的条带**：
        --     dx=2,dy=-2 → ox=128 → 露出 128×768 的一条
        --     dx=2,dy= 2 → oy= 72 → 露出 1024×72 的一条
        -- 这些条带就是用户看到的「应该是正常地面的地方显示为黑块」。
        --
        -- 而且平移只对**完全静态**的内容成立：战斗地面确实是静态的（层 0 不变），
        -- 但平移量超过一格的几何分量时会暴露半格接缝，菱形瓦片按 32/18 的步长
        -- 铺排，128px 的横向平移不是格步长的整数倍组合 —— 接缝处会错位。
        --
        -- 正确做法：**镜头一有变化就重画**（`changed` 已包含 `tooFar`，
        -- 这里再加 `moved`）。重画成本由 CPU/GPU 合成承担，比留下黑条带正确。
        -- **GPU 缓存必须在 `gpuReady` 之后才能贴**（2026-12-07 第二轮定位）
        --
        -- `capture()` 只是把绘制清单交给 SubViewport（`UPDATE_ONCE`），真正的
        -- 渲染要等**本帧结束**才发生；`gpuCaptured → gpuReady` 的流转也在下一帧。
        --
        -- 原来这里写「`gpuActive` 且 `gpuReady`，**或** `had_ground`」—— `had_ground`
        -- 只要 texture 存在、版本对、镜头在可复用范围内就为真，于是 `gpuReady`
        -- 还是 false 时也会 `drawQuad()`，**贴出尚未渲染的空纹理**。
        --
        -- 实测（逐格统计「36×22 瓦片矩形几乎全黑」的格数）：角色每走一步就
        -- 重捕获一次，中间帧贴空纹理 ⇒ 黑格数随移动步数递增 18 → 19 → 27 → 32 → 42。
        -- 这正是用户截图里「靠近屏幕中心的一排黑块」。
        --
        -- 正确判据：**只在 `gpuReady`（或非 GPU 路线）时贴**；否则直绘。
        if cacheHit and not moved and cacheSafeToDraw(BattleGroundCache) then
            BattleGroundCache:drawQuad()
        else
            MR.drawBattleGround(x, y)
        end
    end

    local function battle_overlay_matches(cache, flag, x, y, w, h, v1, v2, v3)
        return cache ~= nil and cache.texture ~= nil
            and cache.lastFlag == flag and cache.lastX == x and cache.lastY == y
            and cache.lastW == w and cache.lastH == h
            and cache.lastV1 == v1 and cache.lastV2 == v2
            and cache.lastV3 == v3
    end

    -- 武功动画区域：主角格 + 所有效果格的屏幕外接框 + 边距（纳入向上延伸的
    -- 精灵与南侧探入的建筑）。只含几何/区域相关的量进 key，v1/v3 每帧变不进 key。
    -- 动态精灵的真实屏幕包围盒：用 SpriteAtlas.getMeta 的 w/h/xoff/yoff，
    -- 只覆盖主角替身帧与特效帧实际占用的像素。静态层已跳过这些格，
    -- 所以区域可以每帧随帧号变化（动态层本来就每帧重捕获）。
    local _SA = nil
    local function spriteAtlas()
        if _SA == nil then
            local ok, m = pcall(require, "framework.sprite_atlas")
            _SA = ok and m or false
        end
        return _SA or nil
    end
    -- 武功动画的**深度带**（相对深度 [dmin,dmax]）与**区域**。
    --
    -- cells 已按 (x+y, x-y) 排序 ⇒ 深度带是连续的一段。把绘制序列按深度
    -- 切成「后层 / 动态层 / 前层」三段，三段拼起来的顺序 == 原版的一次绘制
    -- 顺序 ⇒ 逐像素一致。按屏幕区域切则会破坏深度交错（区域外的格子本该
    -- 夹在区域内的两格之间）——这是先前像素 diff 的根因。
    local function computeAnimBand(x, y, w, h)
        local cfg = rawget(_G, "CONFIG") or {}
        local XS, YS = cfg.XScale or 18, cfg.YScale or 9
        local hw, hh = math.floor(w / 2), math.floor(h / 2)
        local cells = M.getBattleDrawCells()
        local dmin, dmax
        local minx, miny, maxx, maxy
        for _, cell in ipairs(cells) do
            local dx, dy = cell.x - x, cell.y - y
            local d = dx + dy
            local isDyn = (cell.x == x and cell.y == y)
                or (cell.effect and cell.effect > 0)
            if isDyn then
                if dmin == nil or d < dmin then dmin = d end
                if dmax == nil or d > dmax then dmax = d end
            end
        end
        if dmin == nil then return nil end
        for _, cell in ipairs(cells) do
            local dx, dy = cell.x - x, cell.y - y
            local d = dx + dy
            if d >= dmin and d <= dmax then
                local sx = XS * (dx - dy) + hw
                local sy = YS * (dx + dy) + hh
                if minx == nil or sx < minx then minx = sx end
                if maxx == nil or sx > maxx then maxx = sx end
                if miny == nil or sy < miny then miny = sy end
                if maxy == nil or sy > maxy then maxy = sy end
            end
        end
        if minx == nil then return nil end
        local x1 = math.max(0, minx - 120)
        local y1 = math.max(0, miny - 300)
        local x2 = math.min(w, maxx + 120)
        local y2 = math.min(h, maxy + 160)
        if x2 <= x1 or y2 <= y1 then return nil end
        return { dmin, dmax }, { x1, y1, x2, y2 }
    end

    -- flag=4 武功动画：整屏静态层（排除窗口）只在几何变化时捕获一次；
    -- 窗口内格子（含主角/特效）每帧重画到区域尺寸纹理。两层叠加 =
    -- 逐像素等价于整屏立即模式，但每帧只编码 ~81 格而非 ~1000 格。
    local function animRectOf(rec, o)
        local byte = string.byte
        local x = byte(rec, o + 1) + byte(rec, o + 2) * 256
        if x >= 32768 then x = x - 65536 end
        local y = byte(rec, o + 3) + byte(rec, o + 4) * 256
        if y >= 32768 then y = y - 65536 end
        local w = byte(rec, o + 5) + byte(rec, o + 6) * 256
        local h = byte(rec, o + 7) + byte(rec, o + 8) * 256
        return x, y, w, h
    end
    local function animRectHit(ax, ay, aw, ah, bx, by, bw, bh)
        return not (ax + aw <= bx or bx + bw <= ax or ay + ah <= by or by + bh <= ay)
    end
    local function buildAnimSplit(payload, texList)
        local byte = string.byte
        local n = math.floor(#payload / 22)
        if n == 0 then return nil end
        local dyn, dx, dy, dw, dh = {}, {}, {}, {}, {}
        for i = 0, n - 1 do
            local o = i * 22
            if (byte(payload, o + 13) + byte(payload, o + 14) * 256) >= 32768 then
                local x, y, w, h = animRectOf(payload, o)
                dyn[#dyn + 1] = i
                dx[i], dy[i], dw[i], dh[i] = x, y, w, h
            end
        end
        if #dyn == 0 then return nil end
        local first, last = dyn[1], dyn[#dyn]
        local under, over = {}, {}
        for i = 0, n - 1 do
            local o = i * 22
            local isDyn = (byte(payload, o + 13) + byte(payload, o + 14) * 256) >= 32768
            if not isDyn then
                local rec = string.sub(payload, o + 1, o + 22)
                -- **与任何动态精灵都不相交的记录一律归 under**（2026-12-08 真机实测）
                --
                -- `battle=20` 打一招实测：`n=2323 under=967 over=1354`，而 over 里
                -- `i > last` 的 1280 条中**只有 1 条**与动态精灵矩形相交。
                --
                -- 记录画在精灵之前还是之后，只有在**两者像素重叠**时才有区别。
                -- 所以把不相交的记录全部并入 under ⇒ over 只剩真正需要盖在精灵
                -- 上面的那几条，烘 over 从 1354 条降到个位数。
                local toUnder
                if i < first then
                    toUnder = true
                else
                    local x, y, w, h = animRectOf(payload, o)
                    local hitAny = false
                    for k = 1, #dyn do
                        local di = dyn[k]
                        if animRectHit(x, y, w, h, dx[di], dy[di], dw[di], dh[di]) then
                            hitAny = true
                            break
                        end
                    end
                    if not hitAny then
                        toUnder = true
                    elseif i > last then
                        toUnder = false
                    else
                        local hitAfter = false
                        for k = 1, #dyn do
                            local di = dyn[k]
                            if di > i and animRectHit(x, y, w, h, dx[di], dy[di], dw[di], dh[di]) then
                                hitAfter = true
                                break
                            end
                        end
                        toUnder = hitAfter
                    end
                end
                if toUnder then under[#under + 1] = rec else over[#over + 1] = rec end
            end
        end
        local w, h = bridge.width(), bridge.height()
        local stores = AnimSplit.stores or {}
        AnimSplit.stores = stores
        local function storeAt(idx)
            local c = stores[idx]
            if c == nil then
                c = setmetatable({
                    opaque = false, nativeGpu = false, nativeBlend = false,
                    maskBinary = true,
                }, { __index = MapCache })
                function c:reset() MapCache.reset(self) end
                function c:ensureSurface()
                    local w2, h2 = bridge.width(), bridge.height()
                    if self.image == nil or self.w ~= w2 or self.h ~= h2 then
                        self.w, self.h = w2, h2
                        self.image = Image:create(w2, h2, false, Image.FORMAT_RGBA8)
                        self.texture = ImageTexture:create_from_image(self.image)
                    end
                    return self.image ~= nil and self.texture ~= nil
                end
                stores[idx] = c
            end
            return c
        end
        local function bake(parts, idx)
            local c = storeAt(idx)
            c:ensureSurface()
            -- **每次烘焙前必须清空**：consume 是在现有 Image 上叠加，不清
            -- 会把上一段动画的内容残留下来（幽灵精灵/错位地砖）。
            c.image:fill(Color(0, 0, 0, 0))
            c.clipX1, c.clipY1, c.clipX2, c.clipY2 = 0, 0, w, h
            c.originX, c.originY = 0, 0
            local cnt = #parts
            if cnt > 0 then
                -- 整批交给 GDScript 一次合成：避免 ~900 次 Lua->C++ blend。
                local frameImageOf = shared.frameImageOf
                local sources = Array()
                sources:append(nil)   -- payload 的 slot 是 1 基，补 0 号占位
                for si = 1, #texList do sources:append(frameImageOf(texList[si])) end
                gpuCall("cache_blend", c.image, bridge.b64encode(table.concat(parts)),
                    sources, 0, cnt - 1, 0, 0, w, h, true, 0, 0)
            end
            return ImageTexture:create_from_image(c.image)
        end
        print(string.format("[split] n=%d under=%d over=%d dyn=%d", n, #under, #over, #dyn))
        return bake(under, 1), bake(over, 2), w, h
    end
    local function drawBattleAnimCached(MR, flag, x, y, v1, v2, v3, w, h)
        local EA = rawget(_G, "EngineAPI")
        local sp = EA and EA.sprite
        -- v3 的有无只影响动态精灵（每帧重画），不改变 under/over 的静态
        -- 记录集合；不进 key，避免动画中反复烘焙（真机 8 次 -> 4 次）。
        -- **必须含格子集合版本**（2026-12-09）：
        --
        -- AnimSplit 的 isDyn 用「格子 == 当前镜头坐标」判定动态格
        -- （computeAnimBand）。角色换到新格子后，哪些格是动态的会变，
        -- 但 battleGeomVersion 只在层 1/4 变化时递增 —— 层 2/5（角色换位）
        -- 不动它 ⇒ key 不变 ⇒ 复用旧烘焙 ⇒ 角色显示错乱/消失。
        --
        -- 不能直接用「层2/5 任意变化」（那每帧都变 → 武功动画永续捕获 32fps）；
        -- battleCellSetVersion 只在**角色落到新格子**时递增，进入 key 安全。
        local cellVer = M._getBattleCellSetVersion and M._getBattleCellSetVersion() or 0
        local key = table.concat({ x, y, w, h, battleGeomVersion, v2, cellVer }, ":")
        if AnimSplit.key ~= key then
            local sink = {}
            shared.collectResult = sink
            local okc, errc = pcall(MR.drawBattleOverlay, flag, x, y, v1, v2, v3)
            shared.collectResult = nil
            if okc and sink.payload ~= nil then
                local okb, ut, ot, sw, sh = pcall(buildAnimSplit, sink.payload, sink.texList)
                if okb and ut ~= nil then
                    AnimSplit.underTex, AnimSplit.overTex = ut, ot
                    AnimSplit.w, AnimSplit.h = sw, sh
                    AnimSplit.key = key
                else
                    print("[anim_split] build fail: " .. tostring(ut))
                end
            else
                print("[anim_split] collect fail: " .. tostring(errc))
            end
        end
        -- **分段计时钩子**（shared.dbgSeg 为表时启用）：定位出招动画期间的
        -- 帧时间分布。真机实测出招期间有一批 20~34ms 尖峰（prim 仅 88），
        -- 需要知道这四段里哪段贵。
        local segT0 = shared.dbgSeg and bridge.ticksMsec and bridge.ticksMsec() or nil
        drawCachedBattleGround(MR, x, y)
        local segT1 = segT0 and bridge.ticksMsec() or nil
        -- 诊断钩子（shared.animProbe）：只读统计，不改变绘制。
        -- 用来回答「武功动画到底画了什么」—— 见 tests/probe_anim.gd。
        if shared.animProbe then
            local uw, uh = -1, -1
            if AnimSplit.underTex ~= nil then
                local okw, wv = pcall(function() return AnimSplit.underTex:get_width() end)
                local okh, hv = pcall(function() return AnimSplit.underTex:get_height() end)
                uw, uh = (okw and wv) or -1, (okh and hv) or -1
            end
            pcall(shared.animProbe, string.format(
                "key=%s under=%s tex=%sx%s splitW=%s v1=%s v2=%s v3=%s",
                tostring(AnimSplit.key), tostring(AnimSplit.underTex ~= nil),
                tostring(uw), tostring(uh), tostring(AnimSplit.w),
                tostring(v1), tostring(v2), tostring(v3)))
        end
        -- **必须校验 AnimSplit.key 与当前镜头一致**（2026-12-09 第 15 轮）
        --
        -- 上面 `if AnimSplit.key ~= key then ... end` 只在 **key 变了** 时重新烘焙；
        -- 但如果烘焙**失败**（`sink.payload == nil` 或 `buildAnimSplit` 抛错），
        -- `AnimSplit.key` 仍是**上一次**的值，而 `underTex` 也是**上一次镜头**烘的。
        -- 原来这里只看 `underTex ~= nil` ⇒ 把旧镜头的贴图直接画到 (0,0)：
        --   · 贴图里没有当前画面上的角色 ⇒ 角色集体消失
        --   · 旧贴图盖不住新镜头下的屏幕 ⇒ 露出黑底
        --
        -- 判据与烘焙用的 key **逐字一致**：`x:y:w:h:battleGeomVersion:v2`。
        if AnimSplit.underTex ~= nil and AnimSplit.key == key
                and sp ~= nil and sp.drawHandle ~= nil then
            local hUnder = { tex = AnimSplit.underTex, w = AnimSplit.w, h = AnimSplit.h }
            local hOver = { tex = AnimSplit.overTex, w = AnimSplit.w, h = AnimSplit.h }
            -- **这里不能套 `RB.wrap`**（2026-12-05 实测，武功动画不渲染的根因）：
            --
            -- `drawBattlePart` 自己已经在外层的 `RenderBatch.wrap("tile", ...)`
            -- 里（framework/map_render.lua:614），而 `RenderBatch.begin` 明确
            -- **禁止嵌套**（render_batch.lua 的 `if active then return false end`）。
            -- 内层 wrap 检测到外层已 active → 返回 false → **直接执行 fn 但不
            -- 结束批次**，于是这三段绘制被塞进外层缓冲，等外层结束时整体处理。
            --
            -- 后果：`setDynamicOnly` 的"只画动态"过滤已经把静态内容滤掉，
            -- 而这一轮的增量更新与外层的整屏内容混在同一个缓冲里、顺序与
            -- 预期不一致 —— 实测「出招 11 个 AnimPic，画面一帧都不变」。
            --
            -- 正确做法：**直接在同一个批次里画**。顺序依然是
            -- under → 动态精灵 → over，与直接路线的绘制顺序一致。
            sp.drawHandle(hUnder, 0, 0, 1, 255)
            local segT2 = segT0 and bridge.ticksMsec() or nil
            sp.setDynamicOnly(true)
            local segT2b = segT0 and bridge.ticksMsec() or nil
            MR.drawBattleOverlay(flag, x, y, v1, v2, v3, nil, true)
            local segT2c = segT0 and bridge.ticksMsec() or nil
            sp.setDynamicOnly(false)
            local segT3 = segT0 and bridge.ticksMsec() or nil
            if segT0 then
                shared.dbgSeg.overlay = (segT2c - segT2b)
                shared.dbgSeg.setDyn = (segT2b - segT2) + (segT3 - segT2c)
            end
            sp.drawHandle(hOver, 0, 0, 1, 255)
            if segT0 then
                local segT4 = bridge.ticksMsec()
                shared.dbgSeg[#shared.dbgSeg + 1] = string.format(
                    "ground=%d under=%d dyn=%d over=%d total=%d [ovl=%s setdyn=%s]",
                    segT1 - segT0, segT2 - segT1, segT3 - segT2, segT4 - segT3, segT4 - segT0,
                    tostring(shared.dbgSeg.overlay), tostring(shared.dbgSeg.setDyn))
            end
        else
            MR.drawBattleOverlay(flag, x, y, v1, v2, v3)
        end
    end

    local function battle_overlay_matches(cache, flag, x, y, w, h, v1, v2, v3)
        return cache ~= nil and cache.texture ~= nil
            and cache.lastFlag == flag and cache.lastX == x and cache.lastY == y
            and cache.lastW == w and cache.lastH == h
            and cache.lastV1 == v1 and cache.lastV2 == v2
            and cache.lastV3 == v3
    end

    --- 「镜头平移后仍可复用」判定：flag/尺寸/附加参数与瓦片版本一致，
    --- 仅镜头 (x,y) 变化 —— 此时旧贴图整张按等距投影平移即为正确画面，
    --- 可省掉一次全量 overlay 重绘（真机一次约 200ms）。
    local function battle_overlay_stale(cache, flag, w, h, v1, v2, v3, version)
        return cache ~= nil and cache.texture ~= nil
            and cache.lastFlag == flag
            and cache.lastW == w and cache.lastH == h
            and cache.lastV1 == v1 and cache.lastV2 == v2
            and cache.lastV3 == v3
            and cache.lastVersion == version
    end

    --- 绘制战斗地图（flag 0..5 见 map_render.drawBattle 的注释）
    function M.drawBattle(flag, x, y, v1, v2, v3)
        -- **排障日志**（CONFIG.BattleDrawTrace = 1 时开启）
        --
        -- 用户报「多轮战斗回合结束后角色消失 + 地面黑块」，但任何探针都复现不出。
        -- 打开这个开关后，每一次 drawBattle 都会打印 flag/镜头/缓存状态，
        -- 让用户真实游玩一轮即可从 logcat 定位到出问题的那一帧。
        -- **只在异常帧打印**（CONFIG.BattleDrawTrace = 1 时开启）
        --
        -- 每帧都打会把日志淹没，用户翻不出哪一帧异常。改用「绘制数骤降」
        -- 做判据：用户描述「战场角色几乎全部消失」时，那一帧的
        -- `sprite.drawHandle` 调用数会锐减（每少画一个角色就是 2 层）。
        --
        -- 只在骤降时打印一次完整诊断，最多 5 次，日志里就几行。
        local __cfg = rawget(_G, "CONFIG")
        if __cfg ~= nil and __cfg.BattleDrawTrace == 1 and shared.drawLoop == true then
            local __ea = rawget(_G, "EngineAPI")
            local cur = (__ea and __ea.sprite and __ea.sprite.debugDrawCount) and __ea.sprite.debugDrawCount() or nil
            -- **drawCount 是累计值、从不重置** ⇒ 必须取**每帧增量**才是"这一帧画了多少"。
            -- （早期版本直接比较累计值，判据 `cur < prev*0.5` 永远不成立 —— 死代码。）
            local dCur = nil
            if cur ~= nil then
                if shared.battleTraceLastTotal ~= nil then
                    dCur = cur - shared.battleTraceLastTotal
                end
                shared.battleTraceLastTotal = cur
            end
            if shared.battleTracePrevD ~= nil and dCur ~= nil
                    and shared.battleTracePrevD > 200 and dCur < shared.battleTracePrevD * 0.5 then
                shared.battleTraceHits = (shared.battleTraceHits or 0) + 1
                if shared.battleTraceHits <= 5 then
                    local b = BattleCache or {}
                    local g = BattleGroundCache or {}
                    print(string.format(
                        "[BD!] 绘制骤降 %s -> %s | flag=%s x=%s y=%s v1=%s v2=%s v3=%s"
                        .. " | B tex=%s gpu=%s/%s pend=%s stable=%s last=(%s,%s,ov%s)"
                        .. " | G tex=%s gpu=%s/%s last=(%s,%s) | ver=%s ov=%s 拦gpu=%s pend=%s",
                        tostring(shared.battleTracePrevD), tostring(dCur),
                        tostring(flag), tostring(x), tostring(y),
                        tostring(v1), tostring(v2), tostring(v3),
                        tostring(b.texture ~= nil), tostring(b.gpuActive), tostring(b.gpuReady),
                        tostring(b.pendingPayload ~= nil), tostring(b.stableFrames),
                        tostring(b.lastX), tostring(b.lastY), tostring(b.lastOverlayVersion),
                        tostring(g.texture ~= nil), tostring(g.gpuActive), tostring(g.gpuReady),
                        tostring(g.lastX), tostring(g.lastY),
                        tostring(battleMapVersion), tostring(battleOverlayVersion),
                        tostring(shared.cacheBlockedGpu or 0), tostring(shared.cacheBlockedPending or 0)))
                end
            end
            if dCur ~= nil then shared.battleTracePrevD = dCur end
        end
        local MR = mapRender()
        if type(MR.drawBattle) ~= "function" then
            error("map_render.drawBattle missing", 2)
        end
        if not cacheEnabled() then
            MR.drawBattle(flag, x, y, v1, v2, v3)
            return
        end
        if shared.drawLoop ~= true then return end

        local version = battleMapVersion
        local w, h = bridge.width(), bridge.height()
        for _, cache in ipairs({ BattleCache, BattleGroundCache }) do
            if cache.gpuCaptured then
                cache.gpuReady = true
                cache.gpuCaptured = false
            elseif cache.nativeGpu and not cache.gpuActive and cache.texture ~= nil
                    and cache.pendingPayload == nil then
                cache.gpuRetries = (cache.gpuRetries or 0) + 1
                cache.texture, cache.image = nil, nil
                if cache.gpuRetries > 2 then cache.nativeGpu = false end
            end
        end
        BattleCache.seenVersion = version
        if flag == 4 then
            -- **武功动画整屏直绘，不走 AnimSplit 缓存**（2026-12-06 定位）
            --
            -- 用户实测：「发动进攻的一方和接受攻击的一方，只有这 2 方显示，
            -- 其他在场的都消失了」。
            --
            -- `drawBattleAnimCached` 用 `setDynamicOnly(true)` 只补画「动态格」，
            -- 静态内容交给烘焙的 under/over 两张贴图。实测：
            --
            --   帧25  a0=2364（地面+所有角色）a1=4 a4=5   ← 首帧正常
            --   帧50  a0=0                     a1=25 a4=25 ← a0 全没了
            --
            -- 即首批之后 `a0`（wmap 档案 —— 地图地面和**每一个普通角色**的贴图）
            -- 一次都不再画，画面只剩 back 烘焙层 + 替身。而 under/over 烘焙出来
            -- 的内容盖不住这些角色（烘焙走 cache_blend 的 CPU 合成，与直绘的
            -- 像素管线不是同一套）。
            --
            -- 原版 `mainmap.c:JY_DrawWarMap` 的 `case 4:` 里**所有人都会画**：
            -- 行动者画替身（`JY_LoadPic(v2,v1,...)`），其他人照常画
            -- （`else JY_LoadPic(0,pic,...)`）。原版根本没有「只画动态格」这种
            -- 概念 —— `dynOnly` 是 Godot 侧为配合 under/over 缓存引入的，
            -- 它牺牲了正确性。
            --
            -- 武功动画只有 ~20 帧、每帧内容都在变，烘焙缓存本就无收益
            -- （动作结束就回落到 flag=0 的 BattleCache）。所以这里直接整屏画，
            -- 与 `cacheEnabled()==false` 的路线完全一致 —— 那条路线一直是正确的。
            drawBattleAnimCached(MR, flag, x, y, v1, v2, v3, w, h)
            return
        end
        local overlayOldX, overlayOldY = BattleCache.lastX, BattleCache.lastY
        local overlayStale = battle_overlay_stale(
            BattleCache, flag, w, h, v1, v2, v3, version)
            and battle_cache_shift_ok(overlayOldX, overlayOldY, x, y)
        local pending_ready = false
        if BattleCache.pendingPayload ~= nil then
            pending_ready = BattleCache:advance()
            if pending_ready then
                local key = BattleCache.pendingKey
                BattleCache.pendingKey = nil
                BattleCache.dirty = false
                BattleCache.lastFlag = key.flag
                BattleCache.lastX, BattleCache.lastY = key.x, key.y
                BattleCache.lastW, BattleCache.lastH = key.w, key.h
                BattleCache.lastV1, BattleCache.lastV2, BattleCache.lastV3 = key.v1, key.v2, key.v3
                BattleCache.lastVersion = key.version
                BattleCache.lastOverlayVersion = key.overlayVersion
            elseif overlayStale then
                -- **`overlayStale`（同版本、只有镜头变了）也不能按旧贴图平移**：
                -- 地面按新镜头画、overlay 按旧贴图平移 = 坐标系不一致，
                -- 平移后的平行四边形盖不住屏幕 → 露出黑底（2026-12-07 第三处）。
                -- 落到下面的全量重画路径。
                BattleCache.dirty = true
            end
        end
        if flag == 0 or flag == 5 then
            -- **lastOverlayVersion 为 nil 视为「不匹配」**：说明缓存建立时
            -- 没记录 overlay 版本（早期代码路径），此时不能信任它 —— 宁可重建一次，
            -- 也比贴出可能过期的角色层安全。
            local hit = BattleCache.texture and BattleCache.lastVersion == version
                and BattleCache.lastOverlayVersion ~= nil
                and BattleCache.lastOverlayVersion == battleOverlayVersion
                and BattleCache.lastX == x and BattleCache.lastY == y
                and BattleCache.lastW == w and BattleCache.lastH == h
                and BattleCache.lastFlag == flag
                and BattleCache.lastV1 == v1 and BattleCache.lastV2 == v2
                and BattleCache.lastV3 == v3 and not BattleCache.dirty
            if hit then
                -- **GPU 缓存必须等 gpuReady 才能贴**（2026-12-09）
                --
                -- 与 `drawCachedBattleGround` 末尾同一判据。`capture()` 只是把
                -- 绘制清单交给 SubViewport（UPDATE_ONCE），真正的渲染要等**本帧
                -- 结束**；`gpuCaptured -> gpuReady` 的流转在下一帧开头。
                --
                -- 原来这里无条件 `drawQuad()`：gpuReady 还是 false 时贴出的是
                -- **尚未渲染的空纹理** —— 屏幕上角色全没了、地面变黑，下一帧
                -- gpuReady 一置真又恢复正常。这正是用户报的
                -- 「角色消失一瞬又出现 + 地面黑块」。
                -- **分批消费未完成时也不能贴**（2026-12-09 第三个根因）
                --
                -- `deferCapture` 期间：`capture()` 先把 image 填黑，但
                -- `consume()` 检测到 deferCapture 只**存 payload 不 blend**，
                -- 返回 false；之后 `advance()` 每帧消费 128 条，最后一批才
                -- `texture:update(image)`。
                --
                -- overlay 载荷约 2900 条 ⇒ 约 23 帧（真机 ~380ms）里
                -- `texture` 还是**旧内容**，image 是**黑的**。
                -- 这段窗口里贴缓存 = 角色在错误位置 / 消失 + 地面黑块 --
                -- 正是用户报的「回合结束后角色消失一瞬又出现」。
                --
                -- 判据与 `advance()` 的完成条件一致：`pendingPayload == nil`
                -- 才说明 texture 与 image 同步。
                if cacheSafeToDraw(BattleCache) then
                    drawCachedBattleGround(MR, x, y)
                    BattleCache:drawQuad()
                    return
                end
                -- 还没就绪：落到下面直绘（画面正确，代价是一次全屏重画）
            end
            -- **出招刚结束：复用 AnimSplit 的静态层，免掉一次全屏直绘**（2026-12-08）
            --
            -- 真机实测：`War_ShowFight` 收尾是 `WarDrawMap(0)` → `WarDrawMap(2)`
            -- → `WarDrawMap(0)` 三次全屏直绘，合计约 1533ms，这才是「招式动画慢」
            -- 的体感来源（`flag=4` 自身 15 帧才 490ms）。
            --
            -- `AnimSplit.underTex` 烘的是 `drawBattleOverlay` 的**全部静态记录**
            -- （层1 建筑 + 所有非动态角色），而且用的是**当帧镜头** —— 与
            -- `drawCachedBattleGround(x, y)` 同一坐标系。所以
            -- 「地面缓存 + underTex + overTex」叠出来就是 f0 的完整画面。
            --
            -- 注意 `drawBattleOverlay` **不画地面**（`map_render.lua:632`
            -- 的 `if part ~= "overlay"`），所以地面必须由 `drawCachedBattleGround` 提供。
            -- **`sp` 必须在这里重新取**：上面的 `local sp` 属于
            -- `drawCachedBattleAnim` 的作用域，本分支看不到它。
            -- 直接写 `sp` 会被编译成**全局读**，严格全局模式下抛
            -- "attempt read to undeclared variable sp" ⇒ **整个 flag=0 绘制
            -- 被中断 ⇒ 战斗画面全黑**（2026-12-09 用户实测「第 2 轮起全屏变黑」）。
            local sp = nil
            local eapi = rawget(_G, "EngineAPI")
            if eapi ~= nil then sp = eapi.sprite end
            -- **必须校验完整 key**（2026-12-09 用户实测「回合结束后角色消失+地面黑块」）
            --
            -- underTex 烘的是**某个特定镜头**（key 里含 x,y）下的静态记录。
            -- 只比较 w/h 的话，镜头一移动（走位、换人、回合结束回中）
            -- 就会把旧镜头烘的贴图画到 0,0：
            --   1) 旧贴图里没有当前画面上的角色 -> 角色集体消失一瞬
            --   2) 旧贴图不做平移，盖不住新镜头下的屏幕 -> 露出黑底
            --
            -- 判定方式与 buildAnimSplit 的 key 逐字一致：
            --   table.concat({ x, y, w, h, battleGeomVersion, v2 }, ":")
            local splitKey = table.concat({ x, y, w, h, battleGeomVersion, v2,
                M._getBattleCellSetVersion and M._getBattleCellSetVersion() or 0 }, ":")
            if AnimSplit.underTex ~= nil and sp ~= nil and sp.drawHandle ~= nil
                    and AnimSplit.key == splitKey then
                drawCachedBattleGround(MR, x, y)
                sp.drawHandle({ tex = AnimSplit.underTex, w = w, h = h }, 0, 0, 1, 255)
                if AnimSplit.overTex ~= nil then
                    sp.drawHandle({ tex = AnimSplit.overTex, w = w, h = h }, 0, 0, 1, 255)
                end
                return
            end
            local signature = table.concat({ version, x, y, w, h, flag, v1, v2, v3 }, ":")
            if BattleCache.lastDrawSignature == signature then
                BattleCache.stableFrames = (BattleCache.stableFrames or 0) + 1
            else
                BattleCache.lastDrawSignature = signature
                BattleCache.stableFrames = 1
            end
            -- 3 帧（真机 ~115ms）静止才捕获：行走 burst 的 50ms 步进间隙
            -- 不再触发 239ms 级的捕获尖峰，菜单思考等长静帧仍会落缓存。
            --
            -- **必须等满 3 帧，即使还没有任何纹理**（实测踩过）：一度想
            -- 「没有旧贴图就不必等」（`noTextureYet`），结果战斗中「我方回合」
            -- 的像素门挂 760px —— 捕获发生在**内容尚未稳定**的那一帧
            -- （高亮/光标还没画上去），而此后 `version` 不再变，`hit` 判定
            -- 成立，于是那张缺了高亮的贴图被**长期复用**。
            --
            -- 也就是说：3 帧等待不是为了省 capture 次数，而是
            -- **等画面内容收敛到最终形态**。没有可复用的旧贴图时，
            -- 直绘这 3 帧是必要的代价。
            if BattleCache.stableFrames >= 3
                    and BattleCache.pendingPayload == nil then
                BattleCache.deferCapture = true
                BattleCache.pendingKey = {
                    flag = flag, x = x, y = y, w = w, h = h,
                    v1 = v1, v2 = v2, v3 = v3, version = version,
                    overlayVersion = battleOverlayVersion,
                }
                local overlayOldX, overlayOldY = BattleCache.lastX, BattleCache.lastY
                local had_overlay = battle_overlay_stale(
                    BattleCache, flag, w, h, v1, v2, v3, version)
                    and battle_cache_shift_ok(overlayOldX, overlayOldY, x, y)
                local captured = BattleCache:capture({ 0, 0, w, h }, function()
                    MR.drawBattleOverlay(flag, x, y, v1, v2, v3)
                end)
                BattleCache.deferCapture = false
                if captured then
                    BattleCache.pendingKey = nil
                    BattleCache.dirty = false
                    BattleCache.lastFlag = flag
                    BattleCache.lastX, BattleCache.lastY = x, y
                    BattleCache.lastW, BattleCache.lastH = w, h
                    BattleCache.lastV1, BattleCache.lastV2, BattleCache.lastV3 = v1, v2, v3
                    BattleCache.lastVersion = version
                    BattleCache.lastOverlayVersion = battleOverlayVersion
                    drawCachedBattleGround(MR, x, y)
                    -- **不能再按旧贴图平移**（2026-12-07 第二轮，与下面
                    -- `slideFrames` 那处是同一个 bug）：
                    --
                    -- 地面已经用 `drawCachedBattleGround(MR, x, y)` 按**新**镜头画完，
                    -- 若此时把 overlay 的**旧**贴图按 `battle_cache_shift_offset`
                    -- 平移贴上，两者坐标系不一致 —— 平移后的 overlay 是一个斜切的
                    -- 平行四边形，屏幕四角落在它之外，露出地面绘制边界/黑底。
                    --
                    -- 正确做法：GPU 缓存**只有 `gpuReady` 时才贴**（此时贴的是
                    -- 以当前镜头渲染好的纹理），否则直绘。
                    if not cacheSafeToDraw(BattleCache) then
                        MR.drawBattleOverlay(flag, x, y, v1, v2, v3)
                    else
                        BattleCache:drawQuad()
                    end
                    return
                elseif BattleCache.pendingPayload == nil then
                    BattleCache.pendingKey = nil
                end
            end
        end
        -- **不再做「行走滑动复用」**（2026-12-07 定位的战斗中心黑块根因）
        --
        -- 原来这里：镜头在 `MAX_STALE_SHIFT` 内移动时，先 `drawCachedBattleGround(x, y)`
        -- 按**新**镜头画地面，再把 overlay 的**旧**贴图按 `battle_cache_shift_offset`
        -- 平移贴上去（`slideFrames < 2`）。
        --
        -- 两者**不是同一坐标系**：
        --   · 地面      = 以新镜头 (x, y) 为中心的立即模式整屏绘制
        --   · overlay   = 以旧镜头为中心的贴图，再整体偏移 (sx, sy)
        -- 偏移量按等距投影可达 (0,±72) / (±128,0)。平移后 overlay 覆盖的是一个
        -- **斜切过的平行四边形**，屏幕四角落在它之外 ⇒ 露出地面的绘制边界/黑底。
        --
        -- 用户截图（山谷战斗，角色移动时）：可见地面区域中心比视口中心偏移
        -- (+73, -81) px ≈ 格位移 (-1, -3.4)，与 `battle_cache_shift_offset`
        -- 的输出量级（0/-36 或 0/-72）吻合。
        --
        -- 正确做法：**镜头一变就老老实实重画 overlay**（`battle_overlay_stale`
        -- 分支已经能处理同版本平移，这里直接落到下面的全量绘制）。
        if flag == 0 or flag == 5 then
            BattleCache.slideFrames = 0
        end
        drawCachedBattleGround(MR, x, y)
        MR.drawBattleOverlay(flag, x, y, v1, v2, v3)
    end

    --- **调试后门**：强制下一次绘制全量重建缓存
    --
    -- 与 `_mapCacheEnabled` 同级的排障开关（verify 的缓存 diff 门用）：
    -- 调用后下一帧 drawMain/drawScene 走 capture 全量重合成。也用于
    -- 「怀疑缓存失效遗漏」的二分 —— 强制重建后 diff 仍非 0 才是渲染差异，
    -- 归 0 则是失效逻辑漏了某个状态变化。
    function M._mapCacheReset()
        MapCache:reset()
        BattleCache:reset()
        BattleGroundCache:reset()
        return true
    end

    --- **可选契约**：预热（把图集 sheet 的首次解码/建纹理挪进转场阶段）
    --
    -- **为什么不能直接调 drawMain/drawScene 预热**：缓存开启时这两个函数
    -- 开头的 cache guard（`drawLoop ~= true → return`）会**直接早退**，
    -- 瓦片循环根本不跑、sheet 不加载 —— 预热沦为空操作（实测：开场动画
    -- 依旧被首次渲染的 sheet 加载卡掉前几帧）。本方法**绕过缓存守卫**
    -- 直接走 MR 绘制：SpriteAtlas 的解码/建纹理发生在 drawTexture 的
    -- drawLoop 丢弃点**之前**，照常完成；像素与批次都被既有门丢弃。
    --
    -- @param kind string "scene" | "main"
    -- @param ... 与 MR.drawScene / MR.drawMain 同参
    -- @return boolean
    --- 主地图预热：只把可见区域用到的图集帧纹理建好
    --
    -- 见 `M.warmup` 里 kind=="main" 的注释：`drawMain` 在 `drawLoop==false` 时
    -- 一像素都画不出来，只是空跑 7848 次五层嵌套调用（368ms）。
    -- 真正有价值的副作用只有 `getHandle`（首次解码 RLE + 建纹理）。
    --
    -- @param x, y number 主角地图坐标
    -- @return boolean
    local function prewarmMainTiles(x, y)
        -- **幂等**：同一坐标预热过就直接返回（图集纹理已建好且不随场景卸载）
        --
        -- `SpriteAtlas` 的 cache 没有生产代码清理（只有测试用 `clear()`），
        -- 所以同一坐标的第二次预热没有任何新工作可做。
        if prewarmMainLastX == x and prewarmMainLastY == y then
            return true
        end
        local EA = rawget(_G, "EngineAPI")
        if EA == nil or EA.sprite == nil or EA.map == nil then return false end
        local okSA, SA = pcall(require, "framework.sprite_atlas")
        if not okSA or SA == nil or type(SA.getHandle) ~= "function" then return false end
        local CONFIG = rawget(_G, "CONFIG") or {}
        local CC = rawget(_G, "CC") or {}
        local xs, ys = CONFIG.XScale or 18, CONFIG.YScale or 9
        local w, h = CONFIG.Width or 1024, CONFIG.Height or 768
        -- 与 drawMain 相同的循环参数（保证预热的正是绘制会用到的帧）
        local function cdiv(a, b)
            local q = a / b
            return q < 0 and math.ceil(q) or math.floor(q)
        end
        local istart = cdiv(0 - math.floor(w / 2), 2 * xs) - 1 - (CONFIG.MMapAddX or 2)
        local iend = cdiv(0 + w - math.floor(w / 2), 2 * xs) + 1 + (CONFIG.MMapAddX or 2)
        local jstart = cdiv(0 - math.floor(h / 2), 2 * ys) - 1
        local jend = cdiv(0 + h - math.floor(h / 2), 2 * ys) + 1
        local MWidth, MHeight = CC.MWidth or 480, CC.MHeight or 480
        -- **GDScript 快路径：遍历在引擎侧做，Lua 只拿 picnum 列表**（2026-12-08）
        --
        -- 3924 次迭代 × 约 12 次 Lua 操作 = 4.7 万次操作，真机 205ms
        -- （GDScript 时间戳实测，非 os.clock 误差）。整行取也无效 —— 瓶颈是
        -- **Lua 执行基本操作的次数**，不是 `getTile` 调用。
        --
        -- 把整个遍历移进 GDScript（它自己读 earth/surface，按同样的循环参数
        -- 算出可见区域的 picnum 集合并去重），回传一个 CSV；Lua 只对这份
        -- 列表（约 165 项）调 `getHandle` —— 从 4.7 万次操作降到 ~200 次。
        local g = rawget(_G, "GODOT")
        local fnPw = g and g["prewarm_picnums"]
        -- Callable 经 lua-gdextension 暴露给 Lua 是 userdata（不是 function）
        if (type(fnPw) == "function" or type(fnPw) == "userdata")
                and CC.MMapFile ~= nil and CC.MMapFile[1] and CC.MMapFile[2] then
            local spec = table.concat({
                CC.MMapFile[1], CC.MMapFile[2],
                tostring(MWidth), tostring(MHeight), tostring(x), tostring(y),
                tostring(CONFIG.MMapAddX or 2), tostring(CONFIG.MMapAddY or 18),
                tostring(xs), tostring(ys), tostring(w), tostring(h),
            }, "|")
            local okp, csv = pcall(fnPw, spec)
            if okp and type(csv) == "string" then
                local made = 0
                if #csv > 0 then
                    for pv in csv:gmatch("%d+") do
                        if SA.getHandle(0, tonumber(pv)) ~= nil then made = made + 1 end
                    end
                end
                prewarmMainLastX, prewarmMainLastY = x, y
                return made > 0
            end
        end

        local getTile = EA.map.getTile
        local seen = {}
        local made = 0
        for j = 0, 2 * jend - 2 * jstart + (CONFIG.MMapAddY or 18) do
            for i = istart, iend do
                local i1 = i + math.floor(j / 2) + jstart
                local j1 = -i + math.floor(j / 2) + j % 2 + jstart
                local gx, gy = x + i1, y + j1
                if gx >= 0 and gx < MWidth and gy >= 0 and gy < MHeight then
                    local p0 = getTile(gx, gy, 0)
                    if p0 > 0 and not seen[p0] then
                        seen[p0] = true
                        if SA.getHandle(0, p0) ~= nil then made = made + 1 end
                    end
                    local p1 = getTile(gx, gy, 1)
                    if p1 > 0 and not seen[p1] then
                        seen[p1] = true
                        if SA.getHandle(0, p1) ~= nil then made = made + 1 end
                    end
                end
            end
        end
        return made > 0
    end

    function M.warmup(kind, ...)
        local MR = mapRender()
        if kind == "main" then
            -- **主地图预热：只预建图集纹理，不跑 drawMain 的绘制循环**（2026-12-08）
            --
            -- 原来这里直接调 `MR.drawMain(...)`。但 warmup 是在 `_draw()` 之外
            -- 被调用的 —— `shared.drawLoop == false`，于是循环里的每一次
            -- `drawTile → SA.draw → getHandle → drawHandle → drawTexture`
            -- 都会在 `drawTexture` 的第一行 `if shared.drawLoop ~= true then
            -- return false end` 直接弹回。**3924 格 × 2 层 × 5 层嵌套调用，
            -- 一个像素都没画，却要花 368ms**（真机 MI MAX 2 实测）。
            --
            -- drawMain 里唯一有副作用、值得提前做的只有 `getHandle`
            -- （首次访问某 picnum 会解 RLE 并建纹理）。所以这里只遍历
            -- 可见区域的 picnum 调 getHandle，跳过坐标计算与绘制调用。
            local x, y = ...
            return prewarmMainTiles(x, y)
        elseif kind == "battle" then
            -- **战斗预热**：直接调 `MR.drawBattle`（不经过 `M.drawBattle` 的
            -- drawLoop 守卫）。SpriteAtlas 的解码/建纹理、以及
            -- `BattleGroundCache:capture()` 的 CPU 合成都发生在 drawTexture
            -- 的丢弃点之前，照常完成 —— 只是不上屏。
            --
            -- 用来把「战斗地面缓存首建 100ms」（真机实测）从**出招动画第一帧**
            -- 挪到开战准备阶段。
            if type(MR.drawBattle) ~= "function" then return false end
            -- **预热必须走 drawCachedBattleGround**，而不是 MR.drawBattle：
            -- MR.drawBattle 走 drawBattlePart("all") → drawBattleGround（直绘），
            -- 根本不会建 BattleGroundCache。实测预热后 texture 仍是 nil，
            -- 出招首帧照样吃 97ms。
            -- warmup("battle", flag, x, y, v1, v2, v3) —— 第 2/3 个才是坐标
            local _, ax, ay = ...
            -- **w/h 必须在这里取**：原来直接用了 `w`/`h`，但那是
            -- `M.drawBattle` 的局部变量，`M.warmup` 作用域里是 nil
            -- ⇒ capture({0,0,nil,nil}) 建出坏贴图、且 lastW/lastH 被设成 nil
            -- ⇒ hit 判定永远失败 + 画面出现黑块（2026-12-07 回归）。
            local bw, bh = bridge.width(), bridge.height()
            drawCachedBattleGround(MR, ax, ay)
            -- **不要在这里预热 BattleCache**（2026-12-07 回归，已撤销）。
            --
            -- 试过在开战准备阶段 `BattleCache:capture(..., MR.drawBattleOverlay(...))`：
            -- 预热时 `shared.drawLoop == false`，**所有 draw_* 都被丢弃** ⇒ 捕获到
            -- 的是一张**全黑**的图。之后进战斗第一次 `flag=0` 恰好命中这张黑图
            -- （lastX/lastY/flag/version 都对得上），表现为「战斗刚进去地面一片黑」，
            -- 像素门 `WMAP缓存diff@开场` 也从 PASS 变成 FAIL=3458px
            -- （A=0,0,0 vs B=正常地形色）。
            --
            -- BattleGroundCache 能预热是因为它内部走 `batchCapture` → CPU 合成，
            -- **不依赖 drawLoop**；BattleCache 走的是真正的 draw_* 上屏路径。
            -- 出招结束回 flag=0 的那 3 帧直绘因此保留（那是必要的代价）。
            return BattleGroundCache.texture ~= nil
        else
            if type(MR.drawScene) ~= "function" then return false end
            MR.drawScene(...)
        end
        return true
    end

    -- （框架侧探测 `EngineAPI.map.warmup == nil` 决定是否预热；LÖVE 不实现
    -- → 自动跳过。此方法为实现私有能力，不在 engine_api 契约里声明，
    -- 与 `_mapCacheEnabled` / `_mapCacheReset` 同级。）

    return M
end

-- ---------------------------------------------------------------------------
-- 装配（两种约定都支持，理由见文件头「模块形态」）
-- ---------------------------------------------------------------------------
if type(Bridge) == "table" then
    -- 约定 A：本文件被 loadfile(path)(Bridge, shared) 调用，参数已是表
    return build(Bridge, shared)
end

-- 约定 B：require(path) 返回可调用表，engine_godot.lua 的 (Bridge, shared) 触发 build
return setmetatable({}, {
    __call = function(_, bridge, sh)
        return build(bridge, sh)
    end,
})
