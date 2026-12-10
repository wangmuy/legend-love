-- boot_godot.lua
-- Godot 入口的 Lua 侧（对称于 engine-love2d 的 main.lua）
--
-- 本文件**只做三件事**：
--   ① 装 EngineAPI（engine-godot/engine_godot.lua）
--   ② 把 framework/boot.lua 的 4 个入口包一层
--   ③ 把 Godot 的 InputEvent 转成 EngineAPI.input 的注入调用
--
-- **为什么装配逻辑在这边（Lua）而不是 host.gd**：
--   Boot 的 7 步装配、MOD 加载、存档路径全在 framework 里（Lua）。
--   宿主只提供原子能力，装配留在这边才能被 4380 条测试覆盖。
--
-- ⚠️ **本文件在 Godot 编辑器扫描阶段也会被 load 一遍**（所有 *.lua 都会）。
--   那时还没有 host.gd、没有 GODOT 表 —— 所以**顶层不得访问任何 Godot API**，
--   也不得 error。所有真实工作都推迟到 install()/update()/draw() 被调用时。
--   （第一版在顶层 assert GODOT，导致编辑器扫描报错，已修。）

local M = {}

--- 惰性取 GODOT 表（顶层不碰，见文件头）
local function G()
    local g = rawget(_G, "GODOT")
    if g == nil then
        error("boot_godot.lua must be run from host.gd (GODOT table missing)", 2)
    end
    return g
end

local function log(msg)
    print("[boot_godot] " .. tostring(msg))
end

-- ---------------------------------------------------------------------------
-- ① 装 EngineAPI（模块级缓存：只装一次）
-- ---------------------------------------------------------------------------
-- engine_godot 内部用 loadfile 装 impl，并惰性取 GODOT —— 编辑器扫描阶段
-- 调 require 也是安全的（只会构造函数表，不碰 Godot API）。
local _engineInstalled = false

--- 让 require 走 res:// 的搜索器
--
-- **这是整条链路上最关键的一步，不加就全崩**（实测，2026-11-25）：
--
--   Lua 自带的 package.path 里有一条 `./?.lua`。Godot 启动时 CWD = 项目目录，
--   于是 `require("engine-godot.godot_bridge")` 被**原生文件系统搜索器**接住，
--   从 `./engine-godot/godot_bridge.lua` 加载 —— 错误信息里能看到它写的是
--   `[string ".\engine-godot/godot_bridge.lua"]`（相对路径，不是 res://）。
--
--   而 lua-gdextension 只 patch 了它**自己那条 searcher**：只有经 res:// 加载的
--   chunk 才会拿到带 Godot 全局类（Image / Color / KEY_UP …）的 `_ENV`。
--   走原生 searcher 的 chunk 里，`Image` 是未声明全局 → sol2 直接抛
--   `attempt read read to undeclared variable Image`。
--
-- 把 `res://?.lua` 插到 package.path **最前面**，res:// 搜索器就先命中，
-- 根因消失。实测：加之前 100% 失败，加之后正常。
local function patchPackagePath()
    local p = package.path or ""
    if p:sub(1, 10) == "res://?.lua" then return end
    package.path = "res://?.lua;res://?/init.lua;" .. p
end

--- 把 Godot 的全局类/常量**拷进 _G 真表**
--
-- **为什么必须这么做**（实测，2026-11-25，绕了一整圈才定位）：
--
--   Godot 的全局类（Image / FileAccess / KEY_UP …）是通过 `_G` 的 metatable
--   `__index` **函数**提供的，不在 `_G` 本表里。实测：
--       rawget(_G,'Image')   → nil
--       Image                → Image        （经 __index 命中）
--
--   而 lua-gdextension 给「脚本文件」装的 `_ENV` 带**严格全局检查**：
--   模块里出现未声明的全局名会直接抛
--       attempt read read to undeclared variable Image
--   （不是 nil，是硬错误 —— sol2 的严格模式）
--
--   于是同一句 `Image:new()`：在 `do_file` 的入口脚本里能跑，
--   在被 require 的模块里就崩。这个差异无法从 Lua 侧可靠规避。
--
--   解法：在**入口脚本**（能正常读到这些名字）里把它们 rawset 进 `_G` 真表。
--   之后任何 chunk 用 rawget 或直接引用都能拿到，不再依赖 metatable。
--
-- 只导出**实际用到**的名字（多导没坏处，但没必要为未知名字刷日志）。
local GODOT_GLOBALS = {
    -- 图形
    "Image", "ImageTexture", "FontFile", "Color", "Rect2", "Vector2",
    "RenderingServer", "ThemeDB", "CanvasItem",
    -- 资源加载：导出后 png/ttf/wav 都被导入成 .ctex/.fontdata/.import，
    -- 原始文件不在包里 → 必须用 ResourceLoader 才能取到
    "ResourceLoader",
    -- 文件
    "FileAccess", "DirAccess",
    -- 输入
    "Input", "InputEventKey", "InputEventMouseButton", "InputEventMouseMotion",
    "InputEventScreenTouch",
    -- 系统 / 时间
    --
    -- Time 放回来：**宿主注入 Callable 会让 install 段错误**（实测，
    -- 见 host.gd 的「时间」段），而 `Bridge.ticksMsec()` 需要能瞬时取到它。
    -- 这里导出的只是 `_G.Time` 这个**名字**，谁长期持有它才是问题 ——
    -- `impl/time.lua` 拿到值后立刻丢弃，不保存引用。
    "Time", "OS", "Engine", "DisplayServer", "Window", "ProjectSettings",
    -- 音频
    "AudioStreamWAV", "AudioStreamOggVorbis", "AudioStreamPlayer", "AudioServer",
    -- 容器
    "PackedByteArray", "PackedStringArray", "PackedInt32Array",
    -- 序列化：`Marshalls.raw_to_base64` 是 PackedByteArray → base64 的 C++ 实现。
    -- **这是二进制跨 VM 传输的唯一可行方案**（见 godot_bridge.lua 的 fromPBA）：
    -- Godot 的 String 是 NUL 结尾的，`get_string_from_ascii()` 遇 0x00 就截断
    -- （实测 65,0,66 → 只回 1 字节），所以二进制不能直接当 String 传。
    "Marshalls",
    -- 全局函数
    "linear_to_db", "db_to_linear", "lerp", "clamp",
    -- 键盘常量（godot_bridge 的键码表要用）
    "KEY_UP", "KEY_DOWN", "KEY_LEFT", "KEY_RIGHT",
    "KEY_SPACE", "KEY_ENTER", "KEY_KP_ENTER", "KEY_ESCAPE", "KEY_BACKSPACE", "KEY_TAB",
    "KEY_0", "KEY_1", "KEY_2", "KEY_3", "KEY_4",
    "KEY_5", "KEY_6", "KEY_7", "KEY_8", "KEY_9",
    "KEY_A", "KEY_B", "KEY_C", "KEY_D", "KEY_E", "KEY_F", "KEY_G", "KEY_H", "KEY_I",
    "KEY_J", "KEY_K", "KEY_L", "KEY_M", "KEY_N", "KEY_O", "KEY_P", "KEY_Q", "KEY_R",
    "KEY_S", "KEY_T", "KEY_U", "KEY_V", "KEY_W", "KEY_X", "KEY_Y", "KEY_Z",
    "KEY_F1", "KEY_F2", "KEY_F3", "KEY_F4", "KEY_F5", "KEY_F6",
    "KEY_F7", "KEY_F8", "KEY_F9", "KEY_F10", "KEY_F11", "KEY_F12",
    -- 鼠标 / 手柄
    "MOUSE_BUTTON_LEFT", "MOUSE_BUTTON_RIGHT", "MOUSE_BUTTON_MIDDLE",
    "JOY_AXIS_LEFT_X", "JOY_AXIS_LEFT_Y", "JOY_AXIS_RIGHT_X", "JOY_AXIS_RIGHT_Y",
    "JOY_AXIS_TRIGGER_LEFT", "JOY_AXIS_TRIGGER_RIGHT",
}

--- 把 Godot 全局导出到 _G 真表（幂等）
local _globalsExported = false
local function exportGodotGlobals()
    if _globalsExported then return end
    _globalsExported = true

    local n = 0
    for _, name in ipairs(GODOT_GLOBALS) do
        if rawget(_G, name) == nil then
            -- load() 求值能触发 _ENV 的 __index，拿到真正的 Godot 对象
            local chunk = load("return " .. name)
            if chunk then
                local ok, v = pcall(chunk)
                if ok and v ~= nil then
                    rawset(_G, name, v)
                    n = n + 1
                end
            end
        end
    end
    if n > 0 then
        log(string.format("exported %d Godot globals into _G", n))
    end
end

local function ensureEngine()
    if _engineInstalled then return rawget(_G, "EngineAPI") end
    patchPackagePath()
    exportGodotGlobals()
    local EA = require("engine-godot.engine_godot")
    rawset(_G, "EngineAPI", EA)
    _engineInstalled = true
    local n = 0
    for _ in pairs(EA) do n = n + 1 end
    log(string.format("EngineAPI installed (%d modules)", n))
    return EA
end

-- ---------------------------------------------------------------------------
-- ② 四个入口
-- ---------------------------------------------------------------------------

function M.install()
    local g = G()
    ensureEngine()

    local Boot = require("framework.boot")
    local ok = Boot.install({
        quit = function()
            local node = g.host_node
            -- **有序退出**：请求宿主释放 LuaState（宿主 deferred 到下一帧
            -- 清理并退出进程）。这里**绝不能再碰任何 Lua 代码** —— 释放后
            -- 本回调的剩余代码会在已释放的 VM 上执行（崩溃）。
            if node and node.has_method and node:has_method("releaseLuaNow") then
                node:releaseLuaNow()
            end
            return true
        end,
        onError = function(err)
            log("FATAL: " .. tostring(err))
            -- 给验证脚本（verify_desktop）一个可断言的计数器：
            -- 「走出家门大地图整屏黑 + FATAL」那次事故里，原有断言全绿
            -- （只查状态机与 drawHandle 次数，不查画面与错误计数），漏了。
            -- 平时 __VERIFY 不存在，零开销。
            local V = rawget(_G, "__VERIFY")
            if V then V.fatalCount = (V.fatalCount or 0) + 1 end
        end,
    })

    -- **Android 关掉主地图云层**（2026-12-08 用户要求）
    --
    -- 云是纯装饰，但真机 MI MAX 2 上 `loadClouds` 单独吃 **1349ms**
    -- （60 朵云各自 mix 颜色的 GPU 纹理创建 910 + 烘焙 436），
    -- 全部算进「小场景→大地图」的等待。关掉后这段耗时归零。
    --
    -- 桌面版保持开启（与原版一致）；用 `CONFIG.CloudEnabled = 1` 可手动打开。
    do
        local CFG = rawget(_G, "CONFIG")
        log("cloud gate: CONFIG=" .. tostring(CFG ~= nil) .. " CloudEnabled="
            .. tostring(CFG and CFG.CloudEnabled))
        if CFG ~= nil then
            -- **平台名由宿主注入**（`host.gd` 的 `G["os_name"] = OS.get_name()`）：
            -- Lua 侧 `rawget(_G, "OS")` 在真机上取不到（实测 "OS unavailable"），
            -- 而 GODOT 表是宿主保证会有的。
            local osName = g.os_name
            if osName == "Android" then
                CFG.CloudEnabled = 0
                log("Android: CONFIG.CloudEnabled = 0（主地图云层已关闭）")
            else
                log("platform: " .. tostring(osName) .. "（云层保持开启）")
            end
        end
    end

    log("Boot.install = " .. tostring(ok))
    return ok
end

function M.update(dt)
    local Boot = require("framework.boot")
    Boot.update(dt)
end

function M.draw()
    local Boot = require("framework.boot")
    Boot.draw()
end

-- ---------------------------------------------------------------------------
-- ③ 输入事件泵
-- ---------------------------------------------------------------------------
-- 契约层不直接收 Godot 事件（那会让 framework 依赖 Godot），
-- 所以这里把事件翻译成 impl/input.lua 的注入调用，进而喂给 InputManager
-- 的键队列 / 动作队列。
--
-- **按下和松开都必须接**：只接按下会让 InputManager 的键状态与重复定时器
-- 永远不清 —— 按住一次后 isKeyDown 恒 true、repeat 一直发，
-- 而且 AutoMove 的 drain 解除逻辑（依赖 onKeyReleased）会失效。
function M.on_input(event)
    if not _engineInstalled then return end
    local EA = rawget(_G, "EngineAPI")
    if not EA or not EA.input then return end

    -- Godot 的 Lua 绑定没有 `is` 运算符（那是 GDScript），用 get_class()
    local okCls, cls = pcall(function() return tostring(event:get_class()) end)
    if not okCls then return end

    if cls == "InputEventKey" then
        local sdl = EA.input.godotKeyToSDL(event.keycode)
        if sdl then
            -- 第三个参数是 echo：Godot 的自动重复标记，交给 impl 去丢
            pcall(EA.input._injectKey, sdl, event.pressed, event.echo)
        end

    elseif cls == "InputEventMouseMotion" then
        -- 鼠标移动：mousePosition() 优先向宿主实时查询，这里是缓存兜底
        pcall(EA.input._injectMouseMotion, event.position)

    elseif cls == "InputEventMouseButton" then
        pcall(EA.input._injectMouseButton,
            event.button_index, event.position, event.pressed)

    elseif cls == "InputEventScreenTouch" then
        pcall(EA.input._injectTouch, event.index, event.position, event.pressed)

    elseif cls == "InputEventScreenDrag" then
        -- **按住拖动**（2026-12-10）：Godot 的触摸按下/抬起走 ScreenTouch，
        -- 按住后的移动走 ScreenDrag。原来只转发 ScreenTouch ⇒
        -- `shared.touches` 的坐标永远停在按下那一刻 ⇒ 虚拟摇杆高亮点不跟手。
        pcall(EA.input._injectTouchDrag, event.index, event.position)
    end
end

-- ---------------------------------------------------------------------------
-- ④ 单一 dispatch 入口（host.gd 只调这一个）
-- ---------------------------------------------------------------------------
-- **为什么需要它**：实测从 GDScript 直接取 `boot["update"]` 再 `.call(delta)`
-- 会报 `Invalid call to function '...(Callable)'. Expected 1 argument(s)` ——
-- 即使 Lua 侧形参为 0。LuaFunction → Callable 的元数推断不可靠。
--
-- 所以把所有跨语言调用收进一个 `dispatch(what, arg)`：
--   · GDScript 侧永远传 2 个参数，元数固定
--   · 新增入口时 GDScript 不用改
--   · Lua 侧可以按 what 分派任意签名
--
-- @param what string "install" | "update" | "draw" | "input" | "tests"
-- @param arg  any    传给对应函数的唯一参数（不需要时传 nil）
function M.dispatch(what, arg)
    if what == "install" then
        return M.install()
    elseif what == "update" then
        return M.update(arg)
    elseif what == "draw" then
        return M.draw()
    elseif what == "input" then
        return M.on_input(arg)
    elseif what == "tests" then
        -- tests 入口在 run_tests.lua（它不是 boot 表的一部分），
        -- 用 require 拿到再调 —— 这样 host.gd 只需认识 dispatch 一个名字
        local ok, RT = pcall(require, "run_tests")
        if not ok or not RT then
            return false
        end
        return RT.maybeRun()
    end
    error("boot_godot.dispatch: unknown command " .. tostring(what), 2)
end

-- ---------------------------------------------------------------------------
-- ⑤ 注册到 host.gd 的 __DISPATCH 表
-- ---------------------------------------------------------------------------
-- host.gd 无法直接 call LuaFunction（见 host.gd 文件头的实测记录），
-- 只能在 Lua 侧 `do_string("return __DISPATCH_CALL('update', _HOST_ARG)")`。
-- 所以这里把 M.dispatch 挂到那张表上，arg 是 host 通过 _HOST_ARG 传进来的。
local DISP = rawget(_G, "__DISPATCH")
if type(DISP) == "table" then
    DISP["prep"]    = function() ensureEngine() return true end
    DISP["install"] = function() return M.install() end
    DISP["update"]  = function(arg) return M.update(arg or 0) end
    DISP["draw"]    = function() return M.draw() end
    DISP["input"]   = function(arg) return M.on_input(arg) end
    DISP["tests"]   = function()
        local ok, RT = pcall(require, "run_tests")
        if not ok or not RT then return false end
        return RT.maybeRun()
    end
end

return M
