-- impl/color.lua
-- color 模块（2 个契约）
--
-- 契约（engine_api.lua）：
--   color.pack(r, g, b)    → number packed int
--   color.unpack(color)    → r, g, b (0-1 浮点)
--
-- **这套打包格式必须与 engine-love2d 逐位一致**，因为：
--   存档（rN.grp）里存的是 packed int，跨引擎必须能互相读。
--   LÖVE 与 script/jyconst.lua 的 RGB() 都是 `r*65536 + g*256 + b`。
--
-- 本模块**不需要 Bridge**（纯算术），但保留形参以遵守统一的模块形态
-- （engine_godot.lua 会对所有 impl 一视同仁地传 (Bridge, shared)）。

local M = {}

--- 打包 0-255 整数为 packed int
-- @param r, g, b number 0-255
-- @return number packed int
function M.pack(r, g, b)
    r = math.floor(tonumber(r) or 0) % 256
    g = math.floor(tonumber(g) or 0) % 256
    b = math.floor(tonumber(b) or 0) % 256
    return r * 65536 + g * 256 + b
end

--- 解包为 0-1 浮点数
-- @param color number packed int
-- @return number r, g, b (0-1)
function M.unpack(color)
    if type(color) ~= "number" then return 1, 1, 1 end
    local c = math.floor(color)
    local r = math.floor(c / 65536) % 256
    local g = math.floor(c / 256) % 256
    local b = c % 256
    return r / 255, g / 255, b / 255
end

-- ---------------------------------------------------------------------------
-- 两种装载形态（与其它 impl 一致）
--
--   A. loadfile(path)(Bridge, shared)        → 第一个参数是 table
--   B. require(path)(Bridge, shared)         → require 不传 vararg，
--                                              返回可调用表，调用时才 build
--
-- engine_godot.lua 走 B。color 不需要任何依赖，所以 build 是幂等的。
-- ---------------------------------------------------------------------------
local function build()
    return M
end

local A2, B2 = ...
if type(A2) == "table" then
    return build()
end

return setmetatable({}, {
    __call = function(_, bridge, shared)
        return build()
    end,
})
