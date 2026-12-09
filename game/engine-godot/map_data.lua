-- map_data.lua
-- 地图数据读写（纯 Lua）—— 从 engine-love2d/lib_love.lua:511-881 逐字移植
--
-- ## 为什么单独成文件，而不是塞进 impl/map.lua
--
--   lib_love 里的地图代码看着长（370 行），但**没有一行碰图形**：
--     LoadMMap   = 5 次 Byte.LoadToTable16 + 5 张表
--     GetMMap    = mmap[layer][y*W+x] 查表
--     LoadSMap / GetS / SetS / GetD / SetD          同理
--     LoadWarMap / GetWarMap / SetWarMap / CleanWarMap 同理
--   这些属于**数据格式**（.002/.grp/.idx 的排布），不是引擎能力。
--   换引擎时不该重写，否则每换一次引擎都要重新对一遍边界与索引公式。
--
-- ## 唯一的外部依赖（都不需要 Bridge）
--
--   Byte      framework/lib_Byte.lua   LoadToTable16 / SaveFromTable16 / byte2uintl
--   FileUtil  framework/lib_file.lua   只有 LoadWarMap 读 .idx 偏移表时用（= lib_love 同款）
--   而 lib_Byte / lib_file 里真正的 IO 走 EngineAPI.file，所以本文件
--   **不出现** 任何 love.* / lib.* / VK_*，也**不写任何 _G 全局**。
--
-- ## 与 lib_love 的关系：逐字照搬，只换日志出口
--
--   ① 边界判据、索引公式、返回值（越界 → 0）**一模一样** ——
--      这些被 4380 条测试和 20 年内的事件脚本依赖着。
--   ② `JY_Error(...)` / `Debug(...)` 换成 EngineAPI.debug.log：
--      JY_Error 会自己开 CONFIG.ERROR_FILE 写文件，而 Godot 的 res:// 导出后
--      只读（写失败会静默丢日志）。统一走契约，日志出口只剩一个。
--   ③ 仅有的三处加固（都不改变 0..N 合法输入的行为，见各函数注释）：
--      · 数据未载入时返回 0 而不是 `attempt to index a nil value` 崩；
--      · layer 超出 0..4 / 0..5 时记日志返回 0（原版会崩在 mmap[nil]）；
--      · 读表得到 nil 时归一成 0（契约要求返回 number，nil 会让脚本算术崩）。
--
-- ## 状态归属
--
--   三套数组互不相干（主地图 5 层 / 场景 6 层 + D 事件 / 战斗 6 层），
--   和 lib_love 一样放在本模块的 local 里：它们**只被本模块的函数读写**，
--   没有跨模块共享的必要（framework 通过 EngineAPI.map.* 拿数据）。

local M = {}

-- ---------------------------------------------------------------------------
-- 依赖访问器（懒加载 + 兜底）
-- ---------------------------------------------------------------------------

--- 取 EngineAPI（每次现查，不缓存到模块级 local）
--
-- 为什么不缓存：测试会整表替换 `_G.EngineAPI`（stub），缓存会让日志
-- 一直写到旧表里（framework 其他模块踩过这个坑，见 clock.lua 的注释）。
-- @return table|nil
local function engine()
    local api = rawget(_G, "EngineAPI")
    if type(api) == "table" then return api end
    return nil
end

--- 取 Byte 模块
--
-- 优先全局 `Byte`：framework/boot.lua:99 在启动时 rawset 了它，且它与
-- jymain 用的是**同一张表**（存档读写必须共用同一套字节序实现）。
-- 离线单测（没跑 Boot）时退回 require；两者都拿不到就返回 nil，
-- 由调用方降级成全 0 数据（而不是在第一次 loadMain 时崩）。
-- @return table|nil
local byteMod
local function Byte()
    if byteMod ~= nil then return byteMod end
    local g = rawget(_G, "Byte")
    if type(g) == "table" then
        byteMod = g
        return byteMod
    end
    local ok, mod = pcall(require, "framework.lib_Byte")
    if ok and type(mod) == "table" then
        byteMod = mod
        return byteMod
    end
    return nil
end

--- 取 FileUtil（framework/lib_file）
--
-- 只在 LoadWarMap 读 .idx 偏移表时用 —— 与 lib_love.lua:840 完全同款。
-- 它内部转调 EngineAPI.file.openFile，所以 Godot / LÖVE / 测试桩共用一条路径。
-- @return table|nil
local fileUtil
local function FileUtil()
    if fileUtil ~= nil then return fileUtil end
    local ok, mod = pcall(require, "framework.lib_file")
    if ok and type(mod) == "table" then
        fileUtil = mod
        return fileUtil
    end
    return nil
end

--- 打开一个只读句柄（"rb"）
--
-- 优先 framework/lib_file（它处理「不存在返回 nil」「Godot 的 res:// 映射」），
-- 缺模块时退回 EngineAPI.file.openFile（接口形态相同：read/seek/close）。
-- @param path string
-- @return handle|nil
local function openRead(path)
    local FU = FileUtil()
    if FU and type(FU.open) == "function" then
        return FU.open(path, "rb")
    end
    local EA = engine()
    if EA and EA.file and type(EA.file.openFile) == "function" then
        return EA.file.openFile(path, "rb")
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- 日志（原 Debug / JY_Error 的唯一替代出口）
-- ---------------------------------------------------------------------------

--- 输出一行日志
--
-- 优先级：EngineAPI.debug.log → 全局 Debug（lib_log，写 debug.txt）→ print。
-- 全部包 pcall：**日志本身绝不能把地图读崩**（宿主没装好时 debug.log 可能抛错）。
-- @param msg string
local function logLine(msg)
    local EA = engine()
    if EA and EA.debug and type(EA.debug.log) == "function" then
        local ok = pcall(EA.debug.log, msg)
        if ok then return end
    end
    local dbg = rawget(_G, "Debug")
    if type(dbg) == "function" then
        local ok = pcall(dbg, msg)
        if ok then return end
    end
    pcall(print, msg)
end

--- 日志里用的「1 基 flag」文案
--
-- 原版先把 flag 加 1 再打日志（`lib_love.lua:546`），照抄以免新旧日志对不上。
-- 但 `layer + 1` 在 layer 不是数字时会抛错 —— 日志不该因为坏参数把调用崩掉，
-- 所以这里先判类型，非数字原样输出。
-- @param layer any
-- @return string
local function flagText(layer)
    if type(layer) == "number" then
        return tostring(layer + 1)
    end
    return tostring(layer)
end

--- 格式化后输出（格式串写错也只会退化成原样输出，不抛错）
-- @param fmt string
-- @param ... any
local function logf(fmt, ...)
    local ok, s = pcall(string.format, fmt, ...)
    logLine(ok and s or tostring(fmt))
end

-- ---------------------------------------------------------------------------
-- 尺寸：参数优先，CC 兜底
-- ---------------------------------------------------------------------------

--- 取一个维度值
--
-- **为什么允许退回 CC**：lib_love 的 LoadMMap 把 x_max/y_max 参数注释掉了
-- （`lib_love.lua:522-523`），大小完全按 `CC.MWidth * CC.MHeight` 算。
-- 而唯一的生产调用方 `script/jymain.lua:436` 传的正是 CC.MWidth/MHeight，
-- 所以「用参数」与「读 CC」在当前代码里**完全等价**。
--
-- 那为什么优先参数：契约（engine_api.lua:626 的 getSceneSize 注释）明确
-- 反对「从 CC 猜引擎实际状态」—— MOD 改参数时两者会分叉，且分叉后
-- 表现为静默错位而不是报错。所以显式参数优先，CC 只做缺省兜底。
--
-- @param v any 调用方传入的维度
-- @param ccKey string CC 上的兜底字段名
-- @return number 正整数（拿不到时为 0）
local function dimOf(v, ccKey)
    if type(v) == "number" and v > 0 then
        return math.floor(v)
    end
    local CC = rawget(_G, "CC")
    local fb = CC and CC[ccKey]
    if type(fb) == "number" and fb > 0 then
        return math.floor(fb)
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- Byte 读写薄包装
-- ---------------------------------------------------------------------------

--- 读 .grp/.002 为 16 位有符号数组（元素个数 = size）
--
-- 与原版一致的语义（`Byte.LoadToTable16(filename, size, seekPos, true)`）：
--   · 文件不存在 / 短读 → 缺的部分填 **0**（不报错）
--   · 小端、有符号 16 位
--
-- @param filename string
-- @param size number 元素个数
-- @param seekPos number|nil 起始字节偏移
-- @return table 一定返回表（Byte 不可用时返回空表）
local function loadTable16(filename, size, seekPos)
    local n = math.floor(tonumber(size) or 0)
    if n <= 0 then
        logf("map_data: 读取 %s 的 size=%s 非正，跳过（返回空表）",
            tostring(filename), tostring(size))
        return {}
    end
    -- **优先走 Bridge 的一遍过快路径**（big5 大文件专用）
    --
    -- `Byte.LoadToTable16` 的链路是「文件 → PBA → Lua string → 再扫一遍解 u16」，
    -- 对 4.9 MB 的 `allsin.grp` 要多建一个 4.9 MB 中间串、多扫一遍。
    -- `Bridge.loadU16Table` 把它合成一遍（base64 解出 3 字节就当场组装 u16）。
    --
    -- 不可用时（离线单测 / 极简宿主）静默退回旧链路 —— 语义完全一致。
    local Bridge = nil
    do
        local okB, b = pcall(require, "engine-godot.godot_bridge")
        if okB and type(b) == "table" and type(b.loadU16Table) == "function" then
            Bridge = b
        end
    end
    if Bridge ~= nil then
        local okFast, fast = pcall(Bridge.loadU16Table, filename, n, seekPos or 0)
        if okFast and type(fast) == "table" then
            return fast
        end
    end

    local B = Byte()
    if not B or type(B.LoadToTable16) ~= "function" then
        logf("map_data: Byte.LoadToTable16 不可用，%s 以全 0 载入", tostring(filename))
        return {}
    end
    local ok, tbl = pcall(B.LoadToTable16, filename, n, seekPos or 0, true)
    if not ok or type(tbl) ~= "table" then
        logf("map_data: 读取 %s 失败：%s（以空表载入）",
            tostring(filename), tostring(tbl))
        return {}
    end
    return tbl
end

--- 写 16 位小端数组
--
-- @param tbl table
-- @param filename string
-- @param size number 元素个数
-- @return boolean 是否调用了写入
local function saveTable16(tbl, filename, size)
    local n = math.floor(tonumber(size) or 0)
    if n <= 0 then return false end
    local B = Byte()
    if not B or type(B.SaveFromTable16) ~= "function" then
        logf("map_data: Byte.SaveFromTable16 不可用，%s 未保存", tostring(filename))
        return false
    end
    -- 写盘失败（导出包上的 res:// 只读、磁盘满）**不能**把游戏崩在存档流程里：
    -- 原版靠 FileUtil 返回 nil 静默跳过，这里把「句柄以外」的异常也收住。
    local ok, err = pcall(B.SaveFromTable16, tbl, filename, n, 1, nil, true)
    if not ok then
        logf("map_data: 保存 %s 失败：%s", tostring(filename), tostring(err))
        return false
    end
    return true
end

-- ---------------------------------------------------------------------------
-- 主地图（lib_love.lua:511-572）
-- ---------------------------------------------------------------------------

--- 五层的键序（= lib_love 的 `mmap_keys`），**顺序是数据格式的一部分**
local MAIN_KEYS = { "earth", "surface", "building", "buildx", "buildy" }

--- getTile 热路径用的 0-based 层数组（下标 0..4）
--
-- 为什么不用 `mainLayer(layer)`：那条路要 `MAIN_KEYS[layer+1]` 再 `mmap[key]`，
-- 两次表查找 + 一次字符串键哈希；主地图一帧 31905 次 getTile，省下的就是
-- 十几毫秒。数组下标是 O(1) 直接寻址。
--
-- 与 `mmap` 保持同步：loadMain 里赋值、unload 里清空（见那两处）。
local MAIN_LAYERS = {}

local mmap = {
    earth = nil, surface = nil, building = nil, buildx = nil, buildy = nil,
}
local mainW, mainH = 0, 0
local mainWarned = false   -- 未载入只提示一次（getTile 一帧可能被调 2900 次）

--- 主地图某图层的表（未载入时 nil）
-- @param layer number 0..4
-- @return table|nil
local function mainLayer(layer)
    local key = MAIN_KEYS[layer + 1]
    if key == nil then return nil end
    return mmap[key]
end

--- 载入主地图 5 层数据
--
-- 与 `lib_love.LoadMMap` 逐字一致：5 个文件各读 `width*height` 个 16 位元素。
-- `x, y` 两个参数**原版就没用**（那是旧版 `g_LoadMMapType` 的残留，见
-- `GetMMapOffset` 里 `-- g_LoadMMapType==0` 的注释）—— 保留在签名里只为
-- 与契约对齐，不产生任何副作用。
--
-- @param earthFile, surfaceFile, buildingFile, buildXFile, buildYFile string
-- @param width, height number
-- @param x, y number 初始坐标（未使用）
-- ---------------------------------------------------------------------------
-- 主地图懒加载（按行块）
-- ---------------------------------------------------------------------------
--
-- 主地图 5 层 × 480×480 = 115 万 u16。一次解完真机要 ~1050ms（`49f1d6a` 之后
-- 仍是纯 Lua 的 base64 解码），而一屏只看得见约 40 行。
--
-- `lazyLayer` 返回一张**空表 + __index**：首次读到某格时，把该格所在的
-- **行块**（`MAIN_ROW_CHUNK` 行 × 全宽）整体解出来写进表，此后所有访问
-- 都命中真值 —— 热路径（每帧 3 万次 `getTile`）不受影响。
--
-- 越界（x/y 超出 [0,W)×[0,H)）直接返回 0，与 `getMMap` 的越界语义一致。
local MAIN_ROW_CHUNK = 64

local function lazyLayer(filename, w, h)
    local tbl = {}
    local loaded = {}          -- chunkIndex → true
    local count = w * h
    return setmetatable(tbl, {
        __index = function(t, k)
            -- k 是 1 基下标；换算成 y，找到所在行块
            if type(k) ~= "number" or k < 1 or k > count then return 0 end
            local y = math.floor((k - 1) / w)
            local ci = math.floor(y / MAIN_ROW_CHUNK)
            if not loaded[ci] then
                loaded[ci] = true
                local y0 = ci * MAIN_ROW_CHUNK
                local rows = math.min(MAIN_ROW_CHUNK, h - y0)
                local n = rows * w
                local chunk = loadTable16(filename, n, y0 * w * 2)
                local base = y0 * w
                for i = 1, n do t[base + i] = chunk[i] or 0 end
            end
            local v = rawget(t, k)
            if v == nil then return 0 end
            return v
        end,
    })
end

function M.loadMain(earthFile, surfaceFile, buildingFile, buildXFile, buildYFile,
                    width, height, x, y)
    mainW = dimOf(width, "MWidth")
    mainH = dimOf(height, "MHeight")
    local size = mainW * mainH

    -- **按行块懒加载**（2026-12-08，用户提的「只加载视图内的部分」）
    --
    -- 原来 5 层一次解 115 万个 u16，真机 MI MAX 2 实测 ~1050ms —— 全算在
    -- 「小场景→大地图」的等待里。而主地图一屏只看得见约 40 行。
    --
    -- 改成：`mmap.<layer>` 是**空表**，metatable 的 `__index` 在首次访问某格时
    -- 解出**该格所在的行块**（`MAIN_ROW_CHUNK` 行），填进表里再返回。
    -- 之后所有访问都命中已填的真值 —— 热路径仍然是「一次表索引」。
    --
    -- ⚠️ **必须 `pairs` 已填内容时跳过洞**：`MAIN_LAYERS` 被 `setTile` 直接写，
    -- 懒表也要能接受写入（写过的格就是真值，不再触发 __index）。
    mmap.earth    = lazyLayer(earthFile,    mainW, mainH)
    mmap.surface  = lazyLayer(surfaceFile,  mainW, mainH)
    mmap.building = lazyLayer(buildingFile, mainW, mainH)
    mmap.buildx   = lazyLayer(buildXFile,   mainW, mainH)
    mmap.buildy   = lazyLayer(buildYFile,   mainW, mainH)

    -- 同步热路径数组（0-based = flag 值）
    MAIN_LAYERS[0] = mmap.earth
    MAIN_LAYERS[1] = mmap.surface
    MAIN_LAYERS[2] = mmap.building
    MAIN_LAYERS[3] = mmap.buildx
    MAIN_LAYERS[4] = mmap.buildy

    mainWarned = false
    logf("LoadMMap: %dx%d（每层 %d 元素）", mainW, mainH, size)
end

--- 主地图尺寸（非契约，impl/map.lua 用来把实际尺寸记进 shared）
-- @return table {w=, h=}
function M.getMainSize()
    return { w = mainW, h = mainH }
end

--- 读主地图瓦片（= `lib.GetMMap`）
--
-- flag 语义（与原版完全一致，不自造编号）：
--   0 earth / 1 surface / 2 building / 3 buildx / 4 buildy
--
-- **返回值是 0 而不是 -1**：engine_api.lua:535 的注释写「-1 = 越界」，
-- 但 lib_love.GetMMap 越界时返回的是 **0**（`lib_love.lua:548-551`），
-- 且 script 层大量 `if v ~= 0` 判断依赖这个 0。以实现在跑的语义为准。
--
-- @param x, y number
-- @param layer number 0..4
-- @return number
function M.getTile(x, y, layer)
    -- **热路径**：主地图一帧调 31905 次（4416 次绘制 × 平均 7 次查表），
    -- 实测这一处占一帧的 13 ms。原实现在每次调用里做了：
    --   · `type(layer) ~= "number"` 与三层比较
    --   · `mainLayer(layer)` 又一次查 `MAIN_KEYS` 表再查 `mmap`
    --   · 越界时 `logf`（内部 `pcall(string.format)` + `tostring` ×3 + 再 pcall 转发）
    --
    -- 优化：**把合法路径压到最少的表操作**，异常路径保持原样（日志照打）。
    --
    -- 语义逐条对齐原实现：
    --   越界 → 0 + 日志；layer 非法 → 0 + 日志；未载入 → 0 + 一次性日志。
    local tbl = MAIN_LAYERS[layer]        -- 预建的 0-based 数组，非法 layer 直接 nil
    if tbl ~= nil and x >= 0 and x < mainW and y >= 0 and y < mainH then
        local v = tbl[y * mainW + x + 1]
        if v == nil then return 0 end
        return v
    end

    -- ---- 以下是异常路径（保持与原实现完全一致的日志与返回值）----
    if x < 0 or x >= mainW or y < 0 or y >= mainH then
        -- 与原版同一条判据（`GetMMapOffset`）；日志里的 flag 是 **1 基**
        -- （原版先把 flag 加 1 再打日志），照搬以免日志对不上号。
        logf("GetMMap error: data out of range! x=%s,y=%s,flag=%s",
            tostring(x), tostring(y), flagText(layer))
        return 0
    end
    if type(layer) ~= "number" or layer < 0 or layer > 4 then
        -- 加固：原版会在 `mmap[mmap_keys[flag]]` 上索引 nil 直接崩。
        logf("GetMMap error: invalid layer! x=%s,y=%s,flag=%s",
            tostring(x), tostring(y), flagText(layer))
        return 0
    end
    -- 走到这里说明 layer 合法但 tbl 是 nil = 主地图尚未载入
    if not mainWarned then
        mainWarned = true
        logLine("GetMMap: 主地图尚未载入（loadMain 之前被调用），按 0 返回")
    end
    return 0
end

--- 写主地图瓦片（= `lib.SetMMap`，经 JY_SetMMap 暴露）
--
-- **消费者**：`framework/map_render.lua` 的 `buildingSort` —— 它把主角/船
-- 临时写进建筑层参与深度排序，排完立刻恢复原值。所以这里**不需要**做
-- 任何脏标记 / 写盘：写的是内存里的同一张表。
--
-- 越界返回 0（与 lib_love.SetMMap 一致：它是 `return 0`，不是 no-op 返回 nil）。
--
-- @param x, y number
-- @param layer number 0..4
-- @param value number
-- @return number|nil 越界返回 0；成功无返回
function M.setTile(x, y, layer, value)
    if x < 0 or x >= mainW or y < 0 or y >= mainH then
        logf("SetMMap error: data out of range! x=%s,y=%s,flag=%s",
            tostring(x), tostring(y), flagText(layer))
        return 0
    end
    if type(layer) ~= "number" or layer < 0 or layer > 4 then
        logf("SetMMap error: invalid layer! x=%s,y=%s,flag=%s",
            tostring(x), tostring(y), flagText(layer))
        return 0
    end

    local tbl = mainLayer(layer)
    if tbl == nil then
        if not mainWarned then
            mainWarned = true
            logLine("SetMMap: 主地图尚未载入（loadMain 之前被调用），写入被忽略")
        end
        return 0
    end

    tbl[y * mainW + x + 1] = value
end

--- 卸载主地图（= `lib.UnloadMMap`）
--
-- 只清 5 张表，**保留 mainW/mainH**：原版的边界判据来自 CC.MWidth/MHeight，
-- 卸载不会让它们变 0；保留尺寸使卸载后仍走「范围内 → 未载入 → 0」这条
-- 稳定路径，而不是把所有坐标都判成越界再刷日志。
function M.unload()
    for i = 1, #MAIN_KEYS do
        mmap[MAIN_KEYS[i]] = nil
    end
    -- 热路径数组也要清：否则 getTile 会继续读已卸载的旧表
    for i = 0, 4 do MAIN_LAYERS[i] = nil end
    mainWarned = false
end

-- ---------------------------------------------------------------------------
-- 场景地图 S* / D*（lib_love.lua:693-805）
-- ---------------------------------------------------------------------------

-- S 数组：按「场景 × 6 层 × 宽 × 高」排布；D 数组：按「场景 × D_Num1 × D_Num2」。
local sceneW, sceneH = 0, 0
local sceneNum = 0          -- 原 S_Num
local smap = {}             -- 场景 S 数据
-- 每个场景 D 的个数 / 每个 D 的数据个数（原 D_Num1 / D_Num2）。
-- **不能叫 dNum1/dNum2**：loadScene 的形参同名，会让模块级变量永远保持 0，
-- 表现为「D 数组读写索引全错位 + saveScene 写出 0 个元素」——实测踩过。
local dCnt1, dCnt2 = 0, 0
local dmap = {}             -- 场景 D 数据

--- 载入场景地图 S* 与事件数据 D*
--
-- 与 `lib_love.LoadSMap` 逐字一致：
--   s_size = S_XMax * S_YMax * 6 * S_Num
--   d_size = D_Num1 * D_Num2 * S_Num
-- 两者都是**一次性全量读入**（原版的 TODO「部分读取 S 文件」至今没做）。
--
-- `tmpFile` 参数**原版就未使用**（`lib_love.lua:711` 的 TODO 之下直接忽略
-- 了 tmpfilename）—— 保留在签名里只为与契约对齐。
--
-- @param sFile, tmpFile string
-- @param num number 场景数
-- @param width, height number 场景尺寸
-- @param dFile string
-- @param dNum1, dNum2 number
--- 场景 S 层的按场景懒加载表
--
-- `smap` 的下标是 `sceneW*sceneH*(sceneId*6+layer) + y*sceneW + x + 1`，
-- 所以「一个场景」对应**连续的一段**，可以整段 seek 读取。
--
-- @return table 空表 + __index
local function lazySceneSmap(filename, w, h, num)
    local tbl = {}
    local loaded = {}
    local perScene = w * h * 6
    local count = perScene * num
    return setmetatable(tbl, {
        __index = function(t, k)
            if type(k) ~= "number" or k < 1 or k > count then return 0 end
            local si = math.floor((k - 1) / perScene)
            if not loaded[si] then
                loaded[si] = true
                local chunk = loadTable16(filename, perScene, si * perScene * 2)
                local base = si * perScene
                for i = 1, perScene do t[base + i] = chunk[i] or 0 end
            end
            local v = rawget(t, k)
            if v == nil then return 0 end
            return v
        end,
    })
end

function M.loadScene(sFile, tmpFile, num, width, height, dFile, dNum1, dNum2)
    sceneW = dimOf(width, "SWidth")
    sceneH = dimOf(height, "SHeight")
    sceneNum = math.floor(tonumber(num) or 0)

    -- **按场景懒加载**（2026-12-08，同 loadMain 的按行块方案）
    --
    -- 原来一次解 `sceneW × sceneH × 6 层 × sceneNum` = 64×64×6×84 = **206 万个 u16**，
    -- 真机 MI MAX 2 实测 ~1600ms，全部算在「新开始→属性菜单」的等待里。
    -- 但其实一次只用**一个**场景（开局是场景 70）—— 84 个场景里 83 个是白解的。
    --
    -- `lazySceneSmap` 返回空表 + `__index`：首次读到某场景的某格时，
    -- 把**该场景的 6 层全解出来**（一个场景 64×64×6 = 24576 个 u16，约 19ms），
    -- 此后该场景的所有访问都命中真值。
    smap = lazySceneSmap(sFile, sceneW, sceneH, sceneNum)

    -- D 的尺寸参数必须**先赋值再算 d_size**：原版顺序如此（`lib_love.lua:716-721`），
    -- 而且 D 的索引公式用的就是这两个数，写反会让事件数据整体错位。
    local n1 = math.floor(tonumber(dNum1) or 0)
    local n2 = math.floor(tonumber(dNum2) or 0)
    dCnt1, dCnt2 = n1, n2
    dmap = loadTable16(dFile, dCnt1 * dCnt2 * sceneNum)

    logf("LoadSMap: %dx%d, %d 个场景（S=%d 元素, D=%d 元素）",
        sceneW, sceneH, sceneNum, sceneW * sceneH * 6 * sceneNum,
        dCnt1 * dCnt2 * sceneNum)
end

--- 保存场景地图 S* 与 D*（= `lib.SaveSMap`）
--
-- 写的是**内存里被改过的同一张表** —— script 层通过 `setSceneTile` /
-- `setSceneEventData` 改事件、`JY.SceneNum` 之后 SaveRecord 调本函数落盘。
--
-- @param sFile, dFile string
function M.saveScene(sFile, dFile)
    logLine("SaveSMap: start")

    if smap == nil then
        logLine("SaveSMap: smap is nil, returning")
        return
    end
    local sSize = sceneW * sceneH * 6 * sceneNum
    logf("SaveSMap: saving %d elements to %s", sSize, tostring(sFile))
    saveTable16(smap, sFile, sSize)

    if dmap == nil then
        logLine("SaveSMap: dmap is nil, returning")
        return
    end
    local dSize = dCnt1 * dCnt2 * sceneNum
    logf("SaveSMap: saving %d elements to %s", dSize, tostring(dFile))
    saveTable16(dmap, dFile, dSize)
    logLine("SaveSMap: complete")
end

--- 取场景尺寸（原版 S_XMax/S_YMax 是 local，这里经契约暴露）
-- @return table {w=, h=}
function M.getSceneSize()
    return { w = sceneW, h = sceneH }
end

--- 读场景瓦片（= `lib.GetS`）
--
-- level 语义（6 层，与原版一致）：
--   0 地面 / 1 建筑 / 2 空中 / 3 事件编号 / 4 建筑高度修正 / 5 空中高度修正
--
-- **`sceneId < 0` 必须静默返回 0**：切场景过渡期 `JY.SubScene` 会是 -1，
-- 原版为此专门早退（`lib_love.lua:752-755` 注释「直接返回避免日志风暴」）。
-- 下面的越界分支则**照旧记日志**（原版如此），不要合并这两条。
--
-- @param sceneId number
-- @param x, y number
-- @param layer number 0..5
-- @return number
function M.getSceneTile(sceneId, x, y, layer)
    if sceneId < 0 then
        return 0
    end
    if sceneId >= sceneNum or x < 0 or x >= sceneW or y < 0 or y >= sceneH
        or layer < 0 or layer >= 6 then
        logf("GetS error: data out of range! id=%s,x=%s,y=%s,level=%s",
            tostring(sceneId), tostring(x), tostring(y), tostring(layer))
        return 0
    end

    local idx = sceneW * sceneH * (sceneId * 6 + layer) + y * sceneW + x + 1
    local v = smap[idx]
    if v == nil then return 0 end
    return v
end

--- 写场景瓦片（= `lib.SetS`）
--
-- 注意与 GetS 的**不对称**：这里 `id < 0` 也走越界分支（记日志 + 返回 0），
-- 因为原版 SetS 就是这么写的（`lib_love.lua:768`）。不要为了「对称」改掉。
--
-- @param sceneId number
-- @param x, y number
-- @param layer number 0..5
-- @param value number
-- @return number|nil 越界返回 0；成功无返回
function M.setSceneTile(sceneId, x, y, layer, value)
    if sceneId < 0 or sceneId >= sceneNum or x < 0 or x >= sceneW
        or y < 0 or y >= sceneH or layer < 0 or layer >= 6 then
        logf("SetS error: data out of range! id=%s,x=%s,y=%s,level=%s",
            tostring(sceneId), tostring(x), tostring(y), tostring(layer))
        return 0
    end

    local idx = sceneW * sceneH * (sceneId * 6 + layer) + y * sceneW + x + 1
    smap[idx] = value
end

--- 读场景事件字段（= `lib.GetD`）
--
-- **不是地图瓦片**：D 存「每个场景 tile 上挂了什么事件」，
-- `id` 是场景内事件序号、`i` 是字段号（0..10，脚本实际用到 0..10）。
--
-- **原版不检查 id / i 的范围**（只查 Sceneid），照搬：越界的 id 会读到
-- 相邻场景的数据。这不是「可修的小毛病」—— 事件脚本（1018 个）里
-- 存在依赖这一行为读取「下一段连续数组」的写法，改了会静默改变事件内容。
--
-- @param sceneId number
-- @param eventId number
-- @param field number
-- @return number
function M.getSceneEventData(sceneId, eventId, field)
    if sceneId < 0 then
        return 0
    end
    if sceneId >= sceneNum then
        -- 原版日志文案就是 "GetD error"，SetD 里也复用了这句话
        -- （`lib_love.lua:783/798`），保留原文以便新旧日志可以逐行对照。
        logf("GetD error: sceneid=%s out of range!", tostring(sceneId))
        return 0
    end

    local idx = dCnt1 * dCnt2 * sceneId + eventId * dCnt2 + field + 1
    local v = dmap[idx]
    if v == nil then return 0 end
    return v
end

--- 写场景事件字段（= `lib.SetD`）
-- @param sceneId number
-- @param eventId number
-- @param field number
-- @param value number
-- @return number|nil 越界返回 0；成功无返回
function M.setSceneEventData(sceneId, eventId, field, value)
    if sceneId < 0 then
        return 0
    end
    if sceneId >= sceneNum then
        logf("GetD error: sceneid=%s out of range!", tostring(sceneId))
        return 0
    end

    local idx = dCnt1 * dCnt2 * sceneId + eventId * dCnt2 + field + 1
    dmap[idx] = value
end

-- ---------------------------------------------------------------------------
-- 战斗地图（lib_love.lua:808-881）
-- ---------------------------------------------------------------------------

-- 6 层：0 地面 / 1 建筑 / 2 战斗人编号 / 3 可移动范围 / 4 命中效果 / 5 战斗人贴图
local battleW, battleH = 0, 0
local battleNum = 0   -- 原 War_Num（应为 6）
local warmap = {}
local battleDrawCells
local battleDrawCellsDirty = true
-- **格子集合版本**（2026-12-09）：只在角色落到**新格子**时递增。
--
-- 与 battleDrawCellsPicDirty（只刷已有格）区分开：那个每帧都变，
-- 不能进 AnimSplit.key（会让武功动画永续捕获 32fps）；
-- 这个只在格子集合真的变了才变，进 key 是正确且廉价的。
local battleCellSetVersion = 0
-- 层2（人物编号）/层5（人物贴图/姿态）变化时置位：格子的几何（x/y/建筑/效果）
-- 不变，只需就地刷新 fighter/picture，免去全图扫描 + 排序。
-- 武功动画每帧 WarSetPerson() 会清层2/5 再写回同一批格子 —— 走快路径后
-- 从 ~6ms/帧的全量重建+排序降到 ~0.05ms/帧的原地刷新。
local battleDrawCellsPicDirty = false
-- **具体脏格列表**（2026-12-06 真机定位）
--
-- 层2/5 写入原先只置一个全局 `battleDrawCellsPicDirty`，导致
-- `getBattleDrawCells()` 每次遍历**全部 3900+ 格**刷新 fighter/picture。
-- 而 `WarSetPerson()` 每帧只写参战者那么几个格子 —— 武功动画期间
-- 这个全表刷新实测占 6~10ms/帧（分段计时 [ovl] 那段的全部分量）。
--
-- 记下**具体**脏掉的格子，只刷它们。
local battleDirtyPicCells = {}
-- 稀疏格索引：格子键 (y*battleW+x) → cell 对象，全量重建时一并建好，
-- 供 setBattleTile 判断「层2/5 写入是否落在已有格」决定是否可走快路径。
local battleDrawCellIndex

--- 读 .idx 里第 mapId 张地图的起始字节偏移
--
-- 与 `lib_love.LoadWarMap` 的读法逐字一致：idx 是 4 字节小端无符号偏移表，
-- 第 mapId 张的偏移在 `4*(mapId-1)` 处。mapId==0 时调用方直接取 0，
-- 不读 idx（原版如此，见 `lib_love.lua:837-844`）。
--
-- @param idxFile string
-- @param mapId number > 0
-- @return number|nil 失败时 nil（调用方按 0 处理）
local function readIdxOffset(idxFile, mapId)
    local f = openRead(idxFile)
    if not f then
        -- 原版会在这里崩（f 为 nil 直接 :seek）。地图读不到时用 0 偏移
        -- 读到的多半也是错的，但至少能进游戏并留下明确日志。
        logf("LoadWarMap: 打不开 %s，idx 偏移按 0 处理", tostring(idxFile))
        return nil
    end

    local seekOk = pcall(f.seek, f, "set", 4 * (mapId - 1))
    local bytes = nil
    if seekOk then
        local readOk, s = pcall(f.read, f, 4)
        if readOk and type(s) == "string" and #s >= 4 then
            bytes = s
        end
    end
    pcall(f.close, f)

    if bytes == nil then
        logf("LoadWarMap: %s 读 4 字节偏移失败 (mapid=%s)，按 0 处理",
            tostring(idxFile), tostring(mapId))
        return nil
    end

    local B = Byte()
    if not B or type(B.byte2uintl) ~= "function" then
        logf("LoadWarMap: Byte.byte2uintl 不可用，idx 偏移按 0 处理")
        return nil
    end
    local b1, b2, b3, b4 = bytes:byte(1, 4)
    return B.byte2uintl(b1, b2, b3, b4)
end

--- 载入战斗地图（= `lib.LoadWarMap`）
--
-- @param idxFile, grpFile string
-- @param mapId number 地图编号（0 = 从文件头读）
-- @param num number 层数（应为 6）
-- @param width, height number
function M.loadBattle(idxFile, grpFile, mapId, num, width, height)
    battleW = dimOf(width, "WarWidth")
    battleH = dimOf(height, "WarHeight")
    battleNum = math.floor(tonumber(num) or 0)

    local size = battleW * battleH * battleNum

    -- 偏移必须是**字节偏移**（不是元素偏移）：原版直接把 p 传给
    -- LoadToTable16 的 seekPos（`lib_love.lua:846`）。
    local offset = 0
    local id = tonumber(mapId) or 0
    if id ~= 0 then
        offset = readIdxOffset(idxFile, id) or 0
    end

    warmap = loadTable16(grpFile, size, offset)
    battleDrawCellsDirty = true
    battleDrawCellIndex = nil
    battleDrawCellsPicDirty = false
    logf("LoadWarMap: mapid=%s %dx%d x %d 层（%d 元素，偏移 %d）",
        tostring(mapId), battleW, battleH, battleNum, size, offset)
end

--- 取战斗地图尺寸
-- @return table {w=, h=}
--- 战斗格子集合版本（非契约）：角色落到新格子时递增
-- @return number
function M.getBattleCellSetVersion()
    return battleCellSetVersion
end

function M.getBattleSize()
    return { w = battleW, h = battleH }
end

--- 读战斗地图瓦片（= `lib.GetWarMap`）
-- @param x, y number
-- @param layer number 0..5
-- @return number 越界 = 0
function M.getBattleTile(x, y, layer)
    if x < 0 or x >= battleW or y < 0 or y >= battleH
        or layer < 0 or layer >= 6 then
        logf("GetWarMap error: data out of range! x=%s,y=%s,level=%s",
            tostring(x), tostring(y), tostring(layer))
        return 0
    end

    local idx = battleW * battleH * layer + y * battleW + x + 1
    local v = warmap[idx]
    if v == nil then return 0 end
    return v
end

--- 返回建筑、人物和武功效果的非空格，按原等距循环顺序排列。
-- 调用方只读；瓦片变化后下一次调用会重建。
function M.getBattleDrawCells()
    if not battleDrawCellsDirty then
        if battleDrawCellsPicDirty and battleDrawCells then
            local area = battleW * battleH
            if #battleDirtyPicCells > 0 then
                -- **只刷脏格**（见 battleDirtyPicCells 的注释）
                for k = 1, #battleDirtyPicCells do
                    local cell = battleDirtyPicCells[k]
                    local base = cell.y * battleW + cell.x + 1
                    cell.fighter = warmap[area * 2 + base] or -1
                    cell.picture = warmap[area * 5 + base] or -1
                end
                battleDirtyPicCells = {}
            else
                -- 兜底：没有具体列表（老路径/测试桩）时仍走全表
                for _, cell in ipairs(battleDrawCells) do
                    local base = cell.y * battleW + cell.x + 1
                    cell.fighter = warmap[area * 2 + base] or -1
                    cell.picture = warmap[area * 5 + base] or -1
                end
            end
            battleDrawCellsPicDirty = false
        end
        return battleDrawCells or {}
    end
    local cells = {}
    local index = {}
    local area = battleW * battleH
    for y = 0, battleH - 1 do
        for x = 0, battleW - 1 do
            local base = y * battleW + x + 1
            local building = warmap[area + base] or 0
            local fighter = warmap[area * 2 + base] or 0
            local effect = warmap[area * 4 + base] or 0
            local picture = warmap[area * 5 + base] or 0
            local person = fighter >= 0 and picture >= 0
            if building > 0 or person or effect > 0 then
                local cell = { x = x, y = y, building = building,
                    fighter = fighter, picture = picture, effect = effect }
                cells[#cells + 1] = cell
                index[y * battleW + x] = cell
            end
        end
    end
    table.sort(cells, function(a, b)
        local asum, bsum = a.x + a.y, b.x + b.y
        if asum == bsum then return a.x - a.y < b.x - b.y end
        return asum < bsum
    end)
    battleDrawCells = cells
    battleDrawCellIndex = index
    battleDrawCellsDirty = false
    battleDrawCellsPicDirty = false
    battleDirtyPicCells = {}
    return cells
end

--- 写战斗地图瓦片（= `lib.SetWarMap`）
--
-- 日志文案沿用原版的 "GetWarMap error"（`lib_love.lua:864` 就是这么写的），
-- 改掉会让跑过 20 年的日志检索脚本对不上，所以保留错字。
--
-- @param x, y number
-- @param layer number 0..5
-- @param value number
-- @return number|nil 越界返回 0；成功无返回
function M.setBattleTile(x, y, layer, value)
    if x < 0 or x >= battleW or y < 0 or y >= battleH
        or layer < 0 or layer >= 6 then
        logf("GetWarMap error: data out of range! x=%s,y=%s,level=%s",
            tostring(x), tostring(y), tostring(layer))
        return 0
    end

    local idx = battleW * battleH * layer + y * battleW + x + 1
    local old = warmap[idx]
    warmap[idx] = value
    if old == value then return end
    if layer == 2 or layer == 5 then
        -- 人物编号/贴图：落在已有稀疏格上只需就地刷新 fighter/picture；
        -- 新格子（人物换位到空格）才触发全量重建+排序。
        local cell = battleDrawCellIndex and battleDrawCellIndex[y * battleW + x]
        if cell then
            battleDrawCellsPicDirty = true
            battleDirtyPicCells[#battleDirtyPicCells + 1] = cell
        else
            battleDrawCellsDirty = true
            -- **角色落到新格子**（真正改变「哪些格是动态格」）
            -- AnimSplit 的 isDyn 用「格子 == 当前镜头」判定，换格后失效 ——
            -- 必须让 AnimSplit 的 key 变（见 map.lua 的 battleCellSetVersion）。
            battleCellSetVersion = battleCellSetVersion + 1
        end
    elseif layer == 1 or layer == 4 then
        battleDrawCellsDirty = true
    end
end

--- 把战斗地图某一层整层填成给定值（= `lib.CleanWarMap`）
--
-- **原版不检查 layer 范围**（只有 0..5 合法，传 6 会写进数组尾部之外，
-- Lua 表不越界报错，只是写出一段「幽灵数据」）。照搬：战斗流程每回合
-- 都会调 `CleanWarMap(3, 0)` / `CleanWarMap(4, 0)`，改判据反而要重测流程。
--
-- @param layer number 0..5
-- @param value number
function M.clearBattleTile(layer, value)
    if warmap == nil then return end
    local idx = battleW * battleH * layer + 1
    for _ = 1, battleW * battleH do
        warmap[idx] = value
        idx = idx + 1
    end
    if layer == 2 or layer == 5 then
        -- 清层2/5 只改已有格的 fighter/picture 值，格子集合（建筑/效果）不变：
        -- 变空的格子由 drawBattlePart 的 visible 判定跳过即可。
        -- 武功动画每帧 WarSetPerson() 都清层2/5，走快路径避免全量重建+排序。
        -- 真正的「人物换位到新格」由紧随其后的 setBattleTile 发现并置全量脏。
        battleDrawCellsPicDirty = true
    elseif layer == 1 or layer == 4 then
        battleDrawCellsDirty = true
    end
end

return M
