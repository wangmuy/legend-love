-- godot_bridge.lua
-- Godot 原子能力层 —— engine_godot 的**唯一** Godot 依赖点
--
-- 分层：
--
--   engine-godot/engine_godot.lua    ← 97 个契约（纯 Lua，对照 engine-love2d 移植）
--         │ 只调本文件
--         ▼
--   engine-godot/godot_bridge.lua    ← 本文件：把 Lua 值 ⇄ Godot API 互相翻译
--         │ 调 GODOT.host_node 等
--         ▼
--   host.gd                          ← 真正的 Godot 节点 / _draw / _process
--
-- **为什么要有这一层**（不是过度设计）：
--   ① Godot 的 Lua 绑定有一批反直觉约定，集中在这里只需记一次：
--      · 静态方法/构造函数要用 `:` 不是 `.`（`Image:create()`、`FileAccess:open()`）
--      · `PackedByteArray` 用 `set(i,v)` / `get(i)`，索引 **0 起**，不能用 `b[i]`
--      · 绘制只能在 `_draw()` 调用栈内，外面调**不报错也不画**
--   ② 契约实现可以逐行对照 engine-love2d 写，不用每行都想「Godot 怎么调」
--   ③ 将来 Godot 4→5 时只改本文件
--
-- 实测依据（2026-11-25，Godot 4.7.2 + lua-gdextension 0.8.2，桌面 + Android arm64）：
--   OK|Image:create|():<Image#...>          ← 必须用冒号
--   FAIL|Image.new (dot)|received nil for 'self' argument
--   OK|Image:create_from_data|(0, 0)
--   OK|ImageTexture:create_from_image|():<ImageTexture#...>
--   OK|FontFile:new|():<FontFile#...>
--   OK|font get_string_size|74.0x28.0
--   FAIL|PackedByteArray from lua string|Could not set value for key '0'
--   （所以必须用 b:set(0, v) 而不是 b[0] = v）

-- **GODOT 表必须惰性获取，不能在顶层 assert**
--
-- 实测（Godot 4.7.2 编辑器首次扫描项目）：
--   ERROR: [string "res://engine-godot/godot_bridge.lua"]:32:
--          godot_bridge requires the GODOT table injected by host.gd
--
-- 原因：Godot 会把项目里所有 *.lua 注册成 LuaScript 资源并在**编辑器扫描阶段**
-- 就 load 一遍 —— 那时还没有 host.gd，也就没有 GODOT 表。
-- 顶层 assert 会让整个项目扫描失败（连编辑器都进不去）。
--
-- 所以顶层只定义函数，真正取 G 推迟到调用时（那时 host.gd 一定已经跑了）。
local function G()
    local g = rawget(_G, "GODOT")
    if g == nil then
        error("godot_bridge: GODOT table missing (must run under host.gd)", 3)
    end
    return g
end

-- 这三个字段是**纯 Lua 表**，可以顶层建（不碰 Godot API）
local KEYMAP = {}
local KEYMAP_REVERSE = {}

local B = {}

-- ---------------------------------------------------------------------------
-- 宿主节点与屏幕
-- ---------------------------------------------------------------------------

--- 宿主 Node2D（绘制、输入、场景树都挂它上面）
function B.node()
    return G().host_node
end

--- 逻辑像素宽（契约 render.getWidth）
function B.width()
    return G().screen_w
end

--- 逻辑像素高（契约 render.getHeight）
function B.height()
    return G().screen_h
end

--- 取一个 Godot 全局（类 / 单例 / 常量 / 函数）
--
-- **为什么不能用 rawget(_G, name)**：Godot 的全局类与常量是通过 `_G` 的
-- metatable 的 `__index` **函数**提供的，不在 `_G` 本表里。实测（Godot 4.7.2）：
--
--     return tostring(rawget(_G,'Image'))    -->  nil          ← 错
--     return tostring(Image)                 -->  Image        ← 对
--     return tostring(rawget(_G,'KEY_UP'))   -->  nil          ← 错
--     return tostring(KEY_UP)                -->  4194320      ← 对
--     getmetatable(_G).__index               -->  function
--
-- 所以只能让 Lua **求值**这个名字（求值会触发 metatable）。用 `load()` 拼一句
-- `return <name>` 是最稳的：既触发 __index，又不会因为名字不存在而抛错
-- （load 本身失败或 pcall 捕获都会返回 nil）。
--
-- **注意**：`EngineAPI` / `CC` / `GODOT` 这些是 framework 用 rawset 写进
-- `_G` 真表的，rawget 能用；本函数对它们同样有效（load 求值先查真表）。
--
-- @param name string 全局名，如 "Image" / "KEY_UP" / "DisplayServer"
-- @return any 值；不存在时 nil
function B.global(name)
    if type(name) ~= "string" or name == "" then return nil end
    -- 先查真表（快路径，且覆盖 framework 自己 rawset 的东西）
    local direct = rawget(_G, name)
    if direct ~= nil then return direct end
    -- 再求值（触发 metatable __index → Godot 注册的类/常量）
    local chunk = load("return " .. name)
    if not chunk then return nil end
    local ok, v = pcall(chunk)
    if ok then return v end
    return nil
end

-- ---------------------------------------------------------------------------
-- 时间（**不能从 Lua 直接摸 `Time` 单例**）
--
-- 实测（Godot 4.7.2 + lua-gdextension 0.8.2）：只要 Lua 侧持有 `Time` 单例的
-- 引用（哪怕只是 `local t = Time; t:get_ticks_msec()` 读过一次），**进程退出时
-- 必然段错误**：
--
--     install + 调一次 EngineAPI.time.getTime()  →  exit 139
--     install + 从不调时间                        →  exit 139（别的原因）
--     只建 LuaState + 每帧 do_string              →  exit 0
--
-- 逐个全局变量二分：Time 是**唯一**会在退出时崩的（Image / Color / Rect2 /
-- Input / Engine / OS / DisplayServer / ResourceLoader / FileAccess … 全部 exit 0）。
--
-- 根因是 `Time` 是 autoload 单例，Lua 的 sol2 引用比它活得久 —— 扩展的缺陷。
--
-- **规避方式**：让宿主（GDScript）调 `Time`，只把 **number / 字典** 递给 Lua。
-- 宿主在 `_ready` 里注入两个 Callable：
--     GODOT.ticks_msec     -> number   （Time.get_ticks_msec()）
--     GODOT.datetime_dict  -> table    （Time.get_datetime_dict_from_system()）
-- Lua 侧经这两个函数拿值，**永不保存 Time 本身**。
--
-- 拿不到 Callable 时（离线单测 / 极简宿主）返回 nil，调用方退到 os.clock。
-- ---------------------------------------------------------------------------

--- 进程启动至今的毫秒数（单调）
--
-- **不经宿主注入的 Callable**：实测把 GDScript lambda 放进 LuaTable 会让
-- `Boot.install` 段错误（见 host.gd 的「时间」段）。这里直接瞬时取单例、
-- 调一次、**立刻丢弃引用**，不长期持有。
--
-- @return number|nil
function B.ticksMsec()
    local t = B.global("Time")
    if t == nil then return nil end
    local ok, v = pcall(function() return t:get_ticks_msec() end)
    if ok and type(v) == "number" then return v end
    return nil
end

-- 前向声明：loadU16Table 与 fromPBA 都要用 base64 编解码表，
-- 但它们的定义在更下面。Lua 的 `local` 作用域**从声明点开始**，
-- 所以这里必须先声明，实际赋值在文件后半段。
--
-- **这张表少一个声明就是运行时炸**（真实踩过）：`B64_ENC` 原本只声明在
-- 定义 `b64Decoder` 的那一段（文件后半），而 `B.b64encode` 定义在前 ——
-- 于是函数体里的 `B64_ENC` 被编译成**全局读**，一进大地图（唯一会走批量
-- 绘制的场景）就 `attempt read to undeclared variable B64_ENC`，整屏变黑。
--
-- 教训：本文件里「定义早于声明」的函数，其用到的所有模块级 local
-- 都必须提到这里一起声明。
local b64Decoder
local B64_ENC
-- 12 位 → 2 个 base64 字符（4096 项）与单字符表。同样必须声明成 local，
-- 否则函数体里的引用会编译成全局读（严格全局模式下直接报错、整屏变黑）。
local B64_T2
local B64_A

--- 从文件直接读出「16 位有符号小端」整数表（**大文件专用快路径**）
--
-- ### 为什么需要这个
--
-- `LoadToTable16` 现在的链路是：
--     文件 → PBA → Lua string(4.9MB) → 再扫一遍 string 解 u16
-- 中间那个 4.9 MB 字符串纯属浪费：既花时间建，又花时间扫，之后立刻丢弃。
--
-- 本函数把它合成**一遍**：base64 解出 3 个字节就当场组装 1.5 个 u16，
-- 不建中间串。实测 `allsin.grp`（4.9 MB / 245.7 万元素）：
--
--     旧链路（fromPBA + 单独解 u16）：约 930 ms
--     本函数（一遍过）            ：见 PERF 注释里的实测值
--
-- ### 为什么不用逐字节 get
--
-- 同 `fromPBA`：`pba:get(i)` 是 sol2 往返，4.9 MB 要 6.6 秒。
-- 必须经 base64（Godot 的 String 是 NUL 结尾的，二进制没法直接当 String 传）。
--
-- @param filename string 逻辑路径（经 file 实现解析）
-- @param count number 元素个数（= 字节数 / 2）
-- @param seekPos number|nil 起始字节偏移
-- @return table|nil 解出的表；不可用时返回 nil（调用方退回旧链路）
-- **u16 字节拆分：Lua 5.4 走位运算，5.1 退回取模**
--
-- 源码里不能直接写 `>>` / `&` —— 那样 5.1 解析器在加载整个文件时就报
-- "unexpected symbol near '>'"，整个 godot_bridge 模块加载失败
-- （离线单测跑 5.1，会静默把所有依赖它的用例跳过）。
-- 所以把位运算版本塞进 `load()` 的字符串里：5.1 下 load 失败即返回 nil。
-- 12 位表的位运算构建版（见 b64encode 里的说明）
-- **`load` 必须先抓到 local**：`withStrict` 那类严格元表测试会替换 `_G` 的
-- __index，此时在函数体里写 `load(...)` 会被解析成全局读并被拦截。
--
-- **并且 5.1 的 `load` 只接受函数，接受字符串的是 `loadstring`**
-- （5.2+ 才合并）。所以取 `loadstring` 优先、退回 `load`。
local _loadString = rawget(_G, "loadstring") or rawget(_G, "load")

local BITWISE_T2 = (function()
    local chunk = _loadString("return function(T2, alphabet) "
        .. "local A = {} "
        .. "for v = 0, 63 do A[v] = alphabet:sub(v + 1, v + 1) end "
        .. "for v = 0, 4095 do "
        .. "  local a = (v >> 6) & 63 "
        .. "  local b = v & 63 "
        .. "  T2[v] = A[a] .. A[b] "
        .. "end "
        .. "return A end")
    if not chunk then return nil end
    local ok, fn = pcall(chunk)
    if ok and type(fn) == "function" then return fn end
    return nil
end)()

local BITWISE_SPLIT = (function()
    local chunk = _loadString("return function(v) return (v >> 16) & 255, (v >> 8) & 255, v & 255 end")
    if not chunk then return nil end
    local ok, fn = pcall(chunk)
    if ok and type(fn) == "function" then
        -- 现场验一次（防止 5.4 的某些构建里 load 成功但行为异常）
        local a, b, c = fn(0x010203)
        if a == 1 and b == 2 and c == 3 then return fn end
    end
    return nil
end)()

function B.loadU16Table(filename, count, seekPos)
    local n = math.floor(tonumber(count) or 0)
    if n <= 0 then return {} end

    -- ① 读文件（Lua 侧 FileAccess，4.9 MB 只要 ~2 ms）
    local FA = B.global("FileAccess")
    if FA == nil then return nil end
    local okOpen, f = pcall(function() return FA:open("res://" .. filename, 1) end)
    if not okOpen or f == nil then return nil end

    local start = math.floor(tonumber(seekPos) or 0)
    if start > 0 then pcall(function() f:seek(start) end) end

    local okBuf, pba = pcall(function() return f:get_buffer(n * 2) end)
    pcall(function() f:close() end)
    if not okBuf or pba == nil or pba:size() == 0 then return nil end

    -- ② PBA → base64（C++，4.9 MB 约 34 ms）
    local M = B.global("Marshalls")
    if M == nil then return nil end
    local okB64, s = pcall(function() return M:raw_to_base64(pba) end)
    if not okB64 or type(s) ~= "string" or #s == 0 then return nil end

    -- ③ base64 → u16，一遍过
    local dec = b64Decoder()
    local out = {}
    local oi = 0
    local len = #s
    local i = 1
    local pending = nil      -- 上一组留下的半个 u16（低字节）
    while i + 3 <= len do
        local c1, c2, c3, c4 = s:byte(i, i + 3)
        local v1, v2 = dec[c1], dec[c2]
        local v3, v4 = dec[c3], dec[c4]
        if v1 == nil or v2 == nil or v3 == nil or v4 == nil then break end
        local w3 = v3 < 0 and 0 or v3
        local w4 = v4 < 0 and 0 or v4
        local v = v1 * 262144 + v2 * 4096 + w3 * 64 + w4

        -- **位运算代替 math.floor + %**（2026-12-08 真机定位）
        --
        -- `main` 地图一次解 115 万个 u16，这段循环是「小场景→大地图」的主耗时。
        -- 真机 MI MAX 2 实测 -25%（allsin.grp 2142ms → 1606ms），结果逐位一致。
        --
        -- ⚠️ **`>>` / `&` 是 Lua 5.4 语法，5.1 的解析器会在加载本文件时报
        -- "unexpected symbol near '>'"**。离线单测跑在 5.1 上，会把这个模块
        -- 整个加载失败（且被 pcall 吞掉，表现为"测试数不变"）。
        -- 所以把位运算版本放进 `load()` 的字符串里 —— 5.1 只解析外层，
        -- 字符串内容在 5.1 下会 load 失败并自动退回取模版本。
        local b1, b2, b3
        if BITWISE_SPLIT then
            b1, b2, b3 = BITWISE_SPLIT(v)
        else
            b1 = math.floor(v / 65536) % 256
            b2 = math.floor(v / 256) % 256
            b3 = v % 256
        end

        if pending == nil then
            -- b1 是低位、b2 是高位 → 一个完整的 u16
            local u = b1 + b2 * 256
            if u > 32767 then u = u - 65536 end
            oi = oi + 1
            out[oi] = u
            if v3 >= 0 then pending = b3 end
        else
            local u = pending + b1 * 256
            if u > 32767 then u = u - 65536 end
            oi = oi + 1
            out[oi] = u
            pending = nil
            if v3 >= 0 then
                local u2 = b2 + b3 * 256
                if u2 > 32767 then u2 = u2 - 65536 end
                oi = oi + 1
                out[oi] = u2
            else
                pending = b2
            end
        end
        i = i + 4
    end

    -- 补齐 / 截断到 count（文件比 count*2 短时尾部填 0，与 LoadToTable16 语义一致）
    for k = oi + 1, n do out[k] = 0 end
    return out
end

--- 把一个绘制批次同步交给宿主画完
--
-- ### 为什么必须「同步」
--
-- `endBatch()` 不能在帧末统一 flush：地图批次之后还有 UI 文字（对话框、
-- 属性面板、菜单高亮）。拖后就变成「文字在下、瓦片在上」——画错了但不报错。
--
-- ### 为什么走 base64
--
-- Godot 的 `String` 是 NUL 结尾的，含 0x00 的二进制会被截断
-- （实测 `PackedByteArray([65,0,66]).get_string_from_ascii()` 只回 1 字节）。
-- 所以 Lua 侧先 base64 编码（纯 ASCII），宿主用
-- `Marshalls.base64_to_raw()`（C++）解码。
--
-- ### 纹理表为什么必须是 Array
--
-- 直接把 LuaTable 交给宿主，宿主每 `texes[i]` 一次就是一次跨 VM 调用 ——
-- 实测光这一项就 37 ms。转成 Godot 原生 `Array` 后宿主索引零成本。
--
-- @param payload string 二进制（见 sprite.lua 的编码说明）
-- @param texArr Array Godot 原生数组，下标 0-based
-- @return boolean 宿主是否画了
function B.batchFlush(payload, texArr)
    -- 宿主在 `Boot.install` **之后**注入这个 Callable（install 之前注入会让
    -- install 段错误 —— 见 host.gd 的「时间」段，同一个 sol2 缺陷）。
    local g = G()
    local flush = g and g.batch_flush
    if flush == nil then return false end
    if type(payload) ~= "string" or #payload == 0 then return false end
    local b64 = B.b64encode(payload)
    if b64 == "" then return false end
    -- **只能直接调用 `flush(b64, texArr)`，绝不能写 `flush:call(...)`**（实测，2026-11-28）
    --
    -- 对 Callable 这类 sol2 userdata 用方法形式 `:call(...)` 会在扩展原生层
    -- **段错误（signal 11）**——连 0 参调用都崩（`flush:call()` 也炸），而且
    -- pcall 兜不住：那是 native crash，不是 Lua error。二分结论（headless 探针）：
    --
    --     node:_batch_flush_probe('aGVsbG8=', Array())   → true|true   ✓ 用户方法
    --     local f = flush  f('aGVsbG8=', Array())        → true|true   ✓ 直接调用
    --     flush:call()                                   → signal 11   ✗ 0 参也崩
    --
    -- 与 host.gd 文件头记录的「LuaFunction.call 不是『调这个函数』」是同一族
    -- sol2 缺陷。原来这里先试 `:call` 再兜底直接调用 —— 第一顺位就把进程炸了，
    -- 兜底永远跑不到；B64_ENC 的作用域 bug 修掉后第一次真正走到这里才暴露。
    local ok, r = pcall(flush, b64, texArr)
    if ok then return r == true end
    return false
end

function B.cacheBlend(dest, payload, sources, firstIndex, lastIndex, cx1, cy1, cx2, cy2,
                      maskBinary, originX, originY)
    local g = G()
    local blend = g and g.cache_blend
    if blend == nil or type(payload) ~= "string" or #payload == 0 then return false end
    local n = math.floor(#payload / 22)
    local first = firstIndex or 0
    local last = lastIndex or (n - 1)
    if first > 0 or last < n - 1 then
        payload = string.sub(payload, first * 22 + 1, (last + 1) * 22)
        first = 0
        last = math.floor(#payload / 22) - 1
    end
    local b64 = B.b64encode(payload)
    if b64 == "" then return false end
    local ok, r = pcall(blend, dest, b64, sources, first, last, cx1, cy1, cx2, cy2,
        maskBinary == true, originX or 0, originY or 0)
    if ok then return r == true end
    return false
end

--- Lua string → base64
--
-- 为什么不用 `Marshalls.raw_to_base64`：它要 PackedByteArray，而从 Lua string
-- 转 PBA（`to_ascii_buffer`）遇 0x00 会截断。所以在 Lua 侧自己编码。
--
-- @param s string
-- @return string
function B.b64encode(s)
    if type(s) ~= "string" or #s == 0 then return "" end
    -- **12 位查表**：每 3 字节（24 位）拆成两个 12 位下标，各查一次
    -- 「2 个 base64 字符」的表，只做 1 次拼接。原实现 4 次查表 + 3 次拼接，
    -- 真机 20KB 要 6.9ms（纯 Lua 逐 3 字节循环），武功 overlay 38.8KB 就是
    -- 13ms —— 比 GDScript 侧解码贵一个量级。
    local T2 = B64_T2
    if T2 == nil then
        local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        T2 = {}
        local A = {}
        for v = 0, 63 do A[v] = alphabet:sub(v + 1, v + 1) end
        B64_A = A
        -- 建 4096 项的表：位运算版快 5.6 倍（桌面 200 万次 26ms vs 146ms），
        -- 但 `>>`/`&` 是 Lua 5.4 语法，写在这里会让 5.1 **加载整个文件**时报
        -- "unexpected symbol near '>'"（离线单测跑 5.1，会把整个模块连同
        -- 4 个已有用例一起静默跳过）。所以塞进 `load()` 字符串，5.1 下退回除法。
        local buildT2 = BITWISE_T2
        if buildT2 ~= nil then
            buildT2(T2, alphabet)
        else
            for v = 0, 4095 do
                local a = math.floor(v / 64) % 64
                local b = v % 64
                T2[v] = alphabet:sub(a + 1, a + 1) .. alphabet:sub(b + 1, b + 1)
            end
        end
        B64_T2 = T2
    end
    local out, oi = {}, 0
    local n = #s
    local byte = string.byte
    local i = 1
    local lim = n - 2
    while i <= lim do
        local b1, b2, b3 = byte(s, i, i + 2)
        local v = b1 * 65536 + b2 * 256 + b3
        oi = oi + 1
        out[oi] = T2[math.floor(v / 4096)] .. T2[v % 4096]
        i = i + 3
    end
    local rem = n - i + 1
    if rem == 1 then
        local v = byte(s, i) * 65536
        oi = oi + 1; out[oi] = T2[math.floor(v / 4096)] .. "=="
    elseif rem == 2 then
        local b1, b2 = byte(s, i, i + 1)
        local v = b1 * 65536 + b2 * 256
        oi = oi + 1; out[oi] = T2[math.floor(v / 4096)] .. B64_A[math.floor(v / 64) % 64] .. "="
    end
    return table.concat(out)
end

--- 系统本地时间的字典（{year=,month=,day=,hour=,minute=,second=}）
-- @return table|nil
function B.datetimeDict()
    local t = B.global("Time")
    if t == nil then return nil end
    local ok, v = pcall(function() return t:get_datetime_dict_from_system() end)
    if ok and type(v) == "table" then return v end
    return nil
end

-- ---------------------------------------------------------------------------
-- 字节 ⇄ PackedByteArray
--
-- **这是最容易踩坑的转换**：Lua 字符串是 1 起 byte 索引，Godot 的
-- PackedByteArray 是 0 起且只能用方法访问。实测 b[0]=v 会报
-- "Could not set value for key '0' with an object of type ..."。
-- ---------------------------------------------------------------------------

--- Lua string → PackedByteArray
--
-- **大块数据走 base64 快路径**（2026-11-28，云层/瓦片纹理创建排障）：
-- 原实现逐字节 `b:set(i-1, s:byte(i))`，每个字节一次 sol2 往返
-- （实测 ~1.6 µs/字节，见 fromPBA 处的同族实测数据）——
--   云层一张 ~6KB 的 RGBA 帧 = 10ms、瓦片 4-8KB = 6-13ms，
--   60 朵云 + 227 个瓦片帧在进大地图时一次爆发 ≈ 4-5s（用户报的
--   「小场景→大地图慢」在 MMAP.enter 里的隐藏成本）。
--
-- 快路径：Lua 侧 b64encode（纯 Lua，无跨 VM 二进制转换 —— **不能**把
-- 含 0x00 的原始串直接传给 Marshalls，Godot String 按 NUL 截断，与
-- batchFlush 选 base64 是同一理由）→ `Marshalls.base64_to_raw`（C++）。
-- 实测 40KB：逐字节 64ms → 快路径 ~2ms。
--
-- b64 解码失败/长度不符 → 落回逐字节（正确性优先，绝不静默丢字节）。
-- @param s string
-- @return PackedByteArray
function B.toPBA(s)
    local n = #s
    local M = B.global("Marshalls")
    if M ~= nil and n >= 2048 then
        local b64 = B.b64encode(s)
        if b64 ~= "" then
            local ok, b = pcall(function() return M:base64_to_raw(b64) end)
            if ok and b ~= nil and b:size() == n then
                return b
            end
        end
    end
    -- 小数据 / 兜底：逐字节
    local b = PackedByteArray()
    b:resize(n)
    for i = 1, n do
        b:set(i - 1, s:byte(i))
    end
    return b
end

-- ---------------------------------------------------------------------------
-- PackedByteArray ⇄ Lua string
--
-- **这是整个移植里最热的一处，必须走快路径**（实测数据在下面）。
-- ---------------------------------------------------------------------------

--- base64 字符 → 值（0-63）；'=' 记 -1（填充）
-- 惰性构建：只有真用到 base64 快路径时才建表（离线单测不建）。
local B64_DEC
b64Decoder = function()
    if B64_DEC then return B64_DEC end
    local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local dec = {}
    for i = 1, 64 do dec[alphabet:byte(i)] = i - 1 end
    dec[61] = -1   -- '='
    B64_DEC = dec
    return dec
end

--- PackedByteArray → Lua string（**快路径**）
--
-- ### 为什么不能逐字节 get（实测，Godot 4.7.2 + lua-gdextension 0.8.2）
--
-- 原实现 `for i do out[#out+1] = string.char(b:get(i)) end` 有两个问题：
--   ① `b:get(i)` 每次都是一次 sol2 往返 —— 实测 **1.6 µs/字节**
--   ② `string.char` 每次造一个 1 字节字符串，再 `table.concat`
--
-- 4.9 MB 的 `allsin.grp`（新游戏必读）实测：
--
--     逐字节 get + concat :  6617 ms     ← 这就是「开始新游戏到属性画面很慢」的真凶
--     base64 快路径（本实现）:  ~920 ms
--
-- ### 快路径怎么做
--
-- `Marshalls.raw_to_base64()` 是 Godot 的 C++ 实现，4.9 MB 只要 34 ms；
-- base64 是纯 ASCII，**跨 VM 传 string 没有 NUL 截断问题**（这很关键：Godot 的
-- String 是 NUL 结尾的，`get_string_from_ascii()` 遇到 0x00 就截断，
-- 实测 65,0,66 → 只回来 1 字节；二进制数据必须绕开它）。
--
-- Lua 侧再把 base64 解回二进制串。解码用「一次取 4 个 ASCII 字节」的循环，
-- 比逐字节 get 快 ~7 倍。
--
-- ### 阈值
--
-- 小数据（KB 级）逐字节反而是最直的，不必绕 base64。
-- 实测交叉点在 4 KB 附近，取 8 KB 保守一点。
local BASE64_THRESHOLD = 8192

--- PackedByteArray → Lua string
-- @param b PackedByteArray
-- @return string
function B.fromPBA(b)
    if b == nil then return nil end
    local n = b:size()

    -- 小数据：逐字节（简单、无依赖）
    if n < BASE64_THRESHOLD then
        local out = {}
        for i = 0, n - 1 do
            out[i + 1] = string.char(b:get(i))
        end
        return table.concat(out)
    end

    -- 大数据：走 base64
    local M = B.global("Marshalls")
    if M ~= nil then
        local ok, s = pcall(function() return M:raw_to_base64(b) end)
        if ok and type(s) == "string" and #s > 0 then
            local dec = b64Decoder()
            local out = {}
            local oi = 0
            local len = #s
            local i = 1
            while i + 3 <= len do
                local c1, c2, c3, c4 = s:byte(i, i + 3)
                local v1, v2 = dec[c1], dec[c2]
                local v3, v4 = dec[c3], dec[c4]
                if v1 == nil or v2 == nil or v3 == nil or v4 == nil then break end

                -- 填充位当 0 参与算术，但**不能**让 -1 进去（那会算错字节）
                local w3 = v3 < 0 and 0 or v3
                local w4 = v4 < 0 and 0 or v4
                local v = v1 * 262144 + v2 * 4096 + w3 * 64 + w4

                oi = oi + 1; out[oi] = string.char(math.floor(v / 65536) % 256)
                if v3 >= 0 then
                    oi = oi + 1; out[oi] = string.char(math.floor(v / 256) % 256)
                end
                if v4 >= 0 then
                    oi = oi + 1; out[oi] = string.char(v % 256)
                end
                i = i + 4
            end
            return table.concat(out)
        end
    end

    -- base64 不可用（极简宿主 / 测试桩）：退回逐字节
    local out = {}
    for i = 0, n - 1 do
        out[i + 1] = string.char(b:get(i))
    end
    return table.concat(out)
end

-- ---------------------------------------------------------------------------
-- 颜色
--
-- 契约允许两种形态（见 engine_api 的 render.fillRect 注释）：
--   number = 打包 RGB int（C_WHITE = RGB(236,236,236)），既有调用方全用这种
--   table  = {r=,g=,b=} 0-1 浮点
-- 引擎实现必须两种都能处理。
-- ---------------------------------------------------------------------------

--- 契约颜色 → Godot Color
-- @param c number|table
-- @param alpha number|nil 0-255
-- @return Color
function B.color(c, alpha)
    -- **alpha 的优先级**（2026-12-09 修「虚拟按键半透明不生效」）：
    --   ① 显式第二参数 alpha（0-255，LÖVE 的 setColor 语义）
    --   ② 表里的 `c.a`（0-1，契约里 `render.fillRect` 的 color 表就是这种）
    --   ③ 缺省 1.0（不透明）
    --
    -- 原来只认 ① —— 而 `render.fillRect(x1,y1,x2,y2,color)` 只传一个参数，
    -- `color.a` 被直接忽略 ⇒ 所有 fillRect 都画成不透明。
    local a = 1.0
    if alpha ~= nil then
        a = alpha / 255
    elseif type(c) == "table" and type(c.a) == "number" then
        a = c.a
    end

    if type(c) == "number" then
        local r = math.floor(c / 65536) % 256
        local g = math.floor(c / 256) % 256
        local bl = c % 256
        return Color(r / 255, g / 255, bl / 255, a)
    elseif type(c) == "table" then
        return Color(c.r or 0, c.g or 0, c.b or 0, a)
    end
    return Color(1, 1, 1, a)
end

--- 契约颜色的 RGB 分量（0-255），供需要整数运算的调用方用
-- @return number r, g, b
function B.colorRGB255(c)
    if type(c) == "number" then
        return math.floor(c / 65536) % 256, math.floor(c / 256) % 256, c % 256
    elseif type(c) == "table" then
        return math.floor((c.r or 0) * 255), math.floor((c.g or 0) * 255), math.floor((c.b or 0) * 255)
    end
    return 255, 255, 255
end

-- ---------------------------------------------------------------------------
-- 贴图（contract: sprite.createFromRGBA / createFromEncoded）
--
-- 句柄用**纯 Lua table** 而不是 Godot 对象：
--   契约要求句柄能被子引擎查询（sprite.getMeta），而 Lua table 可以直接
--   携带 w/h/xoff/yoff + 底层 ImageTexture，无需额外注册表。
-- ---------------------------------------------------------------------------

--- 从 RGBA 字节创建纹理
-- @param w, h number
-- @param rgbaBytes string 长度 = w*h*4
-- @return table|nil handle { w, h, tex }
function B.textureFromRGBA(w, h, rgbaBytes)
    if type(w) ~= "number" or type(h) ~= "number" or w <= 0 or h <= 0 then return nil end
    if type(rgbaBytes) ~= "string" or #rgbaBytes < w * h * 4 then return nil end

    local img = Image:create_from_data(w, h, false, Image.FORMAT_RGBA8, B.toPBA(rgbaBytes))
    if img == nil or img:is_empty() then return nil end
    local tex = ImageTexture:create_from_image(img)
    if tex == nil then return nil end
    return { w = w, h = h, tex = tex }
end

--- 从编码图片字节创建纹理（PNG/JPG/WebP，Godot 负责解码）
-- @param bytes string
-- @param formatHint string|nil
-- @return table|nil handle
function B.textureFromEncoded(bytes, formatHint)
    if type(bytes) ~= "string" or #bytes == 0 then return nil end

    local pba = B.toPBA(bytes)
    local img = Image:new()
    local hint = (formatHint or ""):lower()
    local err = -1

    if hint == "png" then
        err = img:load_png_from_buffer(pba)
    elseif hint == "jpg" or hint == "jpeg" then
        err = img:load_jpg_from_buffer(pba)
    elseif hint == "webp" then
        err = img:load_webp_from_buffer(pba)
    end

    -- hint 缺失或解码失败 → 依次嗅探三种格式
    if err ~= 0 or img:is_empty() then
        img = Image:new()
        if img:load_png_from_buffer(pba) ~= 0 then
            img = Image:new()
            if img:load_jpg_from_buffer(pba) ~= 0 then
                img = Image:new()
                if img:load_webp_from_buffer(pba) ~= 0 then
                    return nil
                end
            end
        end
    end

    if img:is_empty() then return nil end
    local sz = img:get_size()
    local tex = ImageTexture:create_from_image(img)
    if tex == nil then return nil end
    return { w = math.floor(sz.x + 0.5), h = math.floor(sz.y + 0.5), tex = tex }
end

--- 把 framework 的相对路径规范成 Godot 能解析的路径
--
-- framework 传进来的路径有三种形态：
--   ① 相对路径：`pic/title.png` / `data/earth.002` / `simsun.ttf`
--   ② 已带前缀：`res://...` / `user://...`
--   ③ 绝对路径：`/storage/emulated/0/...`（Android）或 `E:/...`（Windows）
--
-- 只有 ① 需要补前缀。②③ 原样返回。
--
-- **为什么必须补**：`Image:load` / `FontFile:load_dynamic_font` /
-- `AudioStream*:load_from_file` 传相对路径时按**当前工作目录**解析，
-- 导出到 APK 后没有可用的 CWD，一律失败（实测）。
--
-- @param path string
-- @return string
function B.normalizePath(path)
    if type(path) ~= "string" or path == "" then return path end
    local p = path:gsub("\\", "/")
    if p:sub(1, 6) == "res://" or p:sub(1, 7) == "user://" then return p end
    if p:sub(1, 1) == "/" then return p end
    if p:match("^%a:/") then return p end
    return "res://" .. p
end

--- 用图片文件路径创建纹理（drawPictureFile 的缓存源）
--
-- **两个都必须做，否则导出后打不开**：
--
-- ① **路径要补 `res://`**：`Image:load("pic/title.png")` 走**相对 CWD**。
--    桌面直接跑（CWD = 项目目录）恰好能找到；导出后根本没有「文件系统 CWD」，
--    实测报 `ERROR: Error opening file 'pic/title.png'.`。
--
-- ② **必须优先 ResourceLoader**：导出时 Godot 会把 png 导入成
--        assets/.godot/imported/title.png-<hash>.ctex
--        assets/pic/title.png.import
--    **原始 .png 不在包里**（实测：APK 里 15 个 .png 全是 Android 通知图标，
--    游戏自己的一张都没有）。所以 `Image:load()` 在导出后必然失败。
--
--    实测（桌面，导入后）：
--        ResourceLoader:load("res://pic/title.png") → CompressedTexture2D ✔
--        ResourceLoader:load("res://simsun.ttf")     → FontFile ✔
--        ResourceLoader:load("res://sound/atk00.wav")→ AudioStreamWAV ✔
--
-- 所以：ResourceLoader 先试，失败再退回 Image:load（覆盖「未导入的裸文件」，
-- 比如用户直接丢进 user:// 的自定义图片）。
--
-- @param path string
-- @return table|nil handle { w, h, tex }
function B.textureFromFile(path)
    if type(path) ~= "string" or path == "" then return nil end

    local p = B.normalizePath(path)

    -- ① ResourceLoader（已导入资源 → CompressedTexture2D / ImageTexture）
    local rl = B.global("ResourceLoader")
    if rl ~= nil then
        local ok, tex = pcall(function() return rl:load(p, "", 1) end)
        if ok and tex ~= nil then
            -- 只接受纹理类（导错类型时不要把它当贴图用）
            local okC, cls = pcall(function() return tex:get_class() end)
            if okC and (cls == "CompressedTexture2D" or cls == "ImageTexture"
                or cls == "AtlasTexture" or cls == "Texture2D") then
                local okS, sz = pcall(function() return tex:get_size() end)
                if okS and sz ~= nil then
                    return {
                        w = math.floor(sz.x + 0.5),
                        h = math.floor(sz.y + 0.5),
                        tex = tex,
                    }
                end
            end
        end
    end

    -- ② 兜底：直接解码文件字节（未导入的裸 png/jpg）
    local img = Image:new()
    if img:load(p) ~= 0 then return nil end
    local sz = img:get_size()
    local tex = ImageTexture:create_from_image(img)
    if tex == nil then return nil end
    return { w = math.floor(sz.x + 0.5), h = math.floor(sz.y + 0.5), tex = tex }
end


-- ---------------------------------------------------------------------------
-- 字体（contract: font.get / font.measureText）
-- ---------------------------------------------------------------------------

local fontCache = {}

--- 取字体对象
-- @param fontName string|nil（nil = Godot 默认字体）
-- @param size number
-- @return FontFile|Font
function B.font(fontName, size)
    size = size or 20
    local key = tostring(fontName or "@default") .. "|" .. tostring(size)
    local cached = fontCache[key]
    if cached then return cached end

    local f
    if fontName == nil or fontName == "" then
        f = ThemeDB.fallback_font
    else
        -- **字体路径同样要补 res://**（理由同 textureFromFile）：
        -- CONFIG.FontName = "simsun.ttf" 是相对路径，导出后只有 res:// 能解析。
        -- 不补前缀 → load_dynamic_font 失败 → 静默退回 ThemeDB.fallback_font
        -- → **中文全变方块**（不报错，只是字形缺失，最难发现的那种）。
        local fp = B.normalizePath(tostring(fontName))
        -- **优先用 ResourceLoader 载入「已导入」的字体资源**，
        -- 而不是 load_dynamic_font 直接读 ttf 原文件。
        --
        -- 原因（实测 APK 内容）：导出时 ttf 会被 Godot 导入成
        --     assets/.godot/imported/simsun.ttf-<hash>.fontdata
        --     assets/simsun.ttf.import
        -- **原始 .ttf 不在包里**（即便 include_filter 写了解释器也只带 import 结果）。
        -- 所以 `load_dynamic_font("res://simsun.ttf")` 在导出后读不到原文件，
        -- 而 `ResourceLoader:load("res://simsun.ttf")` 能取到导入后的 FontFile。
        --
        -- 实测：
        --   ResourceLoader:load('res://simsun.ttf') → (res://simsun.ttf):<FontFile#...>
        --   FontFile:load_dynamic_font('res://simsun.ttf') → err=0（桌面）
        --
        -- 桌面两端都能用，但只有 ResourceLoader 在导出后也成立，所以它优先。
        local ff = nil
        do
            local rl = B.global("ResourceLoader")
            if rl ~= nil then
                local okL, res = pcall(function()
                    return rl:load(fp, "", 1)   -- 1 = CACHE_MODE_REUSE
                end)
                if okL and res ~= nil then
                    local okC, cls = pcall(function() return res:get_class() end)
                    if okC and (cls == "FontFile" or cls == "Font") then ff = res end
                end
            end
        end

        if ff == nil then
            -- 兜底：直接读 ttf 原文件（未导入的裸文件、或用户放在 user:// 的字体）
            local fresh = FontFile:new()
            local err = fresh:load_dynamic_font(fp)
            if err == 0 then ff = fresh end
        end

        if ff == nil then
            -- **系统字体回退**（用户实测：菜单/对话文字超出边框）：
            -- CONFIG.FontName="simsun.ttf" 指向的文件不在包里（data/ 无 ttf），
            -- 退到 ThemeDB.fallback_font（比例字体）→ CJK 字宽与设计不符，
            -- 文字渲染宽度超过按原版公式算出的菜单盒宽 → 文字出框。
            -- 原版用的就是宋体：Windows 系统自带 simsun.ttc，字形/度量与
            -- 原版一致。逐个候选尝试，全部失败才退 fallback（契约降级）。
            local sysCandidates = {
                "C:/Windows/Fonts/simsun.ttc",
                "C:/Windows/Fonts/simsun.ttf",
                "C:/Windows/Fonts/msyh.ttc",
            }
            for _, sysPath in ipairs(sysCandidates) do
                local fresh2 = FontFile:new()
                local err2 = fresh2:load_dynamic_font(sysPath)
                if err2 == 0 then
                    ff = fresh2
                    break
                end
            end
        end

        if ff == nil then
            -- 字体文件不存在 → 退回默认字体（**不报错**：
            -- 契约要求「取不到就降级」，调用方不该因为字体缺失而崩）
            f = ThemeDB.fallback_font
        else
            f = ff
        end
    end
    fontCache[key] = f
    return f
end

--- 清字体缓存（MOD 切换 / 字体设置变更时）
function B.clearFontCache()
    fontCache = {}
end

--- 测量文本尺寸
-- @param str string
-- @param size number
-- @param fontName string|nil
-- @return number w, number h
function B.measureText(str, size, fontName)
    local f = B.font(fontName, size)
    local sz = f:get_string_size(tostring(str or ""), HORIZONTAL_ALIGNMENT_LEFT, -1, size or 20)
    return sz.x, sz.y
end

-- ---------------------------------------------------------------------------
-- 键码：Godot → SDL2
--
-- 契约要求 input.getKey 返回 **SDL2 keycode**（见 engine_api 的 ADR-2b 表）。
-- Godot 的 KEY_* 值是另一套（KEY_UP=4194320，SDL=1073741906），必须查表。
--
-- 只映射**游戏实际用到**的键（见 framework/input_bindings.lua 的 baseKeyMap）：
--   方向键 / 空格 / 回车 / ESC / 字母 y/n / 数字 1-3 / F1-F12 / 退格 / Tab
-- ---------------------------------------------------------------------------

-- 键码表必须**首次使用时**才建：
--   Godot 常量（KEY_UP 等）只在运行时存在。编辑器扫描阶段它们是 nil，
--   若在顶层 map() 会建出一张全 nil 的空表并永久缓存。
local keymapBuilt = false

local function ensureKeymap()
    if keymapBuilt then return end
    keymapBuilt = true

    -- **不能用 rawget(_G, 名)**：Godot 的全局类与常量是通过 `_G` 的
    -- metatable `__index` 函数提供的，不在 `_G` 本表里。实测：
    --
    --     return tostring(rawget(_G,'Image'))   -->  nil
    --     return tostring(Image)                -->  Image
    --     return tostring(rawget(_G,'KEY_UP'))  -->  nil
    --     return tostring(KEY_UP)               -->  4194320
    --
    -- 所以这里用 load() 求值（能触发 metatable），并 pcall 兜住不存在的情况。
    local function probeGlobal(name)
        local chunk = load("return " .. name)
        if not chunk then return nil end
        local ok, v = pcall(chunk)
        if ok then return v end
        return nil
    end

    local function map(godotName, sdlCode)
        local gk = probeGlobal(godotName)
        if gk ~= nil then
            KEYMAP[gk] = sdlCode
            KEYMAP_REVERSE[sdlCode] = godotName
        end
    end

    -- 方向键（SDL: 0x4000_0000 + 82..85）
    map("KEY_UP",    1073741906)
    map("KEY_DOWN",  1073741905)
    map("KEY_LEFT",  1073741904)
    map("KEY_RIGHT", 1073741903)

    -- 控制键
    map("KEY_SPACE",  32)
    map("KEY_ENTER",  13)
    map("KEY_KP_ENTER", 13)
    map("KEY_ESCAPE", 27)
    map("KEY_BACKSPACE", 8)
    map("KEY_TAB", 9)

    -- 数字（ASCII）
    map("KEY_0", 48) map("KEY_1", 49) map("KEY_2", 50) map("KEY_3", 51) map("KEY_4", 52)
    map("KEY_5", 53) map("KEY_6", 54) map("KEY_7", 55) map("KEY_8", 56) map("KEY_9", 57)

    -- 字母（ASCII 小写）
    map("KEY_A", 97)  map("KEY_B", 98)  map("KEY_C", 99)  map("KEY_D", 100)
    map("KEY_E", 101) map("KEY_F", 102) map("KEY_G", 103) map("KEY_H", 104)
    map("KEY_I", 105) map("KEY_J", 106) map("KEY_K", 107) map("KEY_L", 108)
    map("KEY_M", 109) map("KEY_N", 110) map("KEY_O", 111) map("KEY_P", 112)
    map("KEY_Q", 113) map("KEY_R", 114) map("KEY_S", 115) map("KEY_T", 116)
    map("KEY_U", 117) map("KEY_V", 118) map("KEY_W", 119) map("KEY_X", 120)
    map("KEY_Y", 121) map("KEY_Z", 122)

    -- F1-F12（SDL: 0x4000_002A .. 0x4000_0035）
    for i = 1, 12 do
        map("KEY_F" .. i, 1073741882 + i)
    end
end

B.KEYMAP = KEYMAP
B.KEYMAP_REVERSE = KEYMAP_REVERSE

--- Godot keycode → SDL2 keycode
-- @param gk number Godot 的 event.keycode
-- @return number|nil SDL keycode；无对应时返回 nil
function B.godotKeyToSDL(gk)
    ensureKeymap()
    return KEYMAP[gk]
end

--- SDL2 keycode → Godot keycode（反向，供 is_key_pressed 用）
-- @param sdl number
-- @return number|nil
function B.sdlToGodotKey(sdl)
    ensureKeymap()
    return KEYMAP_REVERSE[sdl]
end

return B
