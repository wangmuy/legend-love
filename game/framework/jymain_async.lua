-- jymain_async.lua
-- 游戏主逻辑的异步版本
-- 替换 MMenu、物品系统等函数中的阻塞调用
-- 更新日期: 2026-03-18
-- 变更: 添加异步物品系统支持

local FlowFacade = require("framework.flow_facade")
local RenderFacade = require("framework.render_facade")
local JyMainAsync = {}

local CoroutineScheduler = require("framework.coroutine_scheduler")
local MenuAsync = require("framework.menu_async")
local AsyncMessageBox = require("framework.async_message_box")
local InputAsync = require("framework.input_async")
local TalkAsync = require("framework.talk_async")
local ItemAsync = require("framework.item_async")
local PersonStatusAsync = require("framework.person_status_async")
local TextBoxLayout = require("framework.text_box_layout")

-- 音量菜单与设置（REQ-MENU-3）
-- Settings 是纯逻辑模块；AudioMenu 只产出菜单项结构，不碰引擎。
local Settings = require("framework.settings")
local AudioSettings = require("framework.audio_settings")
local AudioMenu = require("framework.audio_menu")
local MouseMenu = require("framework.mouse_menu")
-- MOD 根目录（change: mod-dir-saf）：纯逻辑，平台差异由引擎的 pickDirectory 兜
local ModDir = require("framework.mod_dir")

-- ============================================
-- 主菜单系统
-- ============================================

-- 主菜单（协程版本）
function JyMainAsync.MMenuCoroutine()
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("MMenuCoroutine: started") end
    
    local menu = {
        {"医疗", nil, 1},
        {"解毒", nil, 1},
        {"物品", nil, 1},
        {"状态", nil, 1},
        {"离队", nil, 1},
        {"系统", nil, 1},
    }
    
    if JY.Status == GAME_SMAP then
        menu[5][3] = 0
        menu[6][3] = 0
    end
    
    local r = MenuAsync.ShowMenuCoroutine(menu, 6, 0, CC.MainMenuX, CC.MainMenuY, 0, 0, 1, 1, CC.DefaultFont, C_ORANGE, C_WHITE)
    
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("MMenuCoroutine: selected r=" .. tostring(r)) end
    
    -- 根据选择执行对应功能
    if r == 1 then
        JyMainAsync.Menu_Doctor()
    elseif r == 2 then
        JyMainAsync.Menu_DecPoison()
    elseif r == 3 then
        JyMainAsync.Menu_Thing()
    elseif r == 4 then
        JyMainAsync.Menu_Status()
    elseif r == 5 then
        JyMainAsync.Menu_PersonExit()
    elseif r == 6 then
        JyMainAsync.Menu_System()
        if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("MMenuCoroutine: Menu_System returned") end
    end
    -- r == 0 表示 ESC 退出，不执行任何操作
    
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("MMenuCoroutine: ended") end
end

-- 系统子菜单
function JyMainAsync.Menu_System()
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("Menu_System: started") end
    
    -- REQ-MENU-3：音量入口插在「保存进度」之后、「离开游戏」之前。
    -- 3 层结构，无中间的「音量设置」容器层：
    --   系统 → 音乐音量 → 值调节界面
    local menu = {
        {"读取进度", nil, 1},
        {"保存进度", nil, 1},
        {"音乐音量", nil, 1},
        {"音效音量", nil, 1},
        MouseMenu.buildToggleItem(),      -- REQ-MS2-4
        -- MOD 目录（change: mod-dir-saf）：MOD 不内置，玩家自选目录加载。
        -- 文本里带当前根目录的末段，一眼看出「现在从哪读 MOD」，
        -- 不必再进一层子菜单确认。
        {"MOD 目录    " .. ModDir.rootLabel(), nil, 1},
        {"离开游戏", nil, 1},
    }
    
    -- **numItem 必须 = 菜单项个数**（7）：createMenu 只遍历前 numItem 项
    -- （menu_state_machine.lua:117 `for i = 1, numItem`），少写一个会让
    -- **最后一项（离开游戏）整项消失** —— 不报错，只是菜单里没有它。
    local r = MenuAsync.ShowMenuCoroutine(menu, 7, 0, CC.MainSubMenuX, CC.MainSubMenuY, 0, 0, 1, 1, CC.DefaultFont, C_ORANGE, C_WHITE)
    
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("Menu_System: selected r=" .. tostring(r)) end
    
    if r == 0 then
        return 0
    elseif r < 0 then
        return 1
    elseif r == 1 then
        JyMainAsync.Menu_ReadRecord()
        return 1
    elseif r == 2 then
        JyMainAsync.Menu_SaveRecord()
        if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("Menu_System: Menu_SaveRecord returned") end
        return 0
    elseif r == 3 then
        JyMainAsync.Menu_AudioVolume(AudioSettings.MUSIC_KEY, "音乐音量")
        return 0
    elseif r == 4 then
        JyMainAsync.Menu_AudioVolume(AudioSettings.SFX_KEY, "音效音量")
        return 0
    elseif r == 5 then
        -- 鼠标开关已在回调里切换，重新打开系统菜单继续操作
        JyMainAsync.Menu_System()
        return 0
    elseif r == 6 then
        JyMainAsync.Menu_ModDir()
        -- 选完之后回到系统菜单：玩家通常要接着看「MOD 目录」文本有没有变
        JyMainAsync.Menu_System()
        return 0
    elseif r == 7 then
        JyMainAsync.Menu_Exit()
        return 1
    end
    return 0
end

-- MOD 目录（change: mod-dir-saf）
--
-- 需求：MOD **不内置**，玩家自己选目录来加载；桌面与 Android 都要支持。
-- 平台差异全部封在 framework/mod_dir.lua 与引擎的 pickDirectory 里，
-- 这里只负责「拉起选择器 → 等回调 → 汇报结果」三件事。
--
-- **必须用协程等回调**，不能同步阻塞：系统对话框（Android SAF / 内置
-- FileDialog）都是异步的，回来时已经在下一帧甚至更晚。若在这里忙等，
-- 事件循环不跑，回调永远不触发 —— 表现是「点了没反应」。
local function modDirLines()
    local lines = {
        "当前 MOD 目录：",
        ModDir.get(),
        "",
        "识别到 " .. tostring(#ModDir.list()) .. " 个 MOD",
    }
    if ModDir.isUriRoot() then
        -- SAF 根无法枚举（Godot 的 DirAccess 不支持 content://），
        -- 只能列出玩家逐个选过的 MOD —— 这一点必须明说，否则玩家会以为坏了。
        lines[#lines + 1] = "（SAF 目录无法自动枚举，只显示已选过的 MOD）"
    end
    return lines
end

function JyMainAsync.Menu_ModDir()
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
        EngineAPI.debug.log("Menu_ModDir: root=" .. tostring(ModDir.get()))
    end

    -- 先让玩家看清当前状态，再决定要不要改 —— 直接弹系统对话框会让人
    -- 不知道自己刚才选的是什么。
    AsyncMessageBox.ShowMessageCoroutine(-1, -1,
        table.concat(modDirLines(), "\n"), C_WHITE, CC.DefaultFont)

    local scheduler = CoroutineScheduler.getInstance()
    -- 非协程上下文不能 yield（waitForTime 会 error）。此时直接放弃，
    -- 不把「点了没反应」变成「崩一次」—— 菜单只会从协程里调，
    -- 这个分支是给工具/测试留的安全侧。
    if not scheduler:isInCoroutine() then
        if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
            EngineAPI.debug.log("Menu_ModDir: 非协程上下文，跳过目录选择")
        end
        return
    end

    local finished = false
    local okPick, root, err = false, nil, nil

    local started = ModDir.pick(function(ok, newRoot, pickErr, _slug)
        okPick, root, err = ok, newRoot, pickErr
        finished = true
    end)

    if not started then
        AsyncMessageBox.ShowMessageCoroutine(-1, -1,
            "当前引擎不支持目录选择，\nMOD 请手动放到：\n" .. ModDir.get(),
            C_WHITE, CC.DefaultFont)
        return
    end

    -- 等回调（最多 5 分钟：系统对话框可能被玩家挂在那里很久）
    local waited = 0
    while not finished and waited < 300 do
        scheduler:waitForTime(0.1)
        waited = waited + 0.1
    end

    if not finished then
        AsyncMessageBox.ShowMessageCoroutine(-1, -1,
            "目录选择超时（未收到系统回调）", C_WHITE, CC.DefaultFont)
        return
    end

    if not okPick then
        -- 取消不是错误：保持原目录不变，只提示一句
        AsyncMessageBox.ShowMessageCoroutine(-1, -1,
            "已取消，MOD 目录未改动", C_WHITE, CC.DefaultFont)
        return
    end

    local lines = { "MOD 目录已更新：", tostring(root), "" }
    local n = #ModDir.list()
    lines[#lines + 1] = "识别到 " .. tostring(n) .. " 个 MOD"
    if n == 0 then
        -- 空目录是最常见的「选错了一层」：直接给出结构要求，省得反复试
        lines[#lines + 1] = ""
        lines[#lines + 1] = "该目录下没有找到 MOD。"
        lines[#lines + 1] = "MOD 需按 <名字>/data/ 的结构放置。"
    end
    if ModDir.isUriRoot() then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "提示：请直接选中某个 MOD 目录"
        lines[#lines + 1] = "（例如 .../mingdong），选父目录不会自动扫描。"
    end
    if err ~= nil then
        lines[#lines + 1] = "（" .. tostring(err) .. "）"
    end
    AsyncMessageBox.ShowMessageCoroutine(-1, -1,
        table.concat(lines, "\n"), C_WHITE, CC.DefaultFont)
end

-- 音量值调节界面（第 3 层）
--
-- 上下键只改待定值，确认键才提交，取消键放弃（REQ-MENU-1）。
-- 这段逻辑在 menu_state_machine 的值项分支里，本函数只负责构建与持久化。
--
-- 提交后立即写盘：音量是玩家最常调的设置，若只在退出游戏时保存，
-- 崩溃/强杀会丢掉刚调的值。
function JyMainAsync.Menu_AudioVolume(key, label)
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("Menu_AudioVolume: " .. tostring(key)) end

    local before = Settings.get(key)
    local items = AudioMenu.buildValueMenu(key, label)

    MenuAsync.ShowMenuCoroutine(items, 1, 0,
        CC.MainSubMenuX2, CC.MainSubMenuY, 0, 0, 1, 1,
        CC.DefaultFont, C_ORANGE, C_WHITE)

    -- 值真的变了才落盘（ESC 放弃时 before == after，不产生写盘）
    if Settings.get(key) ~= before then
        local ok, err = Settings.save()
        if not ok and EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
            EngineAPI.debug.log("Menu_AudioVolume: Settings.save 失败: " .. tostring(err))
        end
    end
end

-- 离开菜单
function JyMainAsync.Menu_Exit()
    RenderFacade.clearScreen()
    if AsyncMessageBox.ShowYesNoCoroutine(-1, -1, "是否真的要离开游戏？", C_WHITE, CC.DefaultFont) == true then
        JY.Status = GAME_END
    end
end

-- 保存进度
function JyMainAsync.Menu_SaveRecord()
    local startTime = os.clock()
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("Menu_SaveRecord: started") end
    
    local menu = {
        {"进度一", nil, 1},
        {"进度二", nil, 1},
        {"进度三", nil, 1},
    }
    
    local r = MenuAsync.ShowMenuCoroutine(menu, 3, 0, CC.MainSubMenuX2, CC.MainSubMenuY, 0, 0, 1, 1, CC.DefaultFont, C_ORANGE, C_WHITE)
    
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("Menu_SaveRecord: selected r=" .. tostring(r)) end
    
    if r > 0 then
        -- 显示保存提示
        RenderFacade.drawStrBox(CC.MainSubMenuX2, CC.MainSubMenuY, "保存中......", C_WHITE, CC.DefaultFont)
        RenderFacade.present()  -- 强制刷新画面
        
        if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log("Menu_SaveRecord: calling SaveRecord") end
        SaveRecord(r)
        
        -- 显示完成提示
        RenderFacade.clearScreen(CC.MainSubMenuX2, CC.MainSubMenuY, CC.ScreenW, CC.ScreenH)
        local elapsed = os.clock() - startTime
        RenderFacade.drawStrBox(CC.MainSubMenuX2, CC.MainSubMenuY, string.format("保存完成 (%.1f秒)", elapsed), C_WHITE, CC.DefaultFont)
        RenderFacade.present()
        
        -- 短暂显示后清除
        EngineAPI.time.sleep(500)
        RenderFacade.clearScreen(CC.MainSubMenuX2, CC.MainSubMenuY, CC.ScreenW, CC.ScreenH)
        
        if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log(string.format("Menu_SaveRecord: SaveRecord done (%.2fs)", elapsed)) end
    end
    
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then EngineAPI.debug.log(string.format("Menu_SaveRecord: ended (%.2fs total)", os.clock() - startTime)) end
end

-- 读取进度
function JyMainAsync.Menu_ReadRecord()
    local menu = {
        {"进度一", nil, 1},
        {"进度二", nil, 1},
        {"进度三", nil, 1},
    }
    
    local r = MenuAsync.ShowMenuCoroutine(menu, 3, 0, CC.MainSubMenuX2, CC.MainSubMenuY, 0, 0, 1, 1, CC.DefaultFont, C_ORANGE, C_WHITE)
    
    if r > 0 then
        RenderFacade.drawStrBox(CC.MainSubMenuX2, CC.MainSubMenuY, "请稍候......", C_WHITE, CC.DefaultFont)
        -- 在 Love2D 中，不需要手动调用 ShowScreen，让 love.draw() 自动处理
        -- ShowScreen()
        local ok = LoadRecord(r)
        if ok then
            JY.Status = GAME_FIRSTMMAP
        else
            RenderFacade.clearScreen(CC.MainSubMenuX2, CC.MainSubMenuY, CC.ScreenW, CC.ScreenH)
            AsyncMessageBox.ShowMessageCoroutine(-1, -1, "该存档不存在或已损坏", C_WHITE, CC.DefaultFont)
        end
    end
end

-- 状态子菜单
function JyMainAsync.Menu_Status()
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
        EngineAPI.debug.log("JyMainAsync.Menu_Status: started")
    end
    
    RenderFacade.drawStrBox(CC.MainSubMenuX, CC.MainSubMenuY, "要查阅谁的状态", C_WHITE, CC.DefaultFont)
    local nexty = CC.MainSubMenuY + CC.SingleLineHeight

    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
        EngineAPI.debug.log("JyMainAsync.Menu_Status: calling SelectTeamMenuAsync")
    end
    local r = JyMainAsync.SelectTeamMenuAsync(CC.MainSubMenuX, nexty)
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
        EngineAPI.debug.log("JyMainAsync.Menu_Status: SelectTeamMenuAsync returned r=" .. tostring(r))
    end
    
    if r > 0 then
        if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
            EngineAPI.debug.log("JyMainAsync.Menu_Status: calling PersonStatusAsync.ShowStatusCoroutine")
        end
        -- 使用 PersonStatusAsync 显示状态
        PersonStatusAsync.ShowStatusCoroutine(r)
        if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
            EngineAPI.debug.log("JyMainAsync.Menu_Status: PersonStatusAsync.ShowStatusCoroutine returned")
        end
    else
        RenderFacade.clearScreen()
    end
    
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
        EngineAPI.debug.log("JyMainAsync.Menu_Status: ended")
    end
end

-- 离队菜单
function JyMainAsync.Menu_PersonExit()
    RenderFacade.drawStrBox(CC.MainSubMenuX, CC.MainSubMenuY, "要求谁离队", C_WHITE, CC.DefaultFont)
    local nexty = CC.MainSubMenuY + CC.SingleLineHeight

    local r = JyMainAsync.SelectTeamMenuAsync(CC.MainSubMenuX, nexty)
    if r == 1 then
        AsyncMessageBox.ShowMessageCoroutine(-1, -1, "抱歉！没有你游戏进行不下去", C_WHITE, CC.DefaultFont)
    elseif r > 1 then
        local personid = JY.Base["队伍" .. r]
        for i, v in ipairs(CC.PersonExit) do
            if personid == v[1] then
                local AsyncGlobals = require("framework.async_globals")
                AsyncGlobals.install()
                oldCallEvent(v[2])
                AsyncGlobals.uninstall()
            end
        end
        
        if AsyncMessageBox.ShowYesNoCoroutine(-1, -1, JY.Person[personid]["姓名"] .. "要离队吗？", C_WHITE, CC.DefaultFont) == true then
            instruct_21(personid)
        end
    end
    RenderFacade.clearScreen()
end

-- 异步版本的选择队友菜单（简单版本，只显示人名）
-- x, y: 菜单位置
-- 返回选择的队伍位置（1-6），0表示取消
function JyMainAsync.SelectTeamMenuAsync(x, y)
    local menu = {}
    for i = 1, CC.TeamNum do
        menu[i] = {"", nil, 0}
        local id = JY.Base["队伍" .. i]
        if id >= 0 then
            if JY.Person[id]["生命"] > 0 then
                menu[i][1] = JY.Person[id]["姓名"]
                menu[i][3] = 1
            end
        end
    end
    return MenuAsync.ShowMenuCoroutine(menu, CC.TeamNum, 0, x, y, 0, 0, 1, 1, CC.DefaultFont, C_ORANGE, C_WHITE)
end

-- 异步版本的选择队友菜单（带能力值显示）
-- title: 标题字符串
-- abilityKey: 能力值字段名（如"医疗能力"），如果为nil则只显示姓名
-- minAbility: 最小能力值要求，如果为nil则显示所有
-- 当前菜单标题（用于draw函数绘制）
local currentMenuTitle = nil

function JyMainAsync.SelectTeamMemberWithAbilityAsync(title, abilityKey, minAbility)
    -- 设置当前菜单标题
    currentMenuTitle = {
        title = title,
        abilityKey = abilityKey,
        x = CC.MainSubMenuX,
        y = CC.MainSubMenuY
    }
    
    -- 计算菜单起始位置（留出空间显示标题）
    local startY = CC.MainSubMenuY + CC.SingleLineHeight
    if abilityKey then
        startY = startY + CC.SingleLineHeight  -- 再留出能力标题的空间
    end
    
    -- 构建菜单
    local menu = {}
    for i = 1, CC.TeamNum do
        menu[i] = {"", nil, 0}
        local id = JY.Base["队伍" .. i]
        if id >= 0 then
            local shouldShow = true
            
            -- 检查最小能力值要求
            if minAbility and abilityKey then
                if JY.Person[id][abilityKey] < minAbility then
                    shouldShow = false
                end
            end
            
            -- 检查生命是否大于0
            if JY.Person[id]["生命"] <= 0 then
                shouldShow = false
            end
            
            if shouldShow then
                if abilityKey then
                    -- 姓名与能力值两列，稍后按显示宽度统一补齐
                    menu[i].__cells = { JY.Person[id]["姓名"], tostring(JY.Person[id][abilityKey]) }
                else
                    -- 只显示姓名
                    menu[i][1] = JY.Person[id]["姓名"]
                end
                menu[i][3] = 1
            end
        end
    end

    -- 名称与数值按**显示宽度**对齐，不能按字节数。
    -- 旧写法 string.format("%-10s%4d", ...) 的 10 是字节数，汉字占 3 字节，
    -- 于是「补到 10 字节」≈ 3.33 个汉字，3/4 字姓名各占一档。
    -- 实测真实人物姓名，姓名列终点在 84/96 间跳动，抖动 12px = 半个汉字。
    if abilityKey then
        local rows = {}
        for i = 1, #menu do
            if menu[i].__cells then
                rows[#rows + 1] = menu[i].__cells
            end
        end
        if #rows > 0 then
            local lines = TextBoxLayout.formatColumns(rows, CC.DefaultFont)
            local k = 0
            for i = 1, #menu do
                if menu[i].__cells then
                    k = k + 1
                    menu[i][1] = lines[k]
                end
            end
        end
        for i = 1, #menu do
            menu[i].__cells = nil
        end
    end
    
    -- 显示菜单（使用回调确保标题和菜单一起清除）
    local result = nil
    local CoroutineScheduler = require("framework.coroutine_scheduler")
    local scheduler = CoroutineScheduler.getInstance()
    local menuClosed = false
    
    MenuAsync.ShowMenu(menu, CC.TeamNum, 0, CC.MainSubMenuX, startY, 0, 0, 1, 1, CC.DefaultFont, C_ORANGE, C_WHITE, function(returnValue)
        result = returnValue
        menuClosed = true
        -- 菜单关闭时立即清除标题
        currentMenuTitle = nil
    end)
    
    -- 等待菜单关闭
    while not menuClosed do
        scheduler:yield("menu")
    end
    
    return result
end

-- 绘制菜单标题（在EventBridge.draw中调用）
function JyMainAsync.drawMenuTitle()
    if currentMenuTitle then
        -- 绘制主标题
        RenderFacade.drawStrBox(currentMenuTitle.x, currentMenuTitle.y, currentMenuTitle.title, C_WHITE, CC.DefaultFont)
        
        -- 如果有能力标题，绘制它
        if currentMenuTitle.abilityKey then
            local nexty = currentMenuTitle.y + CC.SingleLineHeight
            RenderFacade.drawStrBox(currentMenuTitle.x, nexty, currentMenuTitle.abilityKey, C_ORANGE, CC.DefaultFont)
        end
    end
end

-- 医疗子菜单
function JyMainAsync.Menu_Doctor()
    -- 第一级：选择使用医术的人（显示医疗能力，只显示医疗能力>=20的人）
    local r1 = JyMainAsync.SelectTeamMemberWithAbilityAsync("谁要使用医术", "医疗能力", 20)
    if r1 <= 0 then
        RenderFacade.clearScreen()
        return
    end
    
    local id1 = JY.Base["队伍" .. r1]
    
    -- 检查体力
    if JY.Person[id1]["体力"] < 50 then
        AsyncMessageBox.ShowMessageCoroutine(-1, -1, "体力不足，不能医疗", C_WHITE, CC.DefaultFont)
        RenderFacade.clearScreen()
        return
    end
    
    -- 清除屏幕区域
    RenderFacade.clearScreen(CC.MainSubMenuX, CC.MainSubMenuY, CC.ScreenW, CC.ScreenH)
    
    -- 第二级：选择要医治的人（显示生命值）
    local r2 = JyMainAsync.SelectTeamMemberWithLifeAsync("要医治谁")
    if r2 <= 0 then
        RenderFacade.clearScreen()
        return
    end
    
    local id2 = JY.Base["队伍" .. r2]
    
    -- 执行医疗
    local oldLife = JY.Person[id2]["生命"]
    local num = JyMainAsync.ExecDoctorAsync(id1, id2)
    -- 强制显示结果（即使num为0也显示）
    local newLife = JY.Person[id2]["生命"]
    AsyncMessageBox.ShowMessageCoroutine(-1, -1, string.format("%s 生命 %d -> %d (增加 %d)", 
        JY.Person[id2]["姓名"], oldLife, newLife, num), C_ORANGE, CC.DefaultFont)
    
    RenderFacade.clearScreen()
end

-- 异步版本的选择队友菜单（显示生命值）
function JyMainAsync.SelectTeamMemberWithLifeAsync(title)
    -- 设置当前菜单标题
    currentMenuTitle = {
        title = title,
        abilityKey = nil,
        x = CC.MainSubMenuX,
        y = CC.MainSubMenuY
    }
    
    -- 计算菜单起始位置
    local startY = CC.MainSubMenuY + CC.SingleLineHeight
    
    -- 构建菜单（显示姓名和生命值）
    -- 三列（姓名 / 当前生命 / 最大生命）按显示宽度对齐，不用 %-10s 的字节语义。
    local rows = {}
    local menu = {}
    for i = 1, CC.TeamNum do
        menu[i] = {"", nil, 0}
        local id = JY.Base["队伍" .. i]
        if id >= 0 then
            rows[#rows + 1] = {
                JY.Person[id]["姓名"],
                tostring(JY.Person[id]["生命"]),
                tostring(JY.Person[id]["生命最大值"]),
            }
            menu[i].__row = #rows
            menu[i][3] = 1
        end
    end
    if #rows > 0 then
        -- 第 2、3 列之间用 "/" 连接，避免出现多余空格
        local colW1 = TextBoxLayout.columnWidth(rows, 1, CC.DefaultFont)
        local colW2 = TextBoxLayout.columnWidth(rows, 2, CC.DefaultFont)
        for i = 1, #menu do
            if menu[i].__row then
                local r = rows[menu[i].__row]
                menu[i][1] = TextBoxLayout.padToWidth(r[1], colW1, CC.DefaultFont)
                    .. TextBoxLayout.padToWidth(r[2], colW2, CC.DefaultFont)
                    .. "/" .. r[3]
                menu[i].__row = nil
            end
        end
    end
    
    -- 显示菜单（使用回调确保标题和菜单一起清除）
    local result = nil
    local CoroutineScheduler = require("framework.coroutine_scheduler")
    local scheduler = CoroutineScheduler.getInstance()
    local menuClosed = false
    
    MenuAsync.ShowMenu(menu, CC.TeamNum, 0, CC.MainSubMenuX, startY, 0, 0, 1, 1, CC.DefaultFont, C_ORANGE, C_WHITE, function(returnValue)
        result = returnValue
        menuClosed = true
        -- 菜单关闭时立即清除标题
        currentMenuTitle = nil
    end)
    
    -- 等待菜单关闭
    while not menuClosed do
        scheduler:yield("menu")
    end
    
    return result
end

-- 执行医疗（异步版本）
-- id1: 医疗者ID, id2: 被医疗者ID
-- 返回增加的生命值
function JyMainAsync.ExecDoctorAsync(id1, id2)
    -- 检查医疗者体力
    if CONFIG and CONFIG.Debug == 1 then
        Debug(string.format("ExecDoctorAsync: id1=%d, 体力=%d, 医疗能力=%d", id1, JY.Person[id1]["体力"], JY.Person[id1]["医疗能力"]))
        Debug(string.format("ExecDoctorAsync: id2=%d, 受伤程度=%d, 生命=%d", id2, JY.Person[id2]["受伤程度"], JY.Person[id2]["生命"]))
    end
    
    if JY.Person[id1]["体力"] < 50 then
        if CONFIG and CONFIG.Debug == 1 then
            Debug("ExecDoctorAsync: 体力不足，返回0")
        end
        return 0
    end
    
    local add = JY.Person[id1]["医疗能力"]
    local value = JY.Person[id2]["受伤程度"]
    
    -- 检查受伤程度是否太高
    if value > add + 20 then
        if CONFIG and CONFIG.Debug == 1 then
            Debug(string.format("ExecDoctorAsync: 受伤程度太高(%d > %d)，返回0", value, add + 20))
        end
        return 0
    end
    
    -- 根据受伤程度计算实际医疗能力
    if value < 25 then
        add = add * 4 / 5
    elseif value < 50 then
        add = add * 3 / 4
    elseif value < 75 then
        add = add * 2 / 3
    else
        add = add / 2
    end
    
    add = math.modf(add) + Rnd(5)
    
    -- 减少受伤程度
    AddPersonAttrib(id2, "受伤程度", -add)
    
    -- 增加生命（并返回增加的值）
    local lifeAdded = AddPersonAttrib(id2, "生命", add)
    
    -- 医疗者消耗体力
    if lifeAdded > 0 then
        JY.Person[id1]["体力"] = JY.Person[id1]["体力"] - 2
    end
    
    return lifeAdded
end

-- 解毒子菜单
function JyMainAsync.Menu_DecPoison()
    -- 第一级：选择帮人解毒的人（显示解毒能力，只显示解毒能力>=20的人）
    local r1 = JyMainAsync.SelectTeamMemberWithAbilityAsync("谁要帮人解毒", "解毒能力", 20)
    if r1 <= 0 then
        RenderFacade.clearScreen()
        return
    end
    
    local id1 = JY.Base["队伍" .. r1]
    
    -- 清除屏幕区域
    RenderFacade.clearScreen(CC.MainSubMenuX, CC.MainSubMenuY, CC.ScreenW, CC.ScreenH)
    
    -- 第二级：选择要解毒的人（显示中毒程度）
    local r2 = JyMainAsync.SelectTeamMemberWithPoisonAsync("替谁解毒")
    if r2 <= 0 then
        RenderFacade.clearScreen()
        return
    end
    
    local id2 = JY.Base["队伍" .. r2]
    
    -- 执行解毒
    local oldPoison = JY.Person[id2]["中毒程度"]
    local num = JyMainAsync.ExecDecPoisonAsync(id1, id2)
    -- 强制显示结果（即使num为0也显示）
    local newPoison = JY.Person[id2]["中毒程度"]
    AsyncMessageBox.ShowMessageCoroutine(-1, -1, string.format("%s 中毒 %d -> %d (减少 %d)", 
        JY.Person[id2]["姓名"], oldPoison, newPoison, num), C_ORANGE, CC.DefaultFont)
    
    RenderFacade.clearScreen()
end

-- 异步版本的选择队友菜单（显示中毒程度）
function JyMainAsync.SelectTeamMemberWithPoisonAsync(title)
    -- 设置当前菜单标题
    currentMenuTitle = {
        title = title,
        abilityKey = "中毒程度",
        x = CC.MainSubMenuX,
        y = CC.MainSubMenuY
    }
    
    -- 计算菜单起始位置（留出空间显示标题和副标题）
    local startY = CC.MainSubMenuY + CC.SingleLineHeight * 2
    
    -- 构建菜单（显示姓名和中毒程度）
    -- 两列按显示宽度对齐，不用 %-10s 的字节语义。
    local rows = {}
    local menu = {}
    for i = 1, CC.TeamNum do
        menu[i] = {"", nil, 0}
        local id = JY.Base["队伍" .. i]
        if id >= 0 then
            rows[#rows + 1] = { JY.Person[id]["姓名"], tostring(JY.Person[id]["中毒程度"]) }
            menu[i].__row = #rows
            menu[i][3] = 1
        end
    end
    if #rows > 0 then
        local lines = TextBoxLayout.formatColumns(rows, CC.DefaultFont)
        for i = 1, #menu do
            if menu[i].__row then
                menu[i][1] = lines[menu[i].__row]
                menu[i].__row = nil
            end
        end
    end
    
    -- 显示菜单（使用回调确保标题和菜单一起清除）
    local result = nil
    local CoroutineScheduler = require("framework.coroutine_scheduler")
    local scheduler = CoroutineScheduler.getInstance()
    local menuClosed = false
    
    MenuAsync.ShowMenu(menu, CC.TeamNum, 0, CC.MainSubMenuX, startY, 0, 0, 1, 1, CC.DefaultFont, C_ORANGE, C_WHITE, function(returnValue)
        result = returnValue
        menuClosed = true
        -- 菜单关闭时立即清除标题
        currentMenuTitle = nil
    end)
    
    -- 等待菜单关闭
    while not menuClosed do
        scheduler:yield("menu")
    end
    
    return result
end

-- 执行解毒（异步版本）
-- id1: 解毒者ID, id2: 被解毒者ID
-- 返回减少的中毒程度
function JyMainAsync.ExecDecPoisonAsync(id1, id2)
    local add = JY.Person[id1]["解毒能力"]
    local value = JY.Person[id2]["中毒程度"]
    
    -- 检查中毒程度是否太高
    if value > add + 20 then
        return 0
    end
    
    -- 计算解毒效果（使用Rnd随机数）
    add = limitX(math.modf(add / 3) + Rnd(10) - Rnd(10), 0, value)
    
    -- 减少中毒程度（使用AddPersonAttrib）
    local num = -AddPersonAttrib(id2, "中毒程度", -add)
    
    return num
end

-- 导入物品异步模块
local ItemAsync = require("framework.item_async")

-- 物品子菜单
function JyMainAsync.Menu_Thing()
    -- 使用异步物品选择菜单
    local thingId = ItemAsync.SelectThingAsync()
    
    if thingId >= 0 then
        -- 使用选中的物品
        local success = ItemAsync.UseThingAsync(thingId)
        if success then
            -- 使用成功，减少物品数量（如果需要）
            -- 注意：某些物品（如装备）不会减少数量
            -- 实际减少数量的逻辑在 UseThingAsync 中处理
        end
    end
    
    RenderFacade.clearScreen()
end

return JyMainAsync