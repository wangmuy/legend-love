-- impl/render.lua
-- render 模块（15 个契约）—— Godot 4 实现
--
-- 本文件逐条对应 LÖVE 实现的这些段落（语义以源码为准，注释不复述代码）：
--
--   game/engine-love2d/engine_love2d.lua:15-150   render 全部 15 个契约的绑定
--     text(19-21) / fillRect(23-25) / rectOutline(27-29) / drawBackground(31-33)
--     setClip(35-37) / getClip(38-47) / present(50-52) / presentAndWait(54-56)
--     setDrawLoopFlag(63-67) / beginFrame(74-78) / endFrame(81-85)
--     beginBatch(110-115) / endBatch(122-124) / getWidth(131-140) / getHeight(142-150)
--
--   game/engine-love2d/lib_love.lua:134-230       真正的绘制语义
--     DrawStr(134-141) / SetClip(144-150) / FillColor(157-177)
--     Background(183-190) / DrawRect(197-204)
--     SetDrawLoopFlag(213-215) / ShowSurface(217-223) / ShowSlow(225-230)
--
--   game/engine-love2d/engine_api.lua:125-341     契约定义与设计理由（含大批注记）
--
-- 模块形态见 ../IMPL_CONTRACT.md：Bridge / shared 由 engine_godot.lua
-- 以 vararg 传入，本文件不 require 任何 engine-godot.impl.*，也不碰任何全局。
--
-- 与 LÖVE 实现的三个**语义级**差异（不是风格差异，写错就会错位/黑屏）：
--
--   ① Godot 的 draw_string 以**基线**定位，LÖVE 的 print 以**文字左上角**定位
--      → 必须用 font:get_ascent(size) 把 y 往下推一个字高，否则所有文字整体偏上。
--   ② present / presentAndWait 在 Godot 上是**空操作**（ADR-GD-3）：
--      Godot 的提交由宿主每帧自动完成，LÖVE 里那两个函数在 update/协程路径下
--      本来也因 `if inDrawLoop` 恒假而什么都不做。
--   ③ Godot 没有 LÖVE 那样的全局 scissor，裁剪要经 RenderingServer 设在
--      canvas item 上（见 M.setClip 的坐标假设说明）。
--
-- **绘制时机**：所有 draw_* 只在宿主 `_draw()` 调用栈内有效。
-- `shared.drawLoop == false` 时丢弃本次命令，避免 Godot 报错；宿主下一帧完整重绘。

local A, B = ...

--- 用给定依赖 build 出模块表
-- 拆出来是为了同时支持两种装载形态（见文件末尾）
local function build(Bridge, shared)
    shared = shared or {}

    local M = {}

    -- 原版默认字号（lib_love.lua:95 `DEFAULT_FONT_SIZE = 20`）。
    -- 与 Bridge.font() 内部的默认值一致；本文件显式再声明一次，是为了让
    -- 「size 缺省 = 20」这条契约在 render 层也看得见，不依赖 Bridge 的实现细节。
    local DEFAULT_FONT_SIZE = 20

    -- 屏幕兜底尺寸：与 engine_love2d.lua:139/149 的哨兵值一致。
    -- 契约要求 getWidth/getHeight **必须 > 0、绝不能 nil**，所以即使宿主没注入
    -- screen_w/screen_h（或注入了 0），也要给出可用值而不是把 nil 传给调用方。
    local FALLBACK_WIDTH = 1024
    local FALLBACK_HEIGHT = 768

    -- draw_string 的 alignment 参数。HORIZONTAL_ALIGNMENT_LEFT 是 lua-gdextension
    -- 暴露的全局枚举常量（godot_bridge.lua:251 也这么用）；取不到时用它的数值 0，
    -- 避免把 nil 传给一个必填枚举参数。
    --
    -- **不在模块加载时缓存**：常量由扩展在 LuaState 打开库时注册，而 impl 模块
    -- 可能在注册完成之前就被 require（并行开发时更容易踩到）。每次现取一次
    -- rawget 的成本可以忽略（每行文字一次），换来的是「常量晚到也不会变成 nil」。
    local function alignLeft()
        return rawget(_G, "HORIZONTAL_ALIGNMENT_LEFT") or 0
    end

    -- ---------------------------------------------------------------------------
    -- Godot 内置值类型构造（Vector2 / Rect2）
    --
    -- **为什么需要这层探测**：契约要求「绘制都通过 Bridge」，但 godot_bridge.lua
    -- 目前**没有**暴露 Vector2 / Rect2 的构造函数（它只在内部直接写 `Color(...)`，
    -- 见 godot_bridge.lua:110），而 draw_string 要 Vector2、draw_rect 与
    -- canvas_item_set_custom_rect 要 Rect2 —— 本文件绕不开这两个值类型。
    --
    -- 所以按**优先级**取：
    --   ① 若将来 godot_bridge 补了 `Bridge.vector2/rect2`，自动用它（推荐做法，
    --      这样分层还是「bridge 是唯一 Godot 依赖点」）；
    --   ② 否则自己构造，并只在本文件这一个地方碰这两个类型。
    --
    -- lua-gdextension 把内置 Variant 类型注册成「可调用的表」（`Color(...)` 能跑），
    -- 不同版本也接受 `T(...)` / `T.new(...)` / `T:new(...)` 三种形态。这里每种都
    -- 试一次，成功即用：升级绑定时最坏情况是退化到另一种形态，而不是整个
    -- render 模块在第一次 draw 时崩在「attempt to call a nil value」。
    -- ---------------------------------------------------------------------------

    --- 构造一个 Godot 内置类型；构造不出来时返回 nil（**不抛错**）
    -- @param typeName string "Vector2" | "Rect2"
    -- @return userdata|table|nil
    local function construct(typeName, ...)
        -- **用 Bridge.global 取，不用 rawget**：
        -- Godot 的全局类挂在 `_G` 的 metatable 上，rawget 一律返回 nil
        -- （godot_bridge.lua 的 B.global 注释记了实测）。
        local T = Bridge.global(typeName)
        if T == nil then return nil end

        local function attempt(fn, ...)
            local ok, v = pcall(fn, ...)
            if ok and v ~= nil then return v end
            return nil
        end

        -- **判据是「有没有 __call」，不是「是不是 table/function」**
        --
        -- 实测（Godot 4.7.2）：`Rect2` / `Color` 都是 **userdata**：
        --     type(Rect2)                → "userdata"
        --     getmetatable(Rect2).__call → function
        --     Rect2(1,2,3,4)             → Rect2(P1, S3)
        --
        -- 只判 table/function 会让它们一路落到 `return nil`，于是所有
        -- fillRect / rectOutline / text 都失败且**不报错**——
        -- 整屏纯黑，这是移植期最难定位的一个坑。
        local mt = getmetatable(T)
        if mt ~= nil and type(mt.__call) == "function" then
            local v = attempt(T, ...)
            if v ~= nil then return v end
        end
        if type(T) == "function" then
            return attempt(T, ...)
        end
        if type(T) == "table" then
            if type(T.new) == "function" then
                local v = attempt(T.new, ...)
                if v ~= nil then return v end
                -- 绑定把 new 注册成「方法」时，第一个参数得是 T 自己
                v = attempt(T.new, T, ...)
                if v ~= nil then return v end
            end
        end
        return nil
    end

    local function newVector2(x, y)
        -- ① 优先用 Bridge 提供的能力（若将来补上），② 再退回全局构造
        if type(Bridge.vector2) == "function" then
            local ok, v = pcall(Bridge.vector2, x, y)
            if ok and v ~= nil then return v end
        end
        return construct("Vector2", x, y)
    end

    local function newRect2(x, y, w, h)
        if type(Bridge.rect2) == "function" then
            local ok, v = pcall(Bridge.rect2, x, y, w, h)
            if ok and v ~= nil then return v end
        end
        return construct("Rect2", x, y, w, h)
    end

    -- ---------------------------------------------------------------------------
    -- 坐标归一化
    --
    -- 为什么需要：本模块的绘制函数会被 framework 的 pcall 包着调
    -- （render_facade.lua:63/120/127），**抛错会被静默吞掉** —— 也就是说
    -- `render.text(nil, nil, ...)` 的后果不是报错，而是「这一块不画，且没有日志」。
    -- nil → 0 至少能在画面上看出「有个东西跑到左上角」，比静默消失可查得多。
    --
    -- 只做 nil/非数字兜底，**不改动合法数值**（不做取整 —— 浮点坐标是允许的）。
    -- ---------------------------------------------------------------------------

    --- nil / 非数字 → 默认值，其余原样返回
    local function numOr(v, default)
        local n = tonumber(v)
        if n == nil then return default end
        return n
    end

    -- ---------------------------------------------------------------------------
    -- 绘制时机警告
    --
    -- Godot 在 `_draw()` 外调 draw_* **不报错、不警告、什么都不画**（IMPL_CONTRACT.md
    -- 的「三个坑」之 ③）。这是本项目最贵的坑：逻辑全对、日志正常、屏幕全黑。
    -- 所以只要 `shared.drawLoop` 为假就打印一条警告 —— 这也是这个标志在 Godot 侧
    -- **唯一**的实际用途（不再像 LÖVE 那样决定 present 敢不敢刷屏）。
    --
    -- **只警告一次**：绘制函数每帧被调几百次，若每次/每帧都打印，Godot 的
    -- stdout/logcat 会被淹没，反而更难定位。一次警告 + 明确的成因就够，
    -- 修好之后重启进程自然重新生效。
    -- ---------------------------------------------------------------------------

    local warnedOutsideDraw = false

    --- 帧外绘制只丢弃本次命令；宿主下一帧会从游戏状态完整重绘
    local function warnOutsideDraw(fnName)
        if shared.drawLoop ~= false then return false end
        if warnedOutsideDraw then return true end
        warnedOutsideDraw = true

        -- print 在 host.gd:67-72 被换成写 Godot 日志的函数；离线测试环境里是原生 print。
        local p = rawget(_G, "print")
        if type(p) == "function" then
            p("[engine-godot/render] " .. tostring(fnName)
                .. " 在 _draw() 之外被调用（shared.drawLoop=false）："
                .. "Godot 会静默丢弃这条绘制命令。"
                .. "常见原因：① Boot.draw() 没有在宿主的 _draw() 里调用；"
                .. "② 逻辑层（update/协程）直接调了绘制函数，而本抽象层要求所有绘制都在帧回调内。")
        end
        return true
    end

    -- ---------------------------------------------------------------------------
    -- 屏幕尺寸
    -- ---------------------------------------------------------------------------

    --- 逻辑像素宽（**保证 > 0**，绝不返回 nil）
    local function screenWidth()
        local w = Bridge.width()
        if type(w) == "number" and w > 0 then return w end
        return FALLBACK_WIDTH
    end

    --- 逻辑像素高（**保证 > 0**，绝不返回 nil）
    local function screenHeight()
        local h = Bridge.height()
        if type(h) == "number" and h > 0 then return h end
        return FALLBACK_HEIGHT
    end

    -- ---------------------------------------------------------------------------
    -- 字体度量
    --
    -- 这两个 helper 决定「文字画在哪」和「多行文字行距多少」。
    -- Godot 的 Font:get_ascent(font_size) / Font:get_height(font_size) 都有，
    -- 但为了不让「绑定少一个方法」变成整帧文字消失，失败时给近似兜底值并继续画。
    -- ---------------------------------------------------------------------------

    --- 字体基线到行顶的距离（把 LÖVE 的「顶部定位」换算成 Godot 的「基线定位」）
    -- @return number
    local function fontAscent(font, size)
        if font ~= nil then
            local ok, a = pcall(function() return font:get_ascent(size) end)
            if ok and type(a) == "number" and a > 0 then return a end
        end
        -- 兜底：常用西文/中文字体的 ascent 约为字号的 0.8。这只是「别让文字消失」，
        -- 正常路径不会走到（get_ascent 在 FontFile 与 ThemeDB.fallback_font 上都有）。
        return size * 0.8
    end

    --- 单行行高（LÖVE 的 print 用 font:getHeight 作为 \n 的行距）
    -- @return number
    local function fontLineHeight(font, size)
        if font ~= nil then
            local ok, h = pcall(function() return font:get_height(size) end)
            if ok and type(h) == "number" and h > 0 then return h end
        end
        return size
    end

    -- ---------------------------------------------------------------------------
    -- 裁剪
    -- ---------------------------------------------------------------------------

    --- 把裁剪区应用到宿主 canvas item（rect = nil 表示清除）
    --
    -- **坐标假设**：RenderingServer.canvas_item_set_custom_rect 的 Rect2 是
    -- **相对于该 canvas item 的局部坐标**。宿主节点是 main.tscn 里的 GameHost
    -- （Node2D），**没有设置 position / rotation / scale**，且 project.godot 用
    -- `window/stretch/mode="canvas_items"`（逻辑分辨率固定 1024×768），因此
    -- 「canvas item 局部坐标 == 屏幕逻辑坐标」在本宿主上成立。
    -- 如果将来宿主给节点加了 transform（或把绘制挂到子节点上），这里必须改成
    -- 用 node:get_global_transform() 的逆矩阵换算，否则裁剪区会整体错位。
    -- ---------------------------------------------------------------------------
    local function applyClip(rect)
        local node = Bridge.node()
        if node == nil then return end

        local ci = node:get_canvas_item()
        if ci == nil then return end

        local RS = Bridge.global("RenderingServer")
        if RS == nil then return end

        if rect == nil then
            RS:canvas_item_set_clip(ci, false)
            return
        end

        local box = newRect2(rect.x, rect.y, rect.w, rect.h)
        if box == nil then return end
        RS:canvas_item_set_custom_rect(ci, true, box)
        RS:canvas_item_set_clip(ci, true)
    end

    --- 设置裁剪区域
    --
    -- 契约语义（lib_love.SetClip，lib_love.lua:144-150）：
    --   全 0 → 清除裁剪；否则以 (x1,y1)-(x2,y2) **角点**围出裁剪矩形。
    --
    -- 注意这里没有 +1（FillColor/Background/DrawRect 才有）：LÖVE 的 setScissor
    -- 用的就是 x2-x1、y2-y1，getClip 读回来也是这个 w/h，两边必须一致，
    -- 否则 map_render 用 getClip 反算的可见瓦片范围会多/少一列。
    --
    -- @param x1, y1, x2, y2 number
    function M.setClip(x1, y1, x2, y2)
        x1, y1, x2, y2 = numOr(x1, 0), numOr(y1, 0), numOr(x2, 0), numOr(y2, 0)

        if x1 == 0 and y1 == 0 and x2 == 0 and y2 == 0 then
            -- 清除裁剪（契约哨兵值）
            shared.clip = nil
            applyClip(nil)
            return
        end

        local w = x2 - x1
        local h = y2 - y1
        -- 负宽高**不能**像矩形绘制那样翻正：LÖVE 的 setScissor 遇到负宽高会直接
        -- 报错 —— 实测 setScissor(40, 40, -30, -30) 抛
        -- "Can't set scissor with negative width and/or height"，且 getScissor 返回全 nil。
        -- 本实现不能抛错（契约要求 setClip 可被无条件调用），也不能翻正（那会让
        -- 一次调用方 bug 变成「反着裁一块」的可疑行为）。收敛成 0 面积 =
        -- 裁掉全部绘制：症状明确（一片空白），排查时一眼能看出来。
        if w < 0 then w = 0 end
        if h < 0 then h = 0 end

        -- **先记 shared 再动渲染状态**：即使 RenderingServer 不可用（离线测试/
        -- 异常宿主），getClip 也必须能读回调用方刚设置的值（契约要求）。
        shared.clip = { x = x1, y = y1, w = w, h = h }
        applyClip(shared.clip)
    end

    --- 读当前裁剪区域
    --
    -- 返回**新表**而不是 shared.clip 本身：调用方（framework/map_render.lua:268/377/490
    -- 的 drawMain/drawScene/drawBattle）会拿返回值改 x/y/w/h 反算可见瓦片范围，
    -- 若返回内部表被就地改写，下一帧 getClip 就读到脏数据。
    --
    -- 无裁剪时返回整屏哨兵 {x=0, y=0, w=屏幕宽, h=屏幕高}，与 LÖVE 版
    -- （engine_love2d.lua:38-47）完全一致。
    --
    -- @return table {x=, y=, w=, h=}
    function M.getClip()
        local c = shared.clip
        if c ~= nil then
            return { x = c.x, y = c.y, w = c.w, h = c.h }
        end
        return { x = 0, y = 0, w = screenWidth(), h = screenHeight() }
    end

    -- ---------------------------------------------------------------------------
    -- 绘制原语
    -- ---------------------------------------------------------------------------

    --- 画一行文字（基线定位）
    -- @param node CanvasItem
    -- @param font Font
    -- @param x number 左端
    -- @param baseline number **基线** y（调用方已加过 ascent）
    local function drawTextLine(node, font, x, baseline, text, color, size)
        local pos = newVector2(x, baseline)
        if pos == nil then return end
        node:draw_string(font, pos, text, alignLeft(), -1, size, color)
    end

    --- 绘制文本
    --
    -- @param x, y number **文字左上角**（与 LÖVE 的 print 一致）
    -- @param str string 文本内容
    -- @param color number|table packed int 或 {r=,g=,b=}，经 Bridge.color 归一化
    -- @param size number|nil 字号，缺省 20（lib_love.lua:95）
    -- @param fontname string|nil 字体文件；**第 6 个参数必须透传**
    --
    -- fontname 为什么不能省：原版 luafun.c:25 的 JY_DrawStr 是六个参数全传
    -- （见 engine_love2d.lua:16-21 的注释）。丢掉它会回落到默认字体，
    -- 而默认字体没有中文字形 → 所有中文变成方块。Bridge.font 内部会做
    -- 「字体文件打不开就降级到默认字体」，所以这里只负责传，不负责兜底。
    --
    -- **基线换算**：LÖVE 的 print 把 y 当文字顶边，Godot 的 draw_string 把 y
    -- 当基线（文字底部再往下一小段 descent 才是行底）。不补 ascent 的话，
    -- 整帧文字会偏上约一个字高 —— 表现是「文字压住上边框」而不是报错。
    --- 若当前在绘制批次内，先结束它（保证绘制顺序）
    --
    -- **为什么文字/矩形必须先 flush**：`map_render` 把瓦片包在
    -- `RenderBatch.wrap("tile", ...)` 里；批次结束后紧接着画 IU 文字。
    -- 如果文字进了同一个批次缓冲（或批次没同步提交），
    -- 屏幕上就是「文字在下、瓦片在上」—— 画错但不报错。
    --
    -- 代价：地图批次里没有文字（实测），所以这里绝大多数情况是空操作。
    local function flushBatchIfNeeded()
        local EA = rawget(_G, "EngineAPI")
        local sp = EA and EA.sprite
        if sp and type(sp.isBatching) == "function" and sp.isBatching() then
            if type(sp.endBatch) == "function" then sp.endBatch() end
        end
    end

    function M.text(x, y, str, color, size, fontname)
        if warnOutsideDraw("text") then return end
        flushBatchIfNeeded()
        local node = Bridge.node()
        if node == nil then return end

        -- size 缺省 = 20；同时挡住 nil / 非数字（非数字进 get_ascent 会抛
        -- "bad argument"，而绘制异常会让整帧黑屏 —— 这里是纯防御，不改变正常语义）。
        if type(size) ~= "number" then size = DEFAULT_FONT_SIZE end

        x = numOr(x, 0)
        y = numOr(y, 0)

        local font = Bridge.font(fontname, size)
        if font == nil then return end

        -- 契约允许 packed int 或 {r,g,b} 两种颜色形态，Bridge.color 已归一化。
        local col = Bridge.color(color)
        local ascent = fontAscent(font, size)
        local s = tostring(str or "")
        local baseline = y + ascent

        -- LÖVE 的 print 原生支持 \n（按行高换行）。framework 侧多行文本通常
        -- 已由调用方拆行（menu_state_machine.lua:1015-1026），但直接传 \n 的
        -- 调用方也不应因此丢行，这里做一次等价展开。
        if not s:find("\n", 1, true) then
            drawTextLine(node, font, x, baseline, s, col, size)
            return
        end

        local lineHeight = fontLineHeight(font, size)
        local index = 0
        for line in (s .. "\n"):gmatch("(.-)\n") do
            drawTextLine(node, font, x, baseline + index * lineHeight, line, col, size)
            index = index + 1
        end
    end

    -- ---------------------------------------------------------------------------
    -- 角点 → Rect2
    --
    -- **反向角点必须归一化**（实测，不是推测）：LÖVE 11.5 的
    -- `rectangle("fill", 40, 40, -30, -30)` 会画 **10..40** 那一块（把负宽高翻正），
    -- `setScissor` 却会直接报错 "Can't set scissor with negative width and/or height"。
    -- 也就是说 LÖVE 对「矩形绘制」是宽容的、对「裁剪」是严格的。
    --
    -- Godot 的 Rect2 允许负 size 但绘制行为不在契约里（不同版本可能什么都不画），
    -- 所以这里显式翻正，保证「x2<x1 时仍画出那块区域」与 LÖVE 一致。
    -- ---------------------------------------------------------------------------

    --- 由两个角点构造 Rect2（负宽高自动翻正）
    -- @return Rect2|nil
    local function rectFromCorners(x1, y1, x2, y2)
        local x, w = x1, x2 - x1
        if w < 0 then x, w = x + w, -w end

        local y, h = y1, y2 - y1
        if h < 0 then y, h = y + h, -h end

        return newRect2(x, y, w, h)
    end

    --- 填充矩形（角点参数）
    --
    -- 契约语义（lib_love.FillColor，lib_love.lua:157-177）：
    --   · (x1,y1)-(x2,y2) 是**角点**不是宽高；
    --   · **全 0 → 填满整个屏幕**（原版注释「如果 x1,y1,x2,y2 均为 0，则填充整个表面」）。
    --     这是 Cls() 无参时的清屏路径，调用点遍布 jymain/map_render。
    --
    -- 全屏分支画的是「整屏大小的矩形」而不是某种整屏清除：
    --   · 本抽象层每帧全量重画，「清屏」在上层就是「先铺一层底色」；
    --   · script 的 Cls(x1,y1,x2,y2) 是「先 setClip(区域) 再 fillRect(0,0,0,0)」
    --     （jymain.lua:2950-2975），也就是**全 0 分支必须受当前裁剪约束**。
    --     draw_rect 走 CanvasItem，天然受本模块设在 canvas item 上的 clip 约束；
    --     若改成某种「忽略裁剪的整屏清除」，Cls(区域) 会把整个屏幕擦黑。
    --
    -- 与 LÖVE 的等价性（实机验证，不是推测）：LÖVE 11.5 的 graphics.clear
    -- **确实**受 setScissor 约束 —— 实测在 64×64 canvas 上 setScissor(10,10,20,20)
    -- 后 clear(1,0,0)，只有 (15,15) 变红，(5,5)/(40,40) 仍是黑。所以 LÖVE 的
    -- 「clear + scissor」与本实现的「整屏矩形 + canvas item clip」可见结果一致。
    --
    -- @param color number|table packed int 或 {r=,g=,b=}
    function M.fillRect(x1, y1, x2, y2, color)
        if warnOutsideDraw("fillRect") then return end
        flushBatchIfNeeded()
        local node = Bridge.node()
        if node == nil then return end

        x1, y1, x2, y2 = numOr(x1, 0), numOr(y1, 0), numOr(x2, 0), numOr(y2, 0)

        local rect
        if x1 == 0 and y1 == 0 and x2 == 0 and y2 == 0 then
            rect = newRect2(0, 0, screenWidth(), screenHeight())
        else
            -- 注意：这里**没有 +1**（FillColor 用的是 x2-x1），与 rectOutline /
            -- drawBackground 的 +1 语义不同，逐字对照 lib_love 即可。
            -- 负宽高由 rectFromCorners 翻正（LÖVE 的 rectangle 就是这个行为，实测）。
            rect = rectFromCorners(x1, y1, x2, y2)
        end
        if rect == nil then return end

        node:draw_rect(rect, Bridge.color(color), true)
    end

    --- **实心圆**
    --
    -- 用途：虚拟手柄的圆盘与动作键。**不要用 fillRect 拼带画圆** ——
    -- 每次 fillRect 都 `flushBatchIfNeeded()` 打断渲染批次，
    -- 一帧 711 次会把主地图的 3000+ 次批处理切碎（2026-12-11 实测：地图移动卡）。
    --
    -- Godot 走原生 `draw_circle`（一次调用，不打断 sprite 批次）；
    -- 引擎不提供时（LÖVE / 测试桩）静默返回 false，调用方自行降级。
    --
    -- @param cx, cy number 圆心
    -- @param r number 半径
    -- @param color number|table 同 fillRect
    -- @return boolean 是否画了
    function M.fillCircle(cx, cy, r, color)
        if warnOutsideDraw("fillCircle") then return false end
        local g = rawget(_G, "GODOT")
        local fn = g and g["fill_circle"]
        if type(fn) ~= "function" and type(fn) ~= "userdata" then return false end
        r = numOr(r, 0)
        if r <= 0 then return false end
        local ok = pcall(fn, numOr(cx, 0), numOr(cy, 0), r, Bridge.color(color))
        return ok
    end

    --- 矩形边框
    --
    -- 契约语义（lib_love.DrawRect，lib_love.lua:197-204）：
    --   LÖVE 是 `rectangle("line", x1, y1, x2-x1+1, y2-y1+1)` —— **宽高都 +1**。
    --   这个 +1 不是笔误：它让右上/右下边界落在像素格**外侧**，这样相邻两个
    --   方框的边框不会互相吞掉一行像素（原版 UI 的 1px 边框全靠它对齐）。
    --   Godot 用 filled=false 画描边，Rect2 的尺寸必须照抄这个 +1。
    --
    -- @param color number|table 同 fillRect
    function M.rectOutline(x1, y1, x2, y2, color)
        if warnOutsideDraw("rectOutline") then return end
        local node = Bridge.node()
        if node == nil then return end

        x1, y1, x2, y2 = numOr(x1, 0), numOr(y1, 0), numOr(x2, 0), numOr(y2, 0)

        -- 尺寸 +1；反向角点同样翻正（LÖVE 的 rectangle 对 line 模式也一样宽容）。
        local rect = rectFromCorners(x1, y1, x2 + 1, y2 + 1)
        if rect == nil then return end

        -- width 显式写 1：与 LÖVE 的默认线宽一致。Godot 传 -1 也表示 1px，
        -- 但显式值让「这里就是 1 像素描边」写在代码里，不依赖默认值语义。
        node:draw_rect(rect, Bridge.color(color), false, 1)
    end

    --- 背景变暗（黑色半透明矩形）
    --
    -- 契约语义（lib_love.Background，lib_love.lua:183-190）：
    --   alpha = brightness / 256（**不是 /255**）；画黑色矩形；
    --   x2<x1 或 y2<y1 直接 return（原文注释掉的 DrawRect 没做，这个函数做了）。
    --   尺寸是 x2-x1+1、y2-y1+1（同 DrawRect 的 +1）。
    --
    -- Godot 的 Color alpha 是 0-1 浮点，而 Bridge.color 的 alpha 参数单位是
    -- 0-255（内部除以 255）。为了严格得到 brightness/256，这里把目标 alpha
    -- 乘回 255 再交给 Bridge.color：
    --   Bridge.color(0, (brightness / 256) * 255).a == brightness / 256
    -- 不自己构造 Color 的原因：颜色构造集中在 Bridge，将来换绑定时只改一处。
    --
    -- @param brightness number 0-256（0 = 不暗，256 = 全黑）
    function M.drawBackground(x1, y1, x2, y2, brightness)
        x1, y1, x2, y2 = numOr(x1, 0), numOr(y1, 0), numOr(x2, 0), numOr(y2, 0)
        -- brightness 缺省按 0 处理（= 完全不暗）：nil 直接参与除法会抛错，
        -- 而调用方是 pcall 包着的，后果是「这一层阴影静默消失」。
        brightness = numOr(brightness, 0)

        if x2 < x1 or y2 < y1 then return end

        if warnOutsideDraw("drawBackground") then return end
        local node = Bridge.node()
        if node == nil then return end

        local alpha255 = (brightness / 256) * 255
        -- 走到这里时 x2>=x1、y2>=y1（上面已提前 return），+1 是 lib_love 的原语义。
        local rect = newRect2(x1, y1, x2 - x1 + 1, y2 - y1 + 1)
        if rect == nil then return end

        node:draw_rect(rect, Bridge.color(0, alpha255), true)
    end

    -- ---------------------------------------------------------------------------
    -- 帧边界
    -- ---------------------------------------------------------------------------

    --- 告知引擎「当前处于/离开了帧绘制回调」
    --
    -- 契约已标记 @deprecated：两个新契约出现后，本函数的唯一正确实现是转发
    -- （engine_api.lua:209-218 明确写了这一点）。保留它是为了让旧入口/旧测试
    -- 继续工作，不再推荐新代码使用。
    --
    -- @param flag boolean
    function M.setDrawLoopFlag(flag)
        if flag then
            M.beginFrame()
        else
            M.endFrame()
        end
    end

    --- 进入帧绘制回调
    --
    -- **Godot 侧这个标志的含义变了**：在 LÖVE 里它决定 present() 敢不敢真刷屏
    -- （lib_love.lua:211-223）；在 Godot 里 present 本来就是空操作，标志改为记录
    -- 「当前是否在 _draw() 调用栈内」—— 因为 Godot 在 _draw 外调 draw_* 会
    -- 静默无效（IMPL_CONTRACT.md 的「三个坑」之 ③）。
    --
    -- 为什么标志只用于诊断和帧外早退：
    --   · 初始化协程会在 Boot.install 阶段同步执行，必然产生帧外绘制；
    --   · 这些命令在 Godot 中本来无效，早退只是把引擎报错变成静默丢弃；
    --   · nil 保留给未装载 shared 的离线探针，只有显式 false 才拦截。
    -- 排查黑屏时请读 shared.drawLoop：为 false 就说明绘制调用根本不在
    -- 宿主的 _draw() 里（host.gd:122-132 的 _draw 才是唯一合法入口）。
    function M.beginFrame()
        shared.drawLoop = true
        shared.drawSerial = (shared.drawSerial or 0) + 1
    end

    --- 离开帧绘制回调
    --
    -- 与 beginFrame 成对；Boot.draw 即使中间抛错也会在 finally 位置调它
    -- （framework/boot.lua:218-220），所以这里只需把标志复位，不必清理绘制状态
    -- （Godot 的 CanvasItem 绘制命令由引擎按帧管理）。
    function M.endFrame()
        shared.drawLoop = false
    end

    -- ---------------------------------------------------------------------------
    -- 提交（空操作）
    -- ---------------------------------------------------------------------------

    --- 提交渲染帧（**Godot 上为空操作**）
    --
    -- 设计决策 ADR-GD-3。为什么空：
    --   · Godot 的提交由宿主每帧自动完成，Lua 侧没有对等的 present 调用，
    --     也不能在 _draw 里安全地强制提交；
    --   · LÖVE 版里 present 的实际效果也几乎为零：lib_love.ShowSurface(217-223)
    --     只在 `inDrawLoop` 为真时才 present，而 framework/script 里直接调它的
    --     27 处（grep 实测：game_states 4 / jymain_adapter 2 / war_async 3 /
    --     jymain 15 / newevent 3）绝大多数在 update 或协程路径上，那时
    --     inDrawLoop 恒假 → 原本就是 no-op；
    --   · 保留形参/函数是为了契约完整：framework/render_facade.lua:249-250
    --     用 pcall 调它，若函数不存在会走到不同的分支。
    function M.present()
        -- 故意留空：见上方 ADR-GD-3 的三条理由
    end

    --- 提交渲染帧并等待（**Godot 上为空操作**）
    --
    -- 与 present 同源：LÖVE 的 ShowSlow(225-230) 同样受 `if inDrawLoop` 约束，
    -- 且它从不真的 sleep（delaytime 形参在 LÖVE 版里就没被使用）—— 等待由
    -- 调用方的协程调度器负责（EngineAPI.time.sleep）。所以这里也不能阻塞
    -- 宿主：在 Godot 的 _process 里阻塞会让整个画面卡死。
    --
    -- @param delay number 等待毫秒数（形参必须保留 —— 契约签名）
    function M.presentAndWait(delay)
        -- 显式忽略 delay：不做等待（等待属于 time.sleep 的职责），
        -- 用 `local _` 而不是删掉形参，避免下一任实现者以为可以省。
        local _ = delay
    end

    -- ---------------------------------------------------------------------------
    -- 批处理（不做真批处理）
    -- ---------------------------------------------------------------------------

    --- 开始一个绘制批次
    --
    -- **恒返回 false**，与 LÖVE 版（engine_love2d.lua:87-115）一致。
    --
    -- LÖVE 侧不做批处理的三条理由（port-render-batching design.md ADR-2）：
    --   ① LÖVE 的 graphics 模块对同纹理连续 draw 已有隐式合批，实测主地图
    --      一帧约 2900 次 drawHandle 也流畅，真批处理换不来可感知收益；
    --   ② 真批处理要求「同一 atlas + 固定顶点格式」，而 handle 支持任意纹理、
    --      还带 flags（黑化/白化/alpha）与 tinted 变体，每个组合都是一条新批次；
    --   ③ SpriteBatch 要跟 atlas 加载/卸载/MOD 切换同步，还要在 flags 变化时
    --      flush —— 画错的风险大于画慢的收益。
    --
    -- Godot 侧补充理由：
    --   ④ Godot 的 CanvasItem 在同一 _draw() 内的连续 draw_texture_rect 由
    --      RenderingServer 自动合批（按纹理/材质排序），显式做 SpriteBatch
    --      反而要自己处理纹理切换与批次 flush，是把引擎已经做好的事再做一遍；
    --   ⑤ 本实现直接调 CanvasItem 的 draw_*，没有可提交的「批次对象」，
    --      返回 false 让调用方走逐次绘制路径，渲染结果与 true 路径完全一致。
    --
    -- 调用方（framework/render_batch.lua）拿到 false 后**直接执行**绘制函数，
    -- 并把「不支持」缓存下来（RenderBatch.begin 的 cachedSupported=false），
    -- 之后连 beginBatch 都不再调 —— 所以这里返回 false 不改变任何状态，
    -- 也不会有「每帧几千次无效探测」的开销。
    --
    -- @param kind string|nil "tile" | "text" | "shape"（不做批处理时无意义）
    -- @return boolean 恒为 false
    function M.beginBatch(kind)
        -- 转发给 sprite 模块的批次（地图/贴图全走 drawHandle）。
        -- **为什么批次住在 sprite 而不是这里**：缓冲要记的是纹理 + 目标矩形，
        -- 那是 sprite 的职责；render 只有文字/矩形，它们不进这个缓冲。
        local EA = rawget(_G, "EngineAPI")
        local sp = EA and EA.sprite
        if sp and type(sp.beginBatch) == "function" then
            return sp.beginBatch(kind)
        end
        return false
    end

    --- 结束当前批次（**无害空操作**）
    --
    -- 契约要求：即使 beginBatch 返回 false（从没进过批次），endBatch 也必须
    -- 可以被安全调用，且不改变任何状态。调用方的 RenderBatch.wrap 用 pcall
    -- 保证成对调用；本引擎没有批次状态可清，所以空实现就是正确实现。
    function M.endBatch()
        local EA = rawget(_G, "EngineAPI")
        local sp = EA and EA.sprite
        if sp and type(sp.endBatch) == "function" then
            sp.endBatch()
        end
    end

    -- ---------------------------------------------------------------------------
    -- 渲染目标尺寸
    -- ---------------------------------------------------------------------------

    --- 当前渲染目标宽（逻辑像素）
    --
    -- 为什么走查询而不是 CONFIG.Width/CC.ScreenW：后者是编译期常量，Godot 的
    -- 窗口可运行时缩放、Android 会旋转、多显示器会变 DPI（engine_api.lua:169-177）。
    -- 契约明确要求 > 0 且绝不是 nil，所以 screenWidth() 内有兜底。
    --
    -- @return number
    function M.getWidth()
        return screenWidth()
    end

    --- 当前渲染目标高（逻辑像素）
    -- @return number
    function M.getHeight()
        return screenHeight()
    end

    return M
end

-- ---------------------------------------------------------------------------
-- 两种装载形态
--   A. loadfile(path)(Bridge, shared)   → 第一个参数是 table
--   B. require(path)(Bridge, shared)    → require 不传 vararg，返回可调用表
-- engine_godot.lua 走 B（只有 require 加载的 chunk 才能看到 Godot 全局类）
-- ---------------------------------------------------------------------------
if type(A) == "table" then
    return build(A, B)
end

return setmetatable({}, {
    __call = function(_, bridge, shared)
        return build(bridge, shared)
    end,
})
