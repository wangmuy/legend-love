-- menu_async.lua
-- 异步菜单函数
-- 提供非阻塞版本的ShowMenu和ShowMenu2

local FlowFacade = require("framework.flow_facade")
local MenuAsync = {}

-- 导入菜单状态机
local MenuStateMachine = require("framework.menu_state_machine")

-- 当前活动的菜单回调
local currentCallback = nil

-- 内部调试方法
local function _debug(msg)
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
        EngineAPI.debug.log(msg)
    end
end

-- 显示菜单（异步版本）
-- 参数与ShowMenu相同，但使用回调返回结果
function MenuAsync.ShowMenu(menuItem, numItem, numShow, x1, y1, x2, y2, isBox, isEsc, size, color, selectColor, callback, align)
    _debug("MenuAsync.ShowMenu called")
    
    local msm = MenuStateMachine.getInstance()
    
    -- 创建菜单数据（align 在最后：向后兼容，不传 = 左对齐）
    local menuData = msm:createMenu(menuItem, numItem, numShow, x1, y1, x2, y2, isBox, isEsc, size, color, selectColor, align)
    
    _debug("MenuAsync.ShowMenu: menuData created, newNumItem=" .. tostring(menuData.newNumItem))
    
    -- 保存回调
    currentCallback = callback
    
    -- 打开菜单
    msm:openMenu(menuData, function(returnValue)
        _debug("MenuAsync.ShowMenu: menu closed, returnValue=" .. tostring(returnValue))
        currentCallback = nil
        if callback then
            callback(returnValue)
        end
    end)
    
    _debug("MenuAsync.ShowMenu: menu opened")
    
    return 0  -- 立即返回，不阻塞
end

-- 显示菜单2（横向菜单，异步版本）
function MenuAsync.ShowMenu2(menuItem, numItem, numShow, x1, y1, x2, y2, isBox, isEsc, size, color, selectColor, callback)
    local msm = MenuStateMachine.getInstance()
    
    -- 创建横向菜单数据
    local menuData = msm:createMenu(menuItem, numItem, numShow, x1, y1, x2, y2, isBox, isEsc, size, color, selectColor)
    
    -- 标记为横向菜单
    menuData.isHorizontal = true
    
    -- 重新计算尺寸（横向布局，按显示像素宽测量；旧公式 size*字节数/2 只对 simsun 成立）
    local TextBoxLayout = require("framework.text_box_layout")
    local maxwidth = 0
    for i = 1, menuData.newNumItem do
        local wLine = TextBoxLayout.textWidth(menuData.newMenu[i][1], size)
        if wLine > maxwidth then maxwidth = wLine end
    end
    menuData.w = (maxwidth + CC.RowPixel) * menuData.num + CC.MenuBorderPixel
    menuData.h = size + 2 * CC.MenuBorderPixel
    
    -- 保存回调
    currentCallback = callback
    
    -- 打开菜单
    msm:openMenu(menuData, function(returnValue)
        currentCallback = nil
        if callback then
            callback(returnValue)
        end
    end)
    
    return 0
end

-- 更新菜单（在love.update中调用）
function MenuAsync.update(dt)
    local msm = MenuStateMachine.getInstance()
    msm:update(dt)
end

-- 渲染菜单（在love.draw中调用）
function MenuAsync.draw()
    local msm = MenuStateMachine.getInstance()
    msm:draw()
end

-- 检查是否有活动的菜单
function MenuAsync.hasActiveMenu()
    local msm = MenuStateMachine.getInstance()
    return msm:hasActiveMenu()
end

-- 关闭当前菜单
function MenuAsync.closeMenu(returnValue)
    local msm = MenuStateMachine.getInstance()
    msm:closeMenu(returnValue)
end

-- 清空所有菜单
function MenuAsync.clear()
    _debug("MenuAsync.clear called")
    local msm = MenuStateMachine.getInstance()
    msm:clear()
    currentCallback = nil
    
    -- 确保恢复键盘输入
    local InputManager = require("framework.input_manager")
    InputManager.disableInput = false
    _debug("MenuAsync.clear: disableInput set to false")
end

-- 包装为协程版本（用于在协程中同步调用）
function MenuAsync.ShowMenuCoroutine(menuItem, numItem, numShow, x1, y1, x2, y2, isBox, isEsc, size, color, selectColor, align)
    local CoroutineScheduler = require("framework.coroutine_scheduler")
    local scheduler = CoroutineScheduler.getInstance()
    
    local result = nil
    local menuClosed = false
    
    _debug("ShowMenuCoroutine: creating menu with callback")
    
    MenuAsync.ShowMenu(menuItem, numItem, numShow, x1, y1, x2, y2, isBox, isEsc, size, color, selectColor, function(returnValue)
        _debug("ShowMenuCoroutine: callback called with returnValue=" .. tostring(returnValue))
        result = returnValue
        menuClosed = true
        _debug("ShowMenuCoroutine: set menuClosed=true, result=" .. tostring(result))
    end, align)
    
    _debug("ShowMenuCoroutine: waiting for menu to close")
    
    while not menuClosed do
        scheduler:yield("menu")
    end
    
    _debug("ShowMenuCoroutine: menu closed, returning result=" .. tostring(result))
    return result
end

-- 包装ShowMenu2为协程版本
function MenuAsync.ShowMenu2Coroutine(menuItem, numItem, numShow, x1, y1, x2, y2, isBox, isEsc, size, color, selectColor)
    local CoroutineScheduler = require("framework.coroutine_scheduler")
    local scheduler = CoroutineScheduler.getInstance()
    
    local result = nil
    local menuClosed = false
    
    MenuAsync.ShowMenu2(menuItem, numItem, numShow, x1, y1, x2, y2, isBox, isEsc, size, color, selectColor, function(returnValue)
        result = returnValue
        menuClosed = true
    end)
    
    while not menuClosed do
        scheduler:yield("menu")
    end
    
    return result
end

return MenuAsync
