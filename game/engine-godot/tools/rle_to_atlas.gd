extends Node2D

# RLE→PNG 图集转换工具（godot-map-cache-and-png-atlas Stage B / Task 5）
#
# 用法（headless）：
#   godot --headless --path . --main-scene res://engine-godot/tools/rle_to_atlas.tscn
#
# 输入：data/<name>.idx + data/<name>.grp + data/mmap.col（单一共享调色板）
# 输出：data/atlas/<name>_<k>.png（2048² 上限，超出拆张，裁掉未用空白）
#       data/atlas/<name>.lua（manifest：source/bytes/frames[{x,y,w,h,xoff,yoff,sheet}]）
#
# 确定性：固定 shelf-pack 顺序（帧 id 序），同输入 → 字节一致产物。
# 校验：manifest 的 bytes = 源 .grp 字节数；加载时比对防错配。

var lua: LuaState


func _ready() -> void:
	DirAccess.make_dir_recursive_absolute("res://data/atlas")
	lua = LuaState.new()
	lua.open_libraries()
	lua.do_string("package.path = 'res://?.lua;res://?/init.lua;' .. package.path")
	lua.do_string("""
for _, name in ipairs({ 'Image', 'ImageTexture', 'FileAccess', 'DirAccess',
		'PackedByteArray', 'Rect2i', 'Vector2i', 'OS', 'Time' }) do
	local chunk = load('return ' .. name)
	if chunk then local ok, v = pcall(chunk) if ok and v ~= nil then rawset(_G, name, v) end end
end
""")
	lua.do_string("""
local SD = require('framework.sprite_decoder')
local Conv = {}
rawset(_G, "__CONV", Conv)

local function readBytes(p)
	local f = io.open(p, 'rb')
	if not f then return nil end
	local d = f:read('*a')
	f:close()
	return d
end

local function rgbaToPBA(rgba)
	local pba = PackedByteArray()
	local n = #rgba
	pba:resize(n)
	for i = 1, n do pba[i - 1] = string.byte(rgba, i) end
	return pba
end

local SHEET_MAX = 2048

-- shelf-pack：按帧 id 序逐个放置；行高 = 本行最高帧；放不下换行；换张
function Conv.convert(name, colName, usage)
	local idx = readBytes('data/' .. name .. '.idx')
	local grp = readBytes('data/' .. name .. '.grp')
	local col = readBytes('data/' .. (colName or 'mmap.col'))
	if not idx or not grp or not col then
		return name .. ': read fail'
	end
	local offs = SD.parseIdx(idx, #grp)
	local pal = SD.loadPalette(col)
	local n = #offs - 1
	local sheets = {}
	local sheet, curX, curY, shelfH
	local function newSheet()
		sheet = { image = Image:create(SHEET_MAX, SHEET_MAX, false, Image.FORMAT_RGBA8), frames = {} }
		sheets[#sheets + 1] = sheet
		curX, curY, shelfH = 0, 0, 0
	end
	newSheet()

	-- PNG 内嵌帧的锚点：与 sprite_decoder.decodeAnchors 的 PNG 分支逐字一致
	-- （avatar = 居中/半高；其余 = 水平居中/底部）。hdgrp 以 usage=avatar 加载。
	local function pngAnchors(w, h, usage)
		if usage == 'avatar' then
			return math.floor(w / 2), math.floor(h / 2)
		end
		return math.floor(w / 2), h
	end

	for k = 1, n do
		local seg = grp:sub(offs[k] + 1, offs[k + 1])
		local fr = nil
		-- **PNG 内嵌帧**（韦小宝/韦大宝的头像 = hdgrp slot 60/112）：旧实现
		-- 只调 decodeRLE，PNG 帧返回 nil → 图集留洞 → 对话头像空白
		-- （用户实测 #4）。转换工具本就跑在 Godot 里，直接用 C 解码，
		-- 解出的 Image 直拷上 sheet（不走 rgba 字节串往返）。
		local pngImg = nil
		if #seg > 0 and SD.sniffFormat(seg) == SD.FORMAT_PNG then
			pngImg = Image:new()
			local err = pngImg:load_png_from_buffer(rgbaToPBA(seg))
			if err ~= 0 or pngImg:get_width() <= 0 then pngImg = nil end
		end
		local fr = nil
		if pngImg then
			local w, h = pngImg:get_width(), pngImg:get_height()
			local xoff, yoff = pngAnchors(w, h, usage)
			fr = { w = w, h = h, xoff = xoff, yoff = yoff }
		else
			fr = SD.decodeRLE(seg, pal)
		end
		if fr and fr.w > 0 and fr.h > 0 then
			if curX + fr.w > SHEET_MAX then
				curX = 0
				curY = curY + shelfH
				shelfH = 0
			end
			if curY + fr.h > SHEET_MAX then
				newSheet()
			end
			if pngImg then
				-- PNG 帧：解好的 Image 直拷（保留 alpha——不是 blend）
				sheet.image:blit_rect(pngImg, Rect2i(0, 0, fr.w, fr.h), Vector2i(curX, curY))
			else
				local frameImg = Image:create_from_data(fr.w, fr.h, false,
					Image.FORMAT_RGBA8, rgbaToPBA(fr.rgba))
				-- blit（直拷，保留 alpha——不是 blend）
				sheet.image:blit_rect(frameImg, Rect2i(0, 0, fr.w, fr.h), Vector2i(curX, curY))
			end
			sheet.frames[k] = { x = curX, y = curY, w = fr.w, h = fr.h, xoff = fr.xoff, yoff = fr.yoff }
			-- **+2px 透明 padding**（用户回归 #3）：窗口非整数缩放（最大化
			-- ~2.77x）+ NEAREST 过滤下，瓦片边缘的采样会越界读到相邻单元格
			-- 的像素 → 场景对角边出现 1-texel 宽的暗色「重复重叠」带。透明
			-- padding 让越界采样拿到 alpha=0 → 与 1x 渲染逐像素一致。
			curX = curX + fr.w + 2
			if fr.h + 2 > shelfH then shelfH = fr.h + 2 end
		else
			sheet.frames[k] = nil   -- 解码失败的帧：manifest 留空位
		end
	end

	-- 保存 PNG + manifest（目录由 .gd 侧 make_dir_recursive_absolute 预建）
	local fileList = {}
	for si, s in ipairs(sheets) do
		local right, bottom = 1, 1
		for _, f in pairs(s.frames) do
			right = math.max(right, f.x + f.w)
			bottom = math.max(bottom, f.y + f.h)
		end
		-- 固定 2048² 只作为打包上限；实际纹理按内容裁剪，避免为透明空白分配显存。
		local cropped = s.image:get_region(Rect2i(0, 0, right, bottom))
		local file = 'data/atlas/' .. name .. '_' .. si .. '.png'
		local err = cropped:save_png(file)
		fileList[#fileList + 1] = { file = file, err = err }
	end
	local mf = io.open('data/atlas/' .. name .. '.lua', 'wb')
	if not mf then return name .. ': manifest open fail' end
	mf:write('return {\\n')
	mf:write(string.format('  source = %q,\\n', name .. '.grp'))
	mf:write(string.format('  bytes = %d,\\n', #grp))
	mf:write('  sheets = {\\n')
	for _, f in ipairs(fileList) do
		mf:write(string.format('    { file = %q },\\n', f.file))
	end
	mf:write('  },\\n')
	mf:write('  frames = {\\n')
	for k = 1, n do
		local placed = nil
		for si, s in ipairs(sheets) do
			if s.frames[k] then
				local f = s.frames[k]
				placed = { x = f.x, y = f.y, w = f.w, h = f.h,
					xoff = f.xoff or 0, yoff = f.yoff or 0, sheet = si }
				break
			end
		end
		if placed then
			mf:write(string.format('    { x = %d, y = %d, w = %d, h = %d, xoff = %d, yoff = %d, sheet = %d },\\n',
				placed.x, placed.y, placed.w, placed.h, placed.xoff, placed.yoff, placed.sheet))
		else
			mf:write('    nil,\\n')
		end
	end
	mf:write('  },\\n}\\n')
	mf:close()
	return string.format('%s: frames=%d sheets=%d saved', name, n, #sheets)
end
""")
	var r = lua.do_string("""
local C = __CONV
local out = {}
for _, a in ipairs({ { 'mmap', 'mmap.col' }, { 'smap', 'mmap.col' }, { 'wmap', 'mmap.col' },
		{ 'hdgrp', 'mmap.col', 'avatar' }, { 'thing', 'mmap.col' }, { 'eft', 'mmap.col' } }) do
	out[#out + 1] = C.convert(a[1], a[2], a[3])
end
return table.concat(out, ' | ')
""")
	print("[ATLAS] ", r)
	get_tree().quit(0)
