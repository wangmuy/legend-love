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

    -- **帧像素源与帧 Image 缓存**（godot-map-cache-and-png-atlas Stage A）
    --
    -- pixelSource[tex] = { w=, h=, rgba=<字节串> } —— createFromRGBA 时存入，
    -- 弱键（纹理被 GC 时条目自动消失）。
    -- frameImage[tex]  = Image —— 瓦片缓存合成用，惰性由 frameImageOf 创建。
    -- 两者都在 shared 上，供 map.lua 的缓存消费端跨模块取用。
    if not shared.pixelSource then
        shared.pixelSource = setmetatable({}, { __mode = "k" })
        shared.frameImage = setmetatable({}, { __mode = "k" })
        shared.frameImageOf = function(tex)
            local img = shared.frameImage[tex]
            if img then return img end
            local src = shared.pixelSource[tex]
            if not src then return nil end
            if src.img then
                -- sheet 快路径（createSheetFromFile）已经持有现成 Image，
                -- 直接复用（GPU 读回只做一次）
                shared.frameImage[tex] = src.img
                return src.img
            end
            img = Image:create_from_data(src.w, src.h, false, Image.FORMAT_RGBA8,
                Bridge.toPBA(src.rgba))
            if img == nil then return nil end
            shared.frameImage[tex] = img
            return img
        end
    end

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
    -- 批次状态（模块级，跨帧复用）
    local batchActive = false
    local batchBuf = {}
    local batchCount = 0
    local batchTexIndex = {}
    local batchTexList = {}

    -- ---------------------------------------------------------------------------
    -- 绘制批次（**Godot 侧唯一有效的性能手段**）
    -- ---------------------------------------------------------------------------
    --
    -- ### 为什么必须批处理
    --
    -- 主地图一帧 53 ms 的实测拆分（A/B/C 逐步把东西变空）：
    --
    --     真绘制（4416 次 drawHandle）  38.03 ms
    --     getTile（31905 次）           13.24 ms
    --     其余                           2.04 ms
    --
    -- 而「裸调 4416 次 draw_texture_rect + 复用 Rect2/Color」只要 10.2 ms ——
    -- 也就是说 38 ms 里有 **28 ms 是每次调用的固定开销**：
    -- `Bridge.node()` + 构造函数解析 + `Rect2` 构造 + sol2 参数打包。
    --
    -- 所以唯一出路是**减少跨语言调用次数**，不是优化单次调用。
    --
    -- ### 实现过两版，第一版是负优化（保留教训）
    --
    -- 第一版：Lua 攒 4416 条 → 编码 string → 宿主用 `to_utf8_buffer` 解。
    --
    --     逐次调用 83.82 ms  vs  批处理 105.42 ms   ← **更慢**
    --
    -- 两个错误：
    --   ① `to_utf8_buffer()` 见 0x00 就截断（Godot 的 String 是 NUL 结尾的），
    --      实测 `PackedByteArray([65,0,66]).get_string_from_ascii()` 只回 1 字节。
    --      于是「解码」实际上什么都没解出来，却在错误的路径上空转。
    --   ② 纹理表用 LuaTable 传给宿主，宿主每取一次 `texes[i]` 都是一次跨 VM
    --      调用 —— 光这一项就 37 ms，比批处理省下的还多。
    --
    -- ### 第二版（本实现）的三个关键修正
    --
    --   ① 二进制**走 base64**（纯 ASCII，没有 NUL），宿主用
    --      `Marshalls.base64_to_raw()` 解（C++，37 KB 用 0.9 ms）。
    --   ② 纹理表转成**宿主原生 `Array`**（Variant 序列），宿主索引它零跨 VM 成本。
    --   ③ 缓冲区**复用**（不清 table，只重置计数），少一次 GC 抖动。
    --
    -- 实测（4616 条，37 KB 载荷）：
    --
    --     Lua base64 编码 + 跨 VM 传   7.20 ms
    --     Marshalls.base64_to_raw()    0.91 ms
    --     解码 + draw 4616 次          1.23 ms
    --     ─────────────────────────────────────
    --     合计                         9.34 ms   （vs 逐次 38.03 ms，省 29 ms）
    --
    -- ### 顺序安全（这条不满足就会画出错层）
    --
    -- `endBatch()` 必须**同步**把缓冲交给宿主画完，不能拖到 `_draw()` 末尾 ——
    -- 因为地图批次之后还有 UI 文字（对话框、属性面板），拖后就变成「文字在下、
    -- 瓦片在上」。所以 endBatch 调宿主注入的 `__flush_batch` Callable
    -- （**必须在 Boot.install 之后注入**，install 之前注入会让 install 段错误，
    -- 见 host.gd 的「时间」段）。
    --
    -- @param kind string|nil 批次类型提示（本引擎不区分）
    -- @return boolean 恒 true
    function M.beginBatch(kind)
        local _ = kind
        local flush = Bridge.batchFlush
        if type(flush) ~= "function" then
            -- 宿主没提供批量绘制能力（离线单测 / 极简宿主）→ 走逐次绘制
            return false
        end
        batchActive = true
        batchCount = 0
        -- 不清 table：只重置计数，旧的 string 会被下一次写入覆盖
        batchTexIndex = {}
        batchTexList = {}
        return true
    end

    --- 结束批次：同步交给宿主一次画完
    function M.endBatch()
        if not batchActive then return end
        batchActive = false
        if batchCount == 0 then return end

        local payload = table.concat(batchBuf, "", 1, batchCount)
        batchCount = 0

        -- **捕获模式**（godot-map-cache-and-png-atlas Stage A）：
        -- map.lua 的视口缓存把 shared.batchCapture 指到缓存对象时，本批次的
        -- 绘制清单（payload + 纹理表）交给缓存做 CPU 合成（Image.blend_rect），
        -- 不上屏。绘制清单与直接路线逐条相同 —— 这是缓存像素一致性的根基。
        -- 捕获失败放弃本次（调用方回退），绝不能让渲染链崩。
        -- **_draw() 之外的批次直接丢弃**（godot-map-cache-and-png-atlas 教训）：
        -- update/协程路径的旧式绘制在批处理开启后会走到这里，flush 会在
        -- update 路径调用宿主绘制 → Godot 错误洪水拖垮帧循环。丢弃即可
        -- （这些绘制本来就是冗余的）。
        if shared.drawLoop ~= true then
            batchCount = 0
            batchTexIndex = {}
            batchTexList = {}
            return
        end
        local sink = shared.collectResult
        if type(sink) == "table" then
            sink.payload = payload; sink.texList = batchTexList
            batchTexIndex = {}; batchTexList = {}
            return
        end
        local capture = shared.batchCapture
        if type(capture) == "table" and type(capture.consume) == "function" then
            local ok, err = pcall(capture.consume, capture, payload, batchTexList)
            if not ok then
                shared.batchCapture = nil
                print("[map_cache] consume failed: " .. tostring(err))
            end
            batchTexIndex = {}
            batchTexList = {}
            return
        end

        -- 纹理表转成宿主原生 Array（见上面注释 ②）
        local texArr = Array()
        for i = 1, #batchTexList do
            texArr:append(batchTexList[i])
        end

        Bridge.batchFlush(payload, texArr)
        batchTexIndex = {}
        batchTexList = {}
    end

    --- 当前是否在批次内（render.lua 的文字/矩形要先结束批次以保证顺序）
    function M.isBatching()
        return batchActive
    end

    --- 把一条绘制追加进批次缓冲
    --
    -- 编码（每条 14 字节，小端）：
    --     i16 x, i16 y, u16 w, u16 h, u8 r, u8 g, u8 b, u8 a, u16 texSlot
    --
    -- **x/y 是有符号 16 位（补码）**，w/h 是无符号。
    --
    -- ⚠ 负坐标**不能钳到 0**（真实踩过，2026-11-28）：贴图部分出屏时
    -- `draw_texture_rect(Rect2(-30, y, 64, 64))` 画的是「瓦片右侧露出的一截」，
    -- 钳到 0 后画的是「整个瓦片」—— 可见结果完全不同。表现就是大地图
    -- **左边缘和上边缘**出现一排不该在那里的瓦片（右/下越界不受影响），
    -- 对比 LÖVE 版（无批处理、逐条画）没有。改成补码编码 + 宿主解码成有符号。
    --
    -- 越界上限 32767：屏幕才 1024 宽，合法坐标到不了那里；真越界时
    -- 32767 仍在屏外，等于丢弃，语义与「画到很远处」一致。
    --
    -- @return boolean 恒 true（已入批）
    --- 追加一条绘制（22B/条，Stage B）
    --
    -- 载荷 = 14B 旧格式 + 8B 子区域（u16 sx, sy, sw, sh；无 src → 0xFFFF）。
    -- 22B 旧格式**不再存在**（同一 change 内 Lua/host.gd 两侧同步，无兼容
    -- 窗口 —— host.gd 的解码按 22B stride，见其 _batch_flush 注释）。
    local markDynamic = false
    local dynamicOnly = false
    function M.setDynamicMark(v) markDynamic = (v == true) end
    function M.setDynamicOnly(v) dynamicOnly = (v == true) end
    -- 诊断计数器（tests/probe_anim.gd 读）：本批次实际入批条数。
    -- 用来区分「画了 0 条」与「画了很多条」—— 武功动画看不见时先问这个。
    local drawnCount = 0
    local skippedCount = 0
    function M.debugDrawCount() return drawnCount end
    function M.debugSkipped() return skippedCount end
    function M.debugResetDrawCount() drawnCount, skippedCount = 0, 0 end
    local function batchAppend(tex, x, y, w, h, r, g, b, a, src)
        if dynamicOnly and not markDynamic then
            skippedCount = skippedCount + 1
            return true
        end
        drawnCount = drawnCount + 1
        local slot = batchTexIndex[tex]
        if slot == nil then
            slot = #batchTexList + 1
            batchTexIndex[tex] = slot
            batchTexList[slot] = tex
        end

        if x < -32768 then x = -32768 elseif x > 32767 then x = 32767 end
        if y < -32768 then y = -32768 elseif y > 32767 then y = 32767 end
        if w < 0 then w = 0 elseif w > 65535 then w = 65535 end
        if h < 0 then h = 0 elseif h > 65535 then h = 65535 end

        local sx, sy, sw, sh = 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF
        if type(src) == "table" and src.w and src.h then
            sx = src.x or 0
            sy = src.y or 0
            sw = src.w
            sh = src.h
            if sx < 0 then sx = 0 elseif sx > 65534 then sx = 65534 end
            if sy < 0 then sy = 0 elseif sy > 65534 then sy = 65534 end
            if sw < 0 then sw = 0 elseif sw > 65534 then sw = 65534 end
            if sh < 0 then sh = 0 elseif sh > 65534 then sh = 65534 end
        end

        local slotEnc = slot
        if markDynamic then slotEnc = slot + 32768 end
        batchCount = batchCount + 1
        batchBuf[batchCount] = string.char(
            x % 256, math.floor(x / 256) % 256,
            y % 256, math.floor(y / 256) % 256,
            w % 256, math.floor(w / 256) % 256,
            h % 256, math.floor(h / 256) % 256,
            r, g, b, a,
            slotEnc % 256, math.floor(slotEnc / 256) % 256,
            sx % 256, math.floor(sx / 256) % 256,
            sy % 256, math.floor(sy / 256) % 256,
            sw % 256, math.floor(sw / 256) % 256,
            sh % 256, math.floor(sh / 256) % 256)
        return true
    end


    -- 把 Godot 的 Color 拆成 0-255 的四个整数（供批次编码）
    --
    -- **不能缓存**：批次里的颜色是任意的（染色、alpha 混合），不像
    -- opaqueColor 只有 8 种。但每条只取 4 次属性，远低于一次跨语言绘制的成本。
    -- Color → (r,g,b,a) 0-255 的**反向缓存**
    --
    -- 主地图一帧 4616 次绘制，其中 99% 用的是 `opaqueColor` 预建的那 8 种颜色。
    -- 原实现每次都 `pcall(function() return color.r end)` × 4 ——
    -- 4616 × 4 = **18464 次 pcall/帧**，实测占 17 ms 里的一大块。
    --
    -- 改成：第一次见到某个 Color 就记下它的 RGBA，之后直接查。
    -- 缓存键是 Color 对象本身（userdata，可作 table 键）。
    local rgbaCache = {}

    --- 取颜色的 RGBA（0-255），带缓存
    -- @return r, g, b, a
    local function colorToRGBA(color)
        if color == nil then return 255, 255, 255, 255 end
        local cached = rgbaCache[color]
        if cached ~= nil then
            return cached[1], cached[2], cached[3], cached[4]
        end

        -- 首次：4 次属性读（**不再套 pcall**：Color 是 Godot 原生 userdata，
        -- 属性一定存在；pcall 只是防御，而每帧上万次的防御不值这个价）
        local okR, cr = pcall(function() return color.r end)
        local r = (okR and type(cr) == "number") and math.floor(cr * 255 + 0.5) or 255
        local okG, cg = pcall(function() return color.g end)
        local g = (okG and type(cg) == "number") and math.floor(cg * 255 + 0.5) or 255
        local okB, cb = pcall(function() return color.b end)
        local b = (okB and type(cb) == "number") and math.floor(cb * 255 + 0.5) or 255
        local okA, ca = pcall(function() return color.a end)
        local a = (okA and type(ca) == "number") and math.floor(ca * 255 + 0.5) or 255

        rgbaCache[color] = { r, g, b, a }
        return r, g, b, a
    end

    local function drawTexture(tex, x, y, w, h, color, src)
        if tex == nil then return false end

        -- **_draw() 之外的绘制一律丢弃（契约语义：Godot 反正会丢）**
        --
        -- 为什么必须早退而不是照旧调出去：旧代码仍会真的调
        -- `node:draw_texture_rect`，Godot 每次在控制台打 **6 行**
        -- "Drawing is only allowed inside this node's _draw()" 错误。
        -- 实测（2026-11-27 桌面）：开场剧情的旧式 DrawSMap 调用
        -- （script/jymain.lua:1570 → map.drawScene → drawHandle）走 update
        -- 协程路径，一段开场就 1.7 万次调用 → 12.8 万行错误日志，控制台
        -- I/O 把帧时间拖到 220ms —— 开场从 25s 涨到 121s（全量验证
        -- 「开场剧情能推进到空闲」超时 FAIL 的真凶）。
        --
        -- 画面不受影响：帧回调内的状态绘制每帧本来就完整重画一遍
        -- （这些 update 侧绘制在 Godot 上从来都是画了也被丢弃）。
        --
        -- **不要**在这里 gate beginBatch（update 侧批次会攒到 0 条，
        -- endBatch 自然空操作；若在 beginBatch 上拒绝，RenderBatch 会把
        -- 「不支持」永久缓存，真正要批处理的主地图就再也进不了批次）。
        if shared.drawLoop ~= true then return false end

        -- **区域捕获时，clip 外的精灵连编码都省掉**（武功动画 flag=4 热路径）。
        -- 缓存区域重合成（map.lua 的 capture(clip, ...)）会先 setClip(区域) 再跑
        -- 绘制清单；此前 batchAppend 仍把全图 ~1600 片瓦片逐条 string.char 编码，
        -- 到 consume 才按 clip 丢弃 —— Lua 侧（Godot 是纯 Lua 5.4，无 JIT）
        -- 编码成本 10ms/帧白扔。这里按 clip 求交，完全在区域外的精灵直接不编码；
        -- 跨边界的仍编码，由 consume/cacheBlend 做逐像素裁剪，输出逐位不变。
        --
        -- 注意用 shared.clip（capture 里 setClip 写入）而不是 shared.batchCapture
        -- 是否存在：普通帧 UI 的 Cls 也会设 clip，行为一致（被裁掉的本来就不画）。
        local clip = shared.clip
        if clip ~= nil then
            local cx, cy, cw, ch = clip.x, clip.y, clip.w, clip.h
            if x >= cx + cw or x + w <= cx or y >= cy + ch or y + h <= cy then
                return false
            end
        end

        -- **批次内只编码，不跨语言**（见上方 beginBatch 的性能数据）
        if batchActive then
            local r, g, b, a = colorToRGBA(color)
            return batchAppend(tex, x, y, w, h, r, g, b, a, src)
        end

        local node = Bridge.node()
        if node == nil then return false end

        local rect = newRect2(x, y, w, h)
        if rect == nil then return false end

        -- PNG 图集句柄（Stage B）：src = sheet 内子区域 → region 绘制
        if type(src) == "table" and src.w and src.h then
            local region = newRect2(src.x, src.y, src.w, src.h)
            if region ~= nil then
                node:draw_texture_rect_region(tex, rect, region, color)
                return true
            end
        end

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
        -- **帧像素源**（godot-map-cache-and-png-atlas Stage A）：把解码出的
        -- RGBA 原样留给瓦片缓存做 CPU 合成（Image.blend_rect）。弱键引用
        -- 句柄纹理 —— 纹理被 GC（CleanMemory / 档案重载）时条目自动消失，
        -- 不需要额外的生命周期代码。
        if shared.pixelSource then
            shared.pixelSource[handle.tex] = { w = w, h = h, rgba = rgbaBytes }
        end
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

    --- 直接从文件路径创建纹理（**可选快路径**，Stage B 图集 sheet 用）
    --
    -- **为什么需要**：PNG 图集的 sheet 有 5MB+。走 `EA.file.read` 把字节
    -- 拉进 Lua，会在 Bridge.fromPBA 的 **PBA→Lua string base64 逐段解码
    -- 循环**里耗掉 ~5s（纯 Lua 处理 6.7MB base64 文本，实测 dec.ms=5190）
    -- —— 比 RLE 懒解码还慢。本方法把「读文件 + 解码 + 建纹理」全部留在
    -- Godot 侧（ResourceLoader / Image:load，全 C 路径），Lua 只传路径。
    --
    -- 契约层面是**可选能力**（engine_api.lua 里声明为 optional）：没有它
    -- 的引擎（LÖVE/测试桩）由调用方回退到 read + createFromEncoded。
    --
    -- @param path string 文件路径（相对 res://，与 EA.file.read 同一解析）
    -- @return table|nil handle { w, h, tex }
    function M.createSheetFromFile(path)
        if type(path) ~= "string" or path == "" then return nil end
        local handle = Bridge.textureFromFile(path)
        if not handle then return nil end
        -- **sheet 像素源**（Stage A 瓦片缓存的 CPU 合成需要）：图集句柄的
        -- tex 是整张 sheet 纹理，缓存 consume 按 src 子区域从这张 Image 里
        -- blend。get_image() 把 GPU 纹理读回 CPU —— 每 sheet 只此一次
        -- （弱键缓存），后续 consume 直接复用。
        if shared.pixelSource and handle.tex ~= nil then
            local okImg, img = pcall(function() return handle.tex:get_image() end)
            if okImg and img ~= nil then
                shared.pixelSource[handle.tex] = { w = handle.w, h = handle.h, img = img }
            end
        end
        return handle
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

        return drawTexture(handle.tex, xnew, ynew, handle.w or 0, handle.h or 0, color, handle.src)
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

        return drawTexture(handle.tex, xnew, ynew, handle.w or 0, handle.h or 0, col, handle.src)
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
