# engine-godot —— Godot 4.7 的 EngineAPI 实现

**97 个契约，全部实现。** 与 `engine-love2d` 一一对应，可逐行对照。

## 一句话架构

```
Godot 只做「渲染 + 输入 + 音频 + 文件 + 窗口」的哑终端；
游戏逻辑（framework/ + script/ + 27808 个事件脚本）全部跑在 Lua。
```

```
game/
├── project.godot                ← Godot 项目（res:// = game/）
├── main.tscn / host.gd          ← 宿主：持有节点、_draw、_process、输入泵
├── boot_godot.lua               ← 入口装配（对称于 main.lua 的 4 个转发）
├── run_tests.lua                ← 在 Godot 里跑 LÖVE 的 4380 条测试
└── engine-godot/
    ├── engine_godot.lua         ← 组装 19 个模块
    ├── godot_bridge.lua         ← 原子能力（唯一碰 Godot API 的 Lua 层）
    ├── map_data.lua             ← 地图数据（纯 Lua，从 lib_love 移植）
    └── impl/*.lua               ← 13 个模块
```

## 为什么要 `res:// = game/`

`lua-gdextension` 把 `require` 的路径基准 patch 成 `res://`。而
`framework/config.lua` 必须以 `"framework.config"` 被 require，
所以 `res://` 必须等于 `game/`。LÖVE 的 `main.lua` / `conf.lua` 与本项目共存。

## 跑起来

```bash
# 一次性：装 lua-gdextension（203MB 二进制，不入 git）
#   见 game/addons_install.md

# 桌面运行
godot --path game

# 跑测试（A 方案：复用 LÖVE 的那 4380 条）
godot --headless --path game -- --test
godot --headless --path game -- --test input_manager    # 只跑一个模块

# Android
godot --headless --path game --export-debug "Android" build/jygame.apk
```

## 实测结果（2026-11-25）

| 项 | 桌面 (Windows) | Android (MI MAX 2 / 7.1 / Adreno 506) |
|---|---|---|
| Lua 5.4 执行 | ✔ | ✔ |
| 读 `res://` | ✔ | ✔ |
| 读绝对路径 | ✔ | ✔ `/storage/emulated/0` |
| 写 `user://` | ✔ | ✔ |
| 协程跨帧恢复（3 帧） | ✔ | ✔ |
| `_draw` 渲染 | ✔ | ✔（截图可见） |
| `Boot.install` | ✔ | — |
| 全量测试 | **2169 断言 / 0 失败** | — |
| 与纯 Lua 5.1 对比 | **逐条一致**（2169/0 两边相同） | — |

## 六个 Godot 特有的坑（都踩过，都记在这儿）

### 1. 静态方法/构造函数用 `:` 不是 `.`

```lua
Image:create_from_data(...)        -- ✔
Image.create_from_data(...)        -- ✘ 返回 nil
FileAccess:open(path, flags)       -- ✔
```
sol2 把静态方法绑成「第一个参数是类本身」。`local f = FileAccess.open; f(FileAccess, p, n)`
等价于冒号，也可以。

### 2. `PackedByteArray` 索引 0 起，只能 `set`/`get`

```lua
b:set(0, 255)   -- ✔
b[0] = 255      -- ✘ "Could not set value for key '0'"
```

### 3. 静态方法必须**精确元数**调用

sol2 严格校验参数个数，多传一个就报
`ClassDB::class_call_static: Method expected 2 argument(s), but called with 5`
并返回 nil。**不能**「统一多传几个再试」—— 那不叫兼容。

### 4. Godot 全局类在 `_G` 的 metatable 里，不在 `_G` 真表

```lua
rawget(_G, "Image")   -->  nil       ← 错
Image                 -->  Image     ← 对（经 __index 函数）
```
且 lua-gdextension 给脚本文件装的 `_ENV` 带**严格全局检查**：模块里出现未声明的
全局名会直接抛 `attempt read read to undeclared variable Image`（不是 nil，是硬错误）。

→ `boot_godot.lua` 的 `exportGodotGlobals()` 在入口脚本里把这些名字 `rawset`
进 `_G` 真表，之后任何 chunk 都能用。

### 5. `package.path` 里必须是 `res://` 最前

Lua 自带的 `./?.lua` 会先命中（Godot 的 CWD = 项目目录），于是 chunk 从
**原生文件系统**加载 —— 那种 chunk 的 `_ENV` 没有 Godot 全局，直接崩。
所以 `boot_godot.lua` 把 `res://?.lua` 插到 `package.path` 最前面。

### 6. 从 GDScript 不能直接 `call()` LuaFunction

```gdscript
f.call()        # ✘ Invalid call. Nonexistent function 'install (via call)'
f.call(1, 2)    # ✘ Cannot convert argument 2 from int to StringName
f.callv([1,2])  # ✘ Expected 2 argument(s)
```
唯一可靠方式：**在 Lua 侧求值**。
```gdscript
lua.do_string("return __DISPATCH_CALL('update', _HOST_ARG)")
```

## 设计决策

### present / presentAndWait 是空操作（ADR-GD-3）

LÖVE 版里这两个在 `lib.ShowSurface` 内被 `if inDrawLoop` 拦着，而 9 处调用点
全在 update/协程/enter/exit 回调里 → `inDrawLoop` 恒 false → **现状就是空操作**。
所以 Godot 实现成空函数是**逐帧等价**的，零风险。

### beginBatch 返回 false（与 LÖVE 一致）

Godot 的 `CanvasItem` 在同一 `_draw` 内的连续 `draw_texture_rect` 由
RenderingServer 自动合批，显式 SpriteBatch 反而要处理纹理切换。

### 存档格式与 LÖVE 逐字节一致

`rN.idx`（24 字节 = 6×uint32 分段偏移）+ `rN.grp`（分段二进制）+ `rN.ovr`（文本）。
纯二进制、零引擎依赖 → 两边存档可以直接互拷。

### 路径映射

```
save/  → user://     (可写)
mods/  → user://     (用户自己放)
data/ sound/ pic/ script/  → res://   (随 APK 发)
```

## 已知限制

- **MIDI 不支持**：Godot 无内建合成器。游戏已有 25 首 `.ogg` 预渲染版，
  `playSequence` 的候选顺序 `{.ogg, .mp3, .mid}` 保证 ogg 优先，所以实际不受影响。
- **`res://` 导出后无法枚举**：`listDirectory` 对基础游戏目录返回空表。
  MOD 在 `user://` 所以可枚举。
- **视频不支持**：`playVideo` 返回 `false`（原本 3 处调用都是死代码）。
