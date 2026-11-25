---
status: active
created: 2026-11-25
---
# Design: engine-godot-port

## Context

移植完成后的实际形状（不是设想）：

```
game/
├── project.godot              res:// = game/
├── main.tscn / host.gd        宿主：节点 / _draw / _process / 输入泵
├── boot_godot.lua             入口装配（对称于 main.lua）
├── run_tests.lua              在 Godot 里跑 LÖVE 的测试套件
└── engine-godot/
    ├── engine_godot.lua       组装 19 个模块
    ├── godot_bridge.lua       原子能力层
    ├── map_data.lua           地图数据（纯 Lua）
    └── impl/*.lua             13 个 impl
```

调用链：

```
godot --path game
    │
    ▼
host.gd:_ready
    │  ① 建 LuaState，open_libraries
    │  ② 注入 GODOT 表（host_node / screen_w / screen_h / renderer）
    │  ③ 覆盖 print（加 [lua] 前缀，Android 上进 logcat）
    │  ④ 建 __DISPATCH 分发表
    ▼
boot_godot.lua
    │  ⑤ patchPackagePath()  —— res://?.lua 插到 package.path 最前
    │  ⑥ exportGodotGlobals() —— 把 Godot 全局 rawset 进 _G 真表
    │  ⑦ require("engine-godot.engine_godot")
    ▼
engine_godot.lua
    │  ⑧ require 13 个 impl（双约定：有 __call 就调，否则直接用）
    ▼
framework/boot.lua  →  Boot.install / update / draw
    │
    ▼
framework/ ... →  EngineAPI.*  →  impl/*.lua  →  godot_bridge.lua  →  Godot API
```

## ADR-GD-1：用 lua-gdextension + Lua 5.4

### Context

Godot 里跑 Lua 需要 GDExtension（Lua VM 是 C 写的，绕不过）。候选：

| 方案 | Android arm64 | Lua 版本 | 评价 |
|---|---|---|---|
| `gilzoide/lua-gdextension` | ✔ 官方预编译 | 5.4 / LuaJIT | 有 arm64 `.so`，5.4 版 |
| 自己编 | — | 任意 | NDK 29 已装，但要处理 iOS/Web 交叉编译 |
| LuaJIT 版 | ✔ | LuaJIT 2.1 | 快，但 Web 不支持 |

### Decision

`gilzoide/lua-gdextension` 0.8.2 的 **Lua 5.4** 版。

### Consequences

- ✔ 有 Android arm64 预编译（5.4 MB，ELF64 AArch64，实测在 MI MAX 2 上跑通）
- ✔ 项目 4805 条测试在 5.1 / 5.3 / 5.4 / 5.5 全过，选哪个都行 → 跟着扩展走
- ✔ 自动 patch `require` / `loadfile` / `dofile` 接受 `res://` 前缀
- ✘ **Web 不可用**：它的 Web 版用 `longjmp` 实现协程 yield，官方文档自标「会内存泄漏」
- ✘ 二进制 203 MB 不能入库 → `game/addons_install.md` 写清安装步骤

## ADR-GD-2：`res://` 必须等于 `game/`

### Context

`lua-gdextension` 把 `require` 的路径基准 patch 成 `res://`。而：

```lua
-- game/framework/boot.lua:89
pcall(require, "framework.config")
-- game/script/jymain.lua:13-16
local SpriteAtlas  = require("framework.sprite_atlas")
local FileUtil     = require "lib_file"      -- 裸名，走 require_aliases
```

`require("framework.config")` 必须解析到 `game/framework/config.lua`。

### Decision

`project.godot` 放在 `game/`，而不是 `game/godot/`。

```
game/
├── project.godot      ← Godot 读这个
├── main.lua           ← LÖVE 读这个
├── conf.lua           ← LÖVE 读这个
├── framework/ script/ data/ ...   两端共用
```

### Consequences

- ✔ `require` 天然工作，framework/script/tests **零移动**
- ✔ LÖVE 与 Godot 共用同一份源码
- ✘ LÖVE 的 `main.lua` / `conf.lua` 被打包进 APK（几十 KB，无害）

## ADR-GD-3：`present` / `presentAndWait` 是空实现

### Context

LÖVE 版里这两个的实现是：

```lua
-- engine-love2d/lib_love.lua:217-230
function ShowSurface(flag)
    if inDrawLoop then love.graphics.present() end
end
function ShowSlow(delaytime, flag)
    if inDrawLoop then love.graphics.present() end   -- delaytime 被完全忽略
end
```

`inDrawLoop` 只由 `Boot.draw()` 的 `beginFrame`/`endFrame` 置位。而 9 处调用点：

| 调用点 | 所在回调 | inDrawLoop |
|---|---|---|
| `game_states:399` | `exit` | false |
| `game_states:722` | `update` | false |
| `game_states:912/919` | `enter` | false |
| `war_async:95/223/276` | 协程（update 驱动） | false |
| `jymain_adapter:440/1305` | 协程 | false |

**所以 LÖVE 版里这 9 处调用实际上全是 no-op。**

### Decision

Godot 版实现成空函数，保留形参。

### Alternatives

- **B. 等一帧**（`coroutine.yield("frame")` + scheduler 加分支）——
  能更接近原版 SDL 的"画一半刷屏"节奏，但要给 scheduler 加等待类型，
  且会让 9 处各慢一帧。
- **C. 换契约**（新增 `render.syncFrame()`，9 处调用点改写）——
  语义最清晰，但要改游戏逻辑 + 97 → 98 契约。

### Consequences

- ✔ **与 LÖVE 现状逐帧等价**，零风险
- ✔ 9 处调用点一行都不用改
- ✘ 原版 SDL 的"中途刷屏"视觉效果彻底没有（但那本来就已经没有了）
- **如果实机发现某处需要看到中间画面**（我猜是 `war_async:223` 战斗回合间），
  再针对那 1-2 处单独升级到方案 B

## ADR-GD-4：`beginBatch` 返回 `false`

与 LÖVE 一致。理由补充一条 Godot 侧的：

> Godot 的 `CanvasItem` 在同一 `_draw()` 内的连续 `draw_texture_rect`
> 由 RenderingServer 自动合批；显式 SpriteBatch 反而要处理纹理切换。

## ADR-GD-5：资源一律走 `ResourceLoader`

### Context

导出时 Godot 会把资源全部**导入**：

```
pic/title.png   → .godot/imported/title.png-<hash>.ctex + pic/title.png.import
simsun.ttf      → .godot/imported/simsun.ttf-<hash>.fontdata
sound/x.wav     → sound/x.wav.import
```

**原始文件不在 APK 里**。实测：APK 里 15 个 `.png` 全是 Android 通知图标，
游戏自己的一张都没有。

### Decision

`textureFromFile` / `B.font` / `audio.loadStream` 一律 `ResourceLoader:load()` 优先，
原文件路径兜底（覆盖「用户丢进 `user://` 的裸文件」）。

### Consequences

验证（桌面，导入后）：

```
ResourceLoader:load("res://pic/title.png")   → CompressedTexture2D ✔
ResourceLoader:load("res://simsun.ttf")      → FontFile            ✔
ResourceLoader:load("res://sound/atk00.wav") → AudioStreamWAV      ✔
```

不这么做的话三种症状都不报错：**黑屏 / 中文变方块 / 无声**。

## ADR-GD-6：渲染器锁 `gl_compatibility`

```
W Godot : The vulkan hardware level does not meet the minimum requirement: 1
D Godot : renderingDevice: opengl3 (ProjectSettings)
D Godot : renderer: gl_compatibility (ProjectSettings)
```

Adreno 506 + Android 7.1 的 Vulkan 驱动残缺。锁 `gl_compatibility` 后正常。

## ADR-GD-7：存档格式逐字节不变

存档是三段二进制：

```
rN.idx   24 字节 = 6 × uint32 小端 = 6 段结束偏移
rN.grp   分段二进制
rN.ovr   文本（MOD 字符串覆盖表，可选）
```

实测 LÖVE 版的存档：

```
段1 [0, 836)        836      基础数据（Person/Thing 数值）
段2 [836, 65476)    64640    字符串表
段3 [65476, 117476) 52000    场景数据 S×
段4 [117476, 122684) 5208    事件数据 D×
段5 [122684, 136262) 13578   ？
段6 [136262, 136412) 150     MOD 覆盖/扩展
```

**纯二进制、零引擎依赖** → 两边存档可以**直接互拷**，无需转换器。

差异只在「落在哪」：

```
LÖVE 桌面:  %APPDATA%\LOVE\wangmuy.love2d.jygame\save\
Godot 桌面: %APPDATA%\wangmuy.godot.jygame\save\        ← custom_user_dir_name
```

Android 两端都在 `/data/data/<pkg>/files/`，非 root 打不开 → 需要「导出到 /sdcard」入口（未做）。

## Negative Constraints（本 change 明确不做的事）

| 不做 | 理由 |
|---|---|
| 用 GDScript 重写游戏逻辑 | 27,808 个事件脚本 + MOD 生态会断根 |
| 支持 iOS | 用户明确说暂不做；GDExtension 的 iOS 二进制要自己编 |
| 支持 Web/HTML5 | lua-gdextension 的 Web 版协程用 longjmp，官方自标「会内存泄漏」 |
| 内置任何 MOD | 用户明确要求「可以选择 MOD 目录来加载」 |
| 非协程环境下阻塞等键 | 会冻结 Godot 主线程；`waitForKey` 改为立即返回 -1 |
| 支持 MIDI | Godot 无内建合成器；25 首已预渲染成 .ogg，`{ogg,mp3,mid}` 顺序保证 ogg 优先 |
| 支持视频 | 原本 3 处调用全是死代码；`playVideo` 返回 false |

## Review Checklist

- [ ] 97 契约 0 缺失（脚本核对）
- [ ] `framework/` 的 `love.*` / `VK_*` / `require engine-*` 仍为 0
- [ ] 全量测试 4805 / 0（Lua 5.1 与 5.5）
- [ ] 桌面：标题 → 开始菜单 → 属性 → 主地图 → 场景 → 对话 → 主菜单 全过
- [ ] Android：横屏渲染 + 中文 + 虚拟手柄 + 触摸命中
- [ ] 存档格式与 LÖVE 版逐字节一致
- [ ] 六个 Godot 坑都写进 README
