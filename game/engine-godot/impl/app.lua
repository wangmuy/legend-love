-- impl/app.lua
-- app 模块（5 个契约）
--
-- 契约（engine-love2d/engine_api.lua 的 app 段）：
--   app.quit()                                  退出游戏
--   app.install(runtime)                        装好运行时（宿主能力表）
--   app.requestQuit()                           请求退出（可能被拒绝）→ boolean
--   app.setMusicTemplate(template, startOffset) 注册音乐文件名模板
--   app.toggleFullscreen()                      切换全屏/窗口 → boolean
--
-- ## 跨模块共享状态（**字段名是模块间约定，改一个就静默失效**）
--
--   shared.runtime            宿主能力表（quit / onError / requestFullscreen …）
--   shared.musicTemplate      音乐文件名 printf 模板（**不含扩展名**）
--   shared.musicStartOffset   id → 模板参数的偏移（游戏实测为 1）
--   shared.fullscreen         当前是否全屏（boolean）
--
--   `impl/audio.lua` 读前两个字段拼文件名（`string.format(template, id+offset)`
--   再按 {.ogg,.mid,.mp3} 找候选）。**这里写错字段名音乐就彻底不响**，
--   而且不会有任何报错 —— 只会看到 audio.playSequence 一直返回 false。
--
-- ## runtime 里有什么（照 engine-love2d / framework/boot.lua 确认）
--
--   quit               function() → 退出整个应用
--   onError            function(msg) → 致命错误上报（可选）
--   requestFullscreen  function() → 全屏切换（可选）
--   assetDir           string → 资源根（可选）
--   beforeScript       function() → jymain 之前的额外启动步骤（可选）
--   afterInit          function() → 初始化完成后的额外步骤（可选）
--
--   本模块只**存**不**改**：真正的装配序列在 framework/boot.lua，
--   由入口（神界的 game/boot_godot.lua）调 Boot.install 触发。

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
    -- 内部工具
    -- ---------------------------------------------------------------------------

    --- 引擎内部日志（不 require impl/debug，避免模块间循环依赖）
    local function log(msg)
        local api = rawget(_G, "EngineAPI")
        local dbg = api and api.debug
        if dbg and type(dbg.log) == "function" then
            pcall(dbg.log, tostring(msg))
            return
        end
        print(tostring(msg))
    end

    --- 取宿主 Node2D（Bridge.node 是唯一该调的入口）
    -- @return userdata|table|nil
    local function hostNode()
        if Bridge and type(Bridge.node) == "function" then
            local ok, n = pcall(Bridge.node)
            if ok then
                return n
            end
        end
        local G = rawget(_G, "GODOT")
        return G and G.host_node
    end

    --- 通过场景树退出（Godot 里 **必须**走 get_tree().quit() 才能整进程退出）
    -- @return boolean
    local function quitViaTree()
        local node = hostNode()
        if not node then
            return false
        end
        -- get_tree 在 lua-gdextension 里是实例方法 → 必须用 `:`
        local okTree, tree = pcall(function()
            return node:get_tree()
        end)
        if not okTree or tree == nil then
            return false
        end
        local okQuit = pcall(function()
            tree:quit()
        end)
        return okQuit
    end

    -- ---------------------------------------------------------------------------
    -- install：存宿主 runtime（并把启动转发给 framework/boot）
    -- ---------------------------------------------------------------------------

    --- 装好运行时
    --
    -- @param runtime table|nil 宿主能力表（nil 等价于空表）
    -- @return boolean
    function M.install(runtime)
        if type(runtime) ~= "table" then
            runtime = {}
        end

        -- ① 存进共享表：`shared.runtime.quit` 是本模块 quit / requestQuit 的
        --    第一优先级来源（宿主最清楚「怎么退出这个应用」）。
        --
        --    只存整张表，**不再拆字段到 shared**（assetDir / requestFullscreen
        --    由 framework/boot 自己从 runtime 里读）—— 少一个共享字段就少一处
        --    两个模块互相踩的可能（IMPL_CONTRACT 要求新增字段先登记）。
        shared.runtime = runtime

        log("app.install: runtime 已注册 (quit="
            .. type(runtime.quit) .. ", onError=" .. type(runtime.onError) .. ")")

        -- ② 转发给 framework/boot：契约里 app.install 是「新引擎唯一必须实现的
        --    启动契约」，真正 7 步装配在 Boot.install（幂等，重复调只更新 runtime）。
        --
        --    为什么这里要转发而不是让入口自己调：入口（boot_godot.lua）确实也
        --    直接调了 Boot.install —— 两条路都通向同一个幂等函数，谁先谁后都
        --    不会重复装配。转发是为了让「按契约只调 app.install」的最小宿主
        --    也能把游戏跑起来。
        local okBoot, Boot = pcall(require, "framework.boot")
        if okBoot and Boot and type(Boot.install) == "function" then
            local ok, r = pcall(Boot.install, runtime)
            if not ok then
                log("app.install: Boot.install FAILED: " .. tostring(r))
                return false
            end
            return r ~= false
        end

        -- framework 不可用（极简宿主 / 离线单测）：不算失败，runtime 已存好
        log("app.install: framework.boot 不可用，仅登记 runtime")
        return true
    end

    -- ---------------------------------------------------------------------------
    -- quit / requestQuit
    -- ---------------------------------------------------------------------------

    --- 退出游戏（**无返回值**，与契约一致）
    function M.quit()
        -- 先让 framework 释放（事件桥 / 适配器），再退出宿主进程。
        -- 失败不阻断退出：这时「退不出去」比「资源没释放」严重得多。
        local okBoot, Boot = pcall(require, "framework.boot")
        if okBoot and Boot and type(Boot.quit) == "function" then
            pcall(Boot.quit)
        end

        local rt = shared.runtime
        if rt and type(rt.quit) == "function" then
            local ok, r = pcall(rt.quit)
            if ok and r ~= false then
                return
            end
            log("app.quit: 宿主 runtime.quit 失败，退回场景树退出: " .. tostring(r))
        end

        if not quitViaTree() then
            log("app.quit: 无法退出（宿主节点或场景树不可用）")
        end
    end

    --- 请求退出（可能被拒绝；真正的「拒绝」逻辑在宿主 runtime.quit 里）
    --
    -- 与 quit 的区别：
    --   quit()        强制退出（先释放 framework，再调宿主）
    --   requestQuit() 只**请求**，返回宿主是否接受。framework 内部用它做
    --                 「退出前确认存档」这类可被取消的退出。
    --
    -- @return boolean 是否真的触发了退出
    function M.requestQuit()
        local rt = shared.runtime
        if rt and type(rt.quit) == "function" then
            local ok, r = pcall(rt.quit)
            if not ok then
                log("app.requestQuit: runtime.quit 抛错: " .. tostring(r))
                return false
            end
            -- 宿主返回 false = 明确拒绝（例如还有未保存的进度）
            return r ~= false
        end

        -- 没有宿主钩子 → 转 framework/boot 的降级链（它会再退回 app.quit）
        local okBoot, Boot = pcall(require, "framework.boot")
        if okBoot and Boot and type(Boot.requestQuit) == "function" then
            local ok, r = pcall(Boot.requestQuit)
            return ok and r == true
        end

        log("app.requestQuit: 无宿主退出钩子，已忽略")
        return false
    end

    -- ---------------------------------------------------------------------------
    -- 音乐模板（audio 模块依赖这两个字段）
    -- ---------------------------------------------------------------------------

    --- 注册音乐文件名模板
    --
    -- 模板 **SHALL NOT 含扩展名**（引擎自己按 {.ogg,.mid,.mp3} 找候选）。
    -- @param template string printf 风格模板，如 "sound/game%02d"
    -- @param startOffset number id → 模板参数的偏移（游戏实测 1）
    function M.setMusicTemplate(template, startOffset)
        -- 空串 / 非字符串 = 注销模板（audio.playSequence 会记日志并返回 false，
        -- 这是「没注册」而不是「模板是空串」—— 空串会被 format 成空文件名）
        if type(template) == "string" and template ~= "" then
            shared.musicTemplate = template
        else
            shared.musicTemplate = nil
        end
        shared.musicStartOffset = tonumber(startOffset) or 0
    end

    --- 读回当前模板（测试 / 调试用；audio 模块直接读 shared，不调本函数）
    -- @return string|nil template, number offset
    function M.getMusicTemplate()
        return shared.musicTemplate, shared.musicStartOffset or 0
    end

    -- ---------------------------------------------------------------------------
    -- 全屏切换
    -- ---------------------------------------------------------------------------

    --- 取 DisplayServer 上的窗口模式常量（Godot 4 的枚举名）
    -- @param name string "WINDOW_MODE_FULLSCREEN" / "WINDOW_MODE_WINDOWED"
    -- @return number|nil
    local function windowModeConst(name)
        local ds = Bridge.global("DisplayServer")
        if ds and ds[name] ~= nil then
            return ds[name]
        end
        -- 部分绑定把枚举挂成全局常量
        local g = rawget(_G, name)
        if g ~= nil then
            return g
        end
        return nil
    end

    --- 通过 DisplayServer 切窗口模式
    -- @param fullscreen boolean
    -- @return boolean 是否成功
    local function setWindowModeViaDisplayServer(fullscreen)
        local ds = Bridge.global("DisplayServer")
        if not ds then
            return false
        end
        local mode = fullscreen and windowModeConst("WINDOW_MODE_FULLSCREEN")
            or windowModeConst("WINDOW_MODE_WINDOWED")
        if mode == nil then
            return false
        end
        -- **单例方法必须用 `:`**（点调用会报 self 为 nil）
        local ok = pcall(function()
            ds:window_set_mode(mode)
        end)
        return ok
    end

    --- 通过宿主节点的 Window 切窗口模式（DisplayServer 不可用时的退路）
    -- @param fullscreen boolean
    -- @return boolean
    local function setWindowModeViaWindow(fullscreen)
        local node = hostNode()
        if not node then
            return false
        end
        local okWin, win = pcall(function()
            return node:get_window()
        end)
        if not okWin or win == nil then
            return false
        end
        local W = Bridge.global("Window")
        local mode = nil
        if W then
            mode = fullscreen and W.MODE_FULLSCREEN or W.MODE_WINDOWED
        end
        if mode == nil then
            return false
        end
        local ok = pcall(function()
            win:set_mode(mode)
        end)
        return ok
    end

    --- 切换全屏/窗口模式（对应 lib.FullScreen）
    --
    -- 维护 shared.fullscreen：音频/输入模块不需要它，但设置菜单要显示当前状态；
    -- 用**实际设置成功的结果**回写（不预设切换后的状态，避免「切失败但状态翻转」）。
    --
    -- @return boolean 是否真的切换了（宿主无图形能力时返回 false）
    function M.toggleFullscreen()
        local target = not (shared.fullscreen == true)

        local ok = setWindowModeViaDisplayServer(target)
        if not ok then
            ok = setWindowModeViaWindow(target)
        end

        if not ok then
            log("app.toggleFullscreen: 无可用窗口后端（DisplayServer / Window 都不可用）")
            return false
        end

        shared.fullscreen = target
        return true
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
