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
        local D = data()
        D.loadMain(earthFile, surfaceFile, buildingFile, buildXFile, buildYFile,
                   width, height, x, y)
        recordSize("main", D.getMainSize and D.getMainSize())
    end

    --- 载入场景 S* / D*
    function M.loadScene(sFile, tmpFile, num, width, height, dFile, dNum1, dNum2)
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
        local D = data()
        D.loadBattle(idxFile, grpFile, mapId, num, width, height)
        recordSize("battle", D.getBattleSize and D.getBattleSize())
    end

    --- 卸载主地图（释放 5 层数组）
    function M.unload()
        data().unload()
    end

    --- 读主地图瓦片（layer 0..4）。越界 = 0（不是 nil）
    function M.getTile(x, y, layer)
        return data().getTile(x, y, layer)
    end

    --- 写主地图瓦片（buildingSort 的临时占用 + 立即恢复）
    function M.setTile(x, y, layer, value)
        return data().setTile(x, y, layer, value)
    end

    --- 读场景瓦片（layer 0..5；sceneId < 0 静默返回 0）
    function M.getSceneTile(sceneId, x, y, layer)
        return data().getSceneTile(sceneId, x, y, layer)
    end

    --- 写场景瓦片（layer 0..5）
    function M.setSceneTile(sceneId, x, y, layer, value)
        return data().setSceneTile(sceneId, x, y, layer, value)
    end

    --- 读场景事件字段（D 数组，field 0..10）
    function M.getSceneEventData(sceneId, eventId, field)
        return data().getSceneEventData(sceneId, eventId, field)
    end

    --- 写场景事件字段（改完要 saveScene 才落盘）
    function M.setSceneEventData(sceneId, eventId, field, value)
        return data().setSceneEventData(sceneId, eventId, field, value)
    end

    --- 读战斗地图瓦片（layer 0..5）
    function M.getBattleTile(x, y, layer)
        return data().getBattleTile(x, y, layer)
    end

    --- 写战斗地图瓦片（layer 0..5）
    function M.setBattleTile(x, y, layer, value)
        return data().setBattleTile(x, y, layer, value)
    end

    --- 把战斗地图某层整层填成给定值（回合开始清移动范围/命中效果）
    function M.clearBattleTile(layer, value)
        return data().clearBattleTile(layer, value)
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

    --- 绘制主地图（地面 + 表层 + 建筑深度排序 + 云）
    function M.drawMain(playerX, playerY, playerPic)
        local MR = mapRender()
        if type(MR.drawMain) ~= "function" then
            error("map_render.drawMain missing", 2)
        end
        MR.drawMain(playerX, playerY, playerPic)
    end

    --- 绘制场景地图（地面层 → 建筑/空中/事件/主角，两趟循环）
    function M.drawScene(sceneId, x, y, offX, offY, playerPic)
        local MR = mapRender()
        if type(MR.drawScene) ~= "function" then
            error("map_render.drawScene missing", 2)
        end
        MR.drawScene(sceneId, x, y, offX, offY, playerPic)
    end

    --- 绘制战斗地图（flag 0..5 见 map_render.drawBattle 的注释）
    function M.drawBattle(flag, x, y, v1, v2, v3)
        local MR = mapRender()
        if type(MR.drawBattle) ~= "function" then
            error("map_render.drawBattle missing", 2)
        end
        MR.drawBattle(flag, x, y, v1, v2, v3)
    end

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
