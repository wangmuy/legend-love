-- virtual_pad.lua
-- 虚拟手柄（屏幕上的 D-pad + 按钮），逻辑层
--
-- 分层（见 openspec/changes/input-action-layer/design.md ADR-9）：
--
--   本文件     触摸点 → 按钮命中 → 产出动作事件（**纯逻辑**）
--      ▼
--   EngineAPI.render   绘制（引擎特性）
--   EngineAPI.input.getCapabilities()  能力声明
--
-- **本文件不得直接调用 love.\***：绘制必须经 EngineAPI。
-- 理由：「哪块区域算 UP」是布局与玩法逻辑，不是引擎特性；
--       「怎么画半透明圆」才是引擎特性。参考库 MobileControlsLibrary
--       把两者混在 85 行里且坐标硬编码，所以不可复用。
--
-- 布局用**锚点 + 边距**而不是屏幕比例（ADR-9）：
--   比例布局在超宽屏上会把按钮拉到手指够不到的地方；
--   引擎原生 UI（Godot 的 TouchScreenButton）会把框架绑死到具体引擎。
--   锚点 + 边距只用 4 个数字，框架无需知道屏幕尺寸就能校验合法性。

local InputActions = require("framework.input_actions")
local InputBindings = require("framework.input_bindings")

local VirtualPad = {}

-- ---------------------------------------------------------------------------
-- 布局（可被游戏覆盖）
-- ---------------------------------------------------------------------------
-- anchor: "bottom-left" | "bottom-right" | "top-left" | "top-right"
-- ox/oy:  相对锚点的偏移（像素，负值向内）
-- r:      半径（像素）
--
-- 默认值照桌面/平板横屏：左手 D-pad、右手 A/B。

VirtualPad.DEFAULT_BUTTONS = {
    -- **左侧摇杆盘**（2026-12-09）：一个圆盘，按角度划分 4 个方向扇区。
    --
    -- 为什么用摇杆而不是 D-pad：为将来的"模拟量玩法"铺路
    -- （`input_actions` 的 value 字段已预留 "0..1 摇杆派生事件带力度"）。
    -- 现在摇杆**输出离散方向**，消费方完全不用改；将来要模拟量时，
    -- emit 已经能带 value，链路不用重构。
    -- **尺寸**（2026-12-10 用户实测：太小、不灵敏）
    --   摇杆 110→150（+36%），A 64→78（+22%），B 56→70（+25%），菜单 44→56（+27%）
    --   同时把摇杆中心外移到 ox=180，避免放大后压住屏幕左边。
    { id = "stick", action = InputActions.UP, anchor = "bottom-left",
      ox = 180, oy = -185, r = 150, label = "", kind = "joystick" },
    -- 右手两个动作键
    { id = "accept", action = InputActions.ACCEPT, anchor = "bottom-right",
      ox = -120, oy = -250, r = 78, label = "A" },
    { id = "cancel", action = InputActions.CANCEL, anchor = "bottom-right",
      ox = -255, oy = -140, r = 70, label = "B" },
    -- 系统菜单键
    { id = "menu", action = InputActions.MENU, anchor = "top-right",
      ox = -88, oy = 88, r = 56, label = "≡" },
}

--- 平台默认值（照 mouse_menu.lua 的 platformDefaults 模式）
--
-- Android/iOS 没有物理键盘，虚拟手柄是唯一可行输入 → 默认开；
-- 桌面有键鼠，玩家不想屏幕上多两个半透明圆 → 默认关。
-- **但两者都要能在设置菜单手动开关**（Android 接蓝牙鼠标/手柄的情况真实存在）。
VirtualPad.PLATFORM_DEFAULTS = {
    Android = true,
    iOS     = true,
    Windows = false,
    Linux   = false,
    macOS   = false,
}

VirtualPad.SETTINGS_KEY = "input.virtualPad"

-- ---------------------------------------------------------------------------
-- 内部状态
-- ---------------------------------------------------------------------------
local buttons = {}          -- 生效的按钮表（带按下状态）
local enabled = false
local initialized = false

--- 计算某按钮在屏幕上的圆心（锚点 + 边距 → 绝对坐标）
--
-- 这是布局的唯一"翻译"点：所有绘制与命中都走它，保证两者永远一致。
--
-- @param button table
-- @param screenW number
-- @param screenH number
-- @return number x, y
function VirtualPad.buttonCenter(button, screenW, screenH)
    local ox = button.ox or 0
    local oy = button.oy or 0
    local x, y
    local anchor = button.anchor or "bottom-left"
    if anchor == "bottom-left" then
        x, y = ox, screenH + oy
    elseif anchor == "bottom-right" then
        x, y = screenW + ox, screenH + oy
    elseif anchor == "top-left" then
        x, y = ox, oy
    elseif anchor == "top-right" then
        x, y = screenW + ox, oy
    else
        -- 未知锚点：退回左上，且不报错（布局错误不应该崩主循环）
        x, y = ox, oy
    end
    return math.floor(x), math.floor(y)
end

--- 把一个触摸点映射成命中的按钮
--
-- 返回 nil 表示没命中任何按钮（触摸落在空白处，应穿透给游戏逻辑）。
--
-- 为什么按**距离**判命中而不是矩形：圆形按钮用距离最直观，且与绘制一致
-- （绘制是 circle("fill", ..., r)）。用矩形框会在圆角处误判。
--
-- @param tx number 触摸 x
-- @param ty number 触摸 y
-- @param screenW number
-- @param screenH number
-- @return table|nil 命中的按钮
function VirtualPad.hitTest(tx, ty, screenW, screenH)
    for _, b in ipairs(buttons) do
        if b.kind == "joystick" then
            -- 摇杆盘由 update 内部单独处理，不进按钮命中：
            -- 否则它会被当成一个巨大圆形按钮抢走落在盘内的点击。
        else
        local cx, cy = VirtualPad.buttonCenter(b, screenW, screenH)
        local dx, dy = tx - cx, ty - cy
        local r = b.r or 0
        if (dx * dx + dy * dy) <= (r * r) then
            return b
        end
        end
    end
    return nil
end

--- 设置布局（游戏可覆盖 DEFAULT_BUTTONS）
-- @param list table 按钮列表
function VirtualPad.setLayout(list)
    buttons = {}
    for _, spec in ipairs(list or {}) do
        InputBindings.tickRepeat("virtualPad:" .. tostring(spec.id), false, 0)
        buttons[#buttons + 1] = {
            id     = spec.id,
            action = spec.action,
            anchor = spec.anchor,
            ox     = spec.ox,
            oy     = spec.oy,
            r      = spec.r or 48,
            label  = spec.label or "",
            kind   = spec.kind or "button",
            pressed = false,
            touchId = nil,
        }
    end
    return true
end

--- 取当前布局（只读副本，供绘制用）
function VirtualPad.getLayout()
    local out = {}
    for _, b in ipairs(buttons) do
        out[#out + 1] = {
            id = b.id, action = b.action, anchor = b.anchor,
            ox = b.ox, oy = b.oy, r = b.r, label = b.label,
            kind = b.kind,          -- 绘制/排障需要区分摇杆与动作键
            pressed = b.pressed,
        }
    end
    return out
end

--- 初始化（幂等）
--
-- @param opts table { layout = 按钮列表（可选） }
function VirtualPad.init(opts)
    if initialized then return true end
    opts = opts or {}
    VirtualPad.setLayout(opts.layout or VirtualPad.DEFAULT_BUTTONS)
    enabled = false
    initialized = true
    return true
end

--- 当前是否启用
function VirtualPad.isEnabled()
    return enabled == true
end

--- 开关
function VirtualPad.setEnabled(flag)
    enabled = flag == true
    if not enabled then
        -- 关闭时清掉所有按下状态，避免重新打开时"残留按住"
        for _, b in ipairs(buttons) do
            InputBindings.tickRepeat("virtualPad:" .. tostring(b.id), false, 0)
            b.pressed = false
            b.touchId = nil
        end
    end
    return true
end

-- ---------------------------------------------------------------------------
-- 触摸处理 → 动作事件
-- ---------------------------------------------------------------------------

--- 喂入当前帧的触摸列表，产出动作事件
--
-- touches 形状：{ {id=, x=, y=}, ... }  —— 由引擎侧提供（见 engine_love2d）
--
-- **一个手指只归属一个按钮**：手指 A 按住 UP 后滑到 RIGHT，仍算 UP。
-- 否则拖动会串键（按下 UP 又触发 RIGHT，玩家看到角色乱走）。
--
-- 边沿语义：只有「从未按下 → 按下」才产事件；按住期间靠重复器
-- （InputBindings.tickRepeat）连发。这与键盘的 keyRepeat 行为对齐。
--
-- @param touches table
-- @param screenW number
-- @param screenH number
-- @param now number 当前时间（秒）
-- @param emit function(action, touchId, isRepeat) 产出事件的回调
-- @return number 本帧产出的事件数
function VirtualPad.update(touches, screenW, screenH, now, emit)
    if not enabled then return 0 end
    if type(touches) ~= "table" then return 0 end
    if type(emit) ~= "function" then return 0 end

    local fired = 0

    -- 1) 先处理"已在按住"的手指：只更新位置，不换按钮
    local activeById = {}
    for _, b in ipairs(buttons) do
        if b.kind ~= "joystick" and b.pressed and b.touchId ~= nil then
            activeById[b.touchId] = b
        end
    end

    -- **摇杆盘**（2026-12-09）：一个触摸点驱动一个圆盘，按角度出离散方向。
    --
    -- 与逐按钮判定分开：摇杆要的是"相对圆心的偏移方向"，而不是"落在哪个圆里"。
    -- 一个手指在盘内移动时方向可以变（这就是摇杆的意义），
    -- 所以它**不走**「手指归属某按钮后不换键」那条规则。
    for _, stick in ipairs(buttons) do
        if stick.kind == "joystick" then
            local cx, cy = VirtualPad.buttonCenter(stick, screenW, screenH)
            local r = stick.r or 100
            -- 找落在盘内（含半径外一点余量）的手指
            local owner = nil
            if stick.touchId ~= nil then
                for _, t in ipairs(touches) do
                    if t and t.id == stick.touchId then owner = t break end
                end
            end
            if owner == nil then
                -- **必须从中心附近起手**（2026-12-10 用户需求）
                --
                -- 用户要的是「点击拖拽的摇杆：从中心点击开始，到四个方向边缘」。
                -- 原来在 1.2r 内任意位置点一下就能激活 —— 那更像虚拟触摸板，
                -- 玩家手指落在哪都不确定中心在哪，方向判定会跳。
                --
                -- 现在只有落在**中心启动区**（半径 45% 以内）才捕获这个手指，
                -- 之后手指拖到哪都行（盘内盘外都跟），方向按相对**圆心**的偏移算。
                -- 圆心固定 = 玩家看到摇杆盘的那一刻就知道起点在哪。
                local startR = r * VirtualPad.STICK_START_RATIO
                for _, t in ipairs(touches) do
                    if t and t.id ~= nil then
                        local dx, dy = t.x - cx, t.y - cy
                        if (dx * dx + dy * dy) <= (startR * startR) then
                            owner = t
                            break
                        end
                    end
                end
            end
            local action, ratio = nil, 0
            if owner == nil then
                -- **真正的松手**（手指已从 touches 消失）：清全部状态
                stick.grabbed = false
                stick.lastDX, stick.lastDY = 0, 0
                stick.touchId = nil
                stick.action = nil
                stick.pressed = false
            end
            if owner ~= nil then
                local odx, ody = owner.x - cx, owner.y - cy
                action, ratio = VirtualPad.stickToAction(odx, ody, r)
                -- **摇杆头的位置每帧都要更新**（2026-12-10 用户实测：
                -- 「高亮点没有随手变位置，感觉没有即时反馈」）
                --
                -- 原来 lastAngle 只在这个 if 块里算，而方向不变时走的是
                -- 下面的 elseif 分支 —— 视觉上拇指头就冻在第一次的角度，
                -- 手指在同一象限里移动完全没有反馈。这里改成**只要手指抓住
                -- 就每帧更新比例与角度**，与方向判定解耦。
                stick.lastRatio = ratio or 0
                -- **抓住状态与方向无关**：手指按在中心（死区）也算抓住，
                -- 这样待命点会有「被按住」的视觉反馈（2026-12-10）。
                stick.grabbed = true
                stick.lastDX, stick.lastDY = odx, ody
                if odx ~= 0 or ody ~= 0 then
                    --  在 Lua 5.3+ 被弃用（5.4 仍保留兼容层），
                    -- 这里优先用 atan2，取不到就退到双参 atan（5.3+ 支持）。
                    stick.lastAngle = math.atan2 and math.atan2(ody, odx)
                        or math.atan(ody, odx)
                end
            end
            if action ~= stick.action then
                -- **方向变了**（2026-12-10 修「连续拖动不换方向」）
                --
                -- 原来的两个问题：
                --   ① 无方向时把 `stick.action` 写成 `InputActions.UP`
                --      ⇒ 从中心拖到上方时 `action == stick.action`（都是 UP）
                --      ⇒ 判定「没变」⇒ 不出事件
                --   ② 换方向时旧方向的重复事件还积压在 actionQueue 里，
                --      下游每帧只消费一条 ⇒ 新方向要等几十帧才生效
                --
                -- 修法：无方向时置 nil（而不是 UP）；换方向时清掉队列里
                -- 遗留的摇杆事件，让新方向立刻生效。
                local prev = stick.action
                stick.pressed = (action ~= nil)
                stick.action = action            -- **nil 就是 nil，不要顶替成 UP**
                -- **手指归属不能让"动作变化"顺手清掉**（2026-12-10 用户实测：
                -- 「第一次拖动换方向后就不跟手了」）。
                --
                -- 原来写 `stick.touchId = owner and owner.id or nil` ——
                -- 但这个 if 的进入条件是 `action ~= stick.action`，拇指划过
                -- 死区时 action=nil 也会进 => touchId 被清空 => 下一帧找不到
                -- owner => grabbed=false => 高亮点冻住、按键也没响应。
                --
                -- 手指的归属只由"是否还在 touches 里"决定（上面那段 owner 查找），
                -- 这里绝不能因为方向变化而改写它。
                if owner ~= nil then stick.touchId = owner.id end
                stick.lastRatio = ratio or 0
                if action ~= nil and action ~= prev then
                    emit(action, stick.touchId, false, ratio)
                    fired = fired + 1
                end
                -- 重置重复器：换方向时不该继承上一个方向的连发相位
                InputBindings.tickRepeat("virtualPad:stick", false, now)
            elseif action ~= nil then
                stick.lastRatio = ratio or 0
                local repeatCount = InputBindings.tickRepeat("virtualPad:stick", true, now)
                for _ = 1, repeatCount do
                    emit(action, stick.touchId, true, ratio)
                    fired = fired + 1
                end
            end
        end
    end

    -- 2) 逐个触摸点判定
    for _, t in ipairs(touches) do
        if t and t.id ~= nil then
            local owner = activeById[t.id]
            if owner then
                -- 手指已归属某按钮：不重新命中（防串键）
                if owner.touchId ~= t.id then
                    owner.touchId = t.id
                end
            else
                local hit = VirtualPad.hitTest(t.x, t.y, screenW, screenH)
                if hit and not hit.pressed then
                    hit.pressed = true
                    hit.touchId = t.id
                    emit(hit.action, t.id, false)
                    fired = fired + 1
                elseif hit and hit.pressed and hit.touchId == nil then
                    hit.touchId = t.id
                end
            end
        end
    end

    -- 3) 处理松开：本帧没有对应触摸 ID 的按钮视为已松手
    local presentIds = {}
    for _, t in ipairs(touches) do
        if t and t.id ~= nil then presentIds[t.id] = true end
    end
    for _, b in ipairs(buttons) do
        if b.pressed and b.touchId ~= nil and not presentIds[b.touchId] then
            b.pressed = false
            b.touchId = nil
        end
        local repeatCount = InputBindings.tickRepeat(
            "virtualPad:" .. tostring(b.id), b.pressed, now)
        for _ = 1, repeatCount do
            emit(b.action, b.touchId, true)
            fired = fired + 1
        end
    end

    return fired
end

function VirtualPad.isHeld(action)
    for _, b in ipairs(buttons) do
        if b.action == action then return b.pressed == true end
    end
    return false
end

--- 清空按下状态（场景切换等）
function VirtualPad.reset()
    for _, b in ipairs(buttons) do
        InputBindings.tickRepeat("virtualPad:" .. tostring(b.id), false, 0)
        b.pressed = false
        b.touchId = nil
        -- **摇杆的附加状态必须一起清**（2026-12-10）：
        -- 原来只清 pressed/touchId，`grabbed`/`action`/`lastDX`/`lastDY`
        -- 残留 ⇒ 状态切换后摇杆可能"以为手指还按着"，
        -- 表现为「第二次按下没反应、高亮点不跟手」。
        if b.kind == "joystick" then
            b.grabbed = false
            b.action = nil
            b.lastDX, b.lastDY = 0, 0
            b.lastRatio, b.lastAngle = 0, nil
        end
    end
end

-- ---------------------------------------------------------------------------
-- 绘制（经 EngineAPI.render，不直接调 love.*）
-- ---------------------------------------------------------------------------

--- 每帧绘制
--
-- @param screenW number
-- @param screenH number
-- @return boolean 是否画了东西
function VirtualPad.draw(screenW, screenH)
    if not enabled then return false end
    local EngineAPI = rawget(_G, "EngineAPI")
    if not (EngineAPI and EngineAPI.render and EngineAPI.render.fillRect) then
        return false
    end

    -- **半透明参数**（2026-12-10 用户实测：原来完全不透明，因为
    -- `Bridge.color` 只认第二参数 alpha、忽略表里的 `c.a`，已修）。
    -- 现在这些值才真正生效 —— 全屏游戏里不透明圆盘会挡住地图。
    local baseAlpha = 0.30
    local pressAlpha = 0.55

    -- **画一个「圆」**：EngineAPI.render 只有 fillRect，没有 drawCircle。
    -- 用若干条水平带拼出圆盘（圆的面积近似）：条数越多越圆，但每帧调用也越多。
    --
    -- 12 条是实测的性价比点：直径 220px 的摇杆盘，12 条时边缘锯齿在
    -- 手机上肉眼不可见，而每帧只多 12 次 fillRect（相对战斗 3000+ 次可忽略）。
    -- **画一个平滑的圆**（2026-12-10 修「边缘不像光滑圆形」）
    --
    -- `EngineAPI.render` 只有 fillRect。用「水平带」拼圆时，带的**高度**就是
    -- 锯齿的粒度：原来 `r/9`（r=150 时 16 条，每条 19px 高）⇒ 边缘是明显的
    -- 台阶，尤其在大圆上肉眼可见。
    --
    -- 改进两点：
    --   ① **带高 3px（不再随半径放大）**：原 `r/9` 在 r=150 时是 19px/带，
    --      台阶肉眼可见；3px 足够平滑，且次数可控。
    --      **不能更细**：`render.fillRect` 每次都 `flushBatchIfNeeded()`
    --      （打断渲染批次），2px 带高在 r=150 时要 150 次/圆 × 4 个圆 = 600 次/帧，
    --      会明显拖慢帧率；3px 是「平滑 vs 批次打断」的折中点（约 400 次/帧）。
    --   ② **左右边界取整数像素 + 内缩半带**：相邻带的半宽差通常 <1px，
    --      取整后台阶更规矩；用「带上沿/下沿较窄者」算半宽，圆边缘不溢出。
    local function fillCircle(cx, cy, r, color)
        if r <= 0 then return true end
        -- **带高 2px**（2026-12-10 用户截图实测：3px 在 1080p 下仍有台阶）
        --
        -- 代价：r=150 要 150 条带。每帧 4 个圆约 400~500 次 fillRect
        -- （每次打断渲染批次）。只在触摸设备启用，可接受；
        -- 若将来帧率吃紧，把这里改回 3 并接受轻微台阶。
        local bandH = 2
        local count = math.max(2, math.floor((2 * r) / bandH))
        bandH = (2 * r) / count
        for i = 0, count - 1 do
            local y0 = cy - r + i * bandH
            local yc = y0 + bandH / 2 - cy
            if math.abs(yc) <= r then
                -- 半宽取「该带上沿与下沿」中较窄的一个，圆边缘更收紧不溢出
                local dyIn = math.max(0, math.abs(yc) - bandH / 2)
                local halfW = math.sqrt(math.max(0, r * r - dyIn * dyIn))
                local x0 = math.floor(cx - halfW + 0.5)
                local x1 = math.floor(cx + halfW + 0.5)
                if x1 > x0 then
                    local ok = pcall(EngineAPI.render.fillRect,
                        x0, y0, x1, y0 + bandH, color)
                    if not ok then return false end
                end
            end
        end
        return true
    end

    for _, b in ipairs(buttons) do
        local cx, cy = VirtualPad.buttonCenter(b, screenW, screenH)
        local r = b.r or 48
        local alpha = b.pressed and pressAlpha or baseAlpha
        if b.kind == "joystick" then
            -- **摇杆盘**（2026-12-10 重做）
            --
            -- 用户反馈：「半透明后不明显，需要高亮的外围表达按键范围」。
            -- 所以改成三层：
            --   ① 外圈**亮边**（不透明描边，半径 r）—— 明确"按到哪里算范围内"
            --   ② 内盘半透明填充（0.86r）—— 看清是摇杆但能透出地图
            --   ③ 拇指头（0.30r）—— 跟随手指；未按下时在圆心画个"待命点"
            --
            -- 描边用「大圆减中圆」的两层填充实现：先画 r 的亮圈，
            -- 再用内盘色盖住 r*0.90 以内，露出的环就是边框。
            -- **对比度**（2026-12-10 用户截图：整体发灰、看不出层次）
            -- 亮边提到 0.92、内盘压到 0.55 —— 环与盘拉开明暗差，
            -- 边缘在深色地图上也能看清。
            fillCircle(cx, cy, r,
                { r = b.pressed and 0.55 or 0.30,
                  g = b.pressed and 0.85 or 0.62,
                  b = b.pressed and 1.00 or 0.88,
                  a = b.pressed and 0.98 or 0.92 })   -- ① 亮边（高亮外圈）
            fillCircle(cx, cy, r * 0.88,
                { r = 0.06, g = 0.08, b = 0.12, a = 0.55 })   -- ② 半透明内盘
            -- **拇指头位置：直接用记录的精确偏移**（2026-12-10）
            --
            -- 原来走 angle + cos/sin 还原，且只在方向变化时更新 ⇒ 拇指头冻住。
            -- 现在 update 每帧把 `lastDX/lastDY` 存下来，这里**按比例缩放**：
            -- 手指偏移超过半径就贴到边缘（视觉上"推到底"），
            -- 所以拇指头永远跟着手指走，手感即时。
            local hx, hy = cx, cy
            if b.grabbed then
                local dxp = b.lastDX or 0
                local dyp = b.lastDY or 0
                local d = math.sqrt(dxp * dxp + dyp * dyp)
                local maxPush = r * 0.62          -- 拇指头能移动的最大距离
                if d > maxPush and d > 0 then
                    local k = maxPush / d
                    dxp, dyp = dxp * k, dyp * k
                end
                hx, hy = cx + dxp, cy + dyp
            end
            -- ③ 拇指头：抓住时更亮更大；未抓住时是"待命点"
            local hr = b.grabbed and (r * 0.30) or (r * 0.22)
            fillCircle(hx, hy, hr,
                { r = 1, g = 1, b = 1,
                  a = b.grabbed and 0.95 or 0.55 })    -- ③ 拇指头 / 待命点
            -- 中心十字：即使拇指移开也能看到圆心在哪（对准更容易）
            local arm = r * 0.10
            local t = math.max(2, r * 0.025)
            local cc = { r = 1, g = 1, b = 1, a = b.pressed and 0.75 or 0.40 }
            pcall(EngineAPI.render.fillRect, cx - arm, cy - t / 2, cx + arm, cy + t / 2, cc)
            pcall(EngineAPI.render.fillRect, cx - t / 2, cy - arm, cx + t / 2, cy + arm, cc)
        else
            -- **动作键**（2026-12-10 重做）：同样用「亮边 + 半透明内盘」
            -- 表达按键范围（用户反馈：半透明后不明显，需要高亮外围）。
            -- 同样加强对比：亮边 0.92、内盘 0.55
            fillCircle(cx, cy, r,
                { r = b.pressed and 1.00 or 0.92,
                  g = b.pressed and 0.95 or 0.78,
                  b = b.pressed and 0.80 or 0.60,
                  a = b.pressed and 0.98 or 0.90 })   -- 亮边（偏暖，区分摇杆的冷色）
            fillCircle(cx, cy, r * 0.82,
                { r = 0.06, g = 0.08, b = 0.12, a = 0.55 })   -- 半透明内盘
        end
        -- **标签常显**（不只按下时）：不然半透明按钮看不出是什么键
        if b.label ~= "" and b.kind ~= "joystick" then
            local RF = rawget(_G, "RenderFacade")
            if RF and RF.text then
                local tx = cx - (b.pressed and 7 or 7)
                local ty = cy - 11
                pcall(RF.text, tx, ty, b.label,
                    { r = b.pressed and 0.10 or 1.00,
                      g = b.pressed and 0.10 or 1.00,
                      b = b.pressed and 0.10 or 1.00,
                      a = 1.0 }, 22)
            end
        end
    end
    return true
end

-- ---------------------------------------------------------------------------
-- 摇杆 → 离散方向（2026-12-09）
-- ---------------------------------------------------------------------------
--
-- **为什么摇杆输出离散值**：为将来的"模拟量玩法"铺路，但现在所有消费方
-- （`menu_state_machine`、地图移动、`coroutine_scheduler` 等键）读的都是
-- **离散动作**。摇杆只是"输入设备"，把"拇指落在哪个扇区"翻译成动作。
--
-- 将来要做模拟量（比如战斗力度）：`VirtualPad.update` 的 `emit` 已经能带
-- 第 4 个参数 value（0..1 距离比），消费方按需读即可，不用改架构。
--
-- **死区**：拇指离圆心比 `deadzoneRatio` 更近时视为"没按方向"。
-- 比例而非像素 —— 不同屏幕密度下手感一致。

-- **死区**：2026-12-10 从 0.25 降到 0.12 —— 用户反馈"响应不灵敏"。
-- 现代手游摇杆死区普遍在 10~15%，0.25 太大，要推到很远才出方向。
VirtualPad.STICK_DEADZONE_RATIO = 0.12
-- **启动区**：手指必须落在半径的这个比例以内才能"抓住"摇杆。
-- 抓住之后拖到哪里都跟（这才是"点击拖拽"的手感）。
-- 启动区：从 0.45 放大到 0.75 —— 用户反馈"点击中央没有反馈、拖不顺手"。
-- 盘已经放大到 r=150，0.75 意味着 112px 半径内都能起手，更容易抓住；
-- 抓住后拖出盘外也继续跟随。
VirtualPad.STICK_START_RATIO = 0.75
-- **最小生效距离**（像素）：拇指相对圆心移动超过它才算"开始拖动"。
-- 防止手指微小抖动立刻触发方向（那会显得"跳"）。
VirtualPad.STICK_MIN_DRAG_PX = 6

--- 把摇杆的偏移量换算成离散方向动作
--
-- @param dx, dy number 拇指相对圆心的偏移（屏幕坐标，y 向下为正）
-- @param r number 摇杆半径
-- @return string|nil 动作名（UP/DOWN/LEFT/RIGHT）；死区内返回 nil
-- @return number 距离比 0..1（将来的模拟量）
function VirtualPad.stickToAction(dx, dy, r)
    if type(dx) ~= "number" or type(dy) ~= "number" then return nil, 0 end
    local dist = math.sqrt(dx * dx + dy * dy)
    local ratio = (r and r > 0) and (dist / r) or 0
    if ratio < VirtualPad.STICK_DEADZONE_RATIO then return nil, ratio end
    -- 像素下限兜底：小屏上 0.12 的比例可能只有几像素，手指微抖就跳方向。
    if dist < (VirtualPad.STICK_MIN_DRAG_PX or 0) then return nil, ratio end
    -- **等距视角映射**（2026-12-10 用户实测修正）
    --
    -- 游戏是 45° 等距地图，屏幕方向与地图方向是**斜的**：
    --
    --   摇杆左上 → 左键      摇杆右上 → 上键
    --   摇杆左下 → 下键      摇杆右下 → 右键
    --
    -- 也就是说：屏幕的「左上」这个对角象限 = 地图的「左」。
    -- 用户的原话：「摇杆左上=左键 摇杆左下=下键 摇杆右上=上键 摇杆右下=右键」。
    --
    -- 实现：先按屏幕象限判（上/下 + 左/右），再映射到地图动作。
    --   dy < 0（拇指在上） + dx < 0（偏左） ⇒ 左上象限 ⇒ LEFT
    --   dy > 0（拇指在下） + dx < 0（偏左） ⇒ 左下象限 ⇒ DOWN
    --   dy < 0（拇指在上） + dx > 0（偏右） ⇒ 右上象限 ⇒ UP
    --   dy > 0（拇指在下） + dx > 0（偏右） ⇒ 右下象限 ⇒ RIGHT
    --
    -- 用 |dx| 与 |dy| 比较（等价 45° 分界），避免 atan2 的三角运算与浮点抖动。
    -- **先判象限，再映射**：每个 90° 象限对应一个地图方向。
    -- 用 |dx| 与 |dy| 的大小关系选主导轴，再结合符号定象限：
    --
    --   主导轴 | 符号      | 象限   | 动作
    --   -------|-----------|--------|------
    --   横向   | dx>0 dy<0 | 右上   | UP
    --   横向   | dx>0 dy>0 | 右下   | RIGHT
    --   横向   | dx<0 dy<0 | 左上   | LEFT
    --   横向   | dx<0 dy>0 | 左下   | DOWN
    --   纵向   | dy<0 dx>0 | 右上   | UP
    --   纵向   | dy>0 dx>0 | 右下   | RIGHT
    --   纵向   | dy<0 dx<0 | 左上   | LEFT
    --   纵向   | dy>0 dx<0 | 左下   | DOWN
    --
    -- 两种主导轴给出同一个结果 —— 即整个象限统一，与用户要的
    -- 「摇杆左上=左键」一致。
    if dx > 0 then
        if dy < 0 then return InputActions.UP, ratio end
        return InputActions.RIGHT, ratio
    elseif dx < 0 then
        if dy < 0 then return InputActions.LEFT, ratio end
        return InputActions.DOWN, ratio
    else
        -- dx == 0：纯上下
        if dy < 0 then return InputActions.UP, ratio end
        return InputActions.DOWN, ratio
    end
end


return VirtualPad
