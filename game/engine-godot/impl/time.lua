-- impl/time.lua
-- time 模块（4 个契约）
--
-- 契约（engine-love2d/engine_api.lua 的 time 段）：
--   time.sleep(millis)        等待指定毫秒（@yieldable）
--   time.getTime()            当前毫秒（**单调**，进程启动起算）
--   time.getTimeSeconds()     当前秒（单调，与 update(dt) 同单位）
--   time.formatNow(fmt)       本地墙上时间格式化
--
-- ## 为什么 getTime 用 Time:get_ticks_msec()
--
--   契约要求「毫秒、单调」。Godot 的 `Time:get_ticks_msec()` 是**进程启动
--   起算的毫秒**，与 LÖVE 版（lib_love 的 GetTime = timer 秒数 × 1000）
--   语义完全一致。**不能**换成 `Time:get_unix_time_from_system()`：那是墙上
--   时间，系统时钟被 NTP 校准或用户改时间时会**倒退**，而
--   framework/coroutine_scheduler 的 deadline、防连按、动画计时全都依赖
--   「只增不减」——倒退会让 deadline 永远不到（协程永不恢复）或立刻全到。
--
--   `getTimeSeconds()` 必须由 getTime()/1000 得到（不另取一个时钟），否则
--   脚本层 `GetTime()`（毫秒）与调度器 `waitForTime`（秒）来自两个源，
--   deadline 判定会出现毫秒级漂移。
--
-- ## 为什么 sleep 在非协程环境「不睡」
--
--   Godot 的 `OS.delay_msec(n)` 会**阻塞主线程**：渲染、输入、音频全部停住。
--   而 time.sleep 的调用方（`WaitFrame` / `instruct_*` 的帧率控制）大量
--   位于事件协程里（`EventExecuteCoroutine` → `oldCallEventCoroutine`）。
--   LÖVE 版直接阻塞（lib_love 的 Delay = timer.sleep），实测一次 101ms，
--   画面就冻结 101ms —— 在 Godot 上这是不可接受的。
--
--   所以本实现的分支是：
--     · 在 Lua 协程里 → 把执行权让给 framework 的协程调度器
--       （`CoroutineScheduler:waitForTime` 维护 deadline，到点才 resume）；
--       调度器不可用时退化为 `coroutine.yield("time")`（调度器每帧恢复
--       waitingFor ~= "key"/"action" 的协程，仍是非阻塞的）。
--     · 不在协程里 → **立即返回**并记日志。
--       阻塞主线程 = 冻结游戏；少睡一次最多让某处逻辑快一帧，
--       两害相权取轻。日志是让这个降级**可见**（不静默改变语义）。

-- 装配约定兼容（与 impl/audio.lua / impl/input.lua 同一套，两种都支持）：
--   约定 A：`loadfile(path)(Bridge, shared)`  → 参数就在 vararg
--           （engine_godot.lua 当前采用，见其文件头「为什么用 loadfile」）
--   约定 B：`require(path)` 先拿到表，再 `(Bridge, shared)` 调用
--           （测试桩 / 其他装配方可能这么装，IMPL_CONTRACT.md 要求兼容）
--
-- **为什么不能只写 `local Bridge, shared = ...`**：约定 B 下 require 那一刻
-- 没有实参，Lua 会把**模块名字符串**塞进 vararg（实测：得到
-- "engine-godot.impl.time" + 文件路径）。于是 Bridge 成了一个 string，
-- 所有 `Bridge.xxx()` 静默失效、退回兜底分支 —— 模块「加载成功」但逻辑全走
-- 错分支，堆栈还全指向 impl 内部，极难定位。
-- 所以把模块体包进 build()，两种装配方式都能拿到真的 Bridge / shared。

local A, B = ...

local function build(Bridge, shared)
    if type(shared) ~= "table" then
        shared = {}
    end

    local M = {}

    -- ---------------------------------------------------------------------------
    -- 日志（本模块不依赖 impl/misc 的 debug 模块，避免模块间 require）
    -- ---------------------------------------------------------------------------

    --- 引擎内部日志：优先走契约（宿主/测试可观察），缺失时退回 print
    local function log(...)
        local api = rawget(_G, "EngineAPI")
        local dbg = api and api.debug
        if dbg and type(dbg.log) == "function" then
            pcall(dbg.log, ...)
            return
        end
        local n = select("#", ...)
        local parts = {}
        for i = 1, n do
            parts[i] = tostring((select(i, ...)))
        end
        print(table.concat(parts, "\t"))
    end

    -- ---------------------------------------------------------------------------
    -- 协程检测（Lua 5.1 / 5.4 兼容）
    -- ---------------------------------------------------------------------------

    --- 当前是否运行在一个**可 yield** 的协程里
    --
    -- 版本差异（必须在 5.1 与 5.4 都能判对）：
    --   Lua 5.1（PUC）   coroutine.running() 主线程返回 nil
    --   LuaJIT / 5.2+    coroutine.running() 主线程返回 thread + ismain=true
    --   Lua 5.3+         还有 coroutine.isyieldable()，语义最直接
    --
    -- 只判 `coroutine.running() ~= nil` 在 LuaJIT 上会把**主线程**误判成协程
    -- （实测依据见 engine-love2d 的 coroutine.isRunning 注释），所以必须
    -- 优先用 isyieldable，其次用 ismain 排除主线程。
    -- @return boolean
    local function inCoroutine()
        if type(coroutine.isyieldable) == "function" then
            local ok, y = pcall(coroutine.isyieldable)
            return ok and y == true
        end

        local co, ismain = coroutine.running()
        if co == nil then
            return false
        end
        if ismain == true then
            return false
        end
        return true
    end

    -- ---------------------------------------------------------------------------
    -- 单调时间
    -- ---------------------------------------------------------------------------

    --- 取 Godot 的进程启动毫秒数；绑定缺失时退回 os.clock
    -- @return number
    local function monotonicMs()
        local t = Bridge.global("Time")
        if t then
            -- **静态/单例方法必须用 `:`**：实测 `Image.create_from_data(...)`
            -- 这种点调用会报 "received nil for 'self' argument"。
            local ok, ms = pcall(function()
                return t:get_ticks_msec()
            end)
            if ok and type(ms) == "number" then
                return ms
            end
        end

        -- 离线单测 / 无 Time 绑定的极简宿主：os.clock 也是单调的（进程 CPU 时间），
        -- 只是精度与「墙钟流逝」不完全一致，作为兜底足够。
        if type(os) == "table" and type(os.clock) == "function" then
            return os.clock() * 1000
        end
        return 0
    end

    --- 等待指定毫秒（@yieldable，**不阻塞主线程**）
    -- @param millis number 毫秒
    function M.sleep(millis)
        millis = tonumber(millis) or 0
        if millis <= 0 then
            return
        end

        if not inCoroutine() then
            -- 非协程上下文：不能 yield，也不能阻塞主线程。
            -- 记日志后立即返回（见文件头「为什么 sleep 在非协程环境不睡」）。
            --
            -- 用 %s + math.floor 而不是 %d：Lua 5.3+ 的 %d 遇到 16.67 这样的
            -- 非整数会抛 "number has no integer representation"（实测 Lua 5.5），
            -- 而调用方传进来的常是帧时间差这种浮点毫秒 —— 日志不该成为崩溃源。
            log(string.format(
                "time.sleep: 在非协程上下文请求等待 %sms，已跳过（阻塞主线程会冻结游戏）",
                tostring(math.floor(millis))))
            return
        end

        -- ① 优先交给 framework 的调度器：只有它知道 deadline，
        --    单纯的 yield("time") 会在**下一帧**就恢复（等于没睡）。
        local okCS, CS = pcall(require, "framework.coroutine_scheduler")
        if okCS and type(CS) == "table" and type(CS.getInstance) == "function" then
            local okInst, scheduler = pcall(CS.getInstance)
            if okInst and type(scheduler) == "table"
                and type(scheduler.isInCoroutine) == "function" then
                local okIn, managed = pcall(scheduler.isInCoroutine, scheduler)
                if okIn and managed then
                    -- 单位换算：契约是毫秒，waitForTime 收秒（与 update(dt) 同单位）
                    scheduler:waitForTime(millis / 1000)
                    return
                end
            end
        end

        -- ② 协程存在但不归调度器管（例如外部直接 coroutine.create 的脚本）：
        --    退回原生 yield("time")。调度器 update 会恢复 waitingFor ~= key/action
        --    的协程，因此仍然是非阻塞的（只是可能比请求的时长早恢复）。
        coroutine.yield("time")
    end

    --- 当前时间（毫秒，单调）
    -- @return number
    function M.getTime()
        return monotonicMs()
    end

    --- 当前时间（秒，单调）——**由 getTime 派生**，保证两套单位同源
    -- @return number
    function M.getTimeSeconds()
        return M.getTime() / 1000
    end

    -- ---------------------------------------------------------------------------
    -- 本地墙上时间（存档时间戳 / 日志时间戳）
    -- ---------------------------------------------------------------------------

    --- 用 Godot 的日期字典实现 os.date 的常用子集（os 库缺失时的兜底）
    --
    -- 只支持 %Y %y %m %d %H %M %S %% —— 这正是 framework 里用到的全部
    -- （framework/clock.lua 的默认格式 "%Y-%m-%d %H:%M" 与日志的 "%H:%M:%S"）。
    -- 其余指令原样保留，不假装支持。
    -- @param d table Godot Time.get_datetime_dict_from_system() 的返回值
    -- @param fmt string
    -- @return string
    local function formatFromDict(d, fmt)
        local function num(v)
            return math.floor(tonumber(v) or 0)
        end
        local map = {
            Y = function() return string.format("%04d", num(d.year)) end,
            y = function() return string.format("%02d", num(d.year) % 100) end,
            m = function() return string.format("%02d", num(d.month)) end,
            d = function() return string.format("%02d", num(d.day)) end,
            H = function() return string.format("%02d", num(d.hour)) end,
            M = function() return string.format("%02d", num(d.minute)) end,
            S = function() return string.format("%02d", num(d.second)) end,
        }

        local ok, s = pcall(string.gsub, fmt, "%%([%%YymdHMS])", function(tok)
            if tok == "%" then
                return "%"
            end
            local f = map[tok]
            if not f then
                return "%" .. tok
            end
            return f()
        end)
        if ok and type(s) == "string" then
            return s
        end
        return ""
    end

    --- 取「本地墙上时间」并格式化（**不是**单调时间）
    --
    -- 契约要求：任何实现都不得抛错；无法产出时返回 ""，调用方按「无时间戳」降级。
    -- @param fmt string|nil os.date 风格格式串，默认 "%Y-%m-%d %H:%M"
    -- @return string
    function M.formatNow(fmt)
        fmt = fmt or "%Y-%m-%d %H:%M"
        if type(fmt) ~= "string" then
            fmt = "%Y-%m-%d %H:%M"
        end

        -- ① Lua 的 os.date（lua-gdextension 默认打开全部标准库，通常可用）
        if type(os) == "table" and type(os.date) == "function" then
            local ok, s = pcall(os.date, fmt)
            if ok and type(s) == "string" and s ~= "" then
                return s
            end
        end

        -- ② os 库被裁剪（移动端精简构建）时走 Godot 的 Time 单例。
        --    这是「引擎能力」，比拿单调毫秒硬算 Y-M-D 正确得多
        --    （后者会得到 1970-01-01 这种假日期）。
        local t = Bridge.global("Time")
        if t then
            local ok, d = pcall(function()
                return t:get_datetime_dict_from_system()
            end)
            if ok and type(d) == "table" then
                local s = formatFromDict(d, fmt)
                if s ~= "" then
                    return s
                end
            end
        end

        -- ③ 都不可用：无时间戳，而不是崩
        return ""
    end

    return M
end

-- ---------------------------------------------------------------------------
-- 装配（两种约定都支持）
-- ---------------------------------------------------------------------------
if type(A) == "table" then
    -- 约定 A：本文件被 loadfile(path)(Bridge, shared) 调用，参数已在 A / B
    return build(A, B)
end

-- 约定 B：require(path) 返回可调用表，engine_godot.lua 的 (Bridge, shared) 触发 build
return setmetatable({}, {
    __call = function(_, bridge, shared)
        return build(bridge, shared)
    end,
})
