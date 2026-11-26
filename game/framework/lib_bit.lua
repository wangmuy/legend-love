-- lib_bit.lua
-- 跨版本提供 bit32 风格的两个操作：band（按位与）、rshift（逻辑右移）
--
-- 为什么需要：
--   * Lua 5.1 / LuaJIT  → 没有 bit32（本仓库此前用 framework/luabit.lua 兜底）
--   * Lua 5.2 / 5.3     → 自带 bit32（5.3 起标记为 deprecated，但仍在）
--   * Lua 5.4 / 5.5     → **bit32 已被移除**
-- 而 lib_Byte.lua / lib_love.lua 里 20+ 处直接调 `bit32.band` / `bit32.rshift`，
-- 且原实现只在 `_VERSION < "Lua 5.2"` 时装 luabit，导致 5.4/5.5 下
-- bit32 恒为 nil → `attempt to index a nil value (global 'bit32')`。
-- （测试没暴露这个问题，是因为 tests/test_helper.lua 的 mock 顺手装了 shim。）
--
-- 后端选择（按优先级）：
--   1. 原生 bit32 表        —— 5.2 / 5.3
--   2. 5.3+ 原生运算符 & >> —— 5.4 / 5.5（用 load 隔离，避免 5.1 解析报错）
--   3. **LuaJIT 内建 bit**  —— 5.1 + LuaJIT（LÖVE / 大多数商业 Lua 宿主）
--   4. 纯 Lua luabit        —— 任何拿不到上面三者的环境

local Bit = {}
Bit.backend = "?"

local function nativeBit32()
    local b = rawget(_G, "bit32")
    if type(b) == "table" and type(b.band) == "function"
        and type(b.rshift) == "function" then
        return b.band, b.rshift
    end
    return nil
end

-- 注意：`&` / `>>` 是 Lua 5.3+ 语法。直接写在源码里会让 5.1/LuaJIT 在
-- **加载本文件时**就报语法错误，所以必须用 load 在运行时编译。
-- 另外 Lua 5.1 的 `load` 只接受函数（字符串要用 loadstring），故两者都试。
local function nativeOperators()
    local loader = loadstring or load
    local chunk = loader(
        "return function(a, b) return a & b end, function(a, b) return a >> b end")
    if not chunk then return nil end
    local ok, band, rshift = pcall(chunk)
    if not ok or type(band) ~= "function" or type(rshift) ~= "function" then
        return nil
    end
    return band, rshift
end

--- LuaJIT 内建 bit 库（C 实现，band 约 0.016 µs，比 luabit 快 **约 100 倍**）
--
-- # 为什么必须排在 luabit 之前（这是主地图 23 ms 的真正来源）
--
-- `framework/luabit.lua` 是**纯 Lua** 实现：`band` 要先 `to_bits()` 把两个
-- 整数拆成位表、再逐位比较、最后 `tbl_to_number()` 合回去。实测
-- **1.7 µs/次**；而 LuaJIT 内建的 `bit.band` 是 **0.016 µs/次**。
--
-- `engine-love2d` 的 `sprite.drawHandle` 每次调用要做 1~4 次位测试
-- （锚点 0x1 + 颜色 0x4/0x8 + alpha 0x2）。主地图一帧 4416 次 → 每次
-- drawHandle 光位运算就 5~7 µs，合计 **20+ ms/帧**，占了 23 ms 的绝大部分。
-- 实测把这条链换成原生 bit 后，同一位置的主地图 `draw` 从 26.9 ms → 9 ms
-- 量级（详见 perf_love_report.md）。
--
-- # 为什么以前没选它
--
-- 旧优先级只看 `_G.bit32` 和 5.3+ 的 `&`，两者在 LuaJIT(Lua 5.1) 上都没有，
-- 于是落到 luabit。**注意不能用 `_G.bit` 判断**：`luabit.lua` 自己会
-- `bit = {...}` 写全局表，把 LuaJIT 内建的那份覆盖掉 —— 所以这里用
-- `require("bit")`（走 `package.loaded`，LuaJIT 已在启动时预置）拿原件。
--
-- # 语义一致性（luabit.band/brshift 返回**无符号** 32 位，原生返回有符号）
--
-- 逐值比对过 20000+ 个值 × 13 个掩码 / 9 个移位：把原生结果归一成无符号后
-- **0 处不一致**。归一的方法是 `r < 0 → r + 2^32`；负数的逻辑右移用
-- `arshift`（LuaJIT 的 rshift 对负数按无符号处理，但 arshift 才与 luabit
-- 的「先取补码再除」等价 —— 两者对负数的结果实测一致，这里用 arshift 更直白）。
local function luaJitBit()
    local ok, b = pcall(require, "bit")
    if not ok or type(b) ~= "table" then return nil end
    -- **必须确认拿到的是 LuaJIT 内建那份**，不能是某个碰巧叫 "bit" 的纯 Lua 库：
    -- 下面的归一化规则（无符号 32 位 + 负数走 arshift）是按 LuaJIT 的语义写的。
    -- 判据取 LuaJIT bit 独有的 `tohex` / `arshift`（LuaBit 没有这两个名字），
    -- 缺任一个就退回 luabit 路径 —— 宁可慢一点，也不能静默换语义。
    if type(b.tohex) ~= "function" or type(b.arshift) ~= "function" then
        return nil
    end
    local band, rshift, arshift = b.band, b.rshift, b.arshift
    if type(band) ~= "function" or type(rshift) ~= "function" then return nil end

    local TWO32 = 4294967296
    local floor = math.floor
    -- 2^0..2^31 预算好：逻辑右移的除法路径不必每次算 math.pow
    local POW2 = {}
    for i = 0, 31 do POW2[i] = 2 ^ i end

    local function u32(r)
        if r < 0 then return r + TWO32 end
        return r
    end
    local function bandU(a, c) return u32(band(a, c)) end

    --- 逻辑右移（与 luabit 的 `brshift` 逐值等价）
    --
    -- 分两种情况，**都不依赖原生函数的取模行为**：
    --   非负 a → `floor(a / 2^n)`。这对任意大的整数都精确（原生 rshift 会先
    --            截成 int32，> 2^32 的值会被悄悄绕回，与 luabit 分叉）。
    --   负数 a → `arshift`。luabit 对负数的做法是「先取补码当无符号数再除」，
    --            与算术右移等价；再用 u32() 归一成无符号。
    --
    -- 非整数输入两边都会出错（luabit 的 check_int 直接 error），这里不额外兜底 ——
    -- 静默 floor 反而会把调用方的 bug 藏起来。
    local function rshiftU(a, n)
        if type(a) ~= "number" or type(n) ~= "number" then
            return rshift(a, n)
        end
        if a < 0 and type(arshift) == "function" then
            return u32(arshift(a, n))
        end
        local d = POW2[n]
        if d then return floor(a / d) end
        return floor(a / 2 ^ n)
    end
    return bandU, rshiftU
end

local function pureLua()
    local ok = pcall(require, "framework.luabit")
    local b = rawget(_G, "bit")
    if not ok or type(b) ~= "table" then return nil end
    local band = b.band
    local rshift = b.brshift -- luabit 的逻辑右移叫 brshift
    if type(band) ~= "function" or type(rshift) ~= "function" then return nil end
    return band, rshift
end

local band, rshift = nativeBit32()
if band then
    Bit.backend = "bit32"
else
    band, rshift = nativeOperators()
    if band then
        Bit.backend = "operators"
    else
        band, rshift = luaJitBit()
        if band then
            Bit.backend = "luajit-bit"
        else
            band, rshift = pureLua()
            Bit.backend = band and "luabit" or "none"
        end
    end
end

if not band then
    -- 极端情况：连 luabit 都加载不了。给出明确的错误而不是之后 20 处 nil 索引。
    error("lib_bit: 无法获得按位与/右移实现（bit32 / 原生运算符 / luabit 均不可用）")
end

--- 按位与
-- @param a number
-- @param b number
-- @return number
function Bit.band(a, b) return band(a, b) end

--- 逻辑右移
-- @param a number
-- @param n number
-- @return number
function Bit.rshift(a, n) return rshift(a, n) end

-- 兼容：保留一份可当 bit32 用的表（供 setfenv 的作用域直接引用）
Bit.api = {
    band = Bit.band,
    rshift = Bit.rshift,
}

return Bit
