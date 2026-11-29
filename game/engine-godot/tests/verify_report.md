# Godot 4.7 桌面版游戏内容验证报告

- **仓库 / 分支**：`E:\github\legend-love` / `engine-godot`
- **Godot**：4.7.2 stable mono（`Godot_v4.7.2-stable_mono_win64_console.exe`）
- **渲染后端**：`gl_compatibility`（OpenGL 3.3），驱动 NVIDIA 560.94
- **硬件**：AMD Ryzen 5 5600 / NVIDIA GeForce GTX 1060 6GB / Windows
- **窗口**：1024×768（`project.godot` 的 viewport 尺寸），vsync 开
- **验证脚本**：`game/verify_desktop.gd` + `game/verify_desktop.tscn`（保留，供回归）
- **截图目录**：`game/engine-godot/verify_shots/`（18 张，`.gitignore` 已忽略该目录）
- **未 commit**

运行方式：

```bash
cd /e/github/legend-love/game
GODOT=/e/godot/Godot_v4.7.2-stable_mono_win64_console.exe

# 完整验证（窗口模式，会生成截图；约 6–8 分钟）
$GODOT --path . --main-scene res://engine-godot/tests/verify_desktop.tscn
# 只测逻辑（跳过截图）
$GODOT --headless --path . --main-scene res://engine-godot/tests/verify_desktop.tscn
# 辅助模式
$GODOT --path . --main-scene res://engine-godot/tests/verify_desktop.tscn -- --quick      # 90 帧后退出，用来隔离「退出时段错误」
$GODOT --path . --main-scene res://engine-godot/tests/verify_desktop.tscn -- --talkdiag   # 只跑到「对 NPC 按空格」，打印全部中间量
```

> 结果全部以 `*[VERIFY]*` 前缀打到控制台，末尾有 `断言 PASS=.. FAIL=..` 汇总行。
> **退出码恒为 139（段错误）**，见「发现的问题 #1」，这是引擎侧缺陷，不是验证失败。

---

## 1. 八个场景的验证结果

| # | 场景 | 状态 | 到达方式 | 截图 | 关键断言（实测值） |
|---|---|---|---|---|---|
| 1 | 标题 + 开始菜单 | ✅ PASS | 启动即可 | `01_start_menu.png`<br>`01b_start_menu_item2.png` | `JY.Status==0`；菜单 4 项 `[重新开始][载入进度][设置][离开游戏]`；高亮 `current=1`；按 ↓ → `current=2`，按 ↑ → 回 1（**高亮跟随**）。非黑像素 2.4%（标题画面本来就大面积纯黑） |
| 2 | 人物属性生成 | ✅ PASS | Enter 选「重新开始」 | `02_attr.png` | 弹出「是/否」2 项菜单；`内力=25 内力最大值=25 攻击力=21 轻功=24 防御力=23 生命=38 生命最大值=38 医疗能力=25 …资质=86`；姓名 `徐小侠`；**Y/N 提示与 12 项属性全部渲染出中文**（见截图） |
| 3 | 主地图（大地图） | ✅ PASS | 场景内**用方向键走到出口格 (45,29)** → 自然切到 MMAP | `03_mmap.png` | `JY.Status==2`；`drawHandle=3974/帧`；**等距瓦片完整渲染**（沙滩/草地/海/河流/建筑/树/山），非黑像素 100%；主角可见；**无花屏**（无横向错位、无缺图、无残留条带） |
| 4 | 场景地图（屋内） | ✅ PASS | 开场剧情结束后自然处于场景 70 | `04_smap_indoor.png` | `JY.SubScene==70`（徐小侠居）；`MyPic=2501`（站立帧）；`drawHandle=2633/帧`；S* 数据渲染正确（木板墙/地砖/家具/栅栏/树），主角站在屋内地面 |
| 5 | 对话 | ✅ PASS | 场景内**走到 NPC 相邻格 (19,19)、面朝 (19,18)、按空格**（真实玩家路径） | `05_talk.png` | `talk=true`、`JY.CurrentD=1`；**中文对话 + 头像**正常（"有问题是不是？那我就再跟你讲一些游戏的基本知识…"，头像代号 114）；对话框在底部、头像在右下 |
| 6 | 主菜单（ESC） | ✅ PASS | 地图上按 ESC | `06_main_menu.png`<br>`06b_main_menu_item2.png` | 大地图 **6 项** `[医疗][解毒][物品][状态][离队][系统]`；小场景 4 项（离队/系统按 `jyconst` 置灰）；高亮 `current=1`，↓ → `current=2`；菜单框 `isBox=1 isEsc=1` 坐标 (10,10) |
| 7 | 战斗 | ⚠ **直接调状态**<br>（功能 PASS） | 直接 `scheduler:start(WarMainCoroutine(20,1))` | `07_battle.png`<br>`07b_battle_head.png`<br>`07c_battle_after.png` | 进入 `GAME_WMAP`；`WAR.PersonNum=2`、`地图=20`（6 层战斗图）；**人物朝向全部合法 0..3**（我方 dir=2、敌方 dir=1）、贴图 5110 / 50；**头像 + 生命/内力/体力条**（`WAR.ShowHead=1` 时右下方框完整：徐小侠 生命 429/600 内力 600/600 体力 100）；`drawHandle=5241/帧` |
| 8 | 物品 / 人物状态 | ✅ PASS | 主菜单 → 物品 / 状态 | `08a_item_category.png`<br>`08_item.png`<br>`08b_item_sel.png`<br>`08c_person_status.png`<br>`08d_person_status_p2.png` | 物品：分类菜单 6 项 → `ItemAsync.isActive()==true`，网格 + 名称 + 说明 + 图标 + 页码 `1/1`，`→` 后 `selectedIndex=2`（可移动）；状态：`PersonStatusAsync.isActive()==true`，**第 1 页**属性全渲染（生命/内力/体力/经验/升级 + 攻击力/防御力/轻功/医疗/用毒/解毒/拳掌/御剑/耍刀/特殊兵器/暗器/资质），`→` 后**第 2 页**（所会功夫「野球拳 1」/武器/防具/修炼物品）内容确实变了 |

> `02b_after_intro.png` 与 `04_smap_indoor.png` 的 md5 相同（都是 `362304fe…`）：
> 两者是同一个状态（开场结束即场景 70 室内），中间**没有任何操作**，所以画面本来就该一样。
> 不是截图失败。

补充（不在 8 项清单里，但同样走完了真实玩家路径）：

| 场景 | 截图 | 说明 |
|---|---|---|
| 开场剧情（事件 691） | `02b_after_intro.png` | 连按空格推进 **25.1 s / 272 次按键**：52 帧有对话、208 帧有动画（5 段 `instruct_27`），**能正常跑到空闲**（`CurrentD=-1`、`talk=false`、`anim=false`、`Status=4`） |
| 主地图全景 | `09_perf_mmap.png` | 性能采样后截的同屏 |

**标注「直接调状态」的两处**（其余 6 个场景全部是玩家路径）：

1. **场景 7 战斗**：本游戏的战斗只能由事件脚本（`instruct_6` / `WarMain`）触发，地图上**没有可直接走到的「战斗触发点」**（`war.sta` 里 140 条记录，触发它的入口分散在 1018 个 oldevent 里）。所以用 `WarAsync.WarMainCoroutine(20, 1)` 直接起子协程。**这不是玩家路径**。
2. **场景 5 的收尾**：对话本身是玩家路径（走位 + 按空格）触发的，但推进 40 次空格后仍被「NPC 事件自我重触发」卡住（见问题 #2），收尾时主动 `TalkAsync.clear()` + 杀 `event_*` 协程才继续后面的场景。**对话的出现是玩家路径，结束是脚本强杀**。
3. 附带的测试夹具：开战前把主角生命/内力临时调到 600（否则 38 点血被 260 血的滅絕一击打死，抓不到血条那一帧）。只改运行时数值，不改代码。

---

## 2. 性能数据

### 2.1 采样（每次都重新 reset 计数器，60 帧平均）

| 场景 | FPS | 帧时间 | `update` | `draw` | `drawHandle`/帧 | 引擎 draw_calls | 顶点 |
|---|---|---|---|---|---|---|---|
| 开始菜单（基线，无地图） | **2328** | 0.43 ms | — | — | ~0 | 2 | 30 |
| 主地图 采样 1 | 16.9 | 59.3 ms | 1.53 ms | 49.9 ms | **4416** | 2017 | 8836 |
| 主地图 采样 2 | 14.0 | 71.4 ms | 7.83 ms | 54.9 ms | 4416 | 2017 | 8836 |
| 主地图 采样 3 | 15.8 | 63.2 ms | 0.99 ms | 53.7 ms | 4416 | 2017 | 8836 |
| 场景地图（室内） | — | — | — | — | **2633** | — | — |
| 战斗地图 | — | — | — | — | **5241** | — | — |

- 「FPS / 帧时间」用**墙钟**自算（`Time:get_ticks_usec()` 前后差）。
  **不能用 `Performance.TIME_FPS`**：前几十帧它会读到 `1.0`，是假数据（第一版验证脚本就被它骗过）。
- 上表是**最后一次完整跑**的数值。同一台机器上另外三次完整跑的采样是
  `16.5/16.7/16.5`、`17.4/17.3/16.0`、`18.9/17.6/18.6` fps —— 所以**结论区间是 14–19 fps**，
  单次采样不要当成精确值。
- 三次采样之间的波动属正常抖动（同一帧内容完全相同，`draw_calls` 和顶点数逐次一致）。
- 基线 2328 fps 说明**引擎本身不慢**：空菜单场景 0.43 ms/帧，瓶颈不在引擎主循环。
- `update` 里 7.83 ms 那次是 GC step 抖动（`JYMainAdapter.update` 每帧 `collectgarbage("step", 0)`）。

### 2.2 归因实验（在验证脚本里 monkey-patch 掉某一段，看帧时间怎么变）

| 实验 | 做法 | FPS | 帧时间 | 结论 |
|---|---|---|---|---|
| 1 | `EngineAPI.map.drawMain` 换成空函数 | **790.8** | 1.26 ms | 去掉瓦片绘制，帧时间从 58 ms → 1.3 ms。**99% 的成本在地图绘制里** |
| 2 | `sprite.drawHandle` 换成「只计数、不真画」 | **66.4** | 15.05 ms | 保留 Lua 循环 / 坐标计算 / `getTile`，删掉真正的绘制：58.2 → 15.0 ms。**真绘制占 43 ms** |
| 3 | 恢复原状 | 17.2 | 58.24 ms | 基准 |
| 5 | `drawHandle` 里**复用同一个 `Rect2`/`Color`**（几何错但调用次数相同） | **24.7** | 40.53 ms | 只省掉每帧新建 `Rect2`+`Color` 就快了 17.7 ms |
| 4 | 统计 `EngineAPI.map.getTile` 次数 | 16.8 | 59.5 ms | **28186 次/帧**（4416 次绘制 + 23770 次数据查询） |

微基准（5000 次平均，Lua 侧 `Time:get_ticks_usec()` 夹住）：

| 操作 | 单次成本 |
|---|---|
| `Rect2(x,y,w,h)` 构造 | **0.93 – 2.17 µs**（多次测量波动） |
| `Bridge.color({r,g,b}, 255)` | **1.25 – 1.33 µs** |
| Lua 空循环（对照） | 0.02 µs |

> `draw_texture_rect` 的单次成本**没有**用微基准直接量：它在 `_draw()` 之外调用会抛
> `Drawing is only allowed inside this node's _draw()`，量到的其实是错误路径（62 µs/次，纯属误导）。
> 真实值由「实验 2 vs 实验 3」反推。

### 2.3 成本拆分（主地图一帧 ≈ 58 ms）

```
4416 次 drawHandle：
  ├── Rect2 + Color 构造      17.7 ms  （= 58.24 − 40.53，4.0 µs/次 × 4416）
  └── draw_texture_rect 提交  25.5 ms  （≈ 5.8 µs/次 × 4416）
Lua 侧循环/坐标/getTile       15.0 ms  （= 实验2，含 28186 次 getTile）
update + 引擎其它              ~1.5 ms
─────────────────────────────────────
合计                          ≈ 59 ms  →  16.9 fps
```

### 2.4 结论：**已修，现在 59 fps**（本节以下是最初的「不能稳 60」分析，保留作对照）

> **后续更新（commit `3bc99fa`）**：这一节下面写的「14–19 fps / 不能稳 60」
> 已经被修掉了。三处改动（详见 commit message）：
>
> | 改动 | 省 |
> |---|---|
> | 绘制批处理（`impl/sprite.lua` 的 beginBatch 真实现 + `host.gd` 的 `batch_flush`） | 15.4 ms |
> | `getTile` 热路径（`map_data.lua` 的 `MAIN_LAYERS[]` 直接寻址） | 8.7 ms |
> | `lib_bit` 在 LuaJIT 上选 LuaJIT 内建 bit（纯 Lua luabit 慢 100 倍） | LÖVE 侧 20+ ms / Godot 侧 0 |
>
> **实测（预热 80 帧后 120 帧平均）**：
> ```
> Godot 主地图 draw  53.3 ms → 16.8 ms   14–19 fps → 59.4 fps
> LÖVE  主地图 draw  23.2 ms →  7.7 ms   40 fps → 105 fps（vsync 关）
> ```
>
> **⚠ 口径**：「59 fps」是**预热后**。前 ~80 帧在懒解码 RLE 帧（每帧解几百张），
> 第 150 帧直接测会读到 37.7 ms。这是既有行为，不是本次优化引入。
>
> 剩余 17 ms 的构成：getTile 8.7 + 绘制编码 6.3 + 其余 2.0。
> 再降需要「一次取一整屏二维数组」的新契约（97 → 98，四引擎都要实现），
> 或改 `map_render` 的逐格语义接 TileMap/MultiMesh —— 两者都是另一个量级的改动。

---

### 2.4（原始分析，已被上面取代）桌面 GTX 1060 能稳 60 fps 吗？

**不能。实测主地图 14–19 fps（≈17 fps 均值），约为 60 fps 的 1/3.5。**

瓶颈**不在 GPU**，而在「Lua → Godot 的每次绘制调用」：

1. 每帧 **4416 次** `CanvasItem.draw_texture_rect`，每次都要经 sol2 把
   Lua 的 `Texture2D` / `Rect2` / `Color` 三个 Variant 送进 C++ 并压一条绘制命令。
   每次 ≈ 9.8 µs（其中 4.0 µs 是 `Rect2`/`Color` 的构造，5.8 µs 是调用与命令入队）。
2. 一帧还额外查了 **28186 次** `EngineAPI.map.getTile`（每格 0/1 两层 + 建筑层 + 越界判断）。
3. 相比之下 GPU 侧完全不是问题：`prim=8836`、`draw_calls=2017`（RenderingServer 已经把同纹理的
   绘制合掉了），GPU 连 1% 都没跑到。

**可选的优化方向（按性价比排序，本任务不改生产代码，只给建议）**：

| 方案 | 预期收益 | 代价 |
|---|---|---|
| ① 缓存 `Rect2`/`Color`（按 `(w,h,flags,alpha)` 分组复用） | 省 17.7 ms → **≈ 24 fps** | 很小，`impl/sprite.lua` 里加一张有界缓存即可；风险是 handle 尺寸变化要失效缓存 |
| ② 用 `RenderingServer.canvas_item_add_texture_rect` 绕过 `CanvasItem` 的 `_draw` 命令队列 | 未知，需实测 | 中（要自己管 RID 与绘制顺序） |
| ③ 一次性提交：把所有瓦片塞进一个 `MultiMesh` / 自建 `ArrayMesh`，或用一个 `TileMap`（Godot 4 原生支持 isometric） | 4416 次调用 → 1~2 次，**大概率能上 60 fps** | 大（`map_render.lua` 的逐格绘制语义要变成「填一张实例表」，`drawHandle` 的 flags 语义要映射到材质/顶点色） |
| ④ 用 `Sprite2D`/`TextureRect` 节点池（4416 个节点，每帧只改 position/visible） | 可能到 40–60 fps | 中（节点管理 + 与 `buildingSort` 的深度顺序要一致） |
| ⑤ 把 `EngineAPI.map.getTile` 的 28186 次调用改成「一次取一整屏二维数组」 | 省几 ms | 小—中（要加契约，四个引擎都要实现） |
| ⑥ 试 `renderer/rendering_method="mobile"` 或 `forward_plus` | 未知，需实测 | 很小（改一行配置）；但 gl_compatibility 已是 2D 最省的方式，预期收益有限 |

### 2.5 与 LÖVE 版的对比基准

**本机没有 LÖVE 运行时**（`which love` 为空，`/c` 与 `/e` 下也搜不到 `love.exe`），
所以**无法做同机 A/B 实测**。仓库内能查到的唯一历史记录是
`openspec/changes/archive/2026-11-22-engine-portability/change-manifest.md:424-433`：

> 实测发现主地图一帧 `drawMain` 发出 **约 2900 次 `sprite.drawHandle`**
> （复测 2926；480×480 等距地图，视野内每格 0/1 两层 + 建筑层）。
>
> | 引擎 | 约 2900 次 drawHandle 的实际代价 |
> |---|---|
> | LÖVE (OpenGL) | 同纹理连续 draw 有**隐式批处理** → 实测流畅 |
> | Godot 4 (`draw_texture_rect`) | 每帧重建约 2900 个绘制命令 → 可行 |

也就是说：历史上对 Godot 的预期是「**可行**」，实测是「**可行但只有 17 fps**」——
「可行」这个词掩盖了帧率差距。

两点必须说明：

1. **调用次数对不上**：文档记的是 ~2900，本次实测 **4416**。差异来自配置：
   本次窗口 1024×768、`CONFIG.MMapAddX/Y=4`；文档那次的分辨率/偏移未知。
   所以不能拿 2900 直接反推 LÖVE 的帧率。
2. **LÖVE 的「流畅」是定性结论**，没有记录具体 fps。若要与本次的 17 fps 做定量对比，
   需要在同一台机器上装 LÖVE 11.x 跑 `love game/` 再采一次。

---

### 2.6 「开始新游戏」到属性画面很慢 —— **已修（7829 ms → 449 ms）**

用户反馈：「桌面版在主菜单开始新游戏，到属性选择很慢」。

`JYMainAdapter.startNewGame` 里本来就有 `PerfLog` 埋点，实测：

```
[0.854] startNewGame begin
[8.731] startNewGame.LoadRecord(0) took 7829.0 ms | ok=true   ← 7.8 秒空白
```

**7829 ms 全在 `LoadRecord(0)`**，之后的 `generateRandomAttributes` +
`showAttributeSelection` 都是毫秒级。逐层拆：

```
Byte.loadfile(idx, 24B)                  0 ms
Byte.LoadToTable16(allsin, 2457600)   7494 ms   ← 真凶
Byte.LoadToTable16(d1, 130000)         287 ms
collectgarbage()                       253 ms
```

再拆 `LoadToTable16`（链路：`Handle:read` → `FileAccess:get_buffer` → `Bridge.fromPBA`）：

```
FileAccess:get_buffer(4.9MB)             2 ms   ← 不是 I/O
Bridge.fromPBA(4.9MB)                 7546 ms   ← 是这里
逐字节 pba:get(i) + string.char       7772 ms
纯 u16 解码（已有 string）              176 ms   ← 也不是解码
```

**根因**：`pba:get(i)` 每次都是一次 sol2 往返，4.9 MB = 490 万次 = 7.5 秒
（1.6 µs/次）。

**修法**：二进制不能直接当 Godot String 传（Godot 的 String 是 NUL 结尾的，
实测 `PackedByteArray([65,0,66]).get_string_from_ascii()` 只回来 1 字节），
所以走 base64：

1. `Marshalls.raw_to_base64()`（C++，4.9 MB → 34 ms）+ Lua 侧
   「一次 `string.byte(s, i, i+3)` 取 4 个」的解码循环 → `Bridge.fromPBA`
2. 新增 `Bridge.loadU16Table`：base64 解出 3 字节就当场组装 u16，
   **不建中间 4.9 MB 字符串** → `map_data.loadTable16` 优先用它

**验证**（二进制解错会静默改坏游戏数据，所以保真度必须逐字节验）：

```
256 个字节值 × 100 重复（25600 字节）                     : OK
全 0 字节 20000 个                                        : OK
边界长度 8191/8192/8193/8194/8195/8196/16383/16384/16385  : 全 OK
allsin.grp 前 100000 个 u16 与旧链路逐项对比               : 全等
allsin.grp 全量 2064384 个 u16 与旧链路逐项对比            : 全等
```

**结果**：

```
LoadRecord(0)   7829 ms  →  449 ms      （17 倍）
用户可见：按「重新开始」到属性画面，7.8 秒空白 → 0.45 秒
```

全量测试 **4882 PASS / 0 FAIL**。

---

## 3. 发现的问题

### 问题 #1（严重，引擎侧）：进程退出必段错误，退出码 139

**现象**：任何一次运行都以 `Segmentation fault (exit 139)` 结束，包括**完全不碰验证脚本**的生产入口：

```bash
cd game
Godot_v4.7.2-stable_mono_win64_console.exe --headless --path . --quit-after 60
# → [lua] [boot_godot] Boot.install = true
# → Segmentation fault (exit 139)     ← 30/60/120 帧都一样
```

**复现步骤（最小化，已二分定位）**：

```gdscript
# 新建一个只做这件事的脚本，当主场景跑
var lua := LuaState.new()
lua.open_libraries()
lua.do_string("local chunk = load('return Time') local ok, v = pcall(chunk)")
await get_tree().process_frame
get_tree().quit(0)          # ← 退出时 SIGSEGV
```

**根因**：只要 Lua 侧**读一次 Godot 的 `Time` 单例**（甚至只是 `tostring(Time)`，
连 `rawset(_G,'Time',v)` 都不需要），进程退出时就会段错误。
逐个全局变量二分的结果：

```
Time            → exit 139   ← 唯一一个
Image / Color / Rect2 / Vector2 / Input / Engine / OS / DisplayServer
PackedByteArray / ResourceLoader / FontFile / AudioStreamWAV
ProjectSettings / AudioServer / DirAccess / FileAccess / StringName / linear_to_db / KEY_UP
                → exit 0
```

不是 `boot_godot.lua` 的问题（只 `do_file("res://boot_godot.lua")` 不触发 → exit 0），
也不是 `EngineAPI` 装不装的问题（`require engine-godot/godot_bridge` → exit 0，
`require engine-godot.engine_godot` → exit 0），更不是 `Boot.quit()` 能救的
（加不加 `Boot.quit()` 都 139）。

而 `engine-godot/impl/time.lua` 的 `getTime()` 就是 `Time:get_ticks_msec()`，
`Clock.randomSeed()` / `formatNow()` 也都会走到它 —— 所以**只要游戏跑起来就必然踩到**。
这是 lua-gdextension（或 Godot 4.7.2 的 `Time` 绑定）的引用计数缺陷：
`Time` 是自动加载的 autoload 单例，Lua 侧持有它的 sol2 引用，退出顺序里该引用比单例活得久。

**影响**：不影响游戏内容与画面，但**退出时崩溃**、**退出码永远非 0**（CI 里会被判失败）、
Windows 事件日志里每次留下一条崩溃记录。

**建议修法**（不改代码，只给方向）：

1. **首选**：`impl/time.lua` 里的 `getTime()` 不再走 `Time` 单例，改用
   `Engine:get_singleton("Engine")` 拿不到时钟时退化为「宿主 `host.gd` 里累积的帧计数」——
   即在 `host.gd` 的 `_process(delta)` 里把 `Time.get_ticks_usec()`（**GDScript 侧调用**，
   不进 Lua）算好，通过 `GODOT` 表只传一个 number 给 Lua。这样 Lua 侧永不持有 `Time` 引用。
2. 或者在 `boot_godot.lua` 的 `GODOT_GLOBALS` 里把 `"Time"` 从导出列表**去掉**，
   并在退出前（`Boot.quit` 里）显式 `collectgarbage("collect")` + 把引用置 nil。
   实测「退出前 `rawset(_G,'Time',nil)`」**无效**（仍 139），所以这条不可靠。
3. 上报 lua-gdextension（0.8.2）——这是它的 bug，方案 1 只是规避。

**验证脚本的应对**：脚本本身不受影响（`get_tree().quit()` 之后才崩），
所以 `verify_desktop.gd` 的断言与截图全部完整产出，只是退出码是 139。

---

### 问题 #2（严重，玩法可见）：与 NPC 对话结束后，同一 NPC 会立刻再触发一次，可无限循环

**现象**：站在 NPC 面前按空格开始对话 → 连按空格推进 → **最后一下空格把对话结束的同时，
把同一个 NPC 事件又触发了一遍**。所以「翻完为止」永远翻不完（实测 40 次空格、138 次按键后仍在跑）。

**复现步骤**（`-- --talkdiag` 会自动跑这条路径并打出日志）：

1. 新游戏 → 跑完开场剧情（`Status=4 SubScene=70`）
2. 走到 NPC 相邻格：`人X1=19 人Y1=20`，面朝上（`人方向=0`），面前格 `(19,18)`，`GetS(70,19,18,3)=1`
3. 按空格 → 对话出现（`talkid=2554`，5 页）
4. 连按空格 5 次把 5 页翻完 → 观察日志：

```
TalkExCoroutine: page 5/5 → key pressed=32 → TalkExCoroutine: finished
instruct_1: FINISHED talkid=2554
oldCallEventCoroutine: oldevent_692.lua FINISHED
CoroutineScheduler.start: coroutine 3 completed with result=nil
GAME_SMAP.update: SPACE/RETURN pressed                       ← 同一帧！
GAME_SMAP.update: checking target (19,18), d_num=1
GAME_SMAP.update: executing event d_num=1                     ← 又触发同一个 NPC
oldCallEventCoroutine: oldevent_692.lua START
instruct_1: START talkid=2551 …                               ← 换了一段对话，继续
```

**根因**：一次物理按键会**同时**进两条输入队列（`framework/input_manager.lua`）：

- **键队列** `eventQueue` —— 对话协程用 `scheduler:waitForKey()` → `_peekKeyInternal()` 消费；
- **动作队列** `actionQueue` —— 地图主循环用 `getActionEventKeyOnly()` 消费。

对话期间 `GAME_SMAP.update` 的事件闸门（`_eventRunning2 = JY.CurrentD >= 0`）为真，
所以**动作队列里的那条 `ui.accept` 没有被消费，留在队列里**。
而事件协程结束时会在**同一帧**把 `JY.CurrentD` 复位成 `-1`
（`EventBridge:update` 里 `CoroutineScheduler:update` 先跑、`StateMachine:update` 后跑），
于是同帧稍后的 `GAME_SMAP.update` 看到 `CurrentD == -1`，就把那条**陈旧的动作事件**
当成新的空格，取「面前一格」的 `GetS(...,3)` → `EventExecuteSync(1)` → 同一个 NPC 再来一遍。

由于每翻一页都按一次空格、每按一次都留一条陈旧动作，"结束对话" 与 "重新开始对话" 就锁死了。

**这是 framework 层的问题，与引擎无关**（LÖVE 版走同一套 `input_manager` + `game_states`，
理论上同样会中招；本机没有 LÖVE 运行时，未做同机验证）。

**建议修法**：

1. **最小改动**：事件结束时把动作队列里 `source=="key"` 的 `ui.accept` 清掉
   （`EventExecutor` 的收尾处，或 `GAME_SMAP.update` 的 `_eventRunning2` 从 true 变 false 的那一帧做一次
   `InputManager.clearActionQueue()`）。与既有的 `AutoMove` drain 机制是同一个思路。
2. 更彻底：给动作事件打「产生时的帧号 / 是否在事件执行期产生」的标记，
   事件结束后丢弃执行期内产生的动作（等价于键盘的「按键被事件消费掉」语义）。
3. 已有类似机制的现成参考：`AutoMove.interruptByKey` / `shouldDrainKey`
   （`framework/auto_move.lua`）——它就是为「同一个键被两处消费」设计的。

**为什么值得修**：真实玩家（站在 NPC 前连按空格推进对话）**必然会触发**，
表现为「对话说完立刻又说一遍」，且因为每页都留一条，最长会重复 5 次。

---

### 问题 #3（轻，体验）：`Interact.probe` 会把「有 D 记录但空格事件为 -1」的 NPC 判成可交互

**现象**：鼠标悬停时这些格子会亮**青色**（`MouseHover.INTERACT_COLOR`）提示「可交互」，
走过去点它也确实会走到旁边，但按空格/再点一次什么都不会发生。

**复现**：

1. 场景 70，`D11` 记录：`GetD(70,11,0..4) = (0, 11, -1, -1, -1)` —— 有 D 记录、可通行，但
   **空格/用物品/路过三种触发方式全是 -1**。
2. `Interact.probe("SMAP", 18, 21)` 返回 `kind=event payload=11`（`framework/interact.lua` 只判 `GetS(...,3) >= 0`）。
3. 站到 `(18,20)` 面朝上按空格 → `GetD(70,11,2) = -1` → 无事件 → 什么都不发生。

**根因**：`Interact.probe` 的判据是「这一格有没有 D 记录」，
而「能不能用空格触发」要看 `GetD(sceneId, d, 2) > 0`。两者不是一回事。

**影响**：只影响**鼠标**这条路（键盘本来就不会触发，所以玩家不会期待）。
但会让人以为「这 NPC 坏了」——第一版验证脚本正是被它骗了，
把「走到 D11 旁边按空格没反应」误判成「对话功能坏了」。

**建议修法**：`Interact.probe` 增加一层
「`GetD(d,2) > 0`（空格可触发）或 `GetD(d,3) > 0`（用物品可触发）」的判断，
没有则返回 nil（不亮青色、不自动走位）。

---

### 问题 #4（**误报，记录以备后人别再踩**）：战斗 1 帧内主角显示 0 血

**我先踩到的坑**：早期几轮的战斗快照是 `[1]徐小侠 我方=true 生命=0/41`，
而战前 `JY.Person[0]` 是 `生命=41/41`。我一度判为「血量同步时机有 bug」。

**复测结论：不是 bug。** 战斗对象是 `warid=20`（滅絕，生命 260），
行动顺序按轻功排序、`WAR.CurID=0` 即敌方先动；主角 41 点血**确实在第一回合就被打死**。
补血到 600 再打同一场，同一个读取路径得到 `生命=429/600`（挨了 171 点），
数值链路完全正常。

**这次的教训（写进验证脚本）**：用「一条真实战斗数据」做内容验证时，
必须先确认双方血量量级；否则「抓不到头像 + 血条那一帧」会被误读成渲染 bug。
脚本现在会在开战前把主角生命/内力顶到 600 并把这个动作显式标注成
`[DIRECT] ⚠ 测试夹具`（见 §1 的标注）。

---

## 4. 与 LÖVE 版的差异观察

**限定**：本机没有 LÖVE 运行时，无法同机 A/B。以下差异来自「本仓代码 + 实测截图」，
不是与 LÖVE 实机截图的逐像素比对。

### 4.1 视觉/内容：基本没有差异

- 贴图解码走 `framework/sprite_decoder`（两边同一套），`.idx/.grp` 的 RLE 与调色板一致；
- 地图投影、建筑深度排序、云层、`drawHandle` 的 flags 语义都在 `framework/map_render.lua`
  （引擎无关），两个引擎只负责把 handle 画出来；
- 实测截图里的等距瓦片、主角站位、对话框位置/头像位置、菜单边框与高亮色、
  物品格 40×40 的间距、状态页的 18 列布局，都与代码里的坐标公式一一对上。
- 唯一**已知的像素级差异**在 `impl/sprite.lua` 的注释里就写着：
  `drawHandle` 里 black(0x4) / white(0x8) / alpha(0x2) 是**互斥**的（0x4 优先、alpha 被忽略），
  而 LÖVE 的 `PicLoadCache` 里三者**独立**。目前唯一的 `4+2` 调用点
  （`map_render.drawBattle` 的 flag=3 命中变黑）在两边像素结果相同，所以没暴露。

### 4.2 行为：两处引擎相关的语义差异（都是刻意的）

| 项 | LÖVE | Godot | 影响 |
|---|---|---|---|
| `present` / `presentAndWait` | 在 `inDrawLoop` 内才真 present | **空操作**（ADR-GD-3） | 零差异：LÖVE 版 9 处调用点全在 update/协程里，`inDrawLoop` 恒 false |
| `render.beginBatch` | 恒返回 false | 恒返回 false | 两边都走逐次绘制 |
| `time.sleep` | 真阻塞 | 协程内 yield / 非协程立即返回 | 没有视觉差异，但 `instruct_27` 等动画的节奏由 `CC.AnimationFrame` 计时驱动 |
| `waitForKey` | `while GetKey()==-1 do sleep(20ms) end` | 非协程立即返回 `-1` | 无差异（framework 里所有等键都走 scheduler） |

### 4.3 性能：这才是真正的差异

LÖVE 侧靠 OpenGL 的**隐式批处理**（同纹理连续 draw 合批），
Godot 侧每次 `draw_texture_rect` 都是一次独立的 Lua→C++ 调用 + 命令入队。
4416 次 × 9.8 µs ≈ 43 ms，这就是 17 fps 的全部原因。
**这不是「Godot 慢」，而是「立即模式 + 每次跨语言调用」的组合在 4400 次/帧的量级上撑不住。**

### 4.4 桌面特有的行为

- 鼠标操作（`MouseMenu`）在桌面上 **默认开启**（`PLATFORM_DEFAULTS.Windows = true`），
  Android 默认关闭。验证脚本走的是键盘路径，鼠标路径只验证了「点 NPC 格会走过去」
  （失败，见问题 #3）与「物品界面点格子」（未单独断言）。
- `virtual_pad` 在桌面默认关闭（`Settings` 的 `PLATFORM_DEFAULTS`），画面右下角没有虚拟手柄
  ——与 Android 截图（见上一轮验证）不同，这是预期的。

---

## 5. 没验证到的部分及原因

| 项 | 原因 |
|---|---|
| **设置菜单**（音量 5 档 / 鼠标开关 / 虚拟手柄开关）的界面渲染与调节 | 只确认了「开始菜单有【设置】这一项」；没进子菜单。进入需要 3 层嵌套菜单 + 写盘，与 8 项核心场景无关，时间用得更多在性能归因上 |
| **存档 / 读档**（`Menu_SaveRecord` / `Menu_ReadRecord`，`rN.idx/grp/ovr`） | 同上。本次只验证了 `LoadRecord(0)`（新游戏基础数据）能读到 |
| **战斗的完整流程**：移动 / 武功 / 攻击 / 伤害数字 / 结算 / 升级 / 战败死亡画面 | 只验证到「进入战斗 + 6 层地图 + 朝向 + 头像血条」。要打完一场需要几十次菜单操作，且主角 38 血对 260 血的敌人必败；没有做「打完整场」的自动化 |
| **场景名提示横幅**（`Init_SMap(showname=1)` → `SceneNameAsync`） | 新游戏路径是 `switchState(GAME_SMAP)`（`showname=0`，`jymain_adapter.lua:1396`），所以从开场进场景时**本来就不显示**场景名。从大地图走进场景（`enterSubScene`）才会 `showname=1`——这条路径没走到（大地图这边只验证了「从场景走到大地图」，没验证「从大地图走进另一个场景」） |
| **大地图寻路 / 点击移动 / 悬停菱形 / 寻路失败红闪** | 只验证了「方向键走一格」；鼠标点击路径被问题 #3 干扰（会先把人走到 NPC 旁边，然后什么都不发生），没做完整的 A* 点击移动验证 |
| **云层漂移**（`tickClouds`，每 40ms 移动一次） | 截图里能看到云（`03_mmap.png` 中部两朵白雾），但没有做「隔 N 帧位置变化」的断言 |
| **音频**（音乐/音效/`settings.ini` 的 music=5 sfx=10 是否真的生效） | 无头/自动化环境听不到声音，只能验证 API 返回值；上一轮已验证 `settings.ini` 能读 |
| **MOD 加载** | 不在本任务范围（另一个 agent 正在改 `mod_data.lua` / `mod_dir.lua` / `file.lua`） |
| **与 LÖVE 的同机 A/B 对比** | 本机没有 LÖVE 运行时（见 2.5） |
| **Android 无头/真机回归** | 不在本任务范围（桌面版验证） |
| **段错误的正式修复** | 硬约束是「不改生产代码」，所以只报告 + 给方向（问题 #1） |

---

## 附：验证脚本结构（供后续回归复用）

`game/verify_desktop.gd`（约 1100 行）分四层：

```
_ready()                    把生产用的 res://main.tscn 作为**子节点**实例化
  └─ run()                  场景编排（顺序有讲究，见下）
       ├─ scenario_start_menu()   场景 1
       ├─ scenario_attr()         场景 2
       ├─ skip_intro()            开场剧情（连按空格推进 691）
       ├─ scenario_smap()         场景 4
       ├─ scenario_talk()         场景 5（必须在 SMAP 里做，见下）
       ├─ scenario_mmap()         场景 3（用方向键走出室内）
       ├─ scenario_main_menu()    场景 6
       ├─ scenario_item()         场景 8a
       ├─ scenario_status()       场景 8b
       ├─ perf_main_map()         3×60 帧采样
       ├─ perf_experiments()      6 个归因实验
       └─ scenario_battle()       场景 7（最后一步，见下）
  ├─ press()/click_at()     走 get_viewport().push_input() → host._input → InputManager
  ├─ shot()                 RenderingServer.frame_post_draw 之后 save_png + 统计非黑像素
  └─ install_lua_helpers()  Lua 侧 __VERIFY.* 只读探针（不碰生产逻辑）
```

**三个顺序上的硬约束**（都是实测踩出来的）：

1. **对话必须在 GAME_SMAP 里做** —— `GAME_MMAP.update` 没有 `ACCEPT` 分支，
   大地图上按空格什么都不会发生（第一版把对话放在 MMAP 之后，永远失败）。
2. **战斗必须是最后一步** —— 战斗后 `forceState` 离开 `GAME_WMAP` 会让进程段错误，
   所以性能采样必须在战斗之前。
3. **属性菜单要先按 ↑** —— `MenuStateMachine:createMenu` 会把光标预置到
   `newMenu[i][3] == 2` 的那一项（属性菜单是「否」），直接 Enter 是重新随机属性。

**几个 Godot/GDScript 的坑（写进脚本注释了，免得下一个人再踩）**：

- GDScript 三引号字符串里的 `\n` 是**转义**（会变成真实换行）→ 内联 Lua 代码里不能出现反斜杠转义，
  否则 Lua 报 `unfinished string`。脚本内所有内联 Lua 一律用 `|` 或空格分隔。
- `var x := lua_eval(...)` 推断不出类型（`Variant`），本项目把该警告当错误 → 必须写 `var x = ...` 或 `var x: int = ...`。
- GDScript 没有全局 `tonumber()`。
- `lua-gdextension` 的 `LuaTable` **不支持下标读写**（`t[1]` / `t["k"]` 会抛
  `Invalid access to property or key '1' on a base object of type 'LuaTable'`）
  → 所有复合数据都要在 Lua 侧求值成标量（`return __VERIFY.statePacked()` → `"4|70|-1|0|0|0|0|0|0"`）。
- `Performance.TIME_FPS` 在前几十帧是假值（读到 1.0）→ FPS 用墙钟自算。
- `Time.get_ticks_usec()` 是**静态方法**，Lua 侧必须用冒号 `Time:get_ticks_usec()`，否则返回 nil。
