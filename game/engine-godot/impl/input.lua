-- impl/input.lua
-- input 模块：11 条契约 + 4 个注入入口
--
-- 契约：engine-love2d/engine_api.lua 的 input 段（含 ADR-2b 的键码归一化说明）
-- 对照：engine-love2d/engine_love2d.lua:506-640
-- 消费方：boot_godot.lua 的 on_input（宿主事件泵）、framework/input_manager.lua
--
-- ===========================================================================
-- 一、为什么引擎侧要「注入」而不是自己维护输入状态
-- ===========================================================================
-- LÖVE 版的输入真相在 framework 的 InputManager（三条独立队列：键 / 鼠标 /
-- 动作），引擎只做「宿主回调 → 入队」的翻译：
--
--     宿主按键回调 → InputManager:onKeyPressed(键名, scancode, isrepeat)
--                        ├─① 动作队列：InputBindings.resolveKey(键名) → "ui.accept"
--                        └─② 键队列  ：initKeyMap()[键名] → SDL keycode
--     宿主鼠标回调 → InputManager.enqueueMouseEvent{ type, x, y, button }
--
-- 于是本模块的 getKey / pollAction 只是「读 InputManager 的队头」，不含任何
-- 输入逻辑。**Godot 版必须复刻这条链路**，不能改成引擎自己维护队列，否则：
--   · 动作映射（ui.*）失效
--   · 按键重复的定时器失效（它住在 InputManager:update 里）
--   · disableInput、source 过滤（ADR-3）失效
--   · 鼠标事件与键事件混流，污染 36 处 getKey 调用点
--
-- ===========================================================================
-- 二、为什么必须把 SDL keycode 反查成「宿主键名」
-- ===========================================================================
-- onKeyPressed 的第一个参数是**键名字符串**（"up" / " " / "return" / "y"），
-- 不是数字。它内部用 initKeyMap() 把键名翻成 SDL keycode 入键队列，并用
-- InputBindings.resolveKey(键名) 产动作。所以 Godot 侧拿到数字 keycode 后，
-- 必须先查本文件的 SDL→键名表，翻成键名再调 onKeyPressed。
--
-- 这张表**必须与 framework/input_manager.lua 的 baseKeyMap + initKeyMap
-- 逐项一致**（含 y=121 / n=110）：名字对不上就是「有输入、无异常、静默无效」，
-- 这是最难查的一类缺陷（engine_api 的 ADR-2b 专门为它写了警示）。
--
-- ===========================================================================
-- 三、按键重复（isrepeat 必须传 false）
-- ===========================================================================
-- onKeyPressed 开头就是 `if isrepeat then return end` —— 重复由 framework 的
-- InputManager:update 用自己的定时器产生（只有它知道当前 repeat 参数）。
-- 宿主若把 Godot 的自动重复（event.echo）也送进来，重复速度会翻倍、且键队列
-- 里会出现来源不明的重复事件。所以：
--   · _injectKey 的 isrepeat 永远传 false
--   · echo == true 的事件直接丢弃（见 _injectKey 的第三个参数）
--
-- ===========================================================================
-- 四、waitForKey 的移植决策（本文件最关键的一处差异）
-- ===========================================================================
-- LÖVE 版实现是：
--     while true do
--         local key = GetKey()
--         if key ~= -1 then return key end
--         sleep(20ms)                  -- 真睡眠
--     end
-- 这在 LÖVE 上勉强能活（它的主循环被自己的 sleep 拖住，但好歹还是单线程循环），
-- **在 Godot 主线程上会冻结整个游戏**：Boot.update 卡在 while 里，渲染、
-- 物理、输入全部停摆，Windows 会直接给「未响应」。绝不能照抄。
--
-- 正确做法（与 framework 既有机制对齐）：
--   · 在协程里 → scheduler:waitForKey() → yield("key")，
--     由 CoroutineScheduler:update 每帧用 _peekKeyInternal 唤醒（协程本身就是
--     framework 表达「等玩家输入」的机制，不需要阻塞主线程）
--   · 不在协程里 → **立刻返回 -1**（+ 一条 debug 日志）。
--     返回 -1 而不是 0/nil：契约的哨兵值就是 -1，调用方本来就在处理它；
--     也绝不能在这里退化成「睡一会儿」，那正是要消除的阻塞。
--
-- ===========================================================================
-- 五、装配约定（双兼容，见文件末尾）
-- ===========================================================================
-- IMPL_CONTRACT.md 写的是「函数体形态」：文件被 loadfile(path)(Bridge, shared)
-- 直接调用；而 engine_godot.lua 现状是 require(path)(Bridge, shared)（require
-- 返回一张表，再当函数调）。两者目前不一致，本文件**同时兼容**：
--   · 被当函数体执行（拿得到 Bridge/shared）→ 直接构建并返回 API 表
--   · 被 require（返回表）→ 返回带 __call 的表，调用时再构建
-- 这样无论 engine_godot.lua 后续改成 loadfile 还是保持 require，本模块都能装配。

local A, B = ...

-- ---------------------------------------------------------------------------
-- 六、支撑函数
-- ---------------------------------------------------------------------------
local function build(Bridge, shared)
    -- Bridge 必须是表；非表（例如 require 传进来的模块名字符串）一律视为没有，
    -- 后续所有宿主能力探测都会因此退化为「无此能力」，而不是在 pcall 外崩掉。
    if type(Bridge) ~= "table" then Bridge = nil end
    if type(shared) ~= "table" then shared = {} end

    local M = {}

    -- 共享状态：字段名已在 IMPL_CONTRACT.md 的「shared 表字段」登记
    -- （跨模块交换数据必须登记，避免两个 impl 用同名键互相踩）
    if type(shared.touches) ~= "table" then shared.touches = {} end
    if type(shared.mouse) ~= "table" then shared.mouse = { x = -1, y = -1 } end
    if type(shared.mouseButtons) ~= "table" then shared.mouseButtons = {} end

    ------------------------------------------------------------------------
    -- 调试日志（pcall 保护：纯引擎测试里 framework / EngineAPI 可能都没装）
    --
    -- 用 rawget 而不是直接读 EngineAPI：宿主（jymain_adapter）装了严格 _G
    -- 元表，读未声明全局会**抛错**而不是返回 nil。
    ------------------------------------------------------------------------
    local function debugLog(msg)
        pcall(function()
            local api = rawget(_G, "EngineAPI")
            if api and api.debug and api.debug.log then
                api.debug.log("[input] " .. tostring(msg))
            end
        end)
    end

    -- 取对象的方法（userdata 的 __index 可能抛错，必须 pcall）
    local function hasMethod(obj, name)
        if obj == nil then return false end
        local ok, v = pcall(function() return obj[name] end)
        return ok and v ~= nil
    end

    --- Godot 的 Input 单例
    --
    -- 三种拿法依次尝试（不同绑定版本/打包方式下可用性不同）：
    --   ① 全局 `Input`（lua-gdextension 的常规暴露方式）
    --   ② `GODOT.Input`（宿主将来可能挂进能力表）
    --   ③ `Engine:get_singleton("Input")`（前两者都被裁掉时的最后退路）
    -- 全失败返回 nil —— 调用方一律按「无此能力」处理，绝不让探测本身抛错。
    local function godotInput()
        local Input = Bridge.global("Input")
        if Input ~= nil then return Input end

        local G = rawget(_G, "GODOT")
        if type(G) == "table" and G.Input ~= nil then return G.Input end

        local Engine = Bridge.global("Engine")
        if Engine ~= nil and hasMethod(Engine, "get_singleton") then
            local ok, inst = pcall(function() return Engine:get_singleton("Input") end)
            if ok and inst ~= nil then return inst end
        end
        return nil
    end

    ------------------------------------------------------------------------
    -- InputManager 访问
    --
    -- 读路径（getKey / pollAction）**只读 package.loaded**，与 LÖVE 版逐字一致：
    --   · getKey 是每帧热路径
    --   · 纯引擎测试里 framework 可能尚未初始化，读一次键不该把 framework 拖进来
    -- 写路径（注入 / 设置重复）才按需 require：那里必须真有管理器才谈得上生效。
    ------------------------------------------------------------------------
    local function loadedIM()
        -- 兼容历史裸名别名（旧部署里可能只有 "input_manager"）
        return package.loaded["input_manager"] or package.loaded["framework.input_manager"]
    end

    local function ensureIM()
        local IM = loadedIM()
        if IM then return IM end
        local ok, mod = pcall(require, "framework.input_manager")
        if ok and type(mod) == "table" then return mod end
        return nil
    end

    local function inputManagerInstance()
        local IM = ensureIM()
        if not IM or not IM.getInstance then return nil end
        local ok, inst = pcall(IM.getInstance)
        if ok then return inst end
        return nil
    end

    ------------------------------------------------------------------------
    -- SDL keycode → 宿主键名
    --
    -- 与 framework/input_manager.lua 的 baseKeyMap + initKeyMap 同源：
    --   27 escape / 32 " " / 13 return / 8 backspace /
    --   1073741906 up / 1073741905 down / 1073741904 left / 1073741903 right
    --   121 y / 110 n（initKeyMap 单独补的两项，游戏的是/否快捷键）
    -- 另外按 ASCII 补齐字母与数字（resolveKey 会把它们降级成 ui.text 动作，
    -- 输入框依赖这条；key 队列则因 initKeyMap 没有它们而自然跳过）。
    ------------------------------------------------------------------------
    local LOVE_KEY_BY_SDL = {
        [27] = "escape",
        -- 32 的主键名：baseKeyMap 同时登记了 " " 与 "space" 两个别名，
        -- 两者都映到 32、都绑到 ui.accept，这里取 " "（与契约注释的写法一致）。
        [32] = " ",
        [13] = "return",
        [8]  = "backspace",
        -- tab 不在 baseKeyMap 内 → 不产键事件；保留忠实键名便于将来接入
        [9]  = "tab",
        [1073741906] = "up",
        [1073741905] = "down",
        [1073741904] = "left",
        [1073741903] = "right",
    }

    -- 字母：SDL 的小写字母键码就是 ASCII（SDLK_a = 97）
    for i = 0, 25 do
        LOVE_KEY_BY_SDL[97 + i] = string.char(97 + i)
    end

    -- 数字：ASCII（key 队列不认，但 ui.text 认）
    for i = 0, 9 do
        LOVE_KEY_BY_SDL[48 + i] = tostring(i)
    end

    -- F1..F12：**跟随 godot_bridge 的基址**（1073741882 + i），
    -- 而不是 SDL 规范的 SDLK_F1 = 1073741882。
    -- 背景：bridge 的 map("KEY_F"..i, 1073741882 + i) 比规范值大 1；
    -- 游戏内零 F 键消费者（grep 确认），此处以「与 bridge 自洽、宿主事件能
    -- 双向往返」为准。若将来 bridge 修正基址，这里必须同步。
    for i = 1, 12 do
        LOVE_KEY_BY_SDL[1073741882 + i] = "f" .. i
    end

    --- SDL keycode（或 Godot 原生 keycode）→ 宿主键名
    local function loveKeyNameOf(code)
        if type(code) ~= "number" then return nil end
        code = math.floor(code)
        local name = LOVE_KEY_BY_SDL[code]
        if name then return name end
        -- 兼容：宿主若直接传 Godot 原生键码（KEY_UP = 4194320 这类），
        -- 先经 bridge 归一到 SDL，再查本表（Godot 的 KEY_A = 65 与 SDL 的 97
        -- 不同，所以这一步不是可选优化，而是正确性）。
        if Bridge and Bridge.godotKeyToSDL then
            local ok, sdl = pcall(Bridge.godotKeyToSDL, code)
            if ok and type(sdl) == "number" then
                return LOVE_KEY_BY_SDL[sdl]
            end
        end
        return nil
    end

    ------------------------------------------------------------------------
    -- 七、注入入口（供 boot_godot.lua 的 on_input 调用）
    ------------------------------------------------------------------------

    --- 注入一个按键事件
    --
    -- @param code number SDL keycode（也容忍 Godot 原生 keycode，自动归一）
    -- @param pressed boolean|nil 省略 = true（按下）
    -- @param echo boolean|nil 宿主自动重复（Godot 的 event.echo）→ 直接丢弃
    -- @return boolean 是否成功
    function M._injectKey(code, pressed, echo)
        if code == nil then return false end

        -- Godot 的自动重复必须丢：见文件头第三节
        if echo == true then return false end

        if pressed == nil then pressed = true end

        local name = loveKeyNameOf(code)
        if not name then
            -- 未映射的键静默忽略：媒体键 / 未知功能键可能频繁到达，
            -- 每次都记日志反而掩盖真正的问题
            return false
        end

        local inst = inputManagerInstance()
        if not inst then return false end

        -- pcall：纯引擎测试里 InputManager 可能未加载 / EngineAPI 未装，
        -- 注入失败绝不能让宿主的事件泵崩掉整个游戏
        return pcall(function()
            if pressed then
                -- 第三个参数 isrepeat 固定 false：重复交给 InputManager 的定时器
                inst:onKeyPressed(name, nil, false)
            else
                -- 释放事件不入键队列（onKeyReleased 只清按键状态与重复定时器），
                -- 所以不会污染 getKey —— 与 LÖVE 版行为一致
                inst:onKeyReleased(name, nil)
            end
        end)
    end

    --- 鼠标操作开关是否打开
    --
    -- 与 main.lua 的鼠标回调同构：开关关闭时**不入队**。
    -- 不这么做的话，关闭期间的点击会堆在队列里，等玩家把开关打开后被一次性
    -- 消费掉（表现为「刚打开鼠标就自己点了几下」）。
    local function mouseEnabled()
        local ok, MouseMenu = pcall(require, "framework.mouse_menu")
        if ok and MouseMenu and MouseMenu.isEnabled then
            local ok2, enabled = pcall(MouseMenu.isEnabled)
            if ok2 then return enabled == true end
        end
        -- 模块缺失（纯引擎测试）或设置层异常：不拦，宁可多收也不丢输入
        return true
    end

    --- 从宿主坐标对象取 x / y
    --
    -- 兼容三种形态：{x=,y=} 表（离线测试）、{x,y} 数组、Godot Vector2。
    local function numField(obj, key)
        local v
        local ok = pcall(function() v = obj[key] end)
        if ok then return tonumber(v) end
        return nil
    end

    local function vecXY(pos)
        if pos == nil then return nil, nil end
        local x = numField(pos, "x") or numField(pos, 1)
        local y = numField(pos, "y") or numField(pos, 2)
        return x, y
    end

    --- 注入一个鼠标按键事件
    --
    -- 字段名严格照 framework/input_manager.lua 的 enqueueMouseEvent 与
    -- main.lua 的鼠标回调：{ type = "pressed"|"released", x, y, button }。
    -- （time 由 enqueueMouseEvent 补，这里不填。）
    --
    -- 键号无需换算：契约 1=左/2=右/3=中，Godot 的 MOUSE_BUTTON_LEFT/RIGHT/MIDDLE
    -- 恰好也是 1/2/3（这是两个体系的巧合，不是通用规律，故显式记录）。
    --
    -- @param button number 1|2|3
    -- @param pos table|Vector2 逻辑像素坐标
    -- @param pressed boolean|nil 省略 = true
    -- @return boolean 是否成功
    function M._injectMouseButton(button, pos, pressed)
        if pressed == nil then pressed = true end

        local x, y = vecXY(pos)
        if x and y then
            shared.mouse.x, shared.mouse.y = x, y
        end

        local btn = math.floor(tonumber(button) or 1)
        -- **状态缓存先于开关判断**：mouseButton() 答的是「物理上是否按着」，
        -- 与「这个点击要不要进事件队列」是两件事。开关关着时缓存仍然要更新，
        -- 否则 mouseButton() 会答「没按」而玩家的手指明明按在屏幕上。
        shared.mouseButtons[btn] = pressed and true or false

        if not mouseEnabled() then return false end

        local IM = ensureIM()
        if not (IM and IM.enqueueMouseEvent) then return false end

        return pcall(IM.enqueueMouseEvent, {
            type   = pressed and "pressed" or "released",
            x      = x or shared.mouse.x,
            y      = y or shared.mouse.y,
            button = btn,
        })
    end

    --- 注入鼠标移动（只更新缓存的指针位置，不产生事件）
    --
    -- 鼠标移动不是离散事件：悬停高亮 / 菜单命中每帧轮询 mousePosition()，
    -- 每来一个 motion 就入队会把队列冲爆。
    --
    -- @param x number|Vector2
    -- @param y number|nil
    -- @return boolean
    function M._injectMouseMotion(x, y)
        local nx, ny = tonumber(x), tonumber(y)
        if nx == nil or ny == nil then
            nx, ny = vecXY(x)          -- 兼容直接传 Vector2
        end
        if nx == nil or ny == nil then return false end
        shared.mouse.x, shared.mouse.y = nx, ny
        return true
    end

    --- 注入一个触摸事件（按下 / 抬起）
    --
    -- **坐标不做换算**：Godot 的 InputEventScreenTouch.position 已经是逻辑像素
    -- （canvas_items 拉伸由引擎折算过了），而框架的布局表也用逻辑像素。
    -- 对照：LÖVE 的触摸位置是 0..1 归一量（其 EngineAPI 实现在那边乘了屏幕尺寸），
    -- 两边入参形态不同，但交付给调用方的都是**绝对像素**。
    --
    -- @param index number 触摸点索引（Godot 的 event.index）
    -- @param pos table|Vector2 逻辑像素坐标
    -- @param pressed boolean|nil 省略 = true
    -- @return boolean
    function M._injectTouch(index, pos, pressed)
        if pressed == nil then pressed = true end

        local i = math.floor(tonumber(index) or -1)
        if i < 0 then return false end

        if not pressed then
            -- 抬起：直接摘除。getTouches 只报「当前还按着」的点
            shared.touches[i] = nil
            return true
        end

        local x, y = vecXY(pos)
        if not (x and y) then return false end

        shared.touches[i] = { id = i, x = x, y = y }

        -- **同时记到「本帧新增」表**（见 getTouches 的说明）。
        -- 真机上一次快速点击是「按下 + 抬起」同一帧到达：
        -- 按下写 touches，抬起立刻删掉 → 下次 update 读 getTouches() 时是空的
        -- → 虚拟手柄永远收不到这次点击（实测：hitTest 能命中，但 emit 不触发）。
        shared.touchFresh = shared.touchFresh or {}
        shared.touchFresh[i] = { id = i, x = x, y = y }
        return true
    end

    --- **注入触摸拖动**（2026-12-10，虚拟摇杆"不跟手"的根因之二）
    --
    -- Godot 的 `InputEventScreenTouch` 只在按下/抬起时到达；按住移动发的是
    -- `InputEventScreenDrag`。原来这条链路**两端都没处理**：
    --   · `host.gd` 的 `_input` 没有 Drag 分支 ⇒ `_touches` 不更新
    --   · `boot_godot.on_input` 只转发 ScreenTouch ⇒ 本函数从未被调到
    -- 结果 `shared.touches[id]` 永远停在按下那一刻的坐标 ⇒
    -- `VirtualPad.update` 每帧读到同一个位置 ⇒ 高亮点只在按下时跳一下。
    --
    -- **只更新「状态」通道，不写 `touchFresh`**：拖动不是一次新的点击事件，
    -- 写进去会让虚拟手柄误判为「又按了一下」。
    --
    -- @param index number 触摸 id
    -- @param pos userdata|table Godot Vector2 或 {x,y}
    -- @return boolean 是否更新成功（手指不在 touches 里就忽略）
    function M._injectTouchDrag(index, pos)
        local i = math.floor(tonumber(index) or -1)
        if i < 0 or shared.touches[i] == nil then return false end
        local x, y = vecXY(pos)
        if not (x and y) then return false end
        shared.touches[i] = { id = i, x = x, y = y }
        return true
    end

    ------------------------------------------------------------------------
    -- 八、11 条契约
    ------------------------------------------------------------------------

    --- 取一个按键（非阻塞，消费键队列）
    --
    -- 与 LÖVE 版逐字对齐：从 package.loaded 找 InputManager，读它的队头。
    -- 返回值已经是 SDL keycode（onKeyPressed 入队时用 initKeyMap 翻过了），
    -- 所以这里**不做**任何键码换算 —— 换算是注入侧的职责（见文件头第二节）。
    --
    -- @return number SDL keycode；-1 = 无按键 / InputManager 未加载
    function M.getKey()
        local IM = loadedIM()
        if not IM then return -1 end

        local ok, key = pcall(function()
            return IM.getInstance():getKey()
        end)
        if ok and type(key) == "number" then return key end
        return -1
    end

    --- 等待按键（协程内 yield，非协程立刻返回 -1）
    --
    -- 见文件头第四节：绝不能在宿主主线程上 while + 睡眠。
    --
    -- @return number SDL keycode；非协程环境返回 -1
    function M.waitForKey()
        -- Lua 5.1 主线程里 coroutine.running() 返回 nil；
        -- 5.2+ / LuaJIT 返回 (thread, ismain)，主线程的 ismain == true。
        -- 两种都要判，否则 Lua 5.2+ 上会把主线程误认为协程。
        local co, ismain = coroutine.running()
        local inCoroutine = (co ~= nil) and (ismain ~= true)

        if not inCoroutine then
            debugLog("waitForKey: 非协程环境不支持阻塞等键，立即返回 -1" ..
                     "（Godot 主线程阻塞会冻结整个游戏）")
            return -1
        end

        -- 首选 scheduler 的协程通道：它把当前协程标成 waitingFor="key"，
        -- 由 CoroutineScheduler:update 每帧用 _peekKeyInternal 唤醒。
        local okSch, Scheduler = pcall(require, "framework.coroutine_scheduler")
        if okSch and Scheduler and Scheduler.getInstance then
            local inst = nil
            pcall(function() inst = Scheduler.getInstance() end)
            if inst and inst.isInCoroutine then
                local inScheduler = false
                pcall(function() inScheduler = inst:isInCoroutine() end)
                -- 注意：waitForKey 内部会 yield，**不能**包在 pcall 里：
                -- 标准 Lua 5.1 不允许跨 pcall 边界 yield
                --（"attempt to yield across metamethod/C-call boundary"）。
                if inScheduler then
                    return inst:waitForKey()
                end
            end
        end

        -- 退路：裸协程（不是 scheduler 创建的）→ 用原始 yield。
        -- 唤醒方需要主动 resume(co, key)；这是「尽力而为」的语义，
        -- 正式路径永远是 scheduler（framework 里所有等键都走它）。
        return coroutine.yield("key")
    end

    --- 设置按键重复参数（毫秒），同时启用重复
    --
    -- 语义照 LÖVE 版：delay > 0 视为「开」，且两者都 > 0 时才写参数。
    -- 参数单位换算（毫秒 → 秒）在这里做：InputManager 内部用秒，
    -- 而契约 / CONFIG（KeyRepeatDelay=300, KeyRepeatInterval=40）是毫秒。
    --
    -- @param delay number 首次重复延迟（毫秒；<=0 = 关闭重复）
    -- @param interval number 重复间隔（毫秒）
    -- @return boolean 是否作用到了 InputManager
    local function applyKeyRepeat(delay, interval)
        local inst = inputManagerInstance()
        if not inst then
            -- Godot 侧没有「引擎自动重复」可开：重复完全由 InputManager 的
            -- 定时器实现，管理器不在就没实体可设置。静默返回 false，不抛错。
            return false
        end

        local d  = tonumber(delay) or 0
        local iv = tonumber(interval) or 0

        -- pcall：InputManager:setKeyRepeat 内部会调 EngineAPI.debug.log，
        -- 纯引擎测试里 EngineAPI 可能没装
        return pcall(function()
            if inst.setKeyRepeat then
                inst:setKeyRepeat(d > 0)
            end
            if d > 0 and iv > 0 and inst.setKeyRepeatParams then
                inst:setKeyRepeatParams(d / 1000, iv / 1000)
            end
        end)
    end

    M.setKeyRepeat = applyKeyRepeat

    -- 契约里 setKeyRepeat 与 enableKeyRepeat 是**两条**（历史遗留：前者用毫秒，
    -- 后者在 engine_api 里也标毫秒，实现完全同义）。两条都必须存在：
    -- framework/jymain_adapter.lua 与 script/jymain.lua 调的是 enableKeyRepeat。
    M.enableKeyRepeat = applyKeyRepeat

    --- 取指针位置（逻辑坐标）
    --
    -- 优先向宿主实时查询（与 LÖVE 版一样，坐标已按 DPI/拉伸折算到逻辑空间，
    -- 与 DrawString / DrawRect 同一坐标系，调用方无需感知 DPI）。
    -- 查询不可用时退回最近一次注入的位置（离线测试 / 宿主未提供取点方法）。
    --
    -- **三种取法的顺序不能随便调**：
    --   ① get_local_mouse_position() —— **首选**。它返回「相对宿主节点」的坐标，
    --      而 host.gd 的所有绘制（draw_string/draw_rect）都发生在该节点的
    --      局部坐标里 → 两者天然同空间，菜单命中检测才不会整体偏移。
    --   ② get_global_mouse_position() —— 节点若带变换（将来加摄像机/缩放），
    --      局部与全局不同，但全局仍是「设计分辨率下的画布坐标」，可用。
    --   ③ viewport:get_mouse_position() —— 最后兜底。canvas_items 拉伸下它
    --      通常是逻辑坐标，但受 viewport 自己的变换影响，优先级最低。
    --
    -- 三者都试一遍而不是只挑一个：Godot 的各个取点在「窗口拉伸 / 高 DPI /
    -- 嵌入式子视口」组合下的行为不一致，单点依赖一旦踩中就表现为「鼠标整体
    -- 偏移几十像素」——不会报错，只能靠人眼发现。
    --
    -- @return number x, y；无指针设备返回 -1, -1（不是 nil）
    local function liveMousePosition()
        if not (Bridge and Bridge.node) then return nil, nil end

        local x, y
        pcall(function()
            local node = Bridge.node()
            if node == nil then return end

            local function try(method)
                if x and y then return end
                if type(node[method]) ~= "function" then return end
                local p = node[method](node)
                if p == nil then return end
                local px, py = tonumber(p.x), tonumber(p.y)
                if px and py then x, y = px, py end
            end

            try("get_local_mouse_position")
            try("get_global_mouse_position")

            if x and y then return end
            if type(node.get_viewport) == "function" then
                local vp = node:get_viewport()
                if vp and vp.get_mouse_position then
                    local p = vp:get_mouse_position()
                    local px, py = tonumber(p.x), tonumber(p.y)
                    if px and py then x, y = px, py end
                end
            end
        end)

        if x == nil or y == nil then return nil, nil end
        return x, y
    end

    function M.mousePosition()
        local x, y = liveMousePosition()
        if x and y then
            shared.mouse.x, shared.mouse.y = x, y
            return x, y
        end
        if type(shared.mouse.x) == "number" and shared.mouse.x >= 0 then
            return shared.mouse.x, shared.mouse.y
        end
        return -1, -1
    end

    --- 查询鼠标按键是否按下（状态查询，不是事件）
    --
    -- 直接问宿主（Godot 的 Input 单例），这样「按下期间持续为 true」是真实状态，
    -- 而不是我们缓存的历史。宿主查不到时退回注入时维护的缓存。
    --
    -- @param button number 1=左 2=右 3=中
    -- @return boolean
    function M.mouseButton(button)
        local btn = math.floor(tonumber(button) or 1)

        local Input = godotInput()
        if hasMethod(Input, "is_mouse_button_pressed") then
            local ok, down = pcall(function()
                return Input:is_mouse_button_pressed(btn)
            end)
            if ok then return down == true end
        end

        return shared.mouseButtons[btn] == true
    end

    -- 轴名 → Godot 常量名 + 兜底序号
    --
    -- 这张表同时就是**轴名闭集**（6 个，与 SDL / Godot / Unreal 一致）：
    -- 查不到即非法轴名，一律返回 0。闭集外的名字不能「透传」给宿主 ——
    -- 那会让拼错的轴名在某个引擎上碰巧有值、在另一个上恒为 0（静默差异）。
    --
    -- 兜底序号按 Godot 4 的 JoyAxis 枚举：
    --   LEFT_X=0 LEFT_Y=1 RIGHT_X=2 RIGHT_Y=3 TRIGGER_LEFT=4 TRIGGER_RIGHT=5
    -- （优先读全局常量：绑定层若没导出枚举，序号仍能工作，避免整条轴失效。）
    local AXIS_SPEC = {
        leftx       = { const = "JOY_AXIS_LEFT_X",       index = 0 },
        lefty       = { const = "JOY_AXIS_LEFT_Y",       index = 1 },
        rightx      = { const = "JOY_AXIS_RIGHT_X",      index = 2 },
        righty      = { const = "JOY_AXIS_RIGHT_Y",      index = 3 },
        triggerleft = { const = "JOY_AXIS_TRIGGER_LEFT", index = 4 },
        triggerright= { const = "JOY_AXIS_TRIGGER_RIGHT",index = 5 },
    }

    --- 已连接手柄的数量
    --
    -- **下标基数必须两种都试**：lua-gdextension 的 Godot Array 走原生
    -- `operator[]`（0 起），而部分封装层会补成 1 起。写死任一种都会在另一种
    -- 上「少认一个设备」；而 getAxis 只取第一个设备，后果是「插了手柄但摇杆
    -- 没反应」，没有任何报错。所以先 `size()`，再 `#pads` 兜底。
    local function joypadCount(pads)
        if pads == nil then return 0 end
        if hasMethod(pads, "size") then
            local ok, n = pcall(function() return pads:size() end)
            if ok and type(n) == "number" then return n end
        end
        local ok, n = pcall(function() return #pads end)
        if ok and type(n) == "number" then return n end
        return 0
    end

    --- 按索引读设备号（越界 / 读失败返回 nil，不抛错）
    local function joypadAt(pads, i)
        if pads == nil then return nil end
        local ok, v = pcall(function() return pads[i] end)
        if ok and type(v) == "number" then return v end
        return nil
    end

    --- 探测第一个已连接手柄
    --
    -- @return number|nil device, number count
    local function firstJoypad()
        local Input = godotInput()
        if not hasMethod(Input, "get_connected_joypads") then return nil, 0 end

        local pads
        local ok = pcall(function() pads = Input:get_connected_joypads() end)
        if not ok or pads == nil then return nil, 0 end

        local count = joypadCount(pads)
        if count <= 0 then return nil, 0 end

        -- 0 起优先（Godot 原生），没有再试 1 起
        local device = joypadAt(pads, 0) or joypadAt(pads, 1)
        return device, count
    end

    --- 读一个物理轴（每帧状态查询）
    --
    -- 只取第一个手柄（单手柄场景；多手柄选择留给将来的设备绑定）。
    -- 无手柄 / 轴名非法 / 宿主无手柄 API 一律返回 0 —— 宽容失败，
    -- 让上层不必区分「没设备」与「摇杆在中位」。
    --
    -- @param name string 6 个闭集之一
    -- @return number -1..1（扳机 0..1）
    function M.getAxis(name)
        local spec = type(name) == "string" and AXIS_SPEC[name] or nil
        if not spec then return 0 end

        local Input = godotInput()
        if not hasMethod(Input, "get_joy_axis") then return 0 end

        local device = firstJoypad()
        if device == nil then return 0 end

        local axis = rawget(_G, spec.const)
        if type(axis) ~= "number" then axis = spec.index end

        local ok, v = pcall(function()
            return Input:get_joy_axis(device, axis)
        end)
        if not ok or type(v) ~= "number" then return 0 end

        -- 扳机归一化到 0..1（契约要求）
        --
        -- 摇杆是双极（-1..1），扳机是单极（0..1）。Godot 4 的触发器轴
        -- 已经是 0..1（松手 0、按到底 1），SDL2 的 SDL_CONTROLLER_AXIS_TRIGGER*
        -- 也是 0..1，所以这里**不做**折半映射 —— 那会把「松手 = 0」错算成
        -- 0.5（一半力度），任何读扳机的逻辑都会以为它一直被半按着。
        --
        -- 只做防御性钳制：个别驱动/旧版行为会在松手时报 -1（照搬摇杆的
        -- 双极语义），钳到 0 后语义仍然正确（「没按」）。这比折半映射安全：
        -- 只有在「宿主真的用 -1..1 表示扳机」时才会损失中间值的分辨率，
        -- 而那种宿主本来就很罕见，且损失的只是模拟量精度，不是「一直按着」
        -- 这种会卡住游戏的错误状态。
        if name == "triggerleft" or name == "triggerright" then
            if v < 0 then v = 0 end
        end

        -- 防御：部分驱动给略超 [-1,1] 的值
        if v < -1 then v = -1 elseif v > 1 then v = 1 end
        return v
    end

    --- 查询输入能力
    --
    -- gamepad 的语义与 LÖVE 版一致：**「引擎具备手柄子系统」**，不是
    -- 「此刻插着手柄」（那会随插拔抖动，调用方没法据此做静态布局决策）。
    -- 所以只要宿主有 get_connected_joypads（Godot 恒有），就报 true ——
    -- 这与契约注释里 `#list >= 0` 的写法等价。
    --
    -- touch 恒为 true：Godot 的 InputEventScreenTouch 在任何平台都可被投递，
    -- 用 is_touchscreen_available() 反而会把「Android 平板外接键盘」误报成
    -- 不支持触摸。pointer 恒为 true（鼠标/触摸/手柄光标都算指针）。
    -- vr = false 是契约留槽（ADR-7：结构支持 source="vr"，但没有实现）。
    --
    -- @return table { pointer, touch, gamepad, vr }
    function M.getCapabilities()
        local Input = godotInput()
        local hasJoyApi = hasMethod(Input, "get_connected_joypads")
        return {
            pointer = true,
            touch   = true,
            gamepad = hasJoyApi,
            vr      = false,
        }
    end

    --- 指针位置（设备无关的「位置」语义）
    --
    -- 当前委托 mousePosition()：桌面与 Android 接鼠标时都走它；触摸的
    -- 「位置」由 getTouches() 单独提供（多指，不能压成一个点）。
    -- 将来接 VR 射线时在本函数内合并优先级，契约不变。
    --
    -- @return number x, y
    function M.getPointerPosition()
        return M.mousePosition()
    end

    --- 取出一个语义动作（非阻塞，消费动作队列）
    --
    -- 读的是 InputManager 的**动作队列**（与键队列是两条独立通道，ADR-5）。
    -- 注意它不过滤 source（与 getAction 一致）；只要「玩家真按键」的调用方
    -- 应改用 getActionKeyOnly（见 framework 里对应注释）。
    --
    -- @return string|nil 动作名（如 "ui.accept"）；无动作 / 模块缺失返回 nil
    function M.pollAction()
        local IM = loadedIM()
        if not IM or not IM.getAction then return nil end

        local ok, action = pcall(IM.getAction)
        if ok and type(action) == "string" then return action end
        return nil
    end

    --- 读取当前所有触摸点
    --
    -- 遍历注入时维护的 shared.touches，返回**值拷贝**（调用方改了不影响引擎），
    -- 坐标是逻辑像素（与布局表同一坐标系）。
    -- 按索引排序输出，保证同一组触摸点每帧顺序稳定（多指逻辑容易踩顺序坑）。
    --
    -- 无触摸能力时返回空表（不是 nil，避免调用方做 nil 判断）。
    --
    -- @return table { {id=, x=, y=}, ... }
    function M.getTouches()
        local out = {}
        local seen = {}
        local ids = {}

        -- **合并两个来源**：
        --   ① shared.touches   —— 当前还按着的点（持续状态）
        --   ② shared.touchFresh —— 自上次 getTouches 以来**新按下过**的点
        --
        -- 为什么需要 ②：真机上一次快速点击是「按下 + 抬起」在**同一帧**到达。
        -- 若只看 ①，抬起时已被删掉，调用方（虚拟手柄）下次轮询看到的是空表，
        -- 这次点击就凭空消失了 —— 实测表现为「按钮画出来了、hitTest 也能命中，
        -- 但点了没反应」。
        --
        -- 语义上 ② 属于「事件」通道（读过即清），而 ① 是「状态」通道，
        -- 与 input.getKey 的队列语义一致（一次点击只被消费一次）。
        -- **touchFresh 只用来"补一次已离开的点击"，不能覆盖还按着的点的最新坐标**
        -- （2026-12-11 用户实测：虚拟摇杆"不跟手"的最终根因）
        --
        -- `touchFresh` 是按下那一刻的快照。原来这里无条件把它写进 out 并置
        -- `seen[idx]=true` ⇒ 下面遍历 `shared.touches`（**持续更新**的真实位置）
        -- 时 `not seen[idx]` 把它跳过 ⇒ `getTouches` 永远返回**按下时的坐标** ⇒
        -- 虚拟摇杆的高亮点只在按下时跳一下，之后怎么拖都不动。
        --
        -- 正确语义：
        --   · 点**还在** `shared.touches` 里 ⇒ 用它（最新坐标），忽略 fresh
        --   · 点**已不在** touches 里（同帧按下+抬起）⇒ 用 fresh 补一次
        for idx, t in pairs(shared.touchFresh or {}) do
            if type(t) == "table"
                and type(t.x) == "number" and type(t.y) == "number"
                and shared.touches[idx] == nil then
                out[#out + 1] = { id = t.id or idx, x = t.x, y = t.y }
                seen[idx] = true
            end
        end
        -- 事件通道读过即清（下一帧不再重复上报）
        shared.touchFresh = {}

        for idx, t in pairs(shared.touches) do
            if not seen[idx] and type(t) == "table"
                and type(t.x) == "number" and type(t.y) == "number" then
                ids[#ids + 1] = idx
            end
        end
        table.sort(ids)
        for _, idx in ipairs(ids) do
            local t = shared.touches[idx]
            out[#out + 1] = { id = t.id or idx, x = t.x, y = t.y }
        end

        return out
    end

    ------------------------------------------------------------------------
    -- 九、非契约辅助
    ------------------------------------------------------------------------

    --- Godot keycode → SDL keycode
    --
    -- 契约的 11 条里没有它，但 boot_godot.lua 的事件泵直接调用了
    -- `EngineAPI.input.godotKeyToSDL(event.keycode)`。把它实现掉，宿主的
    -- 事件泵无需改动；数据源仍是 godot_bridge 的 KEYMAP（同一张表，零漂移）。
    --
    -- @param gk number Godot keycode
    -- @return number|nil
    function M.godotKeyToSDL(gk)
        if Bridge and Bridge.godotKeyToSDL then
            local ok, sdl = pcall(Bridge.godotKeyToSDL, gk)
            if ok then return sdl end
        end
        return nil
    end

    --- 导出「SDL keycode → 键名」表副本（排障 / 与 framework 反查表对账用）
    --
    -- 不缓存、每次新建：调用频率极低（测试 / 打印），但能防止外部改坏内部表。
    -- @return table
    function M._keyMap()
        local out = {}
        for code, name in pairs(LOVE_KEY_BY_SDL) do
            out[code] = name
        end
        return out
    end

    return M
end

-- ---------------------------------------------------------------------------
-- 十、装配（两种约定都支持，见文件头第五节）
-- ---------------------------------------------------------------------------
if type(A) == "table" then
    -- 约定 A（IMPL_CONTRACT.md）：本文件是函数体，
    -- 由 loadfile(path)(Bridge, shared) 调用 → 参数已在 A / B
    return build(A, B)
end

-- 约定 B（engine_godot.lua 现状）：require(path) 返回一张表，随后被
-- (Bridge, shared) 调用 → 返回带 __call 的表，调用时再构建
return setmetatable({}, {
    __call = function(_, Bridge, shared)
        return build(Bridge, shared)
    end,
})
