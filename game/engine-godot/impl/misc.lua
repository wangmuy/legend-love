-- impl/misc.lua
-- dialog(3) + debug(1) + coroutine(1) —— 共 5 个契约
--
-- 契约（engine-love2d/engine_api.lua）：
--   dialog.measure(spec)      → layout|nil   纯函数排版计算
--   dialog.draw(spec, layout) → 绘制（**必须在帧绘制回调内**）
--   dialog.clear()            → 幂等清理
--   debug.log(...)            → 调试日志
--   coroutine.isRunning()     → boolean
--
-- ## 为什么这三个模块合并在一个文件
--
--   ① 它们都**不持有跨帧的引擎资源**（dialog 的 layout 由调用方
--      framework/talk_async 持有；debug 只转发；coroutine 只查状态）。
--   ② 按 IMPL_CONTRACT.md，impl 之间**不得互相 require**。dialog.draw 需要
--      记日志（sprite_atlas 缺失时），把 debug 放在同一文件就省掉了这条
--      越界依赖。
--   ③ 仍按三个子表返回：M.dialog / M.debug / M.coroutine，
--      engine_godot.lua 逐个挂到 EngineAPI 上（见文件尾「组装契约」）。
--
-- ## 顶层禁止访问 Godot API（**硬约束**）
--
--   Godot 编辑器扫描项目时会把 `*.lua` 当 LuaScript 资源 load，此时
--   host.gd 还没跑、GODOT 表不存在。所以本文件顶层只有：`local M = {}`、
--   纯 Lua 常量、`return M`。所有 Godot 调用都在函数体内（运行时才执行）。
--
-- ## 循环依赖：为什么用 rawget(_G, "EngineAPI") 而不是 require
--
--   dialog.draw 要调 render.drawBackground / rectOutline / text。若这里
--   `require("engine-godot.impl.render")` 就形成
--     engine_godot → misc → render → … 循环
--   而且 render 的实现是**并行开发**的另一份文件，本文件不该假设它已存在。
--
--   约定是：入口 game/boot_godot.lua 先 rawset `_G.EngineAPI`，engine_godot.lua
--   组装时再把各 impl 挂上去。所以运行时 `rawget(_G, "EngineAPI").render`
--   是唯一稳定的查询点。每次调用都**重新查**（不缓存到模块级 local）：
--   测试会整表替换 EngineAPI（stub），缓存会让它一直指向旧表。
--
-- ## 屏幕尺寸：**运行时值优先**（比 LÖVE 版正确的地方）
--
--   LÖVE 版用 `CC.ScreenW`（= CONFIG.Width，**编译期常量** 1024/768）。
--   在 Godot 上这是错的：窗口可运行时缩放、Android 会旋转、多显示器 DPI
--   不同 —— 契约 render.getWidth/getHeight 存在的理由就是这件事。
--   所以本实现的优先级是：
--     Bridge.width()/height()（宿主 viewport 逻辑像素）
--       → EngineAPI.render.getWidth/getHeight
--       → CC.ScreenW/ScreenH（兜底，离线单测）
--       → 1024/768（最后兜底）
--   超宽屏上对话框因此不会被算到屏幕外。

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

    -- 三个子表：先建表，再往里填函数（顶层只有纯 Lua 操作）
    M.dialog = {}
    M.debug = {}
    M.coroutine = {}

    -- ---------------------------------------------------------------------------
    -- 通用工具
    -- ---------------------------------------------------------------------------

    --- 取 EngineAPI（每次现查，见文件头「循环依赖」）
    -- @return table|nil
    local function EA()
        local api = rawget(_G, "EngineAPI")
        if type(api) == "table" then
            return api
        end
        return nil
    end

    --- 取游戏常量表 CC（由 framework/boot → jymain → jyconst 设置）
    -- @return table|nil
    local function CC()
        local cc = rawget(_G, "CC")
        if type(cc) == "table" then
            return cc
        end
        return nil
    end

    --- 日志
    --
    -- LÖVE 版 debug.log 是 `lib.Debug(...)` → framework/lib_log 的全局 `Debug`：
    -- 遵守 CONFIG.Debug 开关，并写入 CONFIG.DEBUG_FILE（debug.txt）。
    -- 这里保持同一条链（Godot 上 lib_Byte 会 require lib_log，boot 之后全局
    -- Debug 必然存在）；它不在时退回 print（host.gd 会加 "[lua] " 前缀）。
    --
    -- **不在本文件自己写日志文件**：句柄与刷盘节流都在 lib_log 里，
    -- 两处各写一套会让同一个 debug.txt 被两个句柄交替覆盖。
    local function log(...)
        local dbg = rawget(_G, "Debug")
        if type(dbg) == "function" then
            -- Debug 内部用 string.format(fmt, ...)，消息里带裸 % 会抛错；
            -- pcall 后降级到 print，日志永远不该成为崩溃源。
            local ok = pcall(dbg, ...)
            if ok then
                return
            end
        end
        local n = select("#", ...)
        local parts = {}
        for i = 1, n do
            parts[i] = tostring((select(i, ...)))
        end
        print(table.concat(parts, "\t"))
    end

    --- 打包 0-255 整数为 packed int（与 engine-love2d 的 color.pack 同格式）
    local function packRGB(r, g, b)
        return (math.floor(r) % 256) * 65536 + (math.floor(g) % 256) * 256 + (math.floor(b) % 256)
    end

    --- packed int → {r=,g=,b=}（0-1 浮点，契约推荐的 table 形态）
    -- @return table
    local function colorTable(packed)
        packed = tonumber(packed) or 0xFFFFFF
        local c = math.floor(packed) % 0x1000000
        return {
            r = (math.floor(c / 65536) % 256) / 255,
            g = (math.floor(c / 256) % 256) / 255,
            b = (c % 256) / 255,
        }
    end

    -- ---------------------------------------------------------------------------
    -- dialog：布局常量（与原版 TalkEx 对齐，与 engine-love2d 完全一致）
    -- ---------------------------------------------------------------------------

    local DLG_PICW, DLG_PICH = 100, 100          -- 头像最大宽高
    local DLG_BOXPICW, DLG_BOXPICH = 110, 110    -- 头像框 = pic + 10
    local DLG_DX, DLG_DY = 2, 2                  -- 屏幕边距
    local DLG_PAD = 5                            -- 框内边距
    local DLG_MINLINES = 3                       -- 框高按 3 行算（不足留空）

    --- 屏幕逻辑宽（运行时值优先，见文件头）
    -- @return number
    local function screenW()
        if Bridge and type(Bridge.width) == "function" then
            local ok, w = pcall(Bridge.width)
            if ok and type(w) == "number" and w > 0 then
                return w
            end
        end
        local api = EA()
        if api and api.render and type(api.render.getWidth) == "function" then
            local ok, w = pcall(api.render.getWidth)
            if ok and type(w) == "number" and w > 0 then
                return w
            end
        end
        local cc = CC()
        if cc and type(cc.ScreenW) == "number" and cc.ScreenW > 0 then
            return cc.ScreenW
        end
        return 1024
    end

    --- 屏幕逻辑高（同上）
    -- @return number
    local function screenH()
        if Bridge and type(Bridge.height) == "function" then
            local ok, h = pcall(Bridge.height)
            if ok and type(h) == "number" and h > 0 then
                return h
            end
        end
        local api = EA()
        if api and api.render and type(api.render.getHeight) == "function" then
            local ok, h = pcall(api.render.getHeight)
            if ok and type(h) == "number" and h > 0 then
                return h
            end
        end
        local cc = CC()
        if cc and type(cc.ScreenH) == "number" and cc.ScreenH > 0 then
            return cc.ScreenH
        end
        return 768
    end

    --- 框宽上限（**不缓存**：窗口可在运行时缩放，缓存后会一直用旧宽度）
    -- @return number
    local function dlgMaxWidth()
        return screenW() - 2 * DLG_DX - DLG_BOXPICW - 2
    end

    --- 默认字号（由 CC.DefaultFont 决定：320×240 为 16，640×480 为 24）
    -- @return number
    local function defaultFontSize()
        local cc = CC()
        local size = cc and cc.DefaultFont
        if type(size) == "number" and size > 0 then
            return size
        end
        return 24
    end

    --- 取字体名（CC.FontName，通常是 "simsun.ttf"）
    -- @return string|nil
    local function defaultFontName()
        local cc = CC()
        return cc and cc.FontName or nil
    end

    --- 真实文本度量（走 Bridge；不可用时返回 nil，由调用方退回 em 估算）
    --
    -- 为什么必须试真实度量：LÖVE 版用 `font:getWidth()`，字符宽度随字体而变。
    -- em 估算（汉字 1.0em / ASCII 0.5em）只对 simsun@24 实测吻合，换字体或
    -- 字号后换行位置会偏，长句可能溢出框外。
    --
    -- @param fallbackFn function 真实度量失败时的兜底（**必须给**：layoutText 的
    --        widthFn 参与数值比较，返回 nil 会让 `nil > number` 抛错）
    -- @return function (string) -> number
    local function makeWidthFn(size, fontName, fallbackFn)
        if Bridge and type(Bridge.measureText) == "function" then
            return function(s)
                local ok, w = pcall(Bridge.measureText, s, size, fontName)
                if ok and type(w) == "number" and w >= 0 then
                    return w
                end
                return fallbackFn(s)
            end
        end
        return fallbackFn
    end

    --- 真实行高（px）
    --
    -- 为什么不能拿字号当行高：LÖVE 实测 simsun@24 的 getHeight() = 27，≠ 24。
    -- 每行差 3px，3 行累计 9px → 下行被上行挤压、末行贴框底。
    -- @return number
    local function measureLineHeight(size, fontName)
        local h = nil
        if Bridge and type(Bridge.measureText) == "function" then
            local ok, _, mh = pcall(Bridge.measureText, "中", size, fontName)
            if ok and type(mh) == "number" and mh > 0 then
                h = mh
            end
        end
        if h == nil or h < size then
            h = size * 1.125     -- 回退估算：24 * 1.125 = 27
        end
        return h
    end

    --- 由框宽和 flag 计算锚点坐标（**纯几何，无引擎依赖**）
    --
    -- flag 语义（与原版 xy 表一致）：
    --   0 左上+头像   1 右下+头像   2 左上无头像
    --   3 右下+头像   4 右上+头像   5 左下+头像
    -- @return table { textBox = {x,y,w,h}, headBox = {x,y,w,h}|nil, showHead = bool }
    local function dlgBoxes(flag, boxW, boxH)
        local w, h = screenW(), screenH()
        local rightHeadX = w - 1 - DLG_DX - DLG_BOXPICW
        local bottomY = h - DLG_DY - DLG_BOXPICH
        local leftTalkX = DLG_DX + DLG_BOXPICW + 2
        -- 右锚定：talkX 随实际框宽重算，保证右边界贴住头像框
        local rightTalkX = w - 1 - DLG_DX - DLG_BOXPICW - boxW - 2

        local anchors = {
            [0] = { headX = DLG_DX,     headY = DLG_DY,     talkX = leftTalkX,  talkY = DLG_DY,  showHead = true },
            [1] = { headX = rightHeadX, headY = bottomY,    talkX = rightTalkX, talkY = bottomY, showHead = true },
            [2] = { headX = DLG_DX,     headY = DLG_DY,     talkX = leftTalkX,  talkY = DLG_DY,  showHead = false },
            [3] = { headX = rightHeadX, headY = bottomY,    talkX = rightTalkX, talkY = bottomY, showHead = true },
            [4] = { headX = rightHeadX, headY = DLG_DY,     talkX = rightTalkX, talkY = DLG_DY,  showHead = true },
            [5] = { headX = DLG_DX,     headY = bottomY,    talkX = leftTalkX,  talkY = bottomY, showHead = true },
        }
        local a = anchors[flag] or anchors[0]

        local result = {
            textBox = { x = a.talkX, y = a.talkY, w = boxW, h = boxH },
            showHead = a.showHead,
        }
        if a.showHead then
            result.headBox = { x = a.headX, y = a.headY, w = DLG_BOXPICW, h = DLG_BOXPICH }
        end
        return result
    end

    -- ---------------------------------------------------------------------------
    -- dialog：绘制原语（全部经 EngineAPI；缺失时降级为「不画」而不是崩）
    -- ---------------------------------------------------------------------------

    --- 背景变暗（对应 LÖVE 的 lib.Background）
    local function drawBackground(x1, y1, x2, y2, brightness)
        local api = EA()
        local r = api and api.render
        if r and type(r.drawBackground) == "function" then
            pcall(r.drawBackground, x1, y1, x2, y2, brightness)
        end
    end

    --- 矩形边框（对应 lib.DrawRect）
    local function drawRect(x1, y1, x2, y2, colorTbl)
        local api = EA()
        local r = api and api.render
        if r and type(r.rectOutline) == "function" then
            pcall(r.rectOutline, x1, y1, x2, y2, colorTbl)
        end
    end

    --- 文本（对应 lib.DrawStr；第六参数 fontname 只有部分实现会读，多余实参无副作用）
    local function drawText(x, y, str, colorTbl, size, fontName)
        local api = EA()
        local r = api and api.render
        if r and type(r.text) == "function" then
            pcall(r.text, x, y, str, colorTbl, size, fontName)
        end
    end

    --- 绘制带背景的方框（复刻 script/jymain.lua 的 DrawBox 视觉）
    --
    -- 先填半透明黑底（四角留凹口），再描两道凹角边：内层深色 + 外层亮色。
    -- 引擎不能 require script 层（依赖方向：engine → framework/script 单向），
    -- 所以这里用 render 原语重写同一效果。
    --
    -- @param colorPacked number packed int（用于算内层深色）
    -- @param colorTbl table {r=,g=,b=} 外层边色
    local function dlgDrawBox(x1, y1, x2, y2, colorPacked, colorTbl)
        local s = 4
        drawBackground(x1, y1 + s, x1 + s, y2 - s, 128)
        drawBackground(x1 + s, y1, x2 - s, y2, 128)
        drawBackground(x2 - s, y1 + s, x2, y2 - s, 128)

        -- 内层深色描边 = 原色的一半亮度（与 LÖVE 版 floor(r*255/2) 逐位一致）
        local cr = math.floor((math.floor(colorPacked / 65536) % 256) / 2)
        local cg = math.floor((math.floor(colorPacked / 256) % 256) / 2)
        local cb = math.floor((colorPacked % 256) / 2)
        local darkTbl = colorTable(packRGB(cr, cg, cb))

        --- 画一个「凹角」方框：12 段短线拼成，四角各留 ss 像素缺口
        local function box1(bx1, by1, bx2, by2, tbl)
            local ss = 4
            local segs = {
                { bx1 + ss, by1, bx2 - ss, by1 },
                { bx2 - ss, by1, bx2 - ss, by1 + ss },
                { bx2 - ss, by1 + ss, bx2, by1 + ss },
                { bx2, by1 + ss, bx2, by2 - ss },
                { bx2, by2 - ss, bx2 - ss, by2 - ss },
                { bx2 - ss, by2 - ss, bx2 - ss, by2 },
                { bx2 - ss, by2, bx1 + ss, by2 },
                { bx1 + ss, by2, bx1 + ss, by2 - ss },
                { bx1 + ss, by2 - ss, bx1, by2 - ss },
                { bx1, by2 - ss, bx1, by1 + ss },
                { bx1, by1 + ss, bx1 + ss, by1 + ss },
                { bx1 + ss, by1 + ss, bx1 + ss, by1 },
            }
            for i = 1, #segs do
                local sg = segs[i]
                drawRect(sg[1], sg[2], sg[3], sg[4], tbl)
            end
        end

        box1(x1 + 1, y1 + 1, x2, y2, darkTbl)
        box1(x1, y1, x2 - 1, y2 - 1, colorTbl)
    end

    --- 绘制头像（archive 1 = HeadPic 档案）
    --
    -- 完全照搬 LÖVE 版逻辑：`SpriteAtlas.getMeta` 拿尺寸算居中，`draw` 画 handle。
    -- **不走 lib.PicGetXY / PicLoadCache**：那条链已随旧贴图子系统拆除，
    -- 退回它只会掩盖「framework 模块缺失」这个真问题。
    --
    -- sprite_atlas 缺失时：记日志 + 跳过（宁可少一个头像，也要让失败可见）。
    local function drawHead(layout, hb)
        local okSA, SA = pcall(require, "framework.sprite_atlas")
        if okSA and type(SA) == "table" and type(SA.getMeta) == "function"
            and type(SA.draw) == "function" then
            local frameId = layout.headId * 2
            local okMeta, meta = pcall(SA.getMeta, 1, frameId)
            local w = (okMeta and type(meta) == "table" and meta.w) or 0
            local h = (okMeta and type(meta) == "table" and meta.h) or 0
            local offX = (DLG_PICW - w) / 2
            local offY = (DLG_PICH - h) / 2
            pcall(SA.draw, 1, frameId, hb.x + 5 + offX, hb.y + 5 + offY, 0x1)
            return
        end

        log("dialog.draw: framework.sprite_atlas 不可用，跳过头像 (headId="
            .. tostring(layout.headId) .. ")")
    end

    -- ---------------------------------------------------------------------------
    -- dialog：三个契约
    -- ---------------------------------------------------------------------------

    --- 排版计算（纯函数：不绘制、不阻塞、不写全局状态）
    --
    -- 引擎侧只做两件事：
    --   ① 提供字体度量回调（widthFn / 行高）
    --   ② 把 framework/dialog_layout.layoutText 的结果按 LÖVE 版同名字段返回
    --
    -- **不要自己写排版**：换行/框宽/分页算法在 framework/dialog_layout.lua。
    -- 每个引擎各写一套 → 同一段对话在不同平台断行不同，这类差异极难发现。
    --
    -- @param spec table { text=string, headId=number, flag=number }
    -- @return table|nil layout
    function M.dialog.measure(spec)
        spec = type(spec) == "table" and spec or {}
        local text = spec.text
        if type(text) ~= "string" then
            text = ""
        end
        local headId = spec.headId
        if type(headId) ~= "number" then
            headId = -1
        end
        local flag = spec.flag
        if type(flag) ~= "number" or flag < 0 or flag > 5 then
            flag = 0
        end

        local size = defaultFontSize()
        local fontName = defaultFontName()

        local okDL, DialogLayout = pcall(require, "framework.dialog_layout")
        if not okDL or type(DialogLayout) ~= "table"
            or type(DialogLayout.layoutText) ~= "function" then
            log("dialog.measure: framework.dialog_layout 不可用，无法排版")
            return nil
        end

        -- ① 宽度函数：真实度量优先，失败退回 em 估算（兜底函数必须传，
        --    否则 widthFn 返回 nil 会在 layoutText 里与数字比较而抛错）
        local emFn = DialogLayout.emWidthFn(size)
        local widthFn = makeWidthFn(size, fontName, emFn)

        -- ② 行高：真实 get_string_size 高度优先
        local lineHeight = measureLineHeight(size, fontName)

        local maxW = dlgMaxWidth()
        -- 极端窄窗口保护：框宽上限至少放得下一个汉字 + 两侧内边距
        if maxW < size + 2 * DLG_PAD then
            maxW = size + 2 * DLG_PAD
        end

        local lay = DialogLayout.layoutText(text, {
            size = size,
            pad = DLG_PAD,
            minWidth = 12 * size + 10,
            maxWidth = maxW,
            linesPerPage = DLG_MINLINES,
            widthFn = widthFn,
        })
        if type(lay) ~= "table" then
            return nil
        end

        local lines = lay.lines
        if type(lines) ~= "table" or #lines == 0 then
            lines = { "" }
        end

        local boxes = dlgBoxes(flag, lay.width, DLG_BOXPICH)
        if not boxes.showHead then
            headId = -1
        end

        -- 行 y 坐标：按 3 行固定算边距，不足 3 行则顶部对齐、下方留空。
        -- border = (110 - 3*27) / 4 = 7.25
        local border = (DLG_BOXPICH - DLG_MINLINES * lineHeight) / (DLG_MINLINES + 1)
        local lineY = {}
        for i = 1, #lines do
            lineY[i] = boxes.textBox.y + DLG_PAD + border + (i - 1) * lineHeight
        end

        return {
            width = lay.width,
            height = DLG_BOXPICH,
            lineHeight = lineHeight,
            lines = lines,
            pages = lay.pages,
            linesPerPage = lay.linesPerPage,
            headId = headId,
            flag = flag,
            headBox = boxes.headBox,
            textBox = boxes.textBox,
            border = border,
            lineY = lineY,
            fontSize = size,
            showHead = boxes.showHead,
        }
    end

    --- 绘制对话（**必须在帧绘制回调内**调用）
    --
    -- 只按 layout 里给定的坐标画，**绝不重算排版** —— 重算会与 measure 的结果
    -- 不一致，表现为「框和文字错位」。
    --
    -- @param spec table 与 measure 相同（本实现只读 layout，spec 保留给未来）
    -- @param layout table measure 的返回值
    function M.dialog.draw(spec, layout)
        if type(layout) ~= "table" then
            return
        end

        local size = layout.fontSize
        if type(size) ~= "number" or size <= 0 then
            size = defaultFontSize()
        end
        local fontName = defaultFontName()

        -- 颜色：与原版一致取全局 C_WHITE（packed int），再转成契约推荐的 table
        local packed = rawget(_G, "C_WHITE")
        if type(packed) ~= "number" then
            packed = 0xECECEC
        end
        local colorTbl = colorTable(packed)

        -- ① 头像框 + 头像
        if layout.showHead ~= false and type(layout.headId) == "number"
            and layout.headId >= 0 and type(layout.headBox) == "table" then
            local hb = layout.headBox
            dlgDrawBox(hb.x, hb.y, hb.x + hb.w, hb.y + hb.h, packed, colorTbl)
            drawHead(layout, hb)
        end

        -- ② 对话框（框宽由 measure 决定，随内容自适应）
        local tb = layout.textBox
        if type(tb) ~= "table" then
            return
        end
        dlgDrawBox(tb.x, tb.y, tb.x + tb.w, tb.y + tb.h, packed, colorTbl)

        -- ③ 文本行：行距用真实行高 lineHeight（27），不是 CC.DefaultFont（24）
        local lines = layout.lines or {}
        local lineY = layout.lineY or {}
        for i = 1, #lines do
            local line = lines[i]
            if type(line) == "string" and line ~= "" then
                drawText(tb.x + DLG_PAD, lineY[i] or tb.y, line, colorTbl, size, fontName)
            end
        end
    end

    --- 清除对话状态（幂等）
    --
    -- LÖVE 版没有引擎侧缓存（layout 由 framework/talk_async 持有），本实现
    -- 同样不缓存任何 layout。可重复调用是硬要求：TalkAsync.clear 会在
    -- 「对话被战斗打断」时反复调它。
    function M.dialog.clear()
        -- 无引擎侧缓存需要清（本实现不缓存 layout，也不持有 Godot 资源）。
    end

    -- ---------------------------------------------------------------------------
    -- debug：1 个契约
    -- ---------------------------------------------------------------------------

    --- 输出调试日志
    --
    -- LÖVE 版是 `lib.Debug(...)` → 全局 `Debug`（遵守 CONFIG.Debug、写 debug.txt）。
    -- 这里保持同一条链；缺失时退回 print（host.gd 包装成 "[lua] ..."）。
    -- @param ... any
    function M.debug.log(...)
        log(...)
    end

    -- ---------------------------------------------------------------------------
    -- coroutine：1 个契约
    -- ---------------------------------------------------------------------------

    --- 是否运行在一个协程里（**主线程必须返回 false**）
    --
    -- 实现要点（与 engine-love2d 的注释同源）：
    --   · Lua 5.1（PUC）主线程 `coroutine.running()` 返回 nil → 不会误判；
    --   · **LuaJIT / Lua 5.2+** 主线程返回 `thread + ismain=true`，
    --     只判 `~= nil` 会把主线程当协程 → async_globals 的 7 处分支在主线程
    --     全部走异步路径（实测缺陷，见 test_engine_test 的断言）；
    --   · Lua 5.3+ 还提供 `coroutine.isyieldable()`，语义最直接，优先用。
    --
    -- 判错的后果很具体：非协程上下文去 yield →
    -- `attempt to yield from outside a coroutine`（协程直接死掉）。
    -- @return boolean
    function M.coroutine.isRunning()
        if type(coroutine.isyieldable) == "function" then
            local ok, y = pcall(coroutine.isyieldable)
            if ok then
                return y == true
            end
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
    -- 组装契约（engine_godot.lua）
    --
    --   local misc  = loadImpl("engine-godot.impl.misc", Bridge, shared)
    --   EA.dialog    = misc.dialog
    --   EA.debug     = misc.debug
    --   EA.coroutine = misc.coroutine
    --
    -- 本文件**不**创建 impl/dialog.lua / debug.lua / coroutine.lua 转发文件
    -- —— IMPL_CONTRACT.md 明确禁止 impl 之间互相 require。
    -- ---------------------------------------------------------------------------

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
