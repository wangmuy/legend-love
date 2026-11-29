-- engine_godot.lua
-- Godot 4.7 的 EngineAPI 实现（97 个契约）
--
-- 结构（按模块拆文件，便于并行开发与逐批验证）：
--
--   engine_godot.lua          ← 本文件：组装 + 共享状态
--   godot_bridge.lua          ← 原子能力（唯一碰 Godot API 的地方）
--   map_data.lua              ← 地图数据读写（纯 Lua，从 lib_love 移植）
--   impl/render.lua           ← render(15) + color(2)
--   impl/sprite.lua           ← sprite(8) + font(2)
--   impl/map.lua              ← map(22)
--   impl/input.lua            ← input(11)
--   impl/audio.lua            ← audio(9)
--   impl/file.lua             ← file(12) + script(1)
--   impl/misc.lua             ← dialog(3) + debug(1) + coroutine(1)
--   impl/time.lua             ← time(4)
--   impl/app.lua              ← app(5)
--   impl/system.lua           ← system(1)
--
-- **为什么用 `require(...)(Bridge, shared)` 而不是 loadfile**
--
--   ① lua-gdextension 会 patch package.searchers，让 require 接受
--      "engine-godot.impl.render" 这种点号路径，**并且**给 chunk 的
--      `_ENV` 装上 Godot 的全局类（Image / Color / Rect2 / KEY_UP …）。
--
--   ② 用裸 `loadfile()` 加载的 chunk **没有那些全局**。实测：
--        [string ".\engine-godot/godot_bridge.lua"]:217:
--        attempt read read to undeclared variable Image
--      （sol2 的严格全局检查；do_string 里同样的代码却能看到 Image）
--
--   所以必须走 require。代价是：impl 文件要能被"当函数调用"——
--   各 impl 用双约定形态解决：
--
--       local A, B = ...
--       local function build(Bridge, shared) ... return M end
--       if type(A) == "table" then return build(A, B) end      -- loadfile 形态
--       return setmetatable({}, { __call = function(_, b, s)  -- require 形态
--           return build(b, s)
--       end })
--
--   require 不带 vararg，于是 A 是模块名（字符串）→ 返回可调用的表 →
--   本文件 `require(...)(Bridge, shared)` 命中 __call，正常 build。

--- 装一个 impl 文件
-- @param rel string 点号路径（"engine-godot.impl.render"）
-- @return table 该模块的表
local function loadImpl(rel, Bridge, shared)
    local ok, mod = pcall(require, rel)
    if not ok then
        error(string.format("engine_godot: cannot require %s: %s", rel, tostring(mod)), 0)
    end
    if type(mod) ~= "table" then
        error(string.format("engine_godot: %s must return a table, got %s",
            rel, type(mod)), 0)
    end
    -- 双约定：能被调用就调（require 形态），否则已经是成品（loadfile 形态）
    if type(getmetatable(mod)) == "table" and getmetatable(mod).__call then
        local ok2, built = pcall(mod, Bridge, shared)
        if not ok2 then
            error(string.format("engine_godot: %s build failed: %s", rel, tostring(built)), 0)
        end
        mod = built
    end
    return mod
end

local EA = {}

-- 共享状态：所有 impl 模块通过本表的 shared 交换数据
--
-- 字段清单见 engine-godot/IMPL_CONTRACT.md。新增字段必须先登记到那里，
-- 否则两个模块可能用同名键互相踩。
EA._shared = {
    drawLoop = false,     -- 是否在帧绘制回调内（render.beginFrame/endFrame 维护）
    drawSerial = 0,       -- 帧绘制序号（离屏缓存延迟一帧就绪）
    clip = nil,           -- 当前裁剪区 {x=,y=,w=,h=}
    pictureCache = {},    -- drawPictureFile 的 filename → handle
    mouse = { x = -1, y = -1 },   -- 鼠标位置缓存（input 维护）
    mouseButtons = {},    -- [buttonIndex] = boolean
    touches = {},         -- [index] = {id=,x=,y=}
    musicTemplate = nil,  -- app.setMusicTemplate 写入，audio.playSequence 读
    musicStartOffset = 0,
    runtime = nil,        -- app.install 写入的宿主 runtime 表
    fullscreen = false,
}

-- Bridge 必须**最后** require：它内部惰性取 GODOT 表（编辑器扫描时不报错），
-- 但 engine_godot 自己会在编辑器扫描阶段被 load，所以这里也不能 assert。
local Bridge = require("engine-godot.godot_bridge")
EA._bridge = Bridge

EA.render  = loadImpl("engine-godot.impl.render",  Bridge, EA._shared)
EA.color   = loadImpl("engine-godot.impl.color",   Bridge, EA._shared)
EA.sprite  = loadImpl("engine-godot.impl.sprite",  Bridge, EA._shared)
EA.font    = loadImpl("engine-godot.impl.font",    Bridge, EA._shared)
EA.map     = loadImpl("engine-godot.impl.map",     Bridge, EA._shared)
EA.input   = loadImpl("engine-godot.impl.input",   Bridge, EA._shared)
EA.audio   = loadImpl("engine-godot.impl.audio",   Bridge, EA._shared)
EA.file    = loadImpl("engine-godot.impl.file",    Bridge, EA._shared)
EA.script  = loadImpl("engine-godot.impl.script",  Bridge, EA._shared)
EA.time    = loadImpl("engine-godot.impl.time",    Bridge, EA._shared)
EA.app     = loadImpl("engine-godot.impl.app",     Bridge, EA._shared)
EA.system  = loadImpl("engine-godot.impl.system",  Bridge, EA._shared)

-- misc 一个文件里装 dialog / debug / coroutine 三个模块
-- （都很小，且 dialog 需要读 CC 全局 + EngineAPI.render，放一处便于互相引用）
local misc = loadImpl("engine-godot.impl.misc", Bridge, EA._shared)
EA.misc      = misc
EA.dialog    = misc.dialog    or {}
EA.debug     = misc.debug     or {}
EA.coroutine = misc.coroutine or {}

--- 隐式约定的初始化钩子（契约文件里没声明但会被 framework 调）
function EA.init()
    if EA.sprite and EA.sprite.initSprites then
        EA.sprite.initSprites()
    end
    return true
end

return EA
