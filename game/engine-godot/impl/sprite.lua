-- impl/sprite.lua
-- sprite 模块（8 个契约）—— Godot 实现
--
-- 对应 engine-love2d/engine_love2d.lua 的 **152-346 行**（sprite 段）；
-- 契约定义见 engine-love2d/engine_api.lua 的 **343-489 行**。
--
-- 分层（ADR-PORT-013）：
--
--   framework/sprite_decoder.lua   读 .idx/.grp、RLE 解压、查调色板 → RGBA 字节
--          │
--          ▼
--   EngineAPI.sprite.createFromRGBA / createFromEncoded   ← 引擎只上传字节
--   EngineAPI.sprite.drawHandle / drawPictureFile          ← 引擎只画纹理
--
-- 所以本文件里**不出现**「档案 / 调色板 / RLE / 帧编号」这些概念：
-- 换容器格式时只改 framework，引擎零改动。
--
-- **与 LÖVE 版的结构差异**：LÖVE 的句柄带 `img`（引擎侧 Image 对象），
-- Godot 的句柄带 `tex`（ImageTexture）。句柄都是**纯 Lua table**，
-- 由 Bridge 创建并携带 { w, h, tex }；本文件只把锚点（xoff/yoff）
-- 补进同一张表 —— 这样 getMeta 不需要第二张注册表，也不受 GC 影响。
--
-- 本文件不得：require 其他 impl 模块、直接调任何具体引擎的图形 API、
-- 使用虚拟键码常量、写 _G 全局。

local A, B = ...

--- 用给定依赖 build 出模块表
-- 拆出来是为了同时支持两种装载形态（见文件末尾）
local function build(Bridge, shared)
    shared = shared or {}

    local M = {}

    -- ---------------------------------------------------------------------------
    -- 内部工具
    -- ---------------------------------------------------------------------------

    --- 按位测试（跨 Lua 版本）
    --
    -- LÖVE 版在 engine_love2d.lua:306-311 写了同一份：Lua 5.1 没有 bit32，
    -- 5.3 起 bit32 被标记 deprecated，5.4/5.5 已移除。flags 只有低 4 位，
    -- 用整除取位比引入位库简单且结果逐位一致。
    local function hasBit(v, mask)
        return math.floor(v / mask) % 2 == 1
    end

    --- 给句柄补锚点
    --
    -- **必须写进 handle 本体**：契约 getMeta(handle) 只有句柄一个参数
    -- （engine_api.lua:481-488），没有别的地方能存 xoff/yoff。
    -- 漏存的表现是「所有角色贴图向右下偏移 (xoff, yoff)」——
    -- 地图与战斗里都是可见错误，而且解码层数值全对，极难定位。
    local function attachAnchor(handle, opts)
        opts = opts or {}
        handle.xoff = opts.xoff or 0
        handle.yoff = opts.yoff or 0
        return handle
    end

    -- 常量颜色缓存：主地图一帧约 2900 次 drawHandle（engine_api.lua:268-270），
    -- 其中绝大多数 flags=0（不透明、原色）。每次 `Bridge.color` 都是一次
    -- GDExtension 调用 + 一个 Variant，纯属浪费，所以把「不透明的 8 种
    -- r/g/b 组合」懒创建后复用。
    --
    -- 颜色仍经 Bridge.color 构造，而不是直接写 Godot 的 `Color(...)`：
    -- IMPL_CONTRACT 要求 Bridge 是唯一 Godot 依赖点（渲染时机/值类型都集中在
    -- 那里），将来 Godot 5 换 Color 的构造形态时本文件不用动。
    --
    -- 只缓存 alpha == 255 的情形；alpha 混合路径的 alpha 是 0-255 任意值，
    -- 缓存会变成无界表（内存只增不减），不值得。
    local opaqueColors = {}
    local function opaqueColor(r, g, b)
        local key = r * 4 + g * 2 + b
        local c = opaqueColors[key]
        if not c then
            c = Bridge.color({ r = r, g = g, b = b }, 255)
            opaqueColors[key] = c
        end
        return c
    end

    --- 构造 Godot 的 Rect2（draw_texture_rect 的必填参数）
    --
    -- godot_bridge.lua 目前**没有**暴露 Rect2（它只在内部用 Color），而
    -- IMPL_CONTRACT 要求 Bridge 是唯一 Godot 依赖点。所以在 Bridge 补上
    -- `Bridge.rect2` 之前，只能在本文件这一处直接构造值类型：
    --
    --   ① 将来 Bridge 补了 `Bridge.rect2` → 自动优先用它（分层仍成立）
    --   ② 否则退回全局 `Rect2`。lua-gdextension 不同版本把它注册成
    --      「可调用表」或「带 new 的表」，三种形态都试一次 —— 升级绑定后
    --      最坏情况是退化到另一种调用形态，而不是整个 sprite 模块在第一次
    --      绘制时崩在「attempt to call a nil value」。
    --   ③ 都不可用 → 返回 nil，由调用方返回 false（**不抛错**）
    --
    -- 与 impl/render.lua 的 construct() 是同一套探测，故意重复而不共享：
    -- IMPL_CONTRACT 禁止 impl 之间互相 require。
    local function newRect2(x, y, w, h)
        if type(Bridge.rect2) == "function" then
            local ok, r = pcall(Bridge.rect2, x, y, w, h)
            if ok and r ~= nil then return r end
        end

        local T = Bridge.global("Rect2")
        if T == nil then return nil end

        local function attempt(fn, ...)
            local ok, r = pcall(fn, ...)
            if ok and r ~= nil then return r end
            return nil
        end

        -- **实测（Godot 4.7.2 + lua-gdextension 0.8.2）：`Rect2` 是 userdata**
        --       type(Rect2)              → "userdata"     ← 既不是 function 也不是 table
        --       getmetatable(Rect2).__call → function
        --       Rect2(1,2,3,4)           → Rect2(P1,S3)
        --
        -- 第一版只判了 function / table，于是 userdata 一路落到 `return nil`，
        -- 而 drawTexture 拿 nil 就 `return false` —— **一切贴图和文字都画不出来，
        -- 表现为纯黑屏，且没有任何报错**（这是整次移植里最贵的坑）。
        --
        -- 所以判据改成「有没有 __call」：userdata / table / function 三种形态统一处理。
        local mt = getmetatable(T)
        if mt ~= nil and type(mt.__call) == "function" then
            local r = attempt(T, x, y, w, h)
            if r ~= nil then return r end
        end
        if type(T) == "function" then
            return attempt(T, x, y, w, h)
        end
        if type(T) == "table" then
            if type(T.new) == "function" then
                local r = attempt(T.new, x, y, w, h)
                if r ~= nil then return r end
                -- 绑定把 new 注册成「方法」时，第一个参数得是 T 自己
                r = attempt(T.new, T, x, y, w, h)
                if r ~= nil then return r end
            end
        end
        return nil
    end

    --- 画一个矩形区域内的纹理（唯一的实际绘制点）
    --
    -- Godot 的 `draw_texture_rect` 只能在 `_draw()` 调用栈内生效
    -- （IMPL_CONTRACT.md 坑 3：外部调用不报错、不警告、什么都不画）。
    -- 宿主节点由 Bridge.node() 给出，本文件不持有第二份引用。
    --
    -- @return boolean 真的发出了绘制命令
    -- ---------------------------------------------------------------------------
    -- 绘制批次：**本引擎不做**（beginBatch 返回 false）
    --
    -- 我实现过完整一版并实测，结论是**负优化**，细节见下面 beginBatch 的注释。
    -- 保留一个显式的「不支持」而不是删掉函数：契约要求 beginBatch 必须存在且
    -- 返回 boolean（engine_api.lua:325-341），调用方 RenderBatch 依赖它。
    -- ---------------------------------------------------------------------------

    --- 开始批次（本引擎恒返回 false = 不做真批处理）
    --
    -- ### 为什么不做（实测，不是保守）
    --
    -- 实现过的方案：`drawHandle` 在批次内不画，只把 (tex,x,y,w,h,color) 追加到
    -- 缓冲；`endBatch` 编码成一条 ~62 KB 的 Lua string，一次交给宿主解码绘制。
    --
    -- ```
    -- A 逐次跨语言调用 4416 次 ： 83.82 ms
    -- B 批处理（Lua 编码 + 宿主解码）：105.42 ms   ← 其中宿主解码 38 ms
    -- ```
    --
    -- **更慢**。根因：GDScript 从 PackedByteArray 逐字节解 4416×14 字节本身
    -- 就要 38 ms，比逐次跨语言调用的 11 ms 还贵。「字符串编解码不是免费的」。
    --
    -- ### 真正的出路（记录给后续 change）
    --
    -- 不是「减少跨语言调用次数」，而是「让 GPU 一次画」：
    --   · Godot 4 的 isometric TileMap（原生支持本游戏的投影）
    --   · 或 MultiMeshInstance2D（一次提交 4416 个实例变换）
    -- 两者都要求 `map_render.lua` 的「逐格 drawHandle」语义改成「填一张实例表」，
    -- 是另一个量级的改动。
    --
    -- @param kind string|nil
    -- @return boolean 恒 false
    function M.beginBatch(kind)
        local _ = kind
        return false
    end

    --- 结束批次（无害空操作；beginBatch 恒 false，没有状态可清）
    function M.endBatch()
    end

    local function drawTexture(tex, x, y, w, h, color)
        local node = Bridge.node()
        if node == nil or tex == nil then return false end

        local rect = newRect2(x, y, w, h)
        if rect == nil then return false end

        node:draw_texture_rect(tex, rect, false, color)
        return true
    end

    -- ---------------------------------------------------------------------------
    -- 8 个契约
    -- ---------------------------------------------------------------------------

    --- 初始化精灵系统
    --
    -- LÖVE 版里它**什么都不做**（engine_love2d.lua:152-166）：只打一条日志说明
    -- 「调色板已归 framework」，不建注册表、不清缓存。原版 `PicInit` 的唯一
    -- 作用就是加载调色板（旧贴图子系统里 RLE 像素值是调色板索引），而
    -- `framework/sprite_decoder.lua` 的 `loadPalette` 现在负责这件事，引擎拿到的
    -- 永远是成品 RGBA 字节 —— 职责确实转移了，不是被静默丢弃。
    --
    -- 所以 Godot 版与 LÖVE 版保持**逐字等价的无操作**，只保留形参：
    -- framework/jymain_adapter.lua:207 仍在传 CC.PaletteFile，签名不能变
    -- （engine_api.lua:348-358 明确要求实现不得因参数存在而异常）。
    --
    -- **为什么这里不去清 shared.pictureCache**（看起来顺手，但是语义错误）：
    -- 契约把「清整图缓存」独立成 `clearPictureCache`（engine_api.lua:458-470），
    -- 并强调两者语义不同。LÖVE 版的 initSprites 也不碰 `_picCache`；若在这里
    -- 顺手清，任何一次 initSprites（game_states.lua:398、war_async.lua:94/283
    -- 都在状态切换时调）都会让开场/结局大图重新解码，白花一次显存上传。
    --
    -- 引擎侧唯一的状态是 shared.pictureCache，它的生命周期只由
    -- drawPictureFile / clearPictureCache 管理。
    function M.initSprites(paletteFile)
        -- 显式标注忽略：用 `local _ = ...` 而不是删形参，避免下一任实现者
        -- 以为可以省掉这个参数（契约签名要求保留）。
        local _ = paletteFile
    end

    --- 从原始 RGBA 字节创建纹理（ADR-PORT-013）
    --
    -- @param w, h number
    -- @param rgbaBytes string w*h*4 字节，**RGBA 顺序**（契约，无需 swizzle：
    --        Godot 的 FORMAT_RGBA8 恰好就是 RGBA，见 godot_bridge.lua:140-149）
    -- @param opts table|nil { xoff=, yoff= }
    -- @return table|nil handle { w=, h=, xoff=, yoff=, tex= }
    function M.createFromRGBA(w, h, rgbaBytes, opts)
        -- 参数校验在 Bridge 里也有一份；这里先挡一层是为了在**不创建任何
        -- Godot 对象**的前提下快速失败。契约明确「失败返回 nil，不抛错」
        -- （engine_api.lua:405），因为调用方 framework 用 pcall 兜也会把
        -- 一个本可预期的「缺资产」变成日志噪音。
        if type(w) ~= "number" or type(h) ~= "number" or w <= 0 or h <= 0 then return nil end
        if type(rgbaBytes) ~= "string" then return nil end
        if #rgbaBytes < w * h * 4 then return nil end   -- 数据不足 → 拒绝，而不是让 Godot 越界读

        local handle = Bridge.textureFromRGBA(w, h, rgbaBytes)
        if not handle then return nil end
        return attachAnchor(handle, opts)
    end

    --- 从编码后的图片字节创建纹理（引擎负责解码，ADR-PORT-014）
    --
    -- formatHint 只是**提示**：Bridge 在 hint 缺失/解码失败时会依次嗅探
    -- PNG → JPG → WebP（godot_bridge.lua:155-190），所以这里原样透传，
    -- 不做任何解释性判断。
    --
    -- @param bytes string 完整图片文件字节
    -- @param formatHint string|nil "png" | "jpg" | "webp"
    -- @param opts table|nil { xoff=, yoff= }
    -- @return table|nil handle
    function M.createFromEncoded(bytes, formatHint, opts)
        if type(bytes) ~= "string" or bytes == "" then return nil end

        local handle = Bridge.textureFromEncoded(bytes, formatHint)
        if not handle then return nil end
        return attachAnchor(handle, opts)
    end

    --- 绘制一张独立图片文件（整屏图：开场 / 结局 / 死亡画面）
    --
    -- 对应 engine_love2d.lua:238-264。
    --
    -- @param filename string
    -- @param x, y number 位置；**-1 表示该轴屏幕居中**
    --        （既有调用方约定，实测 jymain.lua:2963/2972/4308、
    --         game_states.lua:902/1052 全是 `(..., -1, -1)`）
    -- @param opts table|nil { cache=true }（默认缓存；cache=false 强制重读磁盘）
    -- @return boolean 是否真的画了
    function M.drawPictureFile(filename, x, y, opts)
        -- **空文件名只返回 false，绝不清缓存**。
        -- 契约专门为「清缓存」立了独立函数 clearPictureCache
        -- （engine_api.lua:458-470）：原版 `LoadPicture("")` 的隐式副作用
        -- 是清空整图缓存，jymain.lua:302 就是靠它清上一屏。两条语义混在一起
        -- 时，任何一个「传空串表示不画」的调用都会顺手清掉别的图 —— 所以分开。
        if type(filename) ~= "string" or filename == "" then return false end

        local cache = shared.pictureCache
        if not cache then
            cache = {}
            shared.pictureCache = cache
        end

        -- opts.cache == false = 「这张图强制重读」（换图调试、一次性大图）
        if opts ~= nil and opts.cache == false then cache[filename] = nil end

        local handle = cache[filename]
        if not handle then
            handle = Bridge.textureFromFile(filename)
            if not handle then return false end   -- 文件不存在/解码失败 → false，不抛错
            cache[filename] = handle
        end

        local w = handle.w or 0
        local h = handle.h or 0
        -- 居中该轴：用**当前渲染目标尺寸**而不是 CC.ScreenW（编译期常量），
        -- 因为 Godot 窗口可缩放、Android 会旋转（engine_api.lua:169-177）。
        if x == -1 then x = math.floor((Bridge.width() - w) / 2) end
        if y == -1 then y = math.floor((Bridge.height() - h) / 2) end

        -- 整屏图没有锚点概念（LÖVE 版同样只用 pic:getWidth()），直接按左上角画。
        return drawTexture(handle.tex, x, y, w, h, opaqueColor(1, 1, 1))
    end

    --- 绘制一个纹理句柄（格式透明的新 API）
    --
    -- 对应 engine_love2d.lua:284-320。
    --
    -- flags 位域（engine_api.lua:448-449）：
    --   0x1 忽略锚点 / 0x2 alpha 混合 / 0x4 全黑 / 0x8 全白
    --
    -- @param handle table
    -- @param x, y number
    -- @param flags number|nil
    -- @param alpha number|nil 0-255（**只有 0x2 置位时才生效**）
    -- @return boolean 真的画了 = true；句柄无效 = false
    function M.drawHandle(handle, x, y, flags, alpha)
        if type(handle) ~= "table" or handle.tex == nil then return false end
        flags = flags or 0

        local xnew, ynew = x, y
        -- 0x1 = 忽略锚点：调用方给的坐标已经是左上角（cloud_layer.lua:346 这么用）。
        -- 没有这一位时按原版 PicLoadCache 语义减去锚点。
        if not hasBit(flags, 0x1) then
            xnew = x - (handle.xoff or 0)
            ynew = y - (handle.yoff or 0)
        end

        -- 颜色位与 alpha 位**独立判断**，不能写成 elseif 互斥链：
        -- 0x6（战斗移动范围高亮）= black + alpha，原版是「半透明黑」；
        -- 互斥实现会画成不透明黑块（engine_love2d.lua:295-314 记了这条实测）。
        local r, g, b = 1, 1, 1
        if hasBit(flags, 0x4) then
            r, g, b = 0, 0, 0
        elseif hasBit(flags, 0x8) then
            r, g, b = 1, 1, 1
        end

        -- alpha 缺省 128 与 LÖVE 版逐字一致（engine_love2d.lua:314）：
        -- 两个引擎的像素结果必须相同，否则同一份调用在换引擎后视觉漂移。
        -- 归一化（0-255 → 0-1）交给 Bridge.color，本文件不自己算。
        local color
        if hasBit(flags, 0x2) then
            color = Bridge.color({ r = r, g = g, b = b }, alpha or 128)
        else
            color = opaqueColor(r, g, b)
        end

        return drawTexture(handle.tex, xnew, ynew, handle.w or 0, handle.h or 0, color)
    end

    --- 绘制一个纹理句柄（染色版）
    --
    -- 对应 engine_love2d.lua:323-336。
    --
    -- **恒定应用锚点**：染色版没有 flags 参数，契约里也没有「忽略锚点」的
    -- 变体；现有调用方（SpriteAtlas.drawTinted ← mouse_hover 的悬停描边）
    -- 都依赖锚点对齐。
    --
    -- @param color table {r=, g=, b=} 0-1 浮点
    -- @param alpha number|nil 0-255
    -- @return boolean
    function M.drawHandleTinted(handle, x, y, color, alpha)
        if type(handle) ~= "table" or handle.tex == nil then return false end

        local xnew = x - (handle.xoff or 0)
        local ynew = y - (handle.yoff or 0)

        -- Bridge.color 同时吃 packed int 与 {r,g,b} 两种契约形态
        -- （engine_api.lua:137-140 要求实现两者都支持），并把 alpha 0-255
        -- 归一化到 0-1；alpha 为 nil 时 a=1（与 LÖVE 的 `alpha ~= nil and ...` 等价）。
        local col = Bridge.color(color, alpha)

        return drawTexture(handle.tex, xnew, ynew, handle.w or 0, handle.h or 0, col)
    end

    --- 清空「按文件名缓存的整图」
    --
    -- 对应 engine_love2d.lua:271-282。LÖVE 版那里修过一个活体缺陷：
    -- 清错了表（清旧贴图子系统里的 pictureCache 而实际在用 _picCache）。
    -- Godot 版只有一个表（shared.pictureCache），不存在这个陷阱。
    function M.clearPictureCache()
        shared.pictureCache = {}
    end

    --- 取纹理元数据（尺寸 + 锚点）
    --
    -- 两条创建路径（RGBA / encoded）的句柄都带同一组字段，
    -- 所以本函数对路径无感知。无效句柄返回 nil：
    -- 契约测试 test_engine_conformance.lua:223 明确断言 `getMeta(nil) == nil`
    -- （调用方 jymain.lua:652 用 `m and m.w or 0` 兜底）。
    --
    -- @param handle table
    -- @return table|nil { w=, h=, xoff=, yoff= }
    function M.getMeta(handle)
        if type(handle) ~= "table" then return nil end
        return {
            w    = handle.w or 0,
            h    = handle.h or 0,
            xoff = handle.xoff or 0,
            yoff = handle.yoff or 0,
        }
    end

    return M
end

-- ---------------------------------------------------------------------------
-- 两种装载形态
--   A. loadfile(path)(Bridge, shared)   → 第一个参数是 table
--   B. require(path)(Bridge, shared)    → require 不传 vararg，返回可调用表
-- engine_godot.lua 走 B（只有 require 加载的 chunk 才能看到 Godot 全局类）
-- ---------------------------------------------------------------------------
if type(A) == "table" then
    return build(A, B)
end

return setmetatable({}, {
    __call = function(_, bridge, shared)
        return build(bridge, shared)
    end,
})
