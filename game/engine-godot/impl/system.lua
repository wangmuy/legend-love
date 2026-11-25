-- impl/system.lua
-- system 模块（1 个契约）
--
-- 契约（engine-love2d/engine_api.lua 的 system 段）：
--   system.getOS() → "Windows" | "Linux" | "macOS" | "Android" | "iOS" | "Web" | "unknown"
--
-- ## 为什么这几个字符串**必须逐字一致**
--
--   它们被当作查表的**键**用：
--     framework/virtual_pad.lua  VirtualPad.PLATFORM_DEFAULTS
--       = { Android=true, iOS=true, Windows=false, Linux=false, macOS=false }
--     framework/mouse_menu.lua   MouseMenu.PLATFORM_DEFAULTS
--       = { Windows=true, Linux=true, macOS=true, Android=false, iOS=false }
--
--   少一个字母、大小写错一位（"Windows" → "windows"），查表就**静默不命中**，
--   落到 default 分支：Android/iOS 上虚拟手柄默认关掉、桌面鼠标默认关掉。
--   没有报错、没有日志 —— 玩家只觉得「手机上没方向键，点不动」。
--   所以本文件刻意不写 `os:lower()` 之类的「宽容匹配」，只做精确映射。
--
-- ## Godot 的 OS:get_name() 返回值
--
--   实测/文档集合：Windows / macOS / Linux(BSD) / Android / iOS / Web
--   （老版本 Emscripten 构建可能返回 "HTML5"，一并映射）。
--   其余（FreeBSD / Haiku / 未知）→ "unknown"，让 platformDefaults 落到 default。
--
--   **注意**：契约注释里 Web 写作小写 "web"（engine-web 硬编码），
--   本实现按任务书用 "Web"。两者都不在任何 PLATFORM_DEFAULTS 表里
--   → 行为完全一致（都落 default），所以这个差异不会改变游戏表现。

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

    --- Godot 平台名 → 契约限定集合
    --
    -- 独立成表的好处：单测可以直接喂 Godot 的各种返回值验证映射，
    -- 不需要伪造 OS 单例。
    local OS_NAME_MAP = {
        ["Windows"] = "Windows",
        ["Linux"]   = "Linux",
        ["macOS"]    = "macOS",
        ["OS X"]     = "macOS",     -- 老版本 / 兼容 LÖVE 的写法
        ["Android"]  = "Android",
        ["iOS"]      = "iOS",
        ["Web"]      = "Web",
        ["HTML5"]    = "Web",       -- Emscripten 早期版本的命名
        ["web"]      = "Web",
    }

    --- 读 OS 单例的平台名（取不到时返回 nil）
    -- @return string|nil
    local function osNameFromGodot()
        local OS = Bridge.global("OS")
        if not OS then
            return nil
        end
        -- **单例方法必须用 `:`**（点调用在 lua-gdextension 里 self 为 nil）
        local ok, name = pcall(function()
            return OS:get_name()
        end)
        if ok and type(name) == "string" and name ~= "" then
            return name
        end
        return nil
    end

    --- 当前运行平台
    -- @return string "Windows" | "Linux" | "macOS" | "Android" | "iOS" | "Web" | "unknown"
    function M.getOS()
        local raw = osNameFromGodot()
        if raw == nil then
            return "unknown"
        end
        local mapped = OS_NAME_MAP[raw]
        if mapped ~= nil then
            return mapped
        end

        -- 未收录的名字：记一次日志（便于发现新平台），但**不**透传原字符串
        -- —— 透传会让调用方拿到契约集合外的值。
        local api = rawget(_G, "EngineAPI")
        local dbg = api and api.debug
        if dbg and type(dbg.log) == "function" then
            pcall(dbg.log, "system.getOS: 未收录的平台名 '" .. tostring(raw) .. "' → unknown")
        end
        return "unknown"
    end

    --- 暴露映射表（测试 / 调试用，非契约）
    M.OS_NAME_MAP = OS_NAME_MAP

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
