-- menu_probe.lua —— 复现真实运行时（异步菜单）路径下韦小宝商店菜单的盒宽
local CC  = rawget(_G, "CC")
local JY  = rawget(_G, "JY")
local EA  = rawget(_G, "EngineAPI")

local TB  = require("framework.text_box_layout")
local MSM = require("framework.menu_state_machine")

local okL = pcall(function() return LoadRecord(0) end)
print("[p] LoadRecord ok=" .. tostring(okL) .. " ShopNum=" .. tostring(JY.ShopNum))

local shopId = 0
for i = 0, JY.ShopNum - 1 do
    if CC.ShopScene[i].sceneid == 1 then shopId = i break end
end

local rows = {}
for i = 1, 5 do
    local thingid = JY.Shop[shopId]["物品" .. i]
    rows[i] = { JY.Thing[thingid]["名称"], tostring(JY.Shop[shopId]["物品价格" .. i]) }
end
local lines = TB.formatColumns(rows, CC.DefaultFont)

local menuItem = {}
for i = 1, 5 do
    menuItem[i] = { lines[i], nil, 1 }
end

local size = CC.DefaultFont
local x1 = (CC.ScreenW - 9 * size - 2 * CC.MenuBorderPixel) / 2
local y1 = (CC.ScreenH - 5 * size - 4 * CC.RowPixel - 2 * CC.MenuBorderPixel) / 2

local menu = MSM:createMenu(menuItem, 5, 0, x1, y1, 0, 0, 1, 1, size, 0, 0)
print("[p] createMenu w=" .. tostring(menu.w) .. " h=" .. tostring(menu.h) .. " x1=" .. tostring(x1))

for i = 1, 5 do
    local tw = TB.textWidth(lines[i], size)
    local twd = EA.font.measureText(lines[i], size, CC.FontName)
    print(string.format("[p]   line%d textWidth=%.1f measureCC=%.1f  右缘=%d 盒右缘=%d",
        i, tw, twd or -1, math.floor(x1 + CC.MenuBorderPixel + tw + 0.5),
        math.floor(x1 + menu.w + 0.5)))
end
