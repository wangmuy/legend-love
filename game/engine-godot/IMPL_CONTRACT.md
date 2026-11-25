# engine-godot impl 模块契约（给并行开发的统一接口）

本文件规定 `game/engine-godot/impl/*.lua` 的**模块形态**。所有 impl 文件必须遵守，
否则 `engine_godot.lua` 组装不起来。

## 模块形态

```lua
-- impl/xxx.lua
local A, B = ...               -- 由装配方传入（vararg）

local function build(Bridge, shared)
    local M = {}
    function M.someContract(...) ... end
    return M
end

if type(A) == "table" then return build(A, B) end   -- 约定 A：loadfile(path)(Bridge, shared)
return setmetatable({}, {                            -- 约定 B：require(path) 后 (Bridge, shared)
    __call = function(_, bridge, shared) return build(bridge, shared) end,
})
```

**为什么不能只写 `local Bridge, shared = ...` 再加 `return M`**：
`engine_godot.lua` 走的是约定 B —— `require("engine-godot.impl.xxx")(Bridge, shared)`。
如果文件顶层就 `local Bridge, shared = ...`，require 那一刻没有实参，
Bridge 会是 nil，所有闭包静默捕获 nil：模块加载「成功」，一调就崩，
而且堆栈全指向 impl 内部，极难定位。两种约定都支持才是安全形态。

- 第一个参数 `Bridge`：`engine-godot/godot_bridge.lua` 返回的表
- 第二个参数 `shared`：跨模块共享状态表（`engine_godot.lua` 的 `EA._shared`）
- **不得** `require` 任何 `engine-godot.*` 的其他 impl（避免循环依赖）
- **不得** 直接使用 `love.*` / `lib.*` / `VK_*`
- **不得** 设置任何 `_G` 全局

**已落地的双兼容范本**：`impl/input.lua`、`impl/audio.lua`、`impl/file.lua`、
`impl/script.lua` 都按上面的形态写（判断 vararg → 直接构建，否则返回带
`__call` 的表）。其余 impl 若仍只写 `local Bridge, shared = ...` + `return M`，
在 `engine_godot.lua` 的约定 B 下会**拿不到 Bridge** —— 请照范本补齐。

## Bridge 可用函数（godot_bridge.lua）

```lua
Bridge.node()                     -- 宿主 Node2D
Bridge.width() / Bridge.height()  -- 逻辑像素
Bridge.toPBA(str)                 -- string → PackedByteArray
Bridge.fromPBA(pba)               -- PackedByteArray → string
Bridge.color(c, alpha)            -- number|table → Godot Color
Bridge.colorRGB255(c)             -- → r,g,b (0-255)
Bridge.textureFromRGBA(w,h,bytes) -- → handle{w,h,tex} | nil
Bridge.textureFromEncoded(bytes,hint) -- → handle | nil
Bridge.textureFromFile(path)      -- → handle | nil
Bridge.font(name, size)           -- → FontFile
Bridge.measureText(str,size,name) -- → w,h
Bridge.godotKeyToSDL(gk)          -- → SDL keycode | nil
Bridge.sdlToGodotKey(sdl)         -- → Godot keycode | nil
Bridge.KEYMAP / KEYMAP_REVERSE
```

## shared 表字段

```lua
shared.drawLoop      -- boolean，是否在 _draw() 调用栈内（beginFrame/endFrame 维护）
shared.clip          -- {x=,y=,w=,h=} | nil，当前裁剪区
shared.pictureCache  -- table，drawPictureFile 的 filename → handle 缓存
shared.mouse         -- {x=,y=}，最近一次指针位置（impl/input 维护；查询不可用时的退回值）
shared.mouseButtons  -- table，[button]=bool，注入的鼠标按键状态（宿主查询不可用时的退回值）
shared.touches       -- table，[index]={id=,x=,y=}，当前按住的触摸点（impl/input 维护）
shared.musicTemplate -- string|nil，音乐文件名 printf 模板（**不含扩展名**）
shared.musicStartOffset -- number，id → 模板参数的偏移（游戏实测为 1）
shared.runtime       -- table|nil，宿主能力表（impl/app.install 写入；quit/onError/...）
shared.fullscreen    -- boolean，当前是否全屏（impl/app.toggleFullscreen 维护）
shared.mapSize       -- table，{main={w=,h=}, scene={w=,h=}, battle={w=,h=}}，各地图实际尺寸（impl/map 的 load* 写入）
```

`shared.musicTemplate` / `shared.musicStartOffset` 由 `impl/app.lua` 的
`app.setMusicTemplate` 写入，`impl/audio.lua` 的 `playSequence` 读取。
走 shared 而不是模块间 require，是因为 impl 之间不得互相 require（会成环）。

`shared.mapSize` 由 `impl/map.lua` 的 `loadMain` / `loadScene` / `loadBattle`
写入（数据本体在 `engine-godot/map_data.lua`）。契约 `getSceneSize` /
`getBattleSize` 每次仍回查 map_data 的实际状态，shared 只是给调试面板/日志
这类**不在 map 模块内**的消费者用 —— 它们不该去 require 引擎私有模块。

**新增字段必须先在本文件登记**（避免两个模块用同名键互相踩）。

## Godot Lua 绑定的三个坑（实测）

1. **静态方法/构造函数用 `:` 不是 `.`**
   ```lua
   local img = Image:create_from_data(w,h,false,Image.FORMAT_RGBA8, pba)   -- ✔
   local img = Image.create_from_data(...)                                -- ✘ nil
   ```
2. **PackedByteArray 索引 0 起，只能 set/get**
   ```lua
   b:set(0, 255)   -- ✔
   b[0] = 255      -- ✘ "Could not set value for key '0'"
   ```
3. **绘制只能在 `_draw()` 调用栈内**
   外部调用**不报错、不警告、什么都不画**。`shared.drawLoop` 就是记录这个。
   契约 `render.present` / `presentAndWait` 在 Godot 上是**空操作**（策略 A）。

## 不做的事

- `present` / `presentAndWait` → 空函数（设计决策 ADR-GD-3，见 `openspec` 的 engine-godot 提案）
- `render.beginBatch` → 返回 `false`（与 LÖVE 一致，不做真批处理）
- `input.waitForKey` → 非协程环境下返回 `-1`（不阻塞宿主）
- `audio.playVideo` → 返回 `false`（Godot 无内建视频，且游戏里 3 处调用都是死代码）
