require "framework.lib_log"
local FileUtil = require "framework.lib_file"

-- 按位与 / 右移：跨版本后端（bit32 / 5.3+ 运算符 / luabit）
-- 必须在这里拿到并注入作用域：下面的 `_ENV = M` 会换掉全局环境，
-- 之后 M.__index = _G 才能查到它。
local Bit = require "framework.lib_bit"

local M = {}
do
    setmetatable(M, { __index = _G, })
    if setfenv then
        setfenv(1, M) -- for 5.1
    else
        _ENV = M -- for 5.2
    end

    -- 把 bit32 形状的表挂进本模块作用域（M.__index = _G 使它对全局也可见）。
    --
    -- 历史实现只在 `_VERSION < "Lua 5.2"` 时 require luabit，默认 5.2+
    -- 一定有原生 bit32；但 **Lua 5.4 起 bit32 已被移除**，5.5 同样没有，
    -- 于是 5.4/5.5 下 bit32 恒为 nil，本文件 20+ 处 bit32.band 全部崩。
    -- 改为无条件用 lib_bit 兜底（它优先用原生实现，性能无差异）。
    if not bit32 then
        bit32 = Bit.api
    end
    if _G and bit32 and not _G.bit32 then
        _G.bit32 = bit32
    end
end

-- convert bytes(little endian) to 32 bit signed int
function byte2sintl(b1, b2, b3, b4)
    if not b4 then error("need four bytes to convert to int",2) end
    local n = b1 + b2*256 + b3*65536 + b4*16777216
    return n > 2147483648 and n-4294967296 or n
end

-- convert bytes(little endian) to 32 bit unsigned int
function byte2uintl(b1, b2, b3, b4)
    if not b4 then error("need four bytes to convert to int",2) end
    local n = b1 + b2*256 + b3*65536 + b4*16777216
    return n
end

-- convert bytes(little endian) to 16 bit signed short
function byte2sshortl(b1, b2)
    if not b2 then error("need two bytes to convert to short",3) end
    local n = b1 + b2*256
    return n > 32767 and n-65536 or n
end

-- convert bytes(little endian) to 16 bit unsigned short
function byte2ushortl(b1, b2)
    if not b2 then error("need two bytes to convert to short",3) end
    local n = b1 + b2*256
    return n
end

-- convert bytes(big endian) to 16 bit unsigned short
function byte2ushortb(b1, b2)
    if not b2 then error("need two bytes to convert to short",3) end
    local n = b1*256 + b2
    return n
end

-- convert 16bit signed short to bytes(little endian)
function sshort2bytel(s)
    local us = s>=0 and s or 65536+s
    return bit32.band(us,0xFF), bit32.rshift(us,8)
end

-- convert 16bit signed short to bytes(big endian)
function sshort2byteb(s)
    local us = s>=0 and s or 65536+s
    return bit32.rshift(us,8), bit32.band(us,0xFF)
end

function LoadToTable16Inner(t, filename, size, seekPos, isLittleEndian)
    local oldsize = t and #t or 0
    local tbl = t or {}
    local f = FileUtil.open(filename, "rb")
    if not f then
        for i=1,size do tbl[i]=0 end
        return tbl
    end
    if seekPos~=nil and seekPos>0 then f:seek("set", seekPos) end

    local totalBytes = size * 2
    local blob = f:read(totalBytes) or ""
    local n = #blob
    local j = 1
    if isLittleEndian then
        -- **热路径优化（实测 6330 ms → 待测）**
        --
        -- 主地图/场景/战斗的 16 位表动辄 245 万元素（`allsin.grp` 4.7 MB）。
        -- 原实现每个元素做：2 次 `blob:byte()` + 1 次函数调用
        -- （`byte2sshortl`，内含 1 次 error 检查 + 乘加 + 三目）+ 1 次赋值
        -- ≈ 6 次 Lua 操作 → 1470 万次操作。
        --
        -- 改成：
        --   ① `string.byte(blob, j, j+1)` **一次取两个字节**（多返回值的 C 调用，
        --      比两次单字节调用省一半调用开销）
        --   ② 内联 `byte2sshortl` 的算术，去掉函数调用与 `error` 检查
        --      （`size` 由调用方按 idx 算出来，越界由下面的 `j+1<=n` 兜住）
        --
        -- 语义逐位等价：`b1 + b2*256` 后减 65536 的符号扩展与原函数一致。
        for i = 1, size do
            if j + 1 <= n then
                local b1, b2 = string.byte(blob, j, j + 1)
                local v = b1 + b2 * 256
                if v > 32767 then v = v - 65536 end
                tbl[i] = v
                j = j + 2
            else
                tbl[i] = 0
            end
        end
    else
        for i = 1, size do
            if j + 1 <= n then
                local b1 = blob:byte(j)
                local b2 = blob:byte(j + 1)
                tbl[i] = byte2ushortb(b1, b2)
                j = j + 2
            else
                tbl[i] = 0
            end
        end
    end

    f:close()
    if oldsize > size then
        for i=size+1,oldsize do tbl[i]=nil end
    end
    return tbl
end

function LoadToTable16(filename, size, seekPos, isLittleEndian)
    return LoadToTable16Inner(nil, filename, size, seekPos, isLittleEndian)
end

function SaveFromTable16(t, filename, size, begIdx, seekPos, isLittleEndian)
    if t==nil or #t<=0 then return end
    local startTime = os.clock()
    
    local b = begIdx or 1
    local s = size or #t
    local band = bit32.band
    local rshift = bit32.rshift
    local out = {}

    -- 构建二进制字符串，避免依赖不同版本 Love2D 的 ByteData API 差异
    if isLittleEndian then
        for i = 0, s - 1 do
            local v = t[b + i] or 0
            local us = v>=0 and v or 65536+v
            out[#out + 1] = string.char(band(us, 0xFF), rshift(us, 8))
        end
    else
        for i = 0, s - 1 do
            local v = t[b + i] or 0
            local us = v>=0 and v or 65536+v
            out[#out + 1] = string.char(rshift(us, 8), band(us, 0xFF))
        end
    end
    local dataStr = table.concat(out)
    
    -- 写入文件
    local f = FileUtil.open(filename, "r+b")
    if not f then f = FileUtil.open(filename, "wb") end
    if not f then return end
    if seekPos and seekPos > 0 then f:seek("set", seekPos) end
    f:write(dataStr)
    f:close()
    
    local elapsed = os.clock() - startTime
    if EngineAPI and EngineAPI.debug and EngineAPI.debug.log then
        EngineAPI.debug.log(string.format("SaveFromTable16: %d elements, %.3fs", s, elapsed))
    end
end

function LoadToTable8(t, filename, size, seekPos)
    local oldsize = t and #t or 0
    local tbl = t or {}
    local f = FileUtil.open(filename, "rb")
    if not f then
        for i=1,size do tbl[i]=0 end
        return tbl
    end
    if seekPos~=nil and seekPos>0 then f:seek("set", seekPos) end

    local blob = f:read(size) or ""
    local n = #blob
    for i = 1, size do
        if i <= n then
            tbl[i] = blob:byte(i)
        else
            tbl[i] = 0
        end
    end

    f:close()
    if oldsize > size then
        for i=size+1,oldsize do tbl[i]=nil end
    end
    return tbl
end

function SaveFromTable8(t, filename, size, begIdx, seekPos)
    if t==nil or #t<=0 then return end
    local mode = "r+b"
    local f = FileUtil.open(filename, mode)
    if not f then
        f = FileUtil.open(filename, "wb")
    end
    if not f then return end
    if seekPos~=nil and seekPos>0 then f:seek("set", seekPos) end
    local b = begIdx or 1
    local s = size or #t
    for i=b,b+s-1 do
        f:write( string.char(t[i]) )
    end
    f:close()
end

--[[
// byte数组lua函数
/*  lua 调用形式：(注意，位置都是从0开始
     handle=Byte.create(size);
     Byte.release(h);
     handle=Byte.loadfile(h,filename,start,length);
     Byte.savefile(h,filename,start,length);
     v=Byte.get16(h,start);
     Byte.set16(h,start,v);
     v=Byte.getu16(h,start);
     Byte.setu16(h,start,v);
     v=Byte.get32(h,start);
     Byte.set32(h,start,v);
     str=Byte.getstr(h,start,length);
     Byte.setstr(h,start,length,str);
  */
--]]

-- 假设每个元素是byte数据
function create(size)
    local t = {}
    for i=1,size do
        t[i] = 0
    end
    return t
end

function loadfile(t, filename, start, length)
    return LoadToTable8(t, filename, length, start)
end

function savefile(t, filename, start, length)
    SaveFromTable8(t, filename, length, 1, start)
end

function get16(t, start)
    local idx=start+1 -- lua starts with 1
    return byte2sshortl(bit32.band(t[idx], 0xFF), bit32.band(t[idx+1], 0xFF))
end

function set16(t, start, v)
    local idx=start+1 -- lua starts with 1
    t[idx] = bit32.band(v,0xFF)
    t[idx+1] = bit32.rshift(bit32.band(v,0xFF00), 8)
end

function getu16(t, start)
    local idx=start+1 -- lua starts with 1
    return byte2ushortl(bit32.band(t[idx], 0xFF), bit32.band(t[idx+1], 0xFF))
end

function setu16(t, start, v)
    local idx=start+1 -- lua starts with 1
    t[idx] = bit32.band(v, 0xFF)
    t[idx+1] = bit32.rshift(v, 8)
end

function get32(t, start)
    local idx=start+1 -- lua starts with 1
    return byte2sintl(bit32.band(t[idx], 0xFF), bit32.band(t[idx+1], 0xFF),
        bit32.band(t[idx+2], 0xFF), bit32.band(t[idx+3], 0xFF))
end

function set32(t, start, v)
    local idx=start+1 -- lua starts with 1
        local tmpus = bit32.band(v, 0xFFFF)
        t[idx]   = bit32.band(v,                    0xFF)
        t[idx+1] = bit32.rshift(bit32.band(v,     0xFF00), 8)
        t[idx+2] = bit32.rshift(bit32.band(v,   0xFF0000), 16)
        t[idx+3] = bit32.rshift(bit32.band(v, 0xFF000000), 24)
end

function getstr(t, start, length)
    local tmptbl = {}
    local idx=start+1 -- lua starts with 1

    local c = bit32.band(t[idx], 0xFF)
    while c>0 and length>0 do
        tmptbl[#tmptbl+1] = string.char(c)
        idx = idx+1
        length = length-1
        c = bit32.band(t[idx], 0xFF)
    end
    return table.concat(tmptbl, "")
end

function setstr(t, start, length, str)
    local idx = start+1
    for c in str:gmatch(".") do
        if length <=0 then break end
        t[idx] = string.byte(c)
        idx=idx+1
        length = length-1
    end
end

return M
