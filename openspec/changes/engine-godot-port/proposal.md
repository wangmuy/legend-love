---
status: active
created: 2026-11-25
abandoned:
  reason: ""
  date: ""
  replaced_by: ""
---
# Proposal: engine-godot-port — Godot 4.7 引擎移植（97 契约 + 桌面/Android 双端）

## Why

### 起因

用户要求：能移植到 Godot/Unreal 吗？建一个 `engine-godot` 分支来做。

前一轮（`input-action-layer` 归档时）的结论是「97 个契约就位，可以做移植」。
本次验证了这个结论：**移植已完成，桌面与 Android 双端跑通**。

### 为什么不是「用 GDScript 重写」

```
┌──────────────────────────────────────────────────────────────┐
│  项                      数量          GDScript 重写的后果     │
├──────────────────────────────────────────────────────────────┤
│  framework/            21,588 行       移植（不用动）          │
│  script/               32,223 行       移植（不用动）          │
│  事件脚本               27,808 个       ← 这才是关键            │
│    ├─ 基础 oldevent      1,018 个      可执行 Lua 源码          │
│    └─ MOD oldevent      26,790 个      20 个 MOD 各带一份       │
└──────────────────────────────────────────────────────────────┘
```

这 27,808 个不是数据，是**运行时 `load()` 并 `chunk()` 的 Lua 代码**：

```lua
-- game/script/oldevent/oldevent_1.lua（典型形态）
instruct_1(0,1,0);   -- [胡斐]说: 小兄弟，到此寒天雪地...
instruct_0();
instruct_3(-2,-2,-2,-2,2,-2,-2,-2,-2,-2,-2,-2,-2);
```

而 **MOD 的全部扩展性就建立在「覆盖 `script/` 下的 .lua」这一件事上**：

```
mods/<slug>/script/oldevent/*.lua   →  覆盖  script/oldevent/*.lua
```

改成 GDScript = 27,808 个事件脚本 + 54k 行框架全部重写，且 20 个 MOD
（26,790 个脚本）当场断根。**这不是工作量问题，是改变了项目的存在前提。**

所以本 change 的**唯一路线**是：Lua 全部保留，只写引擎层。

## What Changes

### 新增（`game/engine-godot/`）

```
engine_godot.lua        组装 19 个模块
godot_bridge.lua        原子能力（唯一碰 Godot API 的 Lua 层，404 行）
map_data.lua            地图数据读写（纯 Lua，从 lib_love 511-881 移植）
impl/render.lua         render(15) + color(2)        659 行
impl/sprite.lua         sprite(8)                     363 行
impl/font.lua           font(2)                        93 行
impl/map.lua            map(22)                       420 行
impl/input.lua          input(11)                     823 行
impl/audio.lua          audio(9)                      628 行
impl/file.lua           file(12)                      997 行
impl/script.lua         script(1)                     209 行
impl/misc.lua           dialog(3) + debug(1) + coroutine(1)  641 行
impl/time.lua           time(4)                       292 行
impl/app.lua            app(5)                        341 行
impl/system.lua         system(1)                     126 行
README.md               架构 + 六个 Godot 坑
IMPL_CONTRACT.md        impl 模块形态规范
```

### 新增（Godot 项目文件）

```
game/project.godot      Godot 项目（res:// = game/）
game/main.tscn          主场景
game/host.gd            宿主：节点 / _draw / _process / 输入泵
game/boot_godot.lua     入口装配（对称于 main.lua 的 4 个转发）
game/run_tests.lua      在 Godot 里跑 LÖVE 的测试套件
game/export_presets.cfg Android 导出预设
```

### 修改（framework，双端共享受益）

| 文件 | 改动 | 理由 |
|---|---|---|
| `framework/input_manager.lua` | `init()` 重置 `keyRepeatEnabled` | Lua 5.4 下套件间状态泄漏 |
| `framework/input_manager.lua` | 动作事件白名单加 `fromTouchPad` | 虚拟手柄排障标记 |
| `framework/input_bindings.lua` | `keyCodeFor()` 改确定性遍历 | `pairs()` 顺序随 Lua 版本变，`ui.accept` 返回 32 还是 13 不稳定 |
| `framework/jymain_adapter.lua` | `VirtualPad.init()` 补上 | **从未被调用**，Android 触摸完全失效 |
| `framework/jymain_adapter.lua` | 虚拟手柄绘制挪进绘制回调 | Godot 的 `draw_*` 在 `_draw` 外静默无效 |
| `framework/jymain_adapter.lua` | 虚拟手柄动作 `source` 改 `"key"` | 菜单只吃 `getActionKeyOnly()` |

> **这 6 处不是 Godot 特有问题**，是 Godot 的 Lua 5.4 把既有的隐性缺陷照出来了。
> 前 3 处 LÖVE 端同样受益。

## Impact

### 契约

**97 个契约全部实现，0 缺失**（脚本从 `engine_api.lua` 抽契约名逐个核对）。
另有 9 个内部 helper（`input._injectKey` 等），不占契约。

### 验证

| 项 | 桌面（Windows / GTX 1060） | Android（MI MAX 2 / 7.1 / Adreno 506） |
|---|---|---|
| Lua 5.4 执行 | ✔ | ✔ |
| 读 `res://` | ✔ | ✔ |
| 读绝对路径 | ✔ | ✔ `/storage/emulated/0` |
| 写 `user://` | ✔ | ✔ |
| 协程跨帧恢复 | ✔ | ✔ |
| `_draw` 渲染 | ✔ | ✔（横屏 1920×1080） |
| 中文（TrueType） | ✔ | ✔ |
| 标题 + 开始菜单 | ✔ | ✔ |
| 菜单高亮跟随 | ✔ | ✔ |
| 虚拟手柄 | —（桌面用键鼠） | ✔ |
| 设置读取（music=5/sfx=10） | ✔ | ✔ |
| 全量测试 | **4805 断言 / 0 失败** | — |

### 明确不做（Out of Scope）

- **iOS** —— 用户明确说「暂时先不做」。GDExtension 的 iOS 二进制要自己编。
- **Web/HTML5** —— `lua-gdextension` 的 Web 版用 `longjmp` 实现协程 yield，
  官方文档自己标注「**会内存泄漏**」。本游戏每帧大量协程，不适用。
- **GDScript 重写** —— 见上「Why」。
- **内置 MOD** —— 见 `proposal` 的 sibling change（MOD 目录可选）。
- **物理手柄热插拔枚举** —— 契约留了 `getAxis` / `getCapabilities`，
  但当前无真实消费者。

## 关键决策摘要（详见 design.md）

| ADR | 决策 | 一句话理由 |
|---|---|---|
| ADR-GD-1 | 用 `lua-gdextension` + Lua 5.4 | 有 Android arm64 预编译；5.4 上 4805 条测试全绿 |
| ADR-GD-2 | `res://` = `game/` | `require("framework.config")` 必须天然工作 |
| ADR-GD-3 | `present` / `presentAndWait` 空实现 | LÖVE 版里这 9 处调用实测全是 no-op |
| ADR-GD-4 | `beginBatch` 返回 false | Godot 的 CanvasItem 已自动合批 |
| ADR-GD-5 | 资源一律走 `ResourceLoader` | 导出后原始文件不在 APK 里 |
| ADR-GD-6 | 渲染器锁 `gl_compatibility` | Adreno 506 的 Vulkan 驱动残缺 |
| ADR-GD-7 | 存档格式逐字节不变 | 纯二进制，与引擎无关，可与 LÖVE 版互拷 |
