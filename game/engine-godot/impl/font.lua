-- impl/font.lua
-- font 模块（2 个契约）—— Godot 实现
--
-- 对应 engine-love2d/engine_love2d.lua 的 **941-979 行**（font 段）；
-- 契约定义见 engine-love2d/engine_api.lua 的 **1071-1096 行**。
--
-- **为什么这里几乎没有逻辑**：字体缓存、字体文件缺失时的降级、
-- 真实字形度量，三件事全在 Bridge（godot_bridge.lua:209-253）——
-- 那是唯一碰 Godot `FontFile` / `get_string_size` 的地方。
-- 本文件只做契约形状的适配，保持与 LÖVE 版「薄转发」的同一结构。
--
-- 本文件不得：require 其他 impl 模块、直接调任何具体引擎的图形 API、
-- 使用虚拟键码常量、写 _G 全局。

-- 第二个 vararg（shared）本模块不用：字体缓存由 Bridge 私有持有，
-- 引擎层没有第二个模块需要读它。保留解构是为了遵守 IMPL_CONTRACT 的形态。
local A, B = ...

--- 用给定依赖 build 出模块表
-- 拆出来是为了同时支持两种装载形态（见文件末尾）
local function build(Bridge, shared)
    shared = shared or {}

local _ = shared

local M = {}

--- 获取字体对象
--
-- 直接转发 Bridge.font：
--   · 已有缓存（按 "字体|字号" 键），重复调用不重复加载（godot_bridge.lua:209-237）
--   · 字体文件不存在时**降级到 ThemeDB.fallback_font 而不报错**
--     （契约要求「取不到就降级」，调用方不该因为缺字体崩溃）
--
-- @param fontName string|nil（nil/"" = Godot 默认字体）
-- @param size number|nil（nil = 20，与 LÖVE 版 `size or 20` 一致）
-- @return table 字体对象（FontFile / 默认 Font）
function M.get(fontName, size)
    return Bridge.font(fontName, size)
end

--- 量一段文本的真实像素宽度
--
-- 对应 engine_love2d.lua:954-966。
--
-- 调用方 framework/text_box_layout.lua:77-79 的用法是：
--   `pcall(measureText, str, size, fontName)` → 拿到 number 就用，否则退回 em 估算。
-- 所以本函数**必须**：
--   · 空串返回 0（不是 nil —— nil 会让 textWidth 退回 em，虽然结果也是 0，
--     但多绕一圈且语义不对）；
--   · 无法度量时返回 nil 而不是抛错（契约 engine_api.lua:1090）；
--   · 只返回宽度（Bridge.measureText 返回 w, h 两个值，高度没有消费者）。
--
-- **为什么不抄 LÖVE 的 0.4em 合理性下限**（engine_love2d.lua:961-964）：
-- 那段代码存在的理由是 LÖVE 测试桩（tests 的 love stub）把 getWidth
-- 桩成恒返回 1，不拦住就会让所有菜单框宽塌成 1。Godot 侧的度量来自
-- 真实字体引擎，没有这个坑；而 ThemeDB.fallback_font 是**比例字体**，
-- 像 "iii" 这类窄字串的真实宽度可以低于 0.4em×字符数，加上下限反而
-- 会把有效值误判成 nil，让调用方退回更差的 em 估算。
--
-- @param str string
-- @param size number 字号
-- @param fontName string|nil
-- @return number|nil 像素宽度
function M.measureText(str, size, fontName)
    if type(str) ~= "string" or str == "" then return 0 end
    -- 字号非法时直接返回 nil（与 LÖVE 版一致）：Bridge 内部会 `size or 20`，
    -- 若把 nil 悄悄当 20 处理，调用方会拿到「用错字号量出来的宽度」，
    -- 比拿不到值更糟。
    if type(size) ~= "number" or size <= 0 then return nil end

    -- pcall：Godot 的 get_string_size 对某些字体/非法 UTF-8 可能抛错，
    -- 而契约禁止 measureText 把异常抛给调用方（engine_api.lua:1090）。
    local ok, w = pcall(Bridge.measureText, str, size, fontName)
    if not ok or type(w) ~= "number" then return nil end
    return w
end

return M
end

-- ---------------------------------------------------------------------------
-- 两种装载形态（engine_godot.lua 走约定 B；离线单测可以直接 loadfile 走约定 A）
-- ---------------------------------------------------------------------------
if type(A) == "table" then
    return build(A, B)
end

return setmetatable({}, {
    __call = function(_, bridge, shared)
        return build(bridge, shared)
    end,
})
