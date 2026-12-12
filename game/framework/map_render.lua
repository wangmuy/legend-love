-- map_render.lua
-- 等距地图投影 + 瓦片绘制（引擎无关）
--
-- **为什么有这个模块**（port-map-render-native）：
--
-- 原版的地图绘制住在引擎里（`lib_love.lua` 的 `DrawMMap`/`DrawSMap`/`DrawWarMap`），
-- 但它们的 **90% 是纯投影数学**（等距坐标变换 + 可见瓦片循环），
-- 只有 10% 真的碰引擎（贴图上传 / 裁剪 / 清屏）。
--
--   DrawMMap:   79 行，8 行碰引擎
--   DrawSMap:   79 行，8 行碰引擎
--   DrawWarMap: 122 行，12 行碰引擎
--   BuildingSort: 83 行，**0 行**碰引擎
--
-- 引擎不该持有这些 —— 换引擎时不该重写等距投影。
--
-- **状态归属**：`buildList` / `buildNumber`（建筑深度排序结果）
-- 是本模块的**模块内状态**，不是引擎的。原版放在 `lib_love.lua` 全局里，
-- 那是历史遗留（渲染状态和引擎实现写在同一个文件）。
--
-- **负约束**：
--   ✗ 不 require("engine-*")   —— framework 只经 EngineAPI
--   ✗ 不调 love.*              —— 否则等于换了个地方写引擎代码
--   ✗ 不读 JY.* / WAR.*        —— 游戏状态经参数传入
--
-- 但 `CC.*`（地图尺寸）和 `CONFIG.*`（投影常量）**必须读**：
-- 它们是**数据格式的一部分**（`.grp` 里就是按 CC.MWidth/MHeight 排布的），
-- framework 其他模块也这么做（`game_states.lua` 有 31 处 `CC.`）。
-- 抽成契约反而要每个引擎自己定义映射，是多引擎分歧的源头。

local Bit = require("framework.lib_bit")
-- **批处理薄层**（change: port-render-batching）：只调 EngineAPI.render.beginBatch /
-- endBatch，不做任何引擎细节。放在模块顶部静态 require 而不是 draw 时 lazy require ——
-- 它是本模块的**正常依赖**，缺失应当立刻炸（而不是被 pcall(require) 吞成半坏状态，
-- 那样表现是「地图画了但没有任何批次边界」，很难发现）。
local RenderBatch = require("framework.render_batch")

local MapRender = {}

-- ---------------------------------------------------------------------------
-- 依赖
-- ---------------------------------------------------------------------------

--- 取引擎 API（每次动态查，避免测试 stub 后拿到旧引用）
local function api()
    return rawget(_G, "EngineAPI")
end

--- C 语言整除语义（向零截断）
--
-- 原版 mainmap.c 的循环边界是 C 整数除法：`-384/18 = -21`（向零）。
-- Lua 的 `/` 是浮点、`math.floor(-21.33) = -22` —— 差 1 会让循环多覆盖
-- 一整行/一整列 (i1,j1)，把**地图数据里本就存在、但原版循环根本不画的
-- 边缘瓦片**画了出来（实测：河洛客栈左上/左下多余草皮条带，Love 与
-- Godot 同现，因为边界计算在 framework 层）。
local function cdiv(a, b)
    local q = a / b
    if q < 0 then return math.ceil(q) else return math.floor(q) end
end

--- 限制 x 的范围（与 `script/jyconst.lua:limitX` 逐字一致）
-- 复制而非引用：framework 不能调 script 全局（gate STEP F 的硬约束）。
local function limitX(x, minv, maxv)
    if x < minv then return minv end
    if x > maxv then return maxv end
    return x
end

--- 与 `lib_love.lua` 的 `BuildingType` 逐字一致
local function newBuilding()
    return { x = 0, y = 0, num = 0 }
end

-- ---------------------------------------------------------------------------
-- 建筑深度排序（原 lib.BuildingSort，83 行，零引擎调用）
-- ---------------------------------------------------------------------------

-- 排序结果：附近建筑 + 深度顺序。**逐条对应**原版 `buildList`。
-- 容量 2000 与原版一致（`lib_love.lua` 初始化了 2000 个）。
local MAX_BUILDINGS = 2000
local buildList = {}
local buildNumber = 0
for i = 1, MAX_BUILDINGS do
    buildList[i] = newBuilding()
end

--- 建筑深度排序（**逐字搬移** `lib.BuildingSort`）
--
-- 做什么：扫描主角周围的地图，把建筑按深度顺序排进 `buildList`。
-- 主角和船会被**临时写进建筑层**参与同一份排序（这是原版行为，
-- 拆出来单独绘制会导致「走到大山背后整块露出来」，见 `2c8a644` 的回归）。
--
-- @param x, y number 主角地图坐标
-- @param mypic number 主角贴图编号
function MapRender.buildingSort(x, y, mypic)
    -- **开头就清零**：原实现靠 `DrawMMap` 里的 `buildNumber=0` 兜住早退路径，
    -- 但那样「谁调 buildingSort 谁负责清零」是隐式约定。放这里更稳 ——
    -- 任何早退（EngineAPI 缺失 / 地图未加载）都留下 0 而不是上一次的旧值。
    buildNumber = 0

    local EngineAPI = api()
    if not EngineAPI or not EngineAPI.map then return end

    local CONFIG = rawget(_G, "CONFIG") or {}
    local CC = rawget(_G, "CC") or {}
    local mainView = EngineAPI.map._getMainTileView and EngineAPI.map._getMainTileView()
    local function getMainTile(x, y, layer)
        local rows = mainView and mainView[layer + 1]
        local row = rows and rows[y + 1]
        local value = row and row[x + 1]
        if value == nil then
            value = EngineAPI.map.getTile(x, y, layer)
            if rows ~= nil then
                if row == nil then
                    row = {}
                    rows[y + 1] = row
                end
                row[x + 1] = value
            end
        end
        return value
    end
    local rangex=math.floor(math.floor(CONFIG.Width/(2*CONFIG.XScale))/2)+1+CONFIG.MMapAddX
    local rangey=math.floor(math.floor(CONFIG.Height/(2*CONFIG.YScale))/2)+1

    local range=rangex+rangey+CONFIG.MMapAddY

    local bak=getMainTile(x,y,2)
    local bakx=getMainTile(x,y,3)
    local baky=getMainTile(x,y,4)

    -- **范围必须覆盖主角格**（2026-12-12 round 43，用户报「人物有时消失」）
    --
    -- 原来 `limitX(x-range, 1, MWidth-1)` 把范围夹到 [1, MWidth-1] ——
    -- 主角走到 **x=0**（或 x=MWidth、y=0、y=MHeight）时不在范围内 ⇒
    -- 主角格不进 buildList ⇒ 画不出来 ⇒ **人物消失**；
    -- 再走一步回到 1..MWidth-1 又出现 —— 完全对应「有时消失、继续走又出现」。
    --
    -- 修法：范围下界放到 0、上界放到 MWidth-1（两者都与地图数据同尺寸），
    -- 并**显式把主角格并入范围**（哪怕它因为别的边界逻辑落在外面）。
    local function coverRange(v, r, maxv)
        local lo = limitX(v - r, 0, maxv)
        local hi = limitX(v + r, 0, maxv)
        if v < lo then lo = v end
        if v > hi then hi = v end
        return lo, hi
    end
    local xmin, xmax = coverRange(x, range, CC.MWidth - 1)
    local ymin, ymax = coverRange(y, range, CC.MHeight - 1)

    -- 主角/船临时写进建筑层参与深度排序（两条路径共用）
    EngineAPI.map.setTile(x,y,2, Bit.band(mypic * 2, 0xFFFF))
    EngineAPI.map.setTile(x,y,3,x)
    EngineAPI.map.setTile(x,y,4,y)

    -- **GDScript 快路径：引擎自己读地图文件**（2026-12-08）
    --
    -- Lua 版三重循环真机 465ms。让 Lua 拼 CSV 传过来反而更慢（793ms）。
    -- 这一版**只传文件路径 + 视口参数**（约 100 字节），数据由 GDScript
    -- 用 `decode_s16` 直接读三个 .002 文件并按路径缓存 —— **零搬运**。
    do
        local g = rawget(_G, "GODOT")
        local fn = g and g["buildingsort_files"]
        -- Callable 经 lua-gdextension 暴露给 Lua 是 userdata，不是 function
        if (type(fn) == "function" or type(fn) == "userdata") and CC.MMapFile ~= nil then
            -- **主角必须显式传进去**（2026-12-09 用户实测「走大地图主角隐身」）：
            -- GDScript 读的是磁盘上的 .002，看不到上面 setTile 写进内存的主角格。
            -- 不传的话主角不在 buildList 里 → 画不出来 = 隐身。
            -- 传原始 mypic，GDScript 内部按 `pic*2` 换算（与 drawTile 的编号约定一致）。
            local spec = table.concat({
                CC.MMapFile[4], CC.MMapFile[5], CC.MMapFile[3],
                string.format("%d,%d,%d,%d,%d", xmin, xmax, ymin, ymax, CC.MWidth),
                string.format("%d,%d,%d", x, y, mypic or 0),
            }, "|")
            local t0 = EngineAPI.time and EngineAPI.time.getTime and EngineAPI.time.getTime() or 0
            local okc, csv = pcall(fn, spec)
            local dbg = rawget(_G, "__GDB")
            if dbg then
                dbg.n = (dbg.n or 0) + 1
                dbg.ms = (dbg.ms or 0) + ((EngineAPI.time and EngineAPI.time.getTime and EngineAPI.time.getTime() or 0) - t0)
                dbg.ok = tostring(okc)
                dbg.len = (type(csv) == "string") and #csv or -1
            end
            if okc and type(csv) == "string" then
                local n3 = 0
                for vx, vy, vn in csv:gmatch("(%-?%d+),(%-?%d+),(%-?%d+)") do
                    local idxp = n3 + 1
                    if buildList[idxp] == nil then buildList[idxp] = newBuilding() end
                    buildList[idxp].x = tonumber(vx)
                    buildList[idxp].y = tonumber(vy)
                    buildList[idxp].num = tonumber(vn)
                    n3 = n3 + 1
                end
                buildNumber = n3
                EngineAPI.map.setTile(x,y,2,bak)
                EngineAPI.map.setTile(x,y,3,bakx)
                EngineAPI.map.setTile(x,y,4,baky)
                return true
            end
        end
    end

    local tmpBuild=nil

    -- **把单列处理抽成可重复调用的闭包**（2026-12-08 分帧预加载）
    --
    -- 外层 `i`（x 列）循环有状态：`p`（已收集建筑数）与 `buildList` 跨列累积。
    -- 抽成闭包后，`buildingSort` 可以一次跑完（正常绘制路径），
    -- `buildingSortSlice` 也可以每次只跑若干列（小场景预加载路径）。
    local p = 0
    local seenbefore = false
    local colJob = { i = xmin, p = 0, done = false }
    local function sortColumn(i)
        local dy = ymin
        do
            for j=ymin,ymax do
            local ij3 = getMainTile(i,j,3)
            local ij4 = getMainTile(i,j,4)
            -- **主角格无条件纳入**（2026-12-12 round 45）：bx/by 用 0 表示
            -- 「此格无建筑」，而主角站在第 0 列/第 0 行时写入的 x/y 就是 0 ——
            -- 原来会被 `ij3~=0 and ij4~=0` 跳过 ⇒ 主角消失。
            local isPlayerCell = (i == x and j == y)
            if isPlayerCell or (ij3~=0 and ij4~=0) then
                seenbefore = false
                for k=0,p-1 do
                    local idxk = k+1 -- lua starts with 1
                    --Debug("BuildingSort: i=%d, j=%d, k=%d", i,j,k)
                    if buildList[idxk].x == ij3 and buildList[idxk].y == ij4 then
                        seenbefore = true
                        if k==p-1 then break end

                        for m=j-1,dy,-1 do
                            local im3=getMainTile(i,m,3)
                            local im4=getMainTile(i,m,4)
                            if im3~=0 and im4~=0 then
                                if im3~=ij3 or im4~=ij4 then
                                    if im3~=buildList[idxk].x or im4~=buildList[idxk].y then
                                        -- 与原版 mainmap.c:BuildingSort 逐字一致：
                                        --     tmpBuild = Build[p-1];
                                        --     memmove(&Build[k+1], &Build[k], (p-k-1)*sizeof(BuildingType));
                                        --     Build[k] = tmpBuild;
                                        -- 即把 buildList[idxk..p] 这一段整体右旋一位，数组长度不变。
                                        -- 早期移植误写成 table.insert(buildList, idxk+1, tmp)，造成
                                        --   ① 插入点后移一位 → 建筑深度顺序与原版不一致（遮挡错位）
                                        --   ② buildList 被无限拉长（每次排序增长，长跑内存只增不减）
                                        tmpBuild = buildList[p] -- C: Build[p-1]，最后一个有效元素
                                        for t=p, idxk+1, -1 do
                                            buildList[t] = buildList[t-1]
                                        end
                                        buildList[idxk] = tmpBuild
                                    end
                                end
                            end
                        end
                        dy=j+1
                        break
                    end
                end
                if not seenbefore then
                    local idxp = p+1
                    buildList[idxp] = newBuilding()
                    buildList[idxp].x =ij3
                    buildList[idxp].y =ij4
                    buildList[idxp].num =getMainTile(buildList[idxp].x,buildList[idxp].y,2)
                    p=p+1
                end
            end
        end
        end
        colJob.p = p
    end

    -- 正常绘制路径：一次跑完
    for i=xmin,xmax do sortColumn(i) end

    buildNumber=p
    --Debug("BuildingSort: x=%d,y=%d, buildNumber=%d", x, y, buildNumber)

    EngineAPI.map.setTile(x,y,2,bak)
    EngineAPI.map.setTile(x,y,3,bakx)
    EngineAPI.map.setTile(x,y,4,baky)  
end

--- 当前排序出的建筑数量（供 drawMain 遍历）
function MapRender.buildingCount()
    return buildNumber
end

--- 第 i 个建筑条目（1-based）
-- @return table|nil { x=, y=, num= }
function MapRender.buildingAt(i)
    local idx = i + 1
    if idx < 1 or idx > buildNumber then return nil end
    return buildList[idx]
end

-- ---------------------------------------------------------------------------
-- 贴图绘制
-- ---------------------------------------------------------------------------

--- 绘制一格地图贴图（含锚点偏移）
--
-- @param picnum number 容器帧编号（既有代码里的 picid）
-- @param x, y number 屏幕坐标
--
-- **为什么用 `SpriteAtlas.draw` 而不是 `EngineAPI.sprite.draw`**：
--
--   `EngineAPI.sprite.draw` 的实现是 `lib.PicLoadCache` —— **读 picFileCache**，
--   换引擎时仍要重写那套 RLE 解码（这是 C 要消除的东西）。
--
--   `SpriteAtlas.draw` 走 `EngineAPI.sprite.drawHandle(handle, ...)` ——
--   贴图已由 framework 解好并缓存在 handle 里，引擎只负责把 handle 画出来。
--
-- **编号约定实测一致**：
--   `PicLoadCache(fileid, picid)` → 档案 `picFileCache[fileid+1]`，帧 `floor(picid/2)+1`
--   `SpriteAtlas(atlasId, frameId)` → 档案 `atlases[atlasId]`，帧 `floor(frameId/2)+1`
--   所以 `JY_LoadPic(0, picnum, ...)` 等价于 `SpriteAtlas.draw(0, picnum, ...)`
--
-- **flags 语义差异**（唯一风险点，实测已核对）：
--   `PicLoadCache`：black(0x4) / white(0x8) / alpha(0x2) **三者独立**
--   `drawHandle`  ：black/white/alpha **互斥**（0x4 优先，此时 alpha 被忽略）
--   地图绘制只用到 flag=0 和一处 `4+2`（见 drawBattle）：
--   后者黑化且 alpha=255 → 旧 a=255/255=1，新 alpha 忽略（默认 1）→ **像素相同**
--- 绘制指定档案的一帧（`drawTile` 的 archiveId 变体）
--
-- 战斗武功效果用 `drawTileFrom(3, v3, ...)`（特效档案 3），
-- 替身贴图用 `drawTileFrom(v2, v1, ...)`（动态档案编号）。
    -- **spriteAtlas 必须先在这里前向声明**：drawTileFrom 在其定义之前就调用
    -- 它。Lua 的 local 作用域从声明点开始 —— 不先声明的话，这里的
    -- `spriteAtlas()` 会被编译成**全局读**，严格全局模式（jymain_adapter 给
    -- _G 装的元表）下抛 "attempt read read to undeclared variable spriteAtlas"。
    -- 实测（2026-11-28 桌面全量验证）：战斗一画武功效果就每次 +2 条 FATAL。
    local spriteAtlas
    local function drawTileFrom(atlasId, picnum, x, y, flags, alpha)
    local SA = spriteAtlas()
    if not SA then return false end
    return SA.draw(atlasId, picnum, x, y, flags or 0, alpha)
end

--- 绘制一格地图贴图（含锚点偏移）
--
-- @param picnum number 容器帧编号（既有代码里的 picid）
-- @param x, y number 屏幕坐标
-- **`require` 提到模块级**（性能，实测主地图每帧 4416 次调用）
--
-- 原来每次 drawTile 都 `require("framework.sprite_atlas")`：
-- 那是 package.loaded 的一次哈希查找 + 闭包调用，单次 ~0.5 µs，
-- 4416 次 ≈ 2.2 ms/帧 —— 白扔的。
--
-- 惰性初始化而不是顶层 require：sprite_atlas 依赖 EngineAPI（它可能在
-- map_render 被 require 时还没装好），顶层 require 会拿到半初始化的表。
    local _SA = nil
    spriteAtlas = function()
    if _SA == nil then
        local ok, m = pcall(require, "framework.sprite_atlas")
        _SA = ok and m or false
    end
    return _SA or nil
end

-- **绘制坐标偏移**（2026-12-12 round 21-22）
--
-- 用途：带边距的缓存纹理。缓存比屏幕大 (PAD_X, PAD_Y)，里面的内容必须整体
-- 偏移 (PAD_X, PAD_Y) 才能让「屏幕中央那一块」对应到正确的世界位置。
--
-- 默认 0 ⇒ 现有行为逐字节不变（所有既有调用方不受影响）。
--
-- **为什么放在 drawTile 里统一加**：主地图所有精灵（地面/地表/建筑/空中/
-- 事件/主角）都经过这一个入口，改一处即可，不会漏。
local drawPadX, drawPadY = 0, 0

-- **跳过主角绘制**（2026-12-12 round 23）：平移复用时要先重画「无主角的背景」
-- 覆盖旧缓存里那道残影，再单独把主角画到新位置。
local skipPlayer = false

--- 设置绘制偏移（仅供带边距缓存捕获期间使用）
-- @param px, py number 像素偏移，nil/false 恢复 0
function MapRender.setDrawPad(px, py)
    drawPadX, drawPadY = px or 0, py or 0
end

--- 跳过/恢复主角绘制（仅平移复用的背景修补用）
function MapRender.setSkipPlayer(flag)
    skipPlayer = flag == true
end

local function drawTile(picnum, x, y, flags, alpha)
    local SA = spriteAtlas()
    if not SA then return false end
    if drawPadX ~= 0 then x = x + drawPadX end
    if drawPadY ~= 0 then y = y + drawPadY end
    return SA.draw(0, picnum, x, y, flags or 0, alpha)
end

-- ---------------------------------------------------------------------------
-- 主地图绘制（原 lib.DrawMMap，79 行）
-- ---------------------------------------------------------------------------

--- 绘制主地图（**逐字搬移** `lib.DrawMMap`）
--
-- @param x, y number 主角地图坐标
-- @param mypic number 主角贴图编号
--
-- **工程要点**（都是从原实现注释里保留下来的，改动会引入真实回归）：
--
--  ① 建筑层：单次按 `buildingSort` 的顺序绘制。主角/船由 buildingSort
--     临时写进建筑层，和其它建筑一起参与同一份排序，所以绘制次序 = 深度次序
--     （对应原版 mainmap.c:JY_DrawMMap 唯一的一层循环）。
--
--     **禁止**把主角拆出来「最后单独绘制」：那样任何建筑都遮不住主角，
--     走到大山背后会整块露出来（commit 2c8a644 引入过的回归）。
--
--     **禁止**给主角加额外 y 偏移：屏幕位置完全由贴图头的 xoff/yoff 决定，
--     贴图头里已带正确的 yoff（主角帧 15x39，xoff=5 yoff=44），再叠加就错位。
--
--  ② 云层在建筑层之后、解除裁剪之前绘制（天空层，永远在地面/建筑之上）。
function MapRender.drawMain(x, y, mypic)
    local EngineAPI = api()
    if not EngineAPI or not EngineAPI.map or not EngineAPI.render then return end

    local CONFIG = rawget(_G, "CONFIG") or {}
    local CC = rawget(_G, "CC") or {}
    local mainView = EngineAPI.map._getMainTileView and EngineAPI.map._getMainTileView()
    local function getMainTile(x, y, layer)
        local rows = mainView and mainView[layer + 1]
        local row = rows and rows[y + 1]
        local value = row and row[x + 1]
        if value == nil then
            value = EngineAPI.map.getTile(x, y, layer)
            if rows ~= nil then
                if row == nil then
                    row = {}
                    rows[y + 1] = row
                end
                row[x + 1] = value
            end
        end
        return value
    end

    -- 原实现用 love.graphics.getScissor() 取两次（一次存快照、一次算循环范围）。
    -- framework 只需一次 —— 契约返回的就是当前 clip。
    local oldClip = EngineAPI.render.getClip()

    local rect = oldClip or { x = 0, y = 0, w = CONFIG.Width, h = CONFIG.Height }
    if rect.w == nil then rect.w = CONFIG.Width end
    if rect.h == nil then rect.h = CONFIG.Height end

    -- 根据 clip 确定循环参数。提高绘制速度
    local istart = cdiv(rect.x - math.floor(CONFIG.Width / 2), 2 * CONFIG.XScale) - 1 - CONFIG.MMapAddX
    local iend = cdiv(rect.x + rect.w - math.floor(CONFIG.Width / 2), 2 * CONFIG.XScale) + 1 + CONFIG.MMapAddX

    local jstart = cdiv(rect.y - math.floor(CONFIG.Height / 2), 2 * CONFIG.YScale) - 1
    local jend = cdiv(rect.y + rect.h - math.floor(CONFIG.Height / 2), 2 * CONFIG.YScale) + 1

    -- 建筑排序
    MapRender.buildingSort(x, y, mypic)
    EngineAPI.render.fillRect(0, 0, 0, 0, 0)

    -- **批处理包住「瓦片两层 + 建筑层」**（change: port-render-batching）
    --
    -- 为什么只包这三段：它们是同一帧里唯一的「同质大量绘制」——
    -- 实测主地图一帧 **约 2900 次 `sprite.drawHandle`**（复测 2926；480×480 等距地图，
    -- 视野内每格 0/1 两层 + 建筑层）。云层不在里面：它走 `map.drawClouds`，
    -- 是引擎侧的独立子系统（自己管烘焙与漂移），包进来反而会把批次边界
    -- 交给另一个模块决定。
    --
    -- 为什么用 `wrap` 而不是手写 begin/finish：`wrap` 用 pcall 保证
    -- **即使这三段里抛错也会调 finish**。批次状态属于引擎，跨帧泄漏会让
    -- 下一帧的绘制落进上一帧的批次 → 画面错位/闪烁但不报错（比崩溃难查）。
    --
    -- **引擎不支持时零影响**：`wrap` 检测到 begin 返回 false 就**直接执行**
    -- fn，不发 begin/end、不改变任何绘制调用 —— 渲染输出与改造前逐字节一致
    -- （实机截图 md5 已验证）。这就是「批处理是纯优化」的落地方式。
    -- **地形循环热路径优化**（2026-12-11 真机实测 profile）
    --
    -- 实测单次成本：`SA.draw` = 4.7µs、`getTile` = 0.9µs，7848 次调用
    -- ⇒ SA.draw 占 37ms，而 `drawMain` 总共 86.6ms —— **循环体自身占约 43ms**
    -- （坐标计算的 math.floor / 乘加、边界比较、`drawTile` 转发层）。
    --
    -- 这里做三件事，**输出逐字节不变**：
    --   ① `math.floor(j/2)` 每列算一次（原来每格两次）
    --   ② `x1/y1` 的常量部分提到循环外（`XS*(-j1)` 与 `YS*j1` 的分解）
    --   ③ `getMainTile` 的两层查表在列内缓存行引用，`drawTile` 直接调
    --      `SA.draw`（省掉一层闭包转发）
    local XS, YS = CONFIG.XScale, CONFIG.YScale
    local halfW, halfH = math.floor(CONFIG.Width / 2), math.floor(CONFIG.Height / 2)
    local MW, MH = CC.MWidth, CC.MHeight
    local SA = spriteAtlas()
    local jmax = 2 * jend - 2 * jstart + CONFIG.MMapAddY
    -- **屏幕裁剪边界**（2026-12-12 round 50，真机 profile）
    --
    -- 遍历范围是按 **i/j 网格**算的矩形（39×93 = 3627 格），但等距投影下
    -- 屏幕矩形对应的是**菱形** —— 实测只有 2567 格真正可见，
    -- **29% 的格子是白白查表 + 判断**（每格两次 getMainTile）。
    --
    -- 屏幕坐标：x1 = XS*(2i - j%2) + W/2，y1 = YS*(2*floor(j/2) + j%2 + 2*jstart) + H/2
    --   ⇒ y1 **只依赖 j**（整行同高），x1 **只依赖 i 与本行奇偶**。
    -- 所以可以：
    --   ① 整行不可见 ⇒ 直接跳过这一行的内层循环（省掉整行 39 次）
    --   ② 行内按 x1 跳过首尾不可见的格子（每行最多跳 2×(XS/2) 列）
    --
    -- 瓦片是 36×18，判定留一格余量（跨边界的不裁）。
    -- **余量必须够大**：瓦片以 (x1,y1) 为锚点，真实绘制范围还要再减
    -- xoff/yoff（主角帧可达 44）⇒ 余量取 2 格 + 64，覆盖所有锚点偏移。
    -- 实测余量取 2*XS(36) 时中心区出现 4% 缺块 —— 就是这里不够。
    local MARGIN = 64
    local clipX1 = rect.x - 2 * XS - MARGIN
    local clipX2 = rect.x + rect.w + 2 * XS + MARGIN
    local clipY1 = rect.y - 2 * YS - MARGIN
    local clipY2 = rect.y + rect.h + 2 * YS + MARGIN
    RenderBatch.wrap("tile", function()
        for j = 0, jmax do
            local jh = math.floor(j / 2)
            local jpar = j % 2
            local base = jh + jstart
            -- 整行 y1 固定：不可见就整行跳过
            local rowY = YS * (2 * jh + jpar + 2 * jstart) + halfH
            if rowY >= clipY1 and rowY < clipY2 then
            for i = istart, iend do
                local x1 = XS * (2 * i - jpar) + halfW
                if x1 >= clipX1 and x1 < clipX2 then
                local i1 = i + base
                local j1 = -i + base + jpar
                local y1 = rowY
                local gx, gy = x + i1, y + j1
                if gx >= 0 and gx < MW and gy >= 0 and gy < MH then
                    local picnum = getMainTile(gx, gy, 0)
                    if picnum > 0 then
                        SA.draw(0, picnum, x1, y1, 0)
                    end
                    picnum = getMainTile(gx, gy, 1)
                    if picnum > 0 then
                        SA.draw(0, picnum, x1, y1, 0)
                    end
                end
                end
            end
            end
        end

        -- 建筑层（见上方 ① 的说明）
        for i = 0, buildNumber - 1 do
            local idxi = i + 1
            local i1 = buildList[idxi].x - x
            local j1 = buildList[idxi].y - y
            local x1 = CONFIG.XScale * (i1 - j1) + math.floor(CONFIG.Width / 2)
            local y1 = CONFIG.YScale * (i1 + j1) + math.floor(CONFIG.Height / 2)
            local picnum = buildList[idxi].num
            if picnum > 0 then
                drawTile(picnum, x1, y1)
            end
        end
    end)

    -- 云层（见上方 ② 的说明）
    --
    -- `CONFIG.CloudEnabled = 0` 时整层跳过（Android 默认关，见 config.lua 的说明）。
    -- 注意这里只省绘制；`loadClouds` 的 1349ms 在状态 enter 里，
    -- 由 `EngineAPI.map.loadClouds` 自己按同一开关早退。
    if EngineAPI.map.drawClouds and (CONFIG.CloudEnabled ~= 0) then
        EngineAPI.map.drawClouds(x, y)
    end

    -- 恢复裁剪（原实现就是恢复快照；setClip(0,0,0,0) 表示"清除裁剪"）
    if oldClip then
        EngineAPI.render.setClip(oldClip.x, oldClip.y,
                                 oldClip.x + oldClip.w, oldClip.y + oldClip.h)
    else
        EngineAPI.render.setClip(0, 0, 0, 0)
    end
end

-- ---------------------------------------------------------------------------
-- 场景地图绘制（原 lib.DrawSMap，79 行）
-- ---------------------------------------------------------------------------

--- 绘制场景地图（**逐字搬移** `lib.DrawSMap`）
--
-- @param sceneid number 场景编号
-- @param x, y number 场景坐标
-- @param xoff, yoff number 视口偏移
-- @param mypic number 主角贴图编号
--
-- 原实现是**两趟循环**（对应原版 kys_draw.pas 的两层）：
--   ① 只画地面层（GetS level 0）
--   ② 画建筑 / 空中 / 事件贴图 / 主角（level 1..5）
--
-- 分两趟的原因：地面必须先全部铺完，否则相邻格子的建筑会被后画的地面盖住。
-- **不要合并成一趟**（顺序是视觉正确性的一部分）。
function MapRender.drawScene(sceneid, x, y, xoff, yoff, mypic)
    local EngineAPI = api()
    if not EngineAPI or not EngineAPI.map or not EngineAPI.render then return end

    local CONFIG = rawget(_G, "CONFIG") or {}
    local CC = rawget(_G, "CC") or {}

    local sceneSize = EngineAPI.map.getSceneSize and EngineAPI.map.getSceneSize()
                      or { w = CC.SWidth or 64, h = CC.SHeight or 64 }
    local SXMax, SYMax = sceneSize.w or 64, sceneSize.h or 64
    local tileView = EngineAPI.map._getSceneTileView and EngineAPI.map._getSceneTileView(sceneid)
    local eventViews = {}
    local function getSceneTile(x, y, layer)
        local rows = tileView and tileView[layer + 1]
        local row = rows and rows[y + 1]
        return row and row[x + 1] or 0
    end
    local function getEventPic(eventId)
        local view = eventViews[eventId]
        if view == nil and EngineAPI.map._getSceneEventView then
            view = EngineAPI.map._getSceneEventView(sceneid, eventId)
            eventViews[eventId] = view
        end
        return view and view[8] or EngineAPI.map.getSceneEventData(sceneid, eventId, 7)
    end

    local oldClip = EngineAPI.render.getClip()
    local rect = oldClip or { x = 0, y = 0, w = CONFIG.Width, h = CONFIG.Height }
    if rect.w == nil then rect.w = CONFIG.Width end
    if rect.h == nil then rect.h = CONFIG.Height end

    -- 根据 clip 确定循环参数。提高绘制速度
    local istart = cdiv(rect.x - math.floor(CONFIG.Width / 2), 2 * CONFIG.XScale) - 1 - CONFIG.SMapAddX
    local iend = cdiv(rect.x + rect.w - math.floor(CONFIG.Width / 2), 2 * CONFIG.XScale) + 1 + CONFIG.SMapAddX

    local jstart = cdiv(rect.y - math.floor(CONFIG.Height / 2), 2 * CONFIG.YScale) - 1
    local jend = cdiv(rect.y + rect.h - math.floor(CONFIG.Height / 2), 2 * CONFIG.YScale) + 1

    EngineAPI.render.fillRect(0, 0, 0, 0, 0)

    -- 两趟循环包进**一个瓦片批次**（godot-map-cache-and-png-atlas Stage A）：
    -- ① 视口缓存的捕获靠 endBatch → consume 收绘制清单，drawScene 不进
    --    批次就什么都吃不到（实测 SMAP 缓存 diff=597027 px，整屏不一致）；
    -- ② 顺带把 SMAP 稳态从 ~2500 次直绘收敛成 1 次 flush（与 drawMain
    --    同一待遇）。fillRect 在批外（render.fillRect 会先冲批次）。
    -- clip 在批内恒定（两趟循环之间没有 setClip）。
    -- 引擎不支持批处理时 wrap 直接执行 fn，渲染输出逐字节不变。
    RenderBatch.wrap("tile", function()
    -- ① 地面层
    for j = 0, 2 * jend - 2 * jstart + CONFIG.SMapAddY do
        for i = istart, iend do
            local i1 = i + math.floor(j / 2) + jstart
            local j1 = -i + math.floor(j / 2) + j % 2 + jstart

            local x1 = CONFIG.XScale * (i1 - j1) + math.floor(CONFIG.Width / 2)
            local y1 = CONFIG.YScale * (i1 + j1) + math.floor(CONFIG.Height / 2)

            local xx = x + i1 + xoff
            local yy = y + j1 + yoff

            if (xx >= 0) and (xx < SXMax) and (yy >= 0) and (yy < SYMax) then
                local d0 = getSceneTile(xx, yy, 0)
                if d0 > 0 then
                    drawTile(d0, x1, y1)
                end
            end
        end
    end

    -- ② 建筑 / 空中 / 事件 / 主角
    for j = 0, 2 * jend - 2 * jstart + CONFIG.SMapAddY do
        for i = istart, iend do
            local i1 = i + math.floor(j / 2) + jstart
            local j1 = -i + math.floor(j / 2) + j % 2 + jstart

            local x1 = CONFIG.XScale * (i1 - j1) + math.floor(CONFIG.Width / 2)
            local y1 = CONFIG.YScale * (i1 + j1) + math.floor(CONFIG.Height / 2)

            local xx = x + i1 + xoff
            local yy = y + j1 + yoff

            if (xx >= 0) and (xx < SXMax) and (yy >= 0) and (yy < SYMax) then
                local d1 = getSceneTile(xx, yy, 1)
                local d2 = getSceneTile(xx, yy, 2)
                local d3 = getSceneTile(xx, yy, 3)
                local d4 = getSceneTile(xx, yy, 4)
                local d5 = getSceneTile(xx, yy, 5)

                if d1 > 0 then
                    drawTile(d1, x1, y1 - d4)          -- 建筑
                end
                if d2 > 0 then
                    drawTile(d2, x1, y1 - d5)          -- 空中
                end
                if d3 >= 0 then                        -- 事件
                    local picnum = getEventPic(d3)
                    if picnum > 0 then
                        drawTile(picnum, x1, y1 - d4)
                    end
                end

                if (i1 == -xoff) and (j1 == -yoff) then     -- 主角
                    if not skipPlayer then
                        drawTile(mypic * 2, x1, y1 - d4)
                    end
                end
            end
        end
    end

    end)  -- RenderBatch.wrap("tile")

    if oldClip then
        EngineAPI.render.setClip(oldClip.x, oldClip.y,
                                 oldClip.x + oldClip.w, oldClip.y + oldClip.h)
    else
        EngineAPI.render.setClip(0, 0, 0, 0)
    end
end

-- ---------------------------------------------------------------------------
-- 战斗地图绘制（原 lib.DrawWarMap，122 行，三个地图里最复杂）
-- ---------------------------------------------------------------------------

--- 绘制战斗地图（**逐字搬移** `lib.DrawWarMap`）
--
-- @param flag number 绘制模式：
--   0 = 常规（地面 + 建筑 + 人）
--   1 = 移动范围（+ 高亮格）
--   2 = 攻击范围（+ 高亮格，不同颜色）
--   3 = 命中反馈（血/内力的「变黑」效果）
--   4 = 武功效果（`v3` 是特效帧，`v1`/`v2` 是替身贴图 archive/id）
--   5 = 特殊（与 0 同路的常规显示）
-- @param x, y number 视口中心（战斗地图坐标）
-- @param v1, v2, v3 number 依 flag 语义不同（见上）
--
-- **为什么 flag=3 分支的 `4+2` 值得单独记一笔**：
--   `JY_LoadPic(0, pic, x1, y1, 4+2, 255)` = 「变黑 + alpha 255」。
--   旧实现（`PicLoadCache`）里 black(0x4) 和 alpha(0x2) **独立**判断
--   → a = 255/255 = 1；新实现（`drawHandle`）里 black 优先、alpha 忽略
--   → 默认 a = 1。**两者像素结果相同**，所以迁移后不会变。
-- dynOnly 的格子筛选缓存：{ key = "x:y", n = 全表条数, cells = 动态格列表 }
-- 每次 drawBattlePart 调用都可能重进，按 key 命中直接复用。
local dynOnlyCells

local function drawBattlePart(flag, x, y, v1, v2, v3, part, band, dynOnly)
    local EngineAPI = api()
    if not EngineAPI or not EngineAPI.map or not EngineAPI.render then return end

    local CONFIG = rawget(_G, "CONFIG") or {}

    local battleSize = EngineAPI.map.getBattleSize and EngineAPI.map.getBattleSize()
                       or { w = 64, h = 64 }
    local WarXMax, WarYMax = battleSize.w or 64, battleSize.h or 64
    local battleView = EngineAPI.map._getBattleTileView and EngineAPI.map._getBattleTileView()
    local function getBattleTile(x, y, layer)
        local rows = battleView and battleView[layer + 1]
        local row = rows and rows[y + 1]
        local value = row and row[x + 1]
        if value == nil then value = EngineAPI.map.getBattleTile(x, y, layer) end
        return value
    end

    -- **循环范围按整屏算，不读 scissor 裁剪区**（2026-12-05 定位的
    -- 「出招后人物和特效全消失」根因）
    --
    -- 原版 mainmap.c:JY_DrawWarMap 用的是 `g_Surface->clip_rect` —— 那是
    -- **整个 Surface 的尺寸**（恒等于屏幕），不是渲染裁剪区。
    --
    -- 我们原来写成 `EngineAPI.render.getClip()`，而它返回的是 **scissor**。
    -- 两者语义完全不同：
    --   · Surface clip_rect = 画布有多大 → 决定遍历哪些格子
    --   · scissor          = 只允许往这块区域画 → 决定哪些像素能落地
    --
    -- `War_ShowFight` 的 fastdraw 模式**每帧**把 scissor 设成「新旧替身帧
    -- 的差异小矩形」（实测 479,335 42x48），于是遍历范围被缩到那一小块 ——
    -- 除行动者外的人和地面全都不在循环里，画面看起来「人都消失了」。
    --
    -- 改回整屏范围：遍历全部格子，由 scissor 负责最终裁剪（与原版一致：
    -- 原版也是画全部格子，再由 SDL 的 set_clip_rect 截断）。
    local rect = { x = 0, y = 0, w = CONFIG.Width, h = CONFIG.Height }

    -- 根据 clip 确定循环参数。提高绘制速度
    local istart = cdiv(rect.x - math.floor(CONFIG.Width / 2), 2 * CONFIG.XScale) - 1 - CONFIG.WMapAddX
    local iend = cdiv(rect.x + rect.w - math.floor(CONFIG.Width / 2), 2 * CONFIG.XScale) + 1 + CONFIG.WMapAddX

    local jstart = cdiv(rect.y - math.floor(CONFIG.Height / 2), 2 * CONFIG.YScale) - 1
    local jend = cdiv(rect.y + rect.h - math.floor(CONFIG.Height / 2), 2 * CONFIG.YScale) + 1

    if part ~= "overlay" then
        EngineAPI.render.fillRect(0, 0, 0, 0, 0)
    end

    -- 三个循环包进**一个瓦片批次**（2026-11-28，战斗 11.9fps → 修）：
    -- drawBattle 此前未批处理，Godot 上每瓦片一次独立 draw_texture_rect
    -- （战斗帧 ~4400 个 canvas item）→ frame=83ms（实测 fps=11.9，用户对比
    -- LÖVE 报「战斗不流畅」）。批内顺序即绘制顺序，移动范围高亮的 alpha
    -- 混合同样成立。clip 在批内恒定（三个循环之间无 setClip）。
    -- 引擎不支持批处理时 wrap 直接执行 fn，渲染输出逐字节不变。
    RenderBatch.wrap("tile", function()
    -- 绘战斗地面
    if part ~= "overlay" then
    for j = 0, 2 * jend - 2 * jstart + CONFIG.WMapAddY do
        for i = istart, iend do
            local i1 = i + math.floor(j / 2) + jstart
            local j1 = -i + math.floor(j / 2) + j % 2 + jstart

            local x1 = CONFIG.XScale * (i1 - j1) + math.floor(CONFIG.Width / 2)
            local y1 = CONFIG.YScale * (i1 + j1) + math.floor(CONFIG.Height / 2)
            local xx = x + i1
            local yy = y + j1
            if (xx >= 0) and (xx < WarXMax) and (yy >= 0) and (yy < WarYMax) then
                local num = getBattleTile(xx, yy, 0)
                if num > 0 then
                    drawTile(num, x1, y1)       -- 地面
                end
            end
        end
    end
    end

    -- 移动/攻击范围（flag 1/2）：只画「可走格」(level 3 < 128)
    if part ~= "ground" then
    if (flag == 1) or (flag == 2) then
        if EngineAPI.debug and EngineAPI.debug.log then
            EngineAPI.debug.log(string.format(
                "DrawWarMap: flag=%d, drawing move range", flag))
        end
        for j = 0, 2 * jend - 2 * jstart + CONFIG.WMapAddY do
            for i = istart, iend do
                local i1 = i + math.floor(j / 2) + jstart
                local j1 = -i + math.floor(j / 2) + j % 2 + jstart

                local x1 = CONFIG.XScale * (i1 - j1) + math.floor(CONFIG.Width / 2)
                local y1 = CONFIG.YScale * (i1 + j1) + math.floor(CONFIG.Height / 2)
                local xx = x + i1
                local yy = y + j1
                if (xx >= 0) and (xx < WarXMax) and (yy >= 0) and (yy < WarYMax) then
                    if getBattleTile(xx, yy, 3) < 128 then
                        local showflag
                        if flag == 1 then
                            showflag = 2 + 4
                        else
                            showflag = 2 + 8
                        end

                        -- **picnum=0 是有意的**：高亮格不是贴图，是引擎的
                        -- 「纯色块」绘制路径（drawHandle 收到 picnum=0 →
                        -- SpriteAtlas 取不到 handle → 不画）。
                        -- 原实现靠 PicLoadCache 的 flag 位来画色块，这里必须由
                        -- 引擎侧另行处理（见 drawBattleRange 契约说明）。
                        if (xx == v1) and (yy == v2) then
                            drawTile(0, x1, y1, showflag, 128)
                        else
                            drawTile(0, x1, y1, showflag, 64)
                        end
                    end
                end
            end
        end
    end

    local function markDyn(v)
        local sp = EngineAPI.sprite
        if sp and sp.setDynamicMark then sp.setDynamicMark(v) end
    end
    -- 绘战斗建筑和人
    local function drawBattleCell(xx, yy, x1, y1, cell)
        local num = cell and cell.building or getBattleTile(xx, yy, 1)
        if num > 0 then
            drawTile(num, x1, y1)
        end

        -- **行动者格（武功动画替身）走独立分支，不受 `num >= 0` 约束**。
        --
        -- 原版（mainmap.c:JY_DrawWarMap）是：
        --     if (d1>0) 画建筑
        --     if (d2>=0) { ... }            // 战斗人
        --     if ((i1==-xoff)&&(j1==-yoff)) JY_LoadPic(0,Mypic*2,...)
        -- 主角替身绘制在 `d2>=0` **之外**，只要坐标对上就画。
        --
        -- 我们原来把它塞在 `if num >= 0` 里面 —— 而动画期间行动者格的
        -- 层2/5 可能被清成 -1（动作结算 ClearWarMap(2,-1)/ClearWarMap(5,-1)），
        -- 于是 `num >= 0` 为假 → 替身永远不画 → **武功动画看不见**
        -- （真机实测：动态精灵入批 0 条）。
        if flag == 4 and (xx == x) and (yy == y) then
            markDyn(true)
            if v2 == 0 then
                local pic4 = cell and cell.picture or getBattleTile(xx, yy, 5)
                if pic4 >= 0 then drawTile(pic4, x1, y1) end
            else
                -- 替身贴图：archive=v2, frameId=v1
                drawTileFrom(v2, v1, x1, y1)
            end
            markDyn(false)
        else
            num = cell and cell.fighter or getBattleTile(xx, yy, 2)
            if num >= 0 then
                local pic = cell and cell.picture or getBattleTile(xx, yy, 5)
                if pic >= 0 then
                    if flag == 0 or flag == 1 or flag == 2 or flag == 5 then
                        -- 人物常规显示
                        drawTile(pic, x1, y1)
                    elseif flag == 3 then
                        local hit = cell and cell.effect or getBattleTile(xx, yy, 4)
                        if hit > 1 then    -- 命中
                            drawTile(pic, x1, y1, 4 + 2, 255)              -- 变黑
                        else
                            drawTile(pic, x1, y1)
                        end
                    elseif flag == 4 then
                        -- **`flag==4` 时非行动者格也要画**（原版 mainmap.c:
                        -- JY_DrawWarMap 的 `case 4:` 有 else 分支：
                        -- `else JY_LoadPic(0,pic,x1,y1,0,0)`）。
                        --
                        -- 漏掉这条的后果：出招动画期间**除行动者外的所有角色
                        -- 全部消失**（用户实测「开始攻击时人物消失，出招看不到」）。
                        -- 原版语义：替身帧只替换行动者自己那张图，其他人照常显示。
                        markDyn(true)
                        drawTile(pic, x1, y1)
                        markDyn(false)
                    end
                end
            end
        end

        if flag == 4 and v3 >= 0 then       -- 武功效果
            local effect = cell and cell.effect or getBattleTile(xx, yy, 4)
            -- **`1 <= effect <= 3` 才是特效格**（层 4 平时存地势高度，典型值 70）。
            -- 用 `effect > 0` 会在整屏 3364 格上各画一次特效 —— 真机每帧多花
            -- 10~20ms（见 drawBattlePart 里 isDyn 的同款注释）。
            if effect > 0 and effect <= 3 then
                markDyn(true)
                drawTileFrom(3, v3, x1, y1)
                markDyn(false)
            end
        end
    end

    if part == "overlay" and EngineAPI.map.getBattleDrawCells then
        -- **dynOnly 时先把动态格挑出来，只遍历它们**（2026-12-06 真机性能）
        --
        -- 武功动画每帧要重画「动态格」（行动者 + 特效格，通常 2~4 个），
        -- 但原来是对 `getBattleDrawCells()` 的**全部 ~3300 条**逐条跑完
        -- 整套投影/可见性判断再把 99.9% 过滤掉。这些格子集合在动画期间
        -- 是稳定的（同一场战斗），每帧重算纯属浪费。
        --
        -- 真机实测（MI MAX 2，出招动画期间）：TIME_PROCESS 峰值 409ms，
        -- p90 = 22.3ms → fps 37（p50 已是 16.6ms/60fps）。
        -- 挑一次缓存起来后，这个循环只剩个位数迭代。
        local cellsToDraw = EngineAPI.map.getBattleDrawCells()
        if dynOnly then
            local key = tostring(x) .. ":" .. tostring(y)
            local cached = dynOnlyCells
            if cached == nil or cached.key ~= key or cached.n ~= #cellsToDraw then
                local sel = {}
                -- **筛选判据必须与 visible/isDyn 完全一致**：层 4 平时存地势
                -- 高度（典型值 70），`> 0` 会把 3364 个静态格全塞进"动态格"，
                -- 缓存形同虚设。真正的特效格只有 1/2/3。
                for _, cell in ipairs(cellsToDraw) do
                    local e4 = EngineAPI.map.getBattleTile(cell.x, cell.y, 4) or 0
                    -- **三条件缺一不可**（2026-12-07 回归修复）：
                    -- ① 行动者格（替身）
                    -- ② 特效格（1..3，层 4 平时存地势高度）
                    -- ③ **其他有人物的格** —— 他们在 drawBattleCell 里同样走了
                    --    `markDyn(true)`（原版 case 4 的 else 分支），会被
                    --    buildAnimSplit 排除出 under/over；若这里不选进来，
                    --    dynOnly 那趟就不会画他们 ⇒ 「只有攻防双方显示，
                    --    其他参战者全部消失」。
                    if (cell.x == x and cell.y == y)
                        or (e4 > 0 and e4 <= 3)
                        or ((cell.effect or 0) > 0 and (cell.effect or 0) <= 3)
                        or (cell.fighter >= 0 and cell.picture >= 0) then
                        sel[#sel + 1] = cell
                    end
                end
                cached = { key = key, n = #cellsToDraw, cells = sel }
                dynOnlyCells = cached
            end
            cellsToDraw = cached.cells
        end
        for _, cell in ipairs(cellsToDraw) do
            local xx, yy = cell.x, cell.y
            local dx = xx - x
            local dy = yy - y
            local depth = dx + dy
            local i = (dx - dy + depth % 2) / 2
            -- **行动者格必须始终可见**（武功动画的替身帧）：
            -- `WarSetPerson` 把行动者写进层2/5，但动画期间行动者格的
            -- `fighter/picture` 可能被清成 -1（动作结算会 ClearWarMap(2/5)），
            -- 而原版是「主角替身独立于 fighter 判断绘制」（mainmap.c 的
            -- `if ((i1==-xoff)&&(j1==-yoff)) JY_LoadPic(0,Mypic*2,...)`
            -- 在 `d2>0` 之外）。照搬原版：`flag==4` 且是行动者格 → 可见。
            local isActorCell = (flag == 4) and (xx == x) and (yy == y)
            -- **特效格判据必须是 `1 <= effect <= 3`**（层 4 平时存地势高度，
            -- 典型值 70 —— 用 `effect > 0` 会放行整屏 3364 格，每格都要跑完
            -- 整套投影/可见性判断才在下游被 dynOnly 滤掉，白扔 CPU）。
            -- 真机实测：出招动画期间 prim 仅 24，帧时间却 21~33ms。
            local eff = cell.effect or 0
            local visible = isActorCell
                or cell.building > 0
                or (cell.fighter >= 0 and cell.picture >= 0)
                or (flag == 4 and v3 >= 0 and eff > 0 and eff <= 3)
            -- **按深度带分层**（武功动画缓存）：band = {dmin, dmax}（相对深度）。
            -- cells 已按 (x+y, x-y) 排序，深度带是**连续的一段**，所以
            -- 「后层 / 动态层 / 前层」三段拼起来 == 原版的一次绘制顺序 →
            -- 逐像素一致。按**屏幕区域**切会破坏深度交错（区域外的格子本该
            -- 夹在区域内的两格之间），这是之前像素 diff 的根因。
            if band then
                local d = dx + dy
                if d < band[1] or d > band[2] then visible = false end
            end
            if dynOnly and visible then
                -- **`isDyn` 必须与 `markDyn` 的标记范围完全一致**（2026-12-06 定位）。
                --
                -- 「动态格」在两条路径上都用：`buildAnimSplit` 把被标记的记录
                -- 排除出 under/over 烘焙（`dyn` 数组），`dynOnly` 这一路只重画
                -- 被标记的记录。**两边判据不一致 = 记录两头都丢**。
                --
                -- 实测（4 人战斗）：`flag==4` 时行动者格和其余 3 个人物格都被
                -- `markDyn(true)` 标记 → `buildAnimSplit` 得到 `dyn=4`，这四个格
                -- 都进不了 under/over；而这里 `isDyn` 只认 `(xx==x and yy==y)`
                -- 和特效格 → 其余 3 人被过滤。
                -- 结果：**只有进攻方（和被标记的受击格）还在画，其他参战者全部
                -- 消失** —— 正是用户报的现象。
                --
                -- 统一判据：行动者格 / 特效格 / 以及 `flag==4` 下所有有人物贴图
                -- 的格（它们在 drawBattleCell 里都走了 `markDyn(true)`）。
                -- **特效格判据必须是 `1 <= effect <= 3`，不能是 `effect > 0`**
                -- （2026-12-06 真机定位，出招动画 p90 22.3ms 的根因）。
                --
                -- 层 4 平时存的是**地势高度**（实测整图 3958 格里 3364 格 > 0，
                -- 典型值 70），只有 `War_FightSelectType*` 在招式判定时把它改写成
                -- 命中标记 1（点在范围内）/2（命中扣血）/3（扣内力）。
                -- 用 `effect > 0` 判断"是否要画特效"，等于在**整屏 3364 格**上
                -- 各画一次特效 —— 每格一次跨语言 batchAppend，真机每帧多花
                -- 10~20ms，正好把 p90 顶到 22ms（p50 本来就是 16.6ms/60fps）。
                --
                -- 二分实测：临时跳过这段动态补画 → fps 从 50 回到 60、无尖峰。
                local eff = cell.effect or 0
                local isEffectCell = eff > 0 and eff <= 3
                local isDyn = (xx == x and yy == y)
                    or (flag == 4 and v3 >= 0 and isEffectCell)
                    or (flag == 4 and cell.fighter >= 0 and cell.picture >= 0)
                if not isDyn then visible = false end
            end
            if visible and depth >= 2 * jstart and depth <= 2 * jend + CONFIG.WMapAddY
                and i >= istart and i <= iend then
                local x1 = CONFIG.XScale * (dx - dy) + math.floor(CONFIG.Width / 2)
                local y1 = CONFIG.YScale * depth + math.floor(CONFIG.Height / 2)
                drawBattleCell(xx, yy, x1, y1, cell)
            end
        end
    else
        for j = 0, 2 * jend - 2 * jstart + CONFIG.WMapAddY do
            for i = istart, iend do
                local i1 = i + math.floor(j / 2) + jstart
                local j1 = -i + math.floor(j / 2) + j % 2 + jstart

                local x1 = CONFIG.XScale * (i1 - j1) + math.floor(CONFIG.Width / 2)
                local y1 = CONFIG.YScale * (i1 + j1) + math.floor(CONFIG.Height / 2)
                local xx = x + i1
                local yy = y + j1
                if (xx >= 0) and (xx < WarXMax) and (yy >= 0) and (yy < WarYMax) then
                    drawBattleCell(xx, yy, x1, y1)
                end
            end
        end
    end
    end
    end)  -- RenderBatch.wrap("tile")
end

function MapRender.drawBattle(flag, x, y, v1, v2, v3)
    drawBattlePart(flag, x, y, v1, v2, v3, "all")
end

function MapRender.drawBattleGround(x, y)
    drawBattlePart(0, x, y, 0, 0, -1, "ground")
end

function MapRender.drawBattleOverlay(flag, x, y, v1, v2, v3, band, dynOnly)
    drawBattlePart(flag, x, y, v1, v2, v3, "overlay", band, dynOnly)
end

--- 重置排序状态（测试用）
function MapRender.reset()
    buildNumber = 0
end

return MapRender
