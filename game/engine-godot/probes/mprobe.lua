-- mprobe.lua —— 韦小宝菜单溢出取证（在 Boot.install 之后由 mprobe.gd do_file）
-- 目的：用真实商店菜单数据，对比「测量字体」与「绘制字体」的宽度差，
--       确认 Godot 版溢出根因（measureText 默认 fallback vs 绘制用 CC.FontName）。

local CC  = rawget(_G, "CC")
local JY  = rawget(_G, "JY")
local EA  = rawget(_G, "EngineAPI")

print("[m] CC.FontName=" .. tostring(CC.FontName)
    .. "  DefaultFont=" .. tostring(CC.DefaultFont)
    .. "  MenuBorderPixel=" .. tostring(CC.MenuBorderPixel)
    .. "  RowPixel=" .. tostring(CC.RowPixel))

-- 字体解析对照
local B = require('engine-godot.godot_bridge')
local function fclass(f)
    local o, c = pcall(function() return f:get_class() end)
    return (o and c) or "?"
end
local function fpx(f)
    local o, v = pcall(function() return f.pixel_size end)
    return (o and tostring(v)) or "?"
end
local fn = B.font(nil, CC.DefaultFont)
local fc = B.font(CC.FontName, CC.DefaultFont)
print("[m] B.font(nil)          class=" .. fclass(fn) .. "  pixel_size=" .. fpx(fn))
print("[m] B.font(CC.FontName)  class=" .. fclass(fc) .. "  pixel_size=" .. fpx(fc))

-- 载入基础数据，填充 JY.Shop
local okL, lr = pcall(function() return LoadRecord(0) end)
print("[m] LoadRecord(0) ok=" .. tostring(okL) .. " ret=" .. tostring(lr)
    .. "  ShopNum=" .. tostring(JY.ShopNum))

-- 找河洛客栈（sceneid==1）的商店；找不到就用 0
local shopId = -1
for i = 0, JY.ShopNum - 1 do
    if CC.ShopScene[i].sceneid == 1 then shopId = i break end
end
if shopId < 0 then
    print("[m] !! 没找到 sceneid==1 的商店，用 id=0")
    shopId = 0
end
print("[m] 河洛客栈 shopId=" .. tostring(shopId))

-- 完全照抄 instruct_64 的菜单构造（jymain.lua:4381-4396）
local TB = require('framework.text_box_layout')
local rows = {}
for i = 1, 5 do
    local thingid = JY.Shop[shopId]["物品" .. i]
    rows[i] = { JY.Thing[thingid]["名称"], tostring(JY.Shop[shopId]["物品价格" .. i]) }
end
local lines = TB.formatColumns(rows, CC.DefaultFont)  -- 与 instruct_64 一致：只传 2 参

local size = CC.DefaultFont
local n = #lines

-- ShowMenu 盒宽公式（jymain.lua:2310-2335）复现
local maxlength = 0
for i = 1, n do if #lines[i] > maxlength then maxlength = #lines[i] end end

local function maxMeasure(fontName)
    local mx = 0
    for i = 1, n do
        local mw = EA.font.measureText(lines[i], size, fontName)
        if mw and mw > mx then mx = mw end
    end
    return mx
end

local mnil = maxMeasure(nil)
local mccc = maxMeasure(CC.FontName)

-- nil 口径：measuredMax>0 用测量值，否则退字节公式
local box_nil = (mnil > 0) and (math.floor(mnil) + 2 * CC.MenuBorderPixel)
    or (size * maxlength / 2 + 2 * CC.MenuBorderPixel)
local box_cc = math.floor(mccc) + 2 * CC.MenuBorderPixel

print("[m] 字节maxlength=" .. tostring(maxlength)
    .. "  measure(nil)最大宽=" .. tostring(mnil)
    .. "  measure(CC.FontName)最大宽=" .. tostring(mccc))
print("[m] 盒宽(nil口径)  = " .. tostring(box_nil))
print("[m] 盒宽(CC口径)   = " .. tostring(box_cc))

-- 绘制实际用的是 CC.FontName → 真实文字宽度 = mccc
-- 文字从 x1+border 起，盒内可用宽 = boxW - 2*border；溢出 ⟺ 文字宽 > 盒内可用宽
for i = 1, n do
    local wnil = EA.font.measureText(lines[i], size, nil)
    local wcc  = EA.font.measureText(lines[i], size, CC.FontName)
    print(string.format("[m]   %-14s bytes=%2d  字体宽 nil=%6.1f  cc=%6.1f",
        lines[i], #lines[i], wnil or -1, wcc or -1))
end

local inner_cc = box_cc - 2 * CC.MenuBorderPixel
print("[m] 盒内可用宽 cc口径=" .. tostring(inner_cc) .. "  实际文字宽=" .. tostring(mccc))
-- 修复后 ShowMenu 用 CC.FontName 量宽 → 盒宽=box_cc。逐行校验是否都装得下。
local allFit = true
for i = 1, n do
    local wcc = EA.font.measureText(lines[i], size, CC.FontName)
    if wcc and wcc > inner_cc then
        allFit = false
        print(string.format("[m]   !! 第 %d 行溢出：文字宽 %.1f > 盒内 %.0f（%s）",
            i, wcc, inner_cc, lines[i]))
    end
end
if allFit then
    print("[m] ==> PASS：修复后 CC 口径盒宽 " .. tostring(box_cc)
        .. " 装下最宽行 " .. tostring(mccc) .. "（盒内 " .. tostring(inner_cc) .. "）")
else
    print("[m] ==> FAIL：仍有行溢出")
end
