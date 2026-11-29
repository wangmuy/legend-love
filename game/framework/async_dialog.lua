-- async_dialog.lua
-- 异步对话框管理器
-- 支持非阻塞的对话框显示和交互

local RenderFacade = require("framework.render_facade")
local TextBoxLayout = require("framework.text_box_layout")

local AsyncDialog = {}
AsyncDialog.__index = AsyncDialog

-- 对话框堆栈
local dialogStack = {}
local currentDialog = nil

-- 动画配置
local animationConfig = {
    enabled = false,      -- 禁用动画
    openDuration = 0,     -- 打开动画持续时间
    closeDuration = 0,    -- 关闭动画持续时间
    fadeInOpacity = false, -- 禁用淡入效果
    scaleAnimation = false, -- 禁用缩放动画
}

-- 单例实例
local instance = nil

-- 获取单例
function AsyncDialog.getInstance()
    if not instance then
        instance = setmetatable({}, AsyncDialog)
    end
    return instance
end

-- 初始化对话框管理器
function AsyncDialog:init()
    dialogStack = {}
    currentDialog = nil
end

-- 显示确认对话框（是/否）
-- @param message: 显示的消息
-- @param callback: 回调函数，参数为boolean（true=是，false=否）
-- @param options: 可选配置（x, y, width, height, color, size等）
function AsyncDialog:showYesNo(message, callback, options)
    options = options or {}
    
    -- 计算默认尺寸（使用菜单样式）
    local size = options.size or CC.DefaultFont
    -- 宽度：按消息的真实像素宽（不再用 #message 字节数）或选项宽度取较大值
    local box = TextBoxLayout.measure(message, { size = size })
    local optionWidth = TextBoxLayout.textWidth("是", size) * 2
    local width = math.max(box.width, optionWidth)
    -- 高度：消息行 + 两个选项行 + 边距和间距（多行布局，保持原有垂直排布）
    local lineH = box.lineHeight
    local height = CC.MenuBorderPixel * 2 + lineH + (lineH + CC.RowPixel) * 2 + CC.RowPixel

    -- 计算默认位置（居中），基于真实框尺寸
    local x = options.x
    local y = options.y
    if x == -1 or x == nil then
        x = (CC.ScreenW - width) / 2
    end
    if y == -1 or y == nil then
        y = (CC.ScreenH - height) / 2
    end
    
    -- 创建对话框数据
    local dialog = {
        type = "yesno",
        message = message,
        callback = callback,
        x = x,
        y = y,
        width = width,
        height = height,
        pad = box.pad,
        lineHeight = lineH,
        color = options.color or C_WHITE,
        size = size,
        result = nil,
        state = "opening",
        animationTime = 0,
        selected = 1,  -- 1=是，2=否
    }
    
    self:pushDialog(dialog)
end

-- 显示输入对话框
-- @param prompt: 提示文本
-- @param callback: 回调函数，参数为string（输入内容）或nil（取消）
-- @param options: 可选配置
function AsyncDialog:showInput(prompt, callback, options)
    options = options or {}
    
    local dialog = {
        type = "input",
        prompt = prompt,
        callback = callback,
        x = options.x or -1,
        y = options.y or -1,
        width = options.width or 400,
        height = options.height or 150,
        maxLength = options.maxLength or 20,
        input = "",
        result = nil,
        state = "opening",
        animationTime = 0,
    }
    
    self:pushDialog(dialog)
end

-- 显示选择对话框
-- @param title: 标题
-- @param items: 选项列表 {text, value}
-- @param callback: 回调函数，参数为选中项的value或nil（取消）
-- @param options: 可选配置
function AsyncDialog:showSelect(title, items, callback, options)
    options = options or {}
    
    local dialog = {
        type = "select",
        title = title,
        items = items,
        callback = callback,
        x = options.x or -1,
        y = options.y or -1,
        width = options.width or 300,
        height = options.height or (#items * 30 + 60),
        selected = 1,
        scroll = 0,
        result = nil,
        state = "opening",
        animationTime = 0,
    }
    
    self:pushDialog(dialog)
end

-- 推入对话框堆栈
function AsyncDialog:pushDialog(dialog)
    -- 暂停当前对话框
    if currentDialog then
        currentDialog.paused = true
    end
    
    -- 推入新对话框
    table.insert(dialogStack, dialog)
    currentDialog = dialog
    
    -- 播放打开动画
    if animationConfig.enabled then
        dialog.state = "opening"
        dialog.animationTime = 0
    else
        dialog.state = "open"
    end
end

-- 关闭当前对话框
-- @param result: 返回结果
function AsyncDialog:closeDialog(result)
    if not currentDialog then
        return
    end
    
    currentDialog.result = result
    
    -- 播放关闭动画
    if animationConfig.enabled then
        currentDialog.state = "closing"
        currentDialog.animationTime = 0
    else
        self:doCloseDialog()
    end
end

-- 执行关闭
function AsyncDialog:doCloseDialog()
    if not currentDialog then
        return
    end
    
    -- 调用回调
    if currentDialog.callback then
        currentDialog.callback(currentDialog.result)
    end
    
    -- 移除当前对话框
    table.remove(dialogStack)
    
    -- 恢复上一个对话框
    currentDialog = dialogStack[#dialogStack]
    if currentDialog then
        currentDialog.paused = false
    end
end

-- 更新对话框
function AsyncDialog:update(dt)
    if not currentDialog or currentDialog.paused then
        return
    end
    
    -- 处理动画
    if currentDialog.state == "opening" then
        if animationConfig.enabled then
            currentDialog.animationTime = currentDialog.animationTime + dt
            if currentDialog.animationTime >= animationConfig.openDuration then
                currentDialog.state = "open"
                currentDialog.animationTime = animationConfig.openDuration
            end
        else
            currentDialog.state = "open"
        end
    elseif currentDialog.state == "closing" then
        if animationConfig.enabled then
            currentDialog.animationTime = currentDialog.animationTime + dt
            if currentDialog.animationTime >= animationConfig.closeDuration then
                self:doCloseDialog()
                return
            end
        else
            self:doCloseDialog()
            return
        end
    end
    
    -- 处理输入
    self:handleInput()
end

-- 处理输入
function AsyncDialog:handleInput()
    if not currentDialog or currentDialog.state ~= "open" then
        return
    end

    -- 文本输入分支要用动作队列（见下方 input 分支的注释）。
    -- 这里按需取，避免在模块顶层缓存（会引入跨测试污染）。
    local okIM, InputManager = pcall(require, "framework.input_manager")
    if not okIM then InputManager = nil end

    -- 统一走**动作队列**（input-action-layer Task 5 批 3）
    --
    -- 对话框是模态的：`disableInput` 可能为 true（别的 UI 置的），但对话
    -- 本身必须能收输入。所以用 `_peekActionInternal`（绕过 disableInput、
    -- 不过滤 source —— 鼠标点击推进对话是合法行为）。
    --
    -- **不再读 `EngineAPI.input.getKey()`**：它只收 source=="key"，
    -- 会漏掉鼠标推进对话（这是 ADR-3 之后的正确行为差）。
    local action = InputManager and InputManager.getInstance()
                                and InputManager.getInstance():_peekActionInternal()
    if action == nil then
        return
    end
    -- 已有动作就消费掉（下面各分支按 actionName 处理）
    if InputManager and InputManager.getAction then InputManager.getAction() end

    if currentDialog.type == "message" then
        if action == "ui.accept" then
            self:closeDialog(true)
        end
    elseif currentDialog.type == "yesno" then
        if action == "ui.cancel" then
            self:closeDialog(false)
        elseif action == "ui.accept" then
            self:closeDialog(currentDialog.selected == 1)
        elseif action == "ui.up" or action == "ui.down" then
            currentDialog.selected = currentDialog.selected == 1 and 2 or 1
        end
    elseif currentDialog.type == "input" then
        -- 文本输入改走**动作队列**（input-action-layer REQ-IAL-3b）
        --
        -- 历史缺陷（实测）：原实现依赖「退格键码」与 `key >= 32 and key <= 126`，
        -- 但 baseKeyMap 只映射 9 个键，字母在 onKeyPressed 里就被丢弃，
        -- 且那个常量从未定义（比较恒 false）。结果输入框有三重失效：
        -- 打不出字 / 退格无效 / 只能 RETURN 提交空串。
        --
        -- 现在：可打印字符由 InputBindings.resolveKey 降级成 ui.text 事件，
        -- 走动作队列；动作队列不受 baseKeyMap 白名单限制。
        local handled = false
        if InputManager then
            local ev = InputManager.getActionEvent()
            while ev do
                if ev.action == "ui.cancel" then
                    self:closeDialog(nil)
                    handled = true
                    break
                elseif ev.action == "ui.accept" then
                    self:closeDialog(currentDialog.input)
                    handled = true
                    break
                elseif ev.action == "ui.backspace" then
                    if #currentDialog.input > 0 then
                        currentDialog.input = string.sub(currentDialog.input, 1, -2)
                    end
                    handled = true
                elseif ev.action == "ui.text" and ev.char then
                    if #currentDialog.input < currentDialog.maxLength then
                        currentDialog.input = currentDialog.input .. ev.char
                    end
                    handled = true
                end
                ev = InputManager.getActionEvent()
            end
        end
        -- 兜底：用上面已经取到的 `action`（动作层没消费到时仍能工作）
        --
        -- 注意**不再有** `key >= 32 and key <= 126` 这条：可打印字符现在
        -- 一定走 `ui.text`（`InputBindings.resolveKey` 对所有键生效，
        -- 不受 baseKeyMap 白名单限制），所以那个 ASCII 分支是死代码。
        if not handled then
            if action == "ui.cancel" then
                self:closeDialog(nil)
            elseif action == "ui.accept" then
                self:closeDialog(currentDialog.input)
            elseif action == "ui.backspace" then
                if #currentDialog.input > 0 then
                    currentDialog.input = string.sub(currentDialog.input, 1, -2)
                end
            elseif action == "ui.text" then
                -- ui.text 的字符在事件里（不是动作名），这里只能靠
                -- 上面的 `getActionEvent` 主循环处理。落到这里说明
                -- 主循环已消费完，无字符可用 → 什么也不做。
            end
        end
    elseif currentDialog.type == "select" then
        if action == "ui.cancel" then
            self:closeDialog(nil)
        elseif action == "ui.accept" then
            local item = currentDialog.items[currentDialog.selected]
            if item then
                self:closeDialog(item.value)
            end
        elseif action == "ui.up" then
            currentDialog.selected = currentDialog.selected - 1
            if currentDialog.selected < 1 then
                currentDialog.selected = #currentDialog.items
            end
        elseif action == "ui.down" then
            currentDialog.selected = currentDialog.selected + 1
            if currentDialog.selected > #currentDialog.items then
                currentDialog.selected = 1
            end
        end
    end
end

-- 渲染对话框
function AsyncDialog:draw()
    if not currentDialog then
        return
    end
    
    -- 只有在 open 状态才绘制
    if currentDialog.state ~= "open" then
        return
    end
    
    -- 绘制对话框
    self:drawDialog(currentDialog)
end

-- 绘制对话框
function AsyncDialog:drawDialog(dialog)
    if not dialog then
        return
    end
    
    local x = dialog.x
    local y = dialog.y
    local w = dialog.width
    local h = dialog.height
    
    -- 绘制背景
    RenderFacade.drawBox(x, y, x + w, y + h, C_WHITE)
    
    -- 绘制内容
    if dialog.type == "message" then
        self:drawMessage(dialog, x, y, w, h)
    elseif dialog.type == "yesno" then
        self:drawYesNo(dialog, x, y, w, h)
    elseif dialog.type == "input" then
        self:drawInput(dialog, x, y, w, h)
    elseif dialog.type == "select" then
        self:drawSelect(dialog, x, y, w, h)
    end
end

-- 绘制确认对话框
function AsyncDialog:drawYesNo(dialog, x, y, w, h)
    -- 绘制消息（使用菜单边框样式）
    RenderFacade.drawBox(x, y, x + w, y + h, C_WHITE)
    
    -- 绘制提示文本
    local pad = dialog.pad or CC.MenuBorderPixel
    local lineH = dialog.lineHeight or CC.DefaultFont
    local msgY = y + pad
    RenderFacade.text(x + pad, msgY, dialog.message, C_WHITE, CC.DefaultFont)
    
    -- 绘制选项（上下排列，配合上下方向键选择）
    -- 使用 C_RED（红色）作为选中颜色，与主菜单/属性页"是否"菜单（C_RED 底 C_WHITE 选中）
    -- 风格一致；黄色（C_GOLD）与未选项白色对比不明显，用户反馈易混淆
    local yesColor = dialog.selected == 1 and C_RED or C_WHITE
    local noColor = dialog.selected == 2 and C_RED or C_WHITE
    
    -- 计算选项起始Y位置（在消息下方）
    local optionStartY = msgY + lineH + CC.RowPixel
    
    -- "是"在上，"否"在下，使用菜单样式居中显示
    local optionX = x + w/2 - CC.DefaultFont
    RenderFacade.text(optionX, optionStartY, "是", yesColor, CC.DefaultFont)
    RenderFacade.text(optionX, optionStartY + lineH + CC.RowPixel, "否", noColor, CC.DefaultFont)
end

-- 绘制消息对话框
--
-- 偏移用 pad（= CC.MenuBorderPixel），不是写死的 10。
--
-- 这才是「获取物品提示文字靠下」的直接根因：
--   框高是 size + 2*pad = 24 + 10 = 34px，文字却画在 y + 10，
--   于是上间隙 12px、下间隙只剩 2px —— 文字视觉上明显贴底。
-- 改用 y + pad 后，文字行框占据 [5, 29]，上下各留 5px，对称。
--
-- 实测（画到画布后逐像素扫描墨迹包围盒）：
--   y + 10 -> 上 12 / 下  2   （偏下，用户报告的症状）
--   y +  5 -> 上  7 / 下  7   （居中）
function AsyncDialog:drawMessage(dialog, x, y, w, h)
    local pad = dialog.pad or CC.MenuBorderPixel
    RenderFacade.text(x + pad, y + pad, dialog.message, dialog.color, dialog.size)
end

-- 绘制输入对话框
function AsyncDialog:drawInput(dialog, x, y, w, h)
    -- 绘制提示
    RenderFacade.text(x + 10, y + 10, dialog.prompt, C_WHITE, CC.DefaultFont)
    
    -- 绘制输入框
    RenderFacade.drawBox(x + 10, y + 40, x + w - 10, y + 70, C_WHITE)
    RenderFacade.text(x + 15, y + 45, dialog.input, C_WHITE, CC.DefaultFont)
    
    -- 绘制光标（按显示像素宽定位，任意字体通用）
    local cursorX = x + 15 + TextBoxLayout.textWidth(dialog.input, CC.DefaultFont)
    RenderFacade.text(cursorX, y + 45, "_", C_WHITE, CC.DefaultFont)
end

-- 绘制选择对话框
function AsyncDialog:drawSelect(dialog, x, y, w, h)
    -- 绘制标题
    RenderFacade.text(x + 10, y + 10, dialog.title, C_WHITE, CC.DefaultFont)
    
    -- 绘制选项
    local startY = y + 40
    for i, item in ipairs(dialog.items) do
        local color = (i == dialog.selected) and C_RED or C_WHITE
        RenderFacade.text(x + 20, startY + (i-1) * 30, item.text, color, CC.DefaultFont)
    end
end

----------------------------------------------------------------------
-- 鼠标点击（REQ-MS2-7）
--
-- 「是/否」框点「否」却选中「是」的根因：
--   原来鼠标在对话里只会注入一个「空格键码」，而空格的语义是
--   「确认当前选项」—— 默认选中的是「是」，于是点哪儿都变「是」。
--
-- 所以对话里的鼠标不能一律翻译成 SPACE，要按类型分开：
--   message → 点任意处 = 确认（等价 SPACE）
--   yesno   → 命中哪一行就选哪一行再确认
--   select  → 命中哪一项就选哪一项再确认
--   input   → 不处理（打字只能键盘）
--
-- 命中判据必须与 drawYesNo / drawSelect 的绘制坐标逐字一致，
-- 否则「看到的位置」和「点到的位置」会对不上。
----------------------------------------------------------------------

--- 「是/否」选项的几何（供 draw / 点击 / 悬停**共用**）
--
-- 抽出来的理由：这三处都要算「是」「否」两行的 Y 区间。
-- 各写一份必然漂移成「看到的位置」和「点到的位置」不一致
-- （上一轮物品网格就踩过这个坑）。
--
-- 与 drawYesNo 的绘制公式逐字一致：
--     msgY = y + pad
--     optionStartY = msgY + lineH + CC.RowPixel
--     「是」占 [optionStartY, +rowH)，「否」占 [+rowH, +2*rowH)
--
-- @param dialog table
-- @return table { x1=, x2=, yesY1=, yesY2=, noY1=, noY2= }
function AsyncDialog.yesNoGeometry(dialog)
    if not dialog then return nil end
    local pad = dialog.pad or CC.MenuBorderPixel
    local lineH = dialog.lineHeight or CC.DefaultFont
    local rowH = lineH + CC.RowPixel
    local msgY = dialog.y + pad
    local optionStartY = msgY + lineH + CC.RowPixel

    return {
        -- 横向用整个框宽：文字本身只有「是」那么窄，
        -- 要求严格点中字形太苛刻（实测容易点不中）
        x1 = dialog.x,
        x2 = dialog.x + dialog.width,
        yesY1 = optionStartY,
        yesY2 = optionStartY + rowH,
        noY1 = optionStartY + rowH,
        noY2 = optionStartY + rowH * 2,
    }
end

--- 「选择框」选项的几何（供 draw / 点击 / 悬停共用）
-- @param dialog table
-- @return table { x1=, x2=, rows = { {y1=,y2=}, ... } }
function AsyncDialog.selectGeometry(dialog)
    if not dialog then return nil end
    local startY = dialog.y + 40
    local rowH = 30
    local rows = {}
    for i = 1, #(dialog.items or {}) do
        rows[i] = {
            y1 = startY + (i - 1) * rowH,
            y2 = startY + (i - 1) * rowH + rowH,
        }
    end
    return {
        x1 = dialog.x,
        x2 = dialog.x + dialog.width,
        rows = rows,
    }
end

--- 鼠标悬停：把选项光标移到所指那一行（REQ-MS2-12）
--
-- 用户报告：客栈老板问「是否住宿」，鼠标悬停时选中项不跟随。
-- 原因：AsyncDialog 只实现了点击（handleMouseClick），没有悬停。
--
-- 与菜单/物品格的做法一致：**只移动光标，不确认**。
-- 确认仍由点击（handleMouseClick）或键盘（SPACE/RETURN）负责。
--
-- 支持的类型：
--   yesno  → 悬停「是」/「否」改变 selected
--   select → 悬停某一项改变 selected
--   其它   → 无悬停概念（message 只有一个动作，input 要打字）
--
-- @param mx, my number 屏幕坐标
-- @return boolean 是否需要重绘（光标真的移动了）
function AsyncDialog:handleMouseHover(mx, my)
    local d = currentDialog
    if not d then return false end
    if d.state ~= "open" then return false end

    if d.type == "yesno" then
        local G = AsyncDialog.yesNoGeometry(d)
        if not G then return false end
        -- 横向在框外：不处理（避免鼠标在别处时误改选中项）
        if mx < G.x1 or mx > G.x2 then return false end

        local target
        if my >= G.yesY1 and my < G.yesY2 then
            target = 1
        elseif my >= G.noY1 and my < G.noY2 then
            target = 2
        else
            return false    -- 在消息区/空白处：保持原选中
        end

        if target == d.selected then return false end
        d.selected = target
        return true
    end

    if d.type == "select" then
        local G = AsyncDialog.selectGeometry(d)
        if not G then return false end
        if mx < G.x1 or mx > G.x2 then return false end

        for i, row in ipairs(G.rows) do
            if my >= row.y1 and my < row.y2 then
                if i == d.selected then return false end
                d.selected = i
                return true
            end
        end
        return false
    end

    return false
end

--- 对话框鼠标点击
-- @param mx, my number 屏幕逻辑坐标
-- @return boolean 是否处理了（false = 该对话框不吃鼠标）
function AsyncDialog:handleMouseClick(mx, my)
    local d = currentDialog
    if not d then return false end
    -- 只有完全打开后才接受点击（opening/closing 动画期间不接受）
    if d.state ~= "open" then return true end

    local x, y = d.x, d.y
    local w, h = d.width, d.height

    -- ---- 消息框：点任意处确认 ----
    if d.type == "message" then
        self:closeDialog(true)
        return true
    end

    -- ---- 是/否：命中哪一行就选哪一行 ----
    --
    -- 几何用共享函数（与 drawYesNo / handleMouseHover 同一份公式）
    if d.type == "yesno" then
        local G = AsyncDialog.yesNoGeometry(d)
        if not G then return true end

        if mx < G.x1 or mx > G.x2 then
            return true     -- 点在框外：吃掉但不动作（避免误触改变决定）
        end

        if my >= G.yesY1 and my < G.yesY2 then
            d.selected = 1
            self:closeDialog(true)
            return true
        end
        if my >= G.noY1 and my < G.noY2 then
            d.selected = 2
            self:closeDialog(false)
            return true
        end
        return true         -- 点在框内但不在选项上：吃掉不动作
    end

    -- ---- 选择框：命中哪一项就选哪一项 ----
    if d.type == "select" then
        local G = AsyncDialog.selectGeometry(d)
        if not G then return true end
        if mx < G.x1 or mx > G.x2 then return true end

        for i, row in ipairs(G.rows) do
            if my >= row.y1 and my < row.y2 then
                d.selected = i
                local item = d.items and d.items[i]
                self:closeDialog(item and item.value)
                return true
            end
        end
        return true
    end

    -- ---- 输入框：不吃鼠标（打字只能键盘）----
    return true
end

--- ESC 等价操作（供鼠标右键调用，REQ-MS2-8）
--
-- 语义必须与 handleInput 里的 ESC 分支**完全一致**，否则
-- 「按键盘 ESC」和「点右键」的结果会不同（那是最难查的一类 bug）。
-- 对照 handleInput：
--   message → 任何键都只是确认（ESC 也当确认）
--   yesno   → ESC = 取消 = false
--   input   → ESC = nil（放弃输入）
--   select  → ESC = nil（不选）
function AsyncDialog:handleEscape()
    local d = currentDialog
    if not d then return false end
    if d.state ~= "open" then return true end

    if d.type == "message" then
        self:closeDialog(true)
    elseif d.type == "yesno" then
        self:closeDialog(false)
    else
        -- input / select：与 ESC 一致，返回 nil
        self:closeDialog(nil)
    end
    return true
end

-- 检查是否有对话框显示
function AsyncDialog:hasDialog()
    return #dialogStack > 0
end

-- 获取当前对话框
function AsyncDialog:getCurrentDialog()
    return currentDialog
end

-- 清空所有对话框
function AsyncDialog:clear()
    dialogStack = {}
    currentDialog = nil
end

-- 设置动画配置
function AsyncDialog:setAnimationConfig(config)
    animationConfig.enabled = config.enabled ~= false
    animationConfig.openDuration = config.duration or config.openDuration or 0.2
    animationConfig.closeDuration = config.duration or config.closeDuration or 0.2
end

-- 重置对话框管理器
function AsyncDialog:reset()
    self:clear()
    instance = nil
end

-- ============================================
-- 协程版本的对话框函数
-- ============================================

-- 显示消息框并等待按键（协程版本）
-- @param message: 显示的消息
-- @param options: 可选配置（x, y, color, size等）
-- @return: 无返回值
function AsyncDialog:showMessageCoroutine(message, options)
    local scheduler = require("framework.coroutine_scheduler").getInstance()
    local result = nil
    local done = false
    
    self:showMessage(message, function()
        done = true
        result = true
    end, options)
    
    while not done do
        scheduler:yield("dialog")
    end
    
    return result
end

-- 显示消息框（回调版本）
-- @param message: 显示的消息
-- @param callback: 回调函数
-- @param options: 可选配置
function AsyncDialog:showMessage(message, callback, options)
    options = options or {}
    
    local size = options.size or CC.DefaultFont
    -- 按真实像素宽算框（#message 是 UTF-8 字节数，不能直接当字符数用）
    local box = TextBoxLayout.measure(message, { size = size })
    local width = box.width
    local height = box.height

    local x = options.x
    local y = options.y
    if x == -1 or x == nil then
        x = (CC.ScreenW - width) / 2
    end
    if y == -1 or y == nil then
        y = (CC.ScreenH - height) / 2
    end
    
    local dialog = {
        type = "message",
        message = message,
        callback = callback,
        x = x,
        y = y,
        width = width,
        height = height,
        pad = box.pad,
        lineHeight = box.lineHeight,
        color = options.color or C_WHITE,
        size = size,
        result = nil,
        state = "opening",
        animationTime = 0,
    }
    
    self:pushDialog(dialog)
end

-- 显示确认框并等待选择（协程版本）
-- @param message: 显示的消息
-- @param options: 可选配置
-- @return: boolean (true=是，false=否)
function AsyncDialog:showYesNoCoroutine(message, options)
    local scheduler = require("framework.coroutine_scheduler").getInstance()
    local result = nil
    local done = false
    
    self:showYesNo(message, function(choice)
        done = true
        result = choice
    end, options)
    
    while not done do
        scheduler:yield("dialog")
    end
    
    return result
end

return AsyncDialog
