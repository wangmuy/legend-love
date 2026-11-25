-- impl/script.lua
-- script 模块（1 个契约）
--
-- 契约（engine_api.lua）：
--   script.load(path) → chunk | nil, err
--
-- 调用链：framework/script_loader.lua → EngineAPI.script.load(已做 MOD 解析的路径)
--   未激活 MOD 时传的是 "script/jymain.lua" / "script/oldevent/xxx.lua" 这类
--   **相对 game/ 的路径**；激活 MOD 时是 "mods/<slug>/script/..."。
--
-- ===========================================================================
-- 为什么 Godot 上只需要 loadfile(resolvePath(path))
-- ===========================================================================
--
-- lua-gdextension 把 LuaState 的 require/loadfile 路径基准 patch 到了 res://，
-- 也就是说：
--   · "script/jymain.lua"        → 实际打开 res://script/jymain.lua
--   · "mods/x/script/y.lua"      → 必须 user://mods/x/script/y.lua
-- 所以本模块唯一要做的事就是**把前缀写清楚**（与 impl/file.lua 完全相同的规则：
-- save/ 与 mods/ → user://，其余 → res://），然后交给 loadfile。patched loadfile
-- 认 res:// / user:// 前缀，也认裸相对路径（按 res:// 解析）。
--
-- ===========================================================================
-- 与 LÖVE 实现的差异（**故意不做**的兜底）
-- ===========================================================================
--
-- LÖVE 版有三级兜底：
--   ① filesystem.load(path)
--   ② filesystem.load("game/" .. path)          ← "game/" 前缀
--   ③ loadfile(path) or loadfile("game/" .. path)
-- 那个 "game/" 前缀是 **LÖVE 的目录结构遗留**：LÖVE 的挂载根是仓库根
-- （含 game/ 子目录），而 LÖVE 的写目录又把 game/ 当相对根。
-- Godot 的 res:// 已经**就是** game/（见 project.godot 的注释：
-- "res:// 必须 = game/"），再拼 "game/" 会得到 res://game/script/... —— 不存在。
-- → Godot 版**不做** "game/" 兜底，也不做「先试 path 再试 game/path」的双重探测。
--
-- 另一个差异：MOD 路径不是由本模块解析的。MOD 优先/回退链在
-- framework/mod_data.lua（ScriptFile），本模块只负责「把路径变成 Godot 能打开的
-- 形态并加载」。

-- 装配约定兼容（与 impl/input.lua 同一套，两种都支持）：
--   约定 A（IMPL_CONTRACT.md）：loadfile(path)(Bridge, shared) → 参数在 vararg
--   约定 B（engine_godot.lua 现状）：require(path) 得到表，再 (Bridge, shared) 调用
--
-- 为什么不在文件顶层直接 `local Bridge, shared = ...`：engine_godot.lua 走的是
-- 约定 B —— require 那一刻还没有实参，Bridge 会是 nil，所有闭包静默捕获 nil，
-- 表现成「模块加载成功、一调就崩」，而且堆栈全指向 impl 内部，极难定位。
-- 所以把整个模块体包进 build()，两种装配方式都能拿到真的 Bridge/shared。
local A, B = ...

local function build(Bridge, shared)
    shared = shared or {}

    local M = {}

    -- ---------------------------------------------------------------------------
    -- 小工具
    -- ---------------------------------------------------------------------------

    local function log(msg)
        local api = rawget(_G, "EngineAPI")
        if type(api) == "table" and type(api.debug) == "table"
            and type(api.debug.log) == "function" then
            pcall(api.debug.log, msg)
            return
        end
        pcall(print, "[engine-godot/script] " .. tostring(msg))
    end

    --- 把 framework 的相对路径解析成 Godot 路径
    --
    -- 规则与 impl/file.lua 的 resolvePath **逐条相同**（save/ 与 mods/ → user://，
    -- 其余 → res://，已带前缀/绝对路径原样）。这里重复一份最小副本而不是共享：
    -- IMPL_CONTRACT 规定 impl 之间不得 require（会成环），而公共部分只有 15 行。
    -- 改动时两处要一起改。
    -- @param p string|nil
    -- @return string|nil
    local function resolvePath(p)
        if type(p) ~= "string" or p == "" then return p end
        local s = p:gsub("\\", "/"):gsub("^%./", "")
        if s:sub(1, 6) == "res://" or s:sub(1, 7) == "user://" then return s end
        if s:sub(1, 1) == "/" then return s end
        if s:match("^%a:/") then return s end
        local lower = s:lower()
        -- 注意裸目录名（"save" / "mods"）也要算可写：mod_data.EnsureSaveDir 会去掉
        -- 结尾斜杠后再传目录名（与 impl/file.lua 的 isWritableRoot 同一规则）。
        if lower == "save" or lower == "mods"
            or lower:sub(1, 5) == "save/" or lower:sub(1, 5) == "mods/" then
            return "user://" .. s
        end
        return "res://" .. s
    end

    M._resolvePath = resolvePath

    -- ---------------------------------------------------------------------------
    -- 加载兜底：直接读字节再 load
    --
    -- 什么时候需要：某些 lua-gdextension 版本（或宿主没 patch loadfile 的情况下）
    -- loadfile 只认**真实磁盘路径**，看不到 res:// / user:// 虚拟路径。
    -- 这时用 FileAccess 把源码读出来交给 `load`，语义完全等价（chunkname 用
    -- "@" .. path，让报错信息里出现可读的路径，与 loadfile 一致）。
    -- ---------------------------------------------------------------------------

    local function loadViaFileAccess(path)
        local F = Bridge.global("FileAccess")
        if F == nil then return nil, "no FileAccess" end

        local okOpen, f = pcall(function() return F:open(path, F.READ or 1) end)
        if not okOpen or f == nil then
            pcall(function() f = F.open(path, F.READ or 1) end)
        end
        if f == nil then return nil, "cannot open " .. path end

        local okLen, len = pcall(function() return f:get_length() end)
        if not okLen or type(len) ~= "number" then
            pcall(function() f:close() end)
            return nil, "cannot stat " .. path
        end
        local okBuf, pba = pcall(function() return f:get_buffer(len) end)
        pcall(function() f:close() end)
        if not okBuf or pba == nil then return nil, "cannot read " .. path end

        local okStr, src = pcall(Bridge.fromPBA, pba)
        if not okStr or type(src) ~= "string" then return nil, "cannot decode " .. path end

        -- 编译源码。两个方言都要照顾：
        --   Lua 5.1：load 只收**函数**，字符串得用 loadstring
        --   Lua 5.2+：loadstring 已删除（或只是兼容别名），load 收字符串
        -- 先试 loadstring（5.1 的原生能力），再试 load；两者都必须 pcall ——
        -- 5.1 下把字符串喂给 load 会直接抛错而不是返回 nil。
        -- 注意 pcall 失败时错误对象落在**第一个返回值**上，不是第二/第三个。
        local ls = rawget(_G, "loadstring")
        if type(ls) == "function" then
            local okS, chunk, err = pcall(ls, src, "@" .. path)
            if okS and chunk ~= nil then return chunk end
            if not okS then
                -- 语法错误：把**编译器的**信息带回去，而不是"打不开文件"
                return nil, tostring(chunk)
            end
            if chunk == nil and err ~= nil then return nil, tostring(err) end
        end

        local ld = rawget(_G, "load")
        if type(ld) == "function" then
            local okL, chunk, err = pcall(ld, src, "@" .. path)
            if okL and chunk ~= nil then return chunk end
            if not okL then return nil, tostring(chunk) end
            if err ~= nil then return nil, tostring(err) end
        end

        return nil, "no loader available"
    end

    -- ---------------------------------------------------------------------------
    -- 契约
    -- ---------------------------------------------------------------------------

    --- 加载 Lua 脚本文件（不执行；返回 chunk 供调用方决定何时跑）
    -- @param path string
    -- @return function|nil chunk
    -- @return string|nil err
    function M.load(path)
        if type(path) ~= "string" or path == "" then
            return nil, "script.load: bad path"
        end

        local rp = resolvePath(path)

        -- ① 第一选择：loadfile。lua-gdextension 已 patch 它，能认 res:// / user://。
        local ok, chunk, err = pcall(loadfile, rp)
        if ok and type(chunk) == "function" then
            return chunk
        end

        -- ② 兜底：读字节 + load（见上面注释）。只在 loadfile 不可用时走这里。
        local chunk2, err2 = loadViaFileAccess(rp)
        if type(chunk2) == "function" then
            return chunk2
        end

        -- ③ 最后再给「裸相对路径」一次机会：宿主若没 patch loadfile，
        --    进程 cwd 恰好是 game/ 时裸路径能打开。注意这里**不拼 "game/"**
        --    （理由见文件头：Godot 的 res:// 就是 game/，拼了必然 404）。
        if rp ~= path then
            local ok3, chunk3 = pcall(loadfile, path)
            if ok3 and type(chunk3) == "function" then
                return chunk3
            end
        end

        local msg = tostring(err2 or err or "unknown error")
        log("script.load failed: " .. tostring(path) .. " -> " .. rp .. " : " .. msg)
        return nil, msg
    end

    return M
end

if type(A) == "table" then
    return build(A, B)
end

-- 约定 B：返回可调用表，engine_godot 的 `(...)(Bridge, shared)` 会触发 build
return setmetatable({}, {
    __call = function(_, bridge, shared)
        return build(bridge, shared)
    end,
})
