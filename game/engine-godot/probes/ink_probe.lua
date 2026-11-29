-- ink_probe.lua —— 对比「measureText 宽」与「真实字形墨迹宽」
-- Font.get_image 渲染真实字形位图，其尺寸即绘制墨迹范围，
-- 与 draw_string 上屏的字形完全一致。
local CC = rawget(_G, "CC")
local B = require('engine-godot.godot_bridge')

local size = CC.DefaultFont
local lines = {
	"玉靈散      80",
	"冰魄銀針   100",
	"九轉熊蛇丸 150",
	"凝碧劍     400",
	"龍象般若功 700",
}

local function ink_width(str, fontName)
	local f = B.font(fontName, size)
	local img = f:get_image(str, size, Color(1, 1, 1), Vector2i(4, 40), 0)
	if img == nil then return -1 end
	return img:get_size().x - 8   -- 减去两侧 padding(4)
end

print("[i] size=" .. size .. " CC.FontName=" .. tostring(CC.FontName))
for i = 1, #lines do
	local mw = B.measureText(lines[i], size, CC.FontName)
	local inkCC = ink_width(lines[i], CC.FontName)
	local inkNil = ink_width(lines[i], nil)
	print(string.format("[i] L%d measure=%.1f  墨迹(cc)=%d  墨迹(nil)=%d",
		i, mw, inkCC, inkNil))
end

-- 全角空格/数字混排的墨迹 vs advance：看最后字符
local one = "玉靈散      80"
print("[i] 尾部'80'单独 measure=" .. B.measureText("80", size, CC.FontName)
	.. " 墨迹=" .. ink_width("80", CC.FontName))
print("[i] 空格 measure=" .. B.measureText(" ", size, CC.FontName)
	.. " 墨迹=" .. ink_width(" ", CC.FontName))
