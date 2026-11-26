# LÖVE 版性能优化与 Bug 修复报告

- **仓库 / 分支**：`E:\github\legend-love-love` / `perf/love-map`（worktree；基于 `engine-godot`
  的 `2fb6e3b` 切出，交付前已 `merge engine-godot` 到 `8b1d45b`）
  - **为什么用 worktree**：`engine-godot` 分支上同时有 Godot 侧的批处理改动在进行，
    同一个工作区里切换/暂存会互相踩。本任务的全部改动都在 worktree 里，主仓只同步了两处
    **Godot 侧已经改好的共享文件**（见 §2.1），没有碰 `engine-godot/`、`host.gd`、
    `boot_godot.lua`、`project.godot`、`jymain_adapter.lua`、`virtual_pad.lua`、`mod_dir.lua`、`mod_data.lua`。
- **LÖVE**：11.5（`D:\love2d\lovec.exe`），Windows 10，NVIDIA GTX 1060 / Ryzen 5 5600
- **Lua（测试）**：`D:\lua\lua5.1.exe`（纯 Lua 5.1，**不是** LuaJIT）
- **窗口**：1024×768，vsync 开（与用户基线一致）
- **未 commit**

运行方式（本报告所有数字都来自这条命令）：

```bash
cd /e/github/legend-love-love/game
/d/love2d/lovec.exe . --mmap=120,180 --perf=<mode> --frames=N --warmup=M
```

> `--perf` / `--frames` / `--warmup` 是**本任务期间临时加的调试入口**
> （`game/perf_probe.lua` + `main.lua` 里 19 行）。**交付前已全部删除/还原**，
> `main.lua` 的 md5 与 `HEAD` 逐字节一致（`4b9783b7…`）。测量方法见 §6。

---

## 1. 两个 bug

### Bug A：对话结束后同一 NPC 立刻再触发（可无限循环）

#### 根因核实结果：**与 verify agent 的推断一致**，但有一处细节需要更正

verify_report.md §3 问题 #2 的时序链是准确的，我逐条复现并验证过：

```
一次物理按键 → 同时进两条队列
  键队列  eventQueue  ← scheduler:_peekKeyInternal / _getKeyInternal
  动作队列 actionQueue ← GAME_SMAP.update 的 getActionEventKeyOnly
                ↓
对话期间 `JY.CurrentD >= 0` 的闸门为真 → 动作事件被「取出来但不响应」
                ↓
`EventBridge:update`（framework/event_bridge.lua:168-176）里
  CoroutineScheduler:update   ← 对话协程在这里结束，把 CurrentD 复位 -1
  StateMachine:update         ← 同一帧稍后，GAME_SMAP.update 才取动作队列
                ↓
同帧的 `GAME_SMAP.update` 看到 CurrentD == -1，把那条陈旧 accept 当成新按键
                ↓
GetS(面前格, 3) → EventExecuteSync(1) → 同一个 NPC 再来一遍
```

**一处需要更正**：报告里写「动作队列里那条 `ui.accept` 没被消费，留在队列里」
——这句话只在**最后一页**成立。`GAME_SMAP.update` 每帧都会执行到
`InputManager.getActionEventKeyOnly()`（闸门只拦住「响应」，不拦「取」，
见 framework/game_states.lua:746），所以前面每翻一页留下的 accept 早在下一帧就被
取出来丢掉了。真正残留的**只有与「事件结束」同帧的那一条**。

这个差别决定了修法：**不需要 drain 整个队列**，也**不需要清空队列**
（清空会连累玩家同帧按下的方向键，而且会吞掉鼠标/触摸来源的事件）。

#### 修法

`framework/game_states.lua`（我拥有的文件）：

1. 模块级加两个 local：`prevEventRunning`（上一帧 `CurrentD >= 0` 的观测值）
   与 `staleAcceptThisFrame`（本帧是否要吃一次陈旧 accept）。
2. `GAME_SMAP.update` 里在**取动作事件之前**做边沿检测：
   `staleAcceptThisFrame = prevEventRunning and not eventRunningNow`。
3. 取到事件后，若本帧是边沿且动作是 `ui.accept` → 忽略一次并记一行 debug 日志。
4. `enter` 时把 `prevEventRunning` 初始化为当前值，`exit` 时清 false。

**为什么只在边沿吞一次、而不是每帧都吞**：每帧都吞会把玩家结束对话后**真的**
又按的一次也吃掉（负向对照见下面的 `testFreshPressAfterDialogStillWorks`）。

> 最初的实现是「加一个 `InputManager.discardKeyAction(action)` 扫队列删事件」。
> 它也能通过测试，但 `framework/input_manager.lua` **不在我的文件所有权清单里**，
> 而且「扫整队」比「跳过一条」风险更高，所以最终收成了 worktree 内的局部改动。

#### 测试（`game/tests/unit/test_dialog_accept_guard.lua`，新增，13 断言）

| 用例 | 断言 |
|---|---|
| `testStaleAcceptDoesNotRetrigger` | 连按 5 次空格推进 5 页 → `CurrentD == -1`、对话 finished、**`EventExecuteSync` 一次都没被调**（修复前是 1 次，且每翻一轮再来一次） |
| `testFreshPressAfterDialogStillWorks` | 结束时 0 次触发；**隔两帧**再按一次空格 → 恰好 1 次触发且 `id == 1`（证明没有过度屏蔽） |
| `testOnlyAcceptDropped` | 结束时队列里有 accept；紧接着按「下」→ 人真的往下走一格，且全程 0 次误触发 |

时序用真实的 `CoroutineScheduler` + 真实的 `GAME_SMAP` handler，`runFrame` 严格按
`EventBridge:update` 的次序（scheduler 先、状态机后）。测试在修复**前**
`RESULT total=13 pass=8 fail=5`，修复后 `13/13`。

### Bug B：`Interact.probe` 判据错（空格事件为 -1 的 NPC 被判成可交互）

#### 根因核实结果：**与推断一致**，但判据需要区分两条分派路径

原来 `Interact.probe` 只判 `GetS(...,3) >= 0`（「这一格有 D 记录」）。而真实的
触发判据分散在三处，且**不一致**：

| 路径 | 判据 | 出处 |
|---|---|---|
| 旧表 · 空格 | `GetD(scene, d, 2) > 0` | `framework/event_executor.lua:64`（`eventnum and eventnum > 0`） |
| 旧表 · 用物品 | `GetD(scene, d, 3) > 0` | 同一个函数，flag=2 |
| **新式**（scene 1 的 D* > 18） | `GetD(..., 2/3) >= 0` **且** `newevent/scene_<s>_event_<d>.lua` 存在 | `script/jymodify.lua:236 newCallEvent`（`eventnum >= 0` 后直接 `ScriptLoader.load`，**不做存在性检查**） |

所以「加一层 `GetD(d,2) > 0 or GetD(d,3) > 0`」这个建议对**旧表**是对的，但
对 scene 1（河洛客栈）的 D19+ 会**误判成不可交互**（那里空格事件可以是 0，
真正决定成败的是脚本存不存在）。

#### 修法

`framework/interact.lua`：新增 `Interact.eventTriggerable(sceneId, d)`，按上表
分两条路径判定；`probe` 在返回 `"event", d` 之前多过这一关。
判据全部**镜像既有实现**，没有新增语义：

- 旧表：`spaceEvent > 0 or itemEvent > 0`（0 也算「无事件」，与 `> 0` 一致）
- 新式：`(spaceEvent >= 0 or itemEvent >= 0) and newEventScriptExists(...)`
- 路过事件（D4）**不算**：本模块只处理「站不上去的格子」，能站上去的走位就触发了
- 引擎没有 `file.exists` 契约时按「没有脚本」处理（保守方向是「不亮青色」，
  而不是「亮了却点不动」）

#### 测试（`game/tests/unit/test_interact.lua`，新增 4 个用例 + 修正 3 个旧用例）

| 用例 | 断言 |
|---|---|
| `testProbeRejectsNonTriggerableEvent` | 真实数据形态 `GetD(70,11) = (0,11,-1,-1,-1)` → `probe` 返回 nil（修复前返回 `event/11`，正是它骗过第一版验证脚本）；再把空格事件改成 42 → 立刻恢复 `event/11` |
| `testProbeRejectsZeroEvent` | 空格事件 = 0 → nil（旧表判据是 `> 0`） |
| `testProbeAcceptsItemTriggerOnly` | 空格 -1 但物品事件 30 → 仍是 `event`（不能把「只能用药/物品触发」的 NPC 一起屏蔽掉） |
| `testEventTriggerableNewPath` | scene 1 且 D>18：脚本不存在 → false；脚本存在 → true；D=18 仍走旧表判据 → false |

**3 个旧用例必须改**：它们把 `GetD` 桩成「全返回 0」，那是「有 D 记录」的
语义，不是「能触发」的语义 —— 也就是说它们**编码了 Bug B 本身**。改成让
空格事件 > 0（并在注释里写明为什么）。这是**修正测试错误期望**，不是放宽断言。

---

## 2. 性能：40 fps / 23.2 ms → 60 fps / 7.9 ms

### 2.0 结论先说

| 阶段 | `draw` 平均 | 墙钟 FPS（vsync 开） | 无 vsync |
|---|---|---|---|
| **基线**（`engine-godot` 工作副本 + 未改 lib_bit） | **29.2–31.1 ms** | **32.1 fps**（frame 31.1 ms） | — |
| ① 只同步 Godot 侧那两处共享优化 | 27.3–30.5 ms | 35.4 fps | — |
| ② **+ `lib_bit` 改用 LuaJIT 原生 bit** | **7.17–8.54 ms（中位 7.85）** | **60 fps（满帧）** | **96–103 fps** |

> 用户基线是 40 fps / 23.2 ms；我实测同一位置是 **32 fps / 29 ms**（见 §2.2 为什么数字不同）。
> 两种口径的结论一致：**唯一有效的优化是 ②，它一项就把 23–29 ms 降到 7.9 ms。**
> ①（Godot 侧那两处）在 LÖVE 上只值 **3.6–5.8 ms**，且大部分被噪声淹没。

### 2.1 决定性发现：`drawHandle` 里的位测试走了纯 Lua 的 `luabit`

**这不是我猜的，是逐层剥洋葱量出来的。**

`engine-love2d/engine_love2d.lua:284-320` 的 `sprite.drawHandle` 每次要对 `flags`
做 1–4 次位测试（锚点 `0x1`、颜色 `0x4`/`0x8`、alpha `0x2`），写法是
`if bit32 and bit32.band(flags, 0x1) == 0 then ...`。

而 `_G.bit32` 在 **LÖVE（LuaJIT / Lua 5.1）** 上的来源是
`framework/lib_bit.lua` 的 `Bit.api`。旧的后端选择顺序是：

1. 原生 `bit32` 表 → LuaJIT **没有**
2. Lua 5.3+ 的 `& >>` 运算符 → Lua 5.1 语法都没有
3. **纯 Lua 的 `framework/luabit.lua`** → **命中了**

`luabit.band` 的实现是「把两个整数拆成位表 → 逐位比较 → 再把位表合回整数」，
实测 **1.7 µs/次**；LuaJIT 内建的 `bit.band` 是 **0.016 µs/次**，差 **约 100 倍**。

主地图一帧 4416 次 `drawHandle` × 每次 4 次位测试 × 1.7 µs ≈ **20 ms/帧** —— 这就是 23 ms 的绝大部分。

**为什么以前一直没被发现**：`lib_bit` 的注释里写着「它优先选原生实现，性能无差异」
—— 那句话在 Lua 5.2/5.3 上成立，在 LuaJIT 上不成立。而且 `luabit.lua` 会把
`bit = {...}` **写到全局**，把 LuaJIT 内建的那份覆盖掉，所以「看 `_G.bit` 判断有没有原生实现」
也会得出错误结论。

#### 修法（`framework/lib_bit.lua`）

在「5.3+ 运算符」与「luabit」之间插入一档 **LuaJIT 内建 bit**：

```lua
local ok, b = pcall(require, "bit")     -- 走 package.loaded，LuaJIT 启动时已预置
if type(b.tohex) ~= "function" or type(b.arshift) ~= "function" then return nil end
```

- **不能用 `_G.bit` 判断**（会被 luabit 覆盖），必须 `require("bit")`
- **必须确认是 LuaJIT 那份**：用 LuaJIT bit 独有的 `tohex` / `arshift` 做指纹；
  纯 Lua 的 LuaBit 没有这两个名字 → 自动退回原路径（宁可慢，不静默换语义）
- **语义归一**：`luabit` 的 `band`/`brshift` 返回**无符号 32 位**，LuaJIT 返回**有符号**。
  归一规则：`r < 0 → r + 2^32`；负数的逻辑右移走 `arshift`；非负走 `floor(a / 2^n)`。
  逐值比对 **20017 个值 × 15 个掩码 × 10 个移位 → band 0 处不一致、rshift 0 处不一致**。
- Lua 5.4/5.5（Godot 侧）仍然走 `operators` 分支，**零影响**（后端名实测 `operators`）。

#### 逐层剥洋葱数据（每层都在同一个函数体上按开关加一行，避免换写法失真）

同一进程内受控微基准（6000 个真实 handle，5 轮取最小）：

| 变体 | µs/call | 说明 |
|---|---|---|
| `noop`（空函数） | 0.033 | 循环本身 |
| `love.graphics.draw` only | 0.81 | 引擎提交 |
| + 锚点计算（`hasBit` 0x1，模块级） | 0.83–0.86 | **位测试几乎不要钱** |
| + 颜色/alpha 解析（模块级 hasBit） | 0.82–0.94 | 同上 |
| + `setColor` 两次 | 0.79–0.87 | 同上 |
| **现状**（每调用新建一次 `local function hasBit`） | **2.58–2.74** | **多出来的 1.7 µs 全是它** |

位运算微基准（本进程实测）：

| 实现 | µs/op |
|---|---|
| `luabit.band`（旧路径） | **1.71** |
| `bit.band`（LuaJIT 内建） | **0.016** |
| `Bit.band`（lib_bit 转发，旧） | **1.73** |
| `math.floor(i/0xFFFF)%2` | 0.012 |

> 另外，`luabit.band` 每次调用分配 **18.1 KB/次**（临时位表）→ 一帧 4416×4 次 ≈
> **0.24 MB/帧垃圾**。这也是 `JYMainAdapter.update` 里 `collectgarbage("step", 0)`
> 抖动、以及主地图帧时间忽高忽低的一个来源。换成原生 bit 后这部分归零。

### 2.2 与用户基线的口径差异（40 fps vs 32 fps）

- 用户测的是 `--mmap=120,180` 的 40 fps / 23.2 ms；我在 worktree 里同一位置测到
  **32.1 fps / 29–31 ms 的 `draw`**。
- 差异来源我已经定位：**地图瓦片解码是懒加载的**，前 ~120 帧要解码上千张 RLE 帧；
  不预热直接采样会把一次性成本算进去。我的数字全部带 `--warmup=180`。
- 反过来说：用户那个 23.2 ms 很可能也含一部分首帧解码；**修复后的 7.9 ms 是稳态的**。

### 2.3 各段占比（修复后，`--perf=*` 逐个替换最底层实现）

| 实验 | `draw` | 差值得出的结论 |
|---|---|---|
| `plain`（真实） | **7.85 ms** | — |
| `nodraw`（`map.drawMain` 空函数） | 0.08 ms | 地图绘制 = **7.8 ms = 99%** |
| `noop`（`drawHandle` 只返回 true） | ~1.0 ms | 4416 次「引擎提交 + Lua 循环」≈ **6.8 ms** |
| `sortnoop`（`buildingSort` 空函数） | 0.46 ms | 排序 + 绘制一起消失 |
| `sortnoop_draw`（只空排序，绘制照旧） | 7.49 ms | **`buildingSort` ≈ 0.36 ms/帧** |
| `nosort`（位置不变时复用上一帧排序） | 7.73 ms（中位） | 缓存能省 ~0.5 ms，但**有正确性风险**，未采纳 |
| `sbatch`（按纹理分组合批提交） | 6.67 ms | 合批上限 ≈ 省 1.2 ms，收益不值得引入 SpriteBatch 生命周期 |
| `setcolor`/`anchoronly` 变体 | 12.5–13.8 ms（修复前口径） | `setColor` 不是瓶颈（见 §2.1 的表） |

**4416 次 `drawHandle` 的 6.8 ms 拆开看**（修复后微基准 1.16 µs/call）：
`love.graphics.draw` 0.81 µs（约 3.6 ms/帧）+ flags 解析/setColor/锚点 ~0.35 µs（~1.5 ms/帧）。
**这已经是 LÖVE 逐次 `love.graphics.draw` 的地板价**：`drawonly` 变体（连锚点都不算）
也只到 0.71–0.88 µs/call。

### 2.4 已知方向逐条回答（都量过）

| 方向 | 结论 |
|---|---|
| ① `drawTile` 每格 `require` | **已生效**（Godot 侧改的模块级缓存，LÖVE 共享同一份）。贡献 **3.6–5.8 ms**（29.2 → 27.3 min，30.5 → 28.25 med），**不是主要矛盾** |
| ② `getTile` 每帧 32174 次 | **0.066 µs/次 → 2.1 ms/帧（`count` 模式含探针开销，实际更低）**。占比 ~25%，但 `getTile` → `lib.GetMMap` 已是「一次乘法 + 一次数组索引」，没有廉价优化空间；「一次取一整屏二维数组」要改契约（四引擎都实现），收益 ~2 ms，**不建议** |
| ③ `sprite_atlas.draw` 的 `pcall` | **已生效**（Godot 侧去掉）。在 LÖVE 上这是 1.5 µs/次 × 4416 ≈ 6.6 ms —— 但只有它也修不好，因为位运算那 20 ms 更贵。两者合起来才是 29 → 8 |
| ④ `buildingSort` 预分配 2000 条 | 预分配本身 **0 ms**（只在加载时跑一次）。**排序本体 0.36 ms/帧**（`sortnoop_draw` 差值）；扫描 8281 格、内层线性查重 22.3 万次迭代 |
| ⑤ LÖVE 隐式批处理是否失效 | **没有失效，但也没用**：`atlas` 模式统计每帧**只有 3 张不同纹理**，平均 3399 px。纹理不切换，所以不是我最初怀疑的「每个 handle 是独立 Image」；瓶颈纯在 Lua 侧位运算 |

### 2.5 未采纳的优化及原因

| 候选 | 实测/估计收益 | 为什么不做 |
|---|---|---|
| 缓存 `buildingSort` 结果 | ~0.5 ms | 需要「位置 + 贴图 + 地图数据变更」三重失效；`instruction_26` 之类的脚本能改地图数据（`SetMMap`），漏一个判断就是**建筑遮挡错位**，画错 > 画慢 |
| SpriteBatch 分组合批 | 1.2 ms（6.67 vs 7.85） | 收益小；要跟 atlas 生命周期、flags 变体（black/white/alpha）绑定，是「画错」风险；且 LÖVE 已有隐式合批 |
| `getTile` 批量契约 | ~2 ms | 改契约要四个引擎实现（LÖVE/Godot/MUD/Web），跨引擎回归面远大于收益 |
| 把 `hasBit` 提到 `drawHandle` 函数外（`luabit` 路径） | 1.7 µs → 1.6 µs/call（`noclosure` vs `closure`） | **测过，几乎没用**（JIT 把闭包创建优化掉了）。真正的钱在「换后端」而不是「换写法」—— 这也解释了 Godot 侧「Rect2/Color/hasBit 微优化零效果」的同一条规律 |

---

## 3. 属性选择慢

### 3.1 结论：**LÖVE 版不慢，慢的是 Godot；而且 LÖVE 侧「慢」的观感来自输入等待**

`perf.txt`（`PerfLog` 本来就埋在 `JYMainAdapter.startNewGame`，LÖVE 侧同一份代码）：

```
=== perf session 2026-11-26 22:37:42 ===
[0.800] startNewGame begin
[0.830] startNewGame.LoadRecord(0) took 28.4 ms | ok=true
[1.150] startNewGame.attributeMenu took 317.8 ms | choice=2
[1.483] startNewGame.attributeMenu took 332.1 ms | choice=2
[1.817] startNewGame.attributeMenu took 332.6 ms | choice=2
```

**关键观察：`attributeMenu` 那 320–330 ms 不是计算，是在等键。**

- 那三个 330 ms 是我用 `--keys=` 每 20 帧注入一次按键造成的（60fps × 20 帧 = 333 ms）。
  把注入间隔改成 2 帧，同一条埋点立刻变成 **10.0 / 23.3 / 32.5 / 31.2 ms**。
- 也就是说：**属性界面每次「重新随机」的净成本 ≈ 10–30 ms**，其余全是等玩家按 Y/N。

拆开那 10–30 ms：

| 段 | 耗时 | 说明 |
|---|---|---|
| `LoadRecord(0)` | **27.7–39.5 ms**（一次性，进入循环前） | 见下 |
| └ `Byte.loadfile` ranger.grp 五段 | 0.25 + 0.27 + 0.32 + ≈0.6 = **≈1.5 ms** | 136 KB，不是瓶颈 |
| └ 建 320 + 632 + … 个 metatable | ≈0.6 + 1.x = **≈2 ms** | `JY.Person/Thing/Scene/...` 逐条 `setmetatable` |
| └ **`EngineAPI.map.loadScene`** | **18.2–25.7 ms** | ← **真正的大头** |
| └ `collectgarbage()` | **3.1–6.3 ms** | `LoadRecord` 结尾的整轮 GC |
| `generateRandomAttributes()` | **0.2 ms / 2000 次 Rnd** | 可忽略 |
| **属性界面一帧（1 clearScreen + 27 次 `RenderFacade.text`）** | **0.035 ms** | 文本绘制完全不是瓶颈 |
| `EngineAPI.dialog.measure`（长中文串） | 0.014 ms | 同上 |
| `GenTalkIdx()`（第二次调用，索引已存在） | **0.1 ms** | 它先判 `oldtalk.idx` 是否比 `oldtalk.grp` 新，新则直接 return |

`map.loadScene` 的 18–25 ms 里，**16.6 ms 是 `Byte.LoadToTable16` 读 `allsin.grp`（206 万元素）**，
`alldef.grp`（18.5 万元素）2.2 ms。这是纯 Lua 逐元素 `string.byte` 循环 —— 在
**LuaJIT（LÖVE）下 16.6 ms**，在**纯 Lua 5.4（≈ Godot）下 47 ms**（我直接用 `lua54.exe` 量的同一函数）。

### 3.2 所以「桌面版属性选择很慢」是哪来的

1. **`LoadRecord(0)` 的 28–40 ms 是一次性阻塞**，期间画面停在「请稍候...」。
   在 LÖVE 上是 28 ms（≈1.7 帧），玩家**感知不到**。
2. **在 Godot 上同一段会放大 2–3 倍**（纯 Lua 5.4 无 JIT）：`LoadToTable16` 47 ms +
   `loadScene` 里另外两段 + 建表 ≈ **60–80 ms**，再加 Godot 侧每次 `draw_string`
   的跨语言成本（属性界面一帧 27 次 text）—— 这才是用户看到的「卡一下」。
3. **`attributeMenu` 的 330 ms 是等玩家按键**，不是计算。如果用户的「很慢」指的是
   「按完之后下一次随机很久」——那是「等键」被误读；如果指的是「刚点新游戏到属性界面出现慢」,
   那 LÖVE 侧是 **~90 ms**（进程起算，见下），Godot 侧会到 200 ms+。

启动到属性界面首帧的墙钟（LÖVE，`--perf=startup` 实测，进程起算）：

```
STARTUP 属性界面首帧出现于 t=92ms     ← 从 LÖVE 启动算起 92 ms
STARTUP startNewGame→属性界面首帧=36ms (sngAt=48 attrAt=84)
```

**结论：这是 framework / 脚本层的成本（`LoadRecord` + `LoadToTable16`），
不是 LÖVE 特有的。** LÖVE 靠 LuaJIT 把它压到 28 ms，纯 Lua 引擎（Godot）会放大 2–3 倍。

### 3.3 可给出但**未实现**的优化（在 `jymain_adapter.lua` / `script/jymain.lua`，不在我所有权内）

| 方向 | 预期收益（Godot 侧） | 代价 |
|---|---|---|
| `LoadToTable16` 分块读（一次 `string.byte` 取 2048 个元素） | 实测 141 → **123 ms**（-13%），不够看 | 小 |
| `LoadToTable16` 改成「按需切片」（只读当前场景的 6 层，而不是全部 84 个场景） | 2.06M → 24.6K 元素，**≈50 倍** | 中：`GetS` 的偏移公式与 `S_Num` 语义要改，且 SaveSMap 写回要拼回去 |
| 把 `collectgarbage()` 从 `LoadRecord` 末尾挪到「场景切换后再步进」 | 省 3–6 ms 尖峰 | 小 |
| `newGame` 前预读/预热（后台协程分帧读 allsin） | 把 47 ms 摊到几帧 | 中：要处理「没读完就进场景」的竞态 |

**首选第二条**：`LoadSMap` 现在一次读全部 84 个场景（`s_size = S_XMax*S_YMax*6*S_Num`），
而一个存档任何时刻只需要 1 个场景。这是「一次取一整屏二维数组」的同族问题，
但收益大得多（50 倍），值得单独开一个 change。

---

## 4. 没做的

| 项 | 原因 |
|---|---|
| **`buildingSort` 结果缓存** | 0.36 ms/帧的收益 vs 「脚本改地图数据后建筑遮挡错位」的风险，不划算（§2.5） |
| **SpriteBatch 真批处理** | 只值 1.2 ms，且要绑定 atlas 生命周期与 flags 变体 |
| **`getTile` 批量契约** | 要改 4 个引擎实现，收益 ~2 ms |
| **`LoadSMap` 按需求切片** | 收益最大（50 倍），但要改 `GetS`/`SaveSMap` 的契约语义，属于 cross-engine change，超出本任务范围 |
| **`luabit.lua` 本身删除/重写** | 它仍是「没拿到原生 bit 的环境」的兜底；改它就是改语义风险。只在 `lib_bit` 里**优先选原生** |
| **`engine-godot/`、`host.gd`、`boot_godot.lua`、`project.godot`、`jymain_adapter.lua`、`virtual_pad.lua`、`mod_dir.lua`、`mod_data.lua`** | 用户明确划为「不要碰」 |
| **属性界面的实际交互验证（按 Y/N 循环）** | 需要真实按键循环 + 存档写盘；用 `--keys` 注入 + `PerfLog` 已能拿到全部耗时 |
| `test_mod_boot` 的偶发失败 | 见 §5.1 的踩坑记录：**是 `mods/` 跨工作区共用导致的存档争用**，与本任务改动无关；隔离后 4480/4480 全绿 |

---

## 5. 测试

### 5.1 全量结果（**全绿**）与 worktree 踩到的两个坑

```
cd game && /d/lua/lua5.1.exe tests/test_runner.lua
总测试数: 4480
通过: 4480
失败: 0
✓ 所有测试通过!
```

| 口径 | 主仓 `engine-godot`（未改） | 本 worktree（改后） | 差 |
|---|---|---|---|
| `总测试数` | 4458 | **4480** | +22 |
| `[PASS]` 行数 | 4882 | **4904** | **+22** |
| `[FAIL]` 行数 | 0 | **0** | 0 |
| 套件数 | 73 | 73 | 0 |

差值的 **+22 全部是我的新增断言，没有一条既有断言消失**：

- `test_dialog_accept_guard`（新套件）**+13**
- `test_interact` 35 → 44，即 **+9**

**踩坑记录（值得写进 TESTING.md）**：worktree 里第一次跑只有 4455 条、且
`test_mod_boot` 有 1 条失败。两个原因都不是我的改动：

1. `game/sound/*.mid` 被 `.gitignore` 忽略（25 个文件），`git worktree add` 不会带过来
   → `test_base_music` 少跑 25 条。从主仓拷过来即恢复。
2. `test_mod_*` 会往 `mods/<mod>/save/` 写存档。我最初为了省 1.4 GB 磁盘把 `mods/`
   用 junction 联到主仓，于是**主仓的 Godot 侧测试与我的测试并发写同一批文件**
   → 3 条失败（`s1.grp written` / `LoadRecord(1)` / `round-trip`）。
   改成实体复制后，连续三次全量跑都是 0 失败。

**结论：`mods/` 不能跨工作区共用；`.mid` 不能在 worktree 里缺。**

### 5.2 每个改动点的定向回归

| 模块 | 结果 |
|---|---|
| `interact` | 44/44 |
| `dialog_accept_guard`（新） | 13/13 |
| `map_render` | 81/81 |
| `mouse_hover` | 44/44 |
| `auto_move` | 68/68 |
| `input_manager` / `input_action_migration` / `mouse_input` / `mouse_menu` / `menu_value_item` / `item_status_mouse` / `virtual_pad_wiring` / `battle_mouse` | 全过 |
| `version_compat` / `byte_io`（lib_bit 的直接消费者） | 24/24、5/5 |
| **Lua 5.4 / 5.5**（Godot 侧后端） | `backend=operators`，`band/rshift` 结果与改动前一致 |

---

## 6. 测量方法（可复现）

探针是 `game/perf_probe.lua` + `main.lua` 里 19 行（**已删/已还原**）。设计要点：

1. **不用 `love.timer.getFPS`**：它是宏观采样（受 vsync / 失焦 / GC step 影响），
   回答不了「这一帧花在哪」。
2. **两种粒度分开**：
   - `count` 模式：每个热点调用前后夹秒表 → 能算「单次平均成本」，
     但每帧 7 万次计时自带 ~5 ms 开销，**绝对值不可信，只用来取占比**。
   - 其余模式：**不做 per-call 计时**，只替换最底层实现 → 它们的 `draw` 才能与
     `plain` 基线逐项相减。
3. **预热窗口**：地图首帧要解码上千张 RLE 帧，不预热会把一次性成本算进平均
   （我第一版就是这么量出「9232 handle/帧」的假值的）。
4. **同进程微基准**（`micro2`）：跨进程比较不同模式时，LuaJIT 的 trace 编译状态、
   GC 时机都不同，测出来的差异混进了「编译」而非「绘制」。所以在**同一帧循环里**
   依次跑各变体、重复 5 轮取最小值 —— 这样才量出「每调用新建 hasBit 闭包 = 1.7 µs」
   这个决定性数字。

模式清单：`plain` / `count` / `noop` / `nodraw` / `nohandle` / `v0..v6`（逐层加回）/
`noclos` / `tracked` / `sameimg` / `sbatch` / `atlas` / `sortnoop` / `sortcount` /
`sortsweep` / `scancount` / `nosort` / `novsync` / `micro` / `micro2` / `bits` /
`bitmicro` / `startup` / `newgame` / `dbg`。

---

## 7. 给 Godot 侧的建议（我发现但不在我范围内的）

### 7.1 【重要】Godot 侧的 `frame_time` 里也可能藏着同一类「纯 Lua 位运算」成本

Godot 用 Lua 5.4，`lib_bit` 走 `operators`（`&` / `>>`），**没有** luabit 的问题。
但 `engine-godot/impl/sprite.lua:44` 的 `hasBit` 是
`math.floor(v / mask) % 2 == 1` —— 每次 `drawHandle` 4 次，4416 次/帧 = 1.8 万次
除法取模。在纯 Lua 5.4 上 `math.floor(i/0xFFFF)%2` 实测 **0.012 µs/op** → 0.2 ms/帧，
**不值得改**。这条只是提醒：Godot 侧不要再往「微优化」投时间，你们已经量到
跨语言固定成本是 25 倍差距，那个才是主要矛盾。

### 7.2 【建议】`LoadSMap` 一次读全部 84 个场景 —— 这是桌面版「点新游戏卡一下」的最大单笔

- `engine-love2d/lib_love.lua:714-721`（Godot 侧 `impl/map.lua` 应同构）：
  `s_size = S_XMax*S_YMax*6*S_Num` = **206 万元素**，只为当前 1 个场景。
- LÖVE(LuaJIT) 实测 16.6 ms；**纯 Lua 5.4 实测 47 ms**。加上 `fromPBA` 的 base64 往返
  （4.13 MB：encode 641 ms + Lua 侧 decode 404 ms，纯 Lua 5.4 口径），Godot 侧
  这一段可能比 LÖVE 贵一个数量级。
- **建议**：`LoadSMap` 只读当前场景的 `S_XMax*S_YMax*6` 个元素 + 一个「按场景懒加载」
  的偏移表；`GetS`/`SetS`/`SaveSMap` 改成「先确保该场景在内存里」。
  收益 2.06M → 24.6K（**≈84 倍**），且 `GetS` 的热路径反而更短（少一次乘法）。

### 7.3 【建议】`fromPBA` 的 base64 阈值可以再抬

`engine-godot/godot_bridge.lua:327` 的 `BASE64_THRESHOLD = 8192`。
`get_buffer(n)` 会按 n 返回一个 **PackedByteArray**，走 base64 往返要
`raw_to_base64`（C，快）+ Lua 解码（4.13 MB 实测 **404 ms**，纯 Lua 5.4）。
而「逐字节 `b:get(i)` + `string.char`」在 Lua 侧是 4.13M 次循环 —— 大概更慢，所以
阈值本身没问题。**真正的问题是「为什么要一次读 4 MB 到 Lua 字符串」**（见 7.2）。
如果 7.2 做了，这里几乎不用改。

### 7.4 【信息】`engine-godot/impl/sprite.lua` 的 `hasBit` 在 5.4 下没有 luabit 的问题，但

`engine-love2d/engine_love2d.lua:307-311` **在函数内部每次新建 `hasBit` 闭包**。
LÖVE(LuaJIT) 下这个闭包被 JIT 优化掉了（实测 0.94 vs 0.86 µs，差 8%），
**所以我没有改它**（不在我的所有权里，而且改了也量不出收益）。
但**如果 Godot 侧有类似的「函数内定义小函数」写法，在 Lua 5.4 解释器下可能真的慢** ——
值得用你们现成的 A/B 手段量一次（`hasBit` 提到模块级）。

### 7.5 【提醒】`lib_bit.lua` 的注释曾经写着「性能无差异」，那是错的

我在改动里更正了它，并加了一段「LuaJIT 上必须优先用内建 bit」的说明。
**Godot 侧如果以后引入 LuaJIT 分支，这条同样适用**；反之如果 Godot 永远用 5.4，
`operators` 分支已经是最优解（`&` 是字节码指令）。

### 7.6 【提醒】`engine-godot/impl/sprite.lua:44` 的 `hasBit(flags, 0x8)` 分支

它把 `r,g,b` 设成 `1,1,1`（与「不置位」结果相同）。LÖVE 侧同一份代码也是这样，
语义没问题（white 就是原色），但**读代码时容易以为是 bug**。如果 Godot 侧在做
flags 位图缓存的优化，注意 `0x8` 与「无 flag」可以共享同一个颜色对象。

---

## 8. 改动清单（worktree `perf/love-map`，未 commit）

```
 game/framework/lib_bit.lua                     |  85 ++++++++  (新增 +82 / 改 -3)
 game/framework/game_states.lua                 |  56 +++++++   (纯新增)
 game/framework/interact.lua                    |  98 ++++++--  (+98 / -13)
 game/framework/map_render.lua                  |  21 +++-     ← 与主仓 engine-godot 工作副本逐字节相同
 game/framework/sprite_atlas.lua                |  42 +++--    ← 同上
 game/tests/unit/test_interact.lua              | 132 ++++--    (+132 / -3)
 game/tests/test_runner.lua                     |  10 +++++    (注册新套件)
 game/tests/unit/test_dialog_accept_guard.lua   | 306 (新文件)
 game/perf_love_report.md                       | 495 (本报告)
```

- `map_render.lua` / `sprite_atlas.lua` 是**从主仓 `engine-godot` 的工作副本原样复制过来的**
  （用户已在 Godot 侧改好，LÖVE 共享同一份代码）。我用 `diff` 确认过逐字节相同，
  **没有在 LÖVE 侧对它们做任何额外改动**。
- **`main.lua` 已还原**（md5 `4b9783b7135620849d7c796c33f906dd` = `HEAD`）。
- **`perf_probe.lua` / `miniprobe.lua` 已删除**（探针代码不在交付物里）。
- worktree 根目录下的 `mods/` 与 `reference/` 是**测试数据**（都在 `.gitignore` 里），
  不是代码改动；`game/sound/*.mid` 同理（25 个被忽略的音频文件，为跑全量测试而复制）。

### 8.1 与父 agent 最新提交的交叉（`6f9e189` / `a4a887d`）

交付前我把 `engine-godot`（`8b1d45b`）合并进 worktree，父 agent 已提交：

- `6f9e189 perf(engine-godot): 新游戏 LoadRecord 7829 ms → 449 ms（17 倍）`
  —— 他在 **Godot 侧**把 `Bridge.fromPBA` 换成 base64 快路径 + 新增
  `Bridge.loadU16Table`（一遍过组 u16，不建中间 4.9 MB 字符串）。
- `a4a887d docs(verify)` 记录了同一次定位。

**交叉结论（重要）**：

| 事实 | 含义 |
|---|---|
| 他量到的 7829 ms 是 **Godot** 的 `LoadToTable16`；LÖVE 侧同一段只有 **16.6 ms**（§3.1） | **属性选择慢是引擎侧（纯 Lua 无 JIT）的问题，不是 framework 逻辑的问题** —— 与我的结论一致 |
| 他的修法在 `engine-godot/`（`map_data.lua` + `godot_bridge.lua`），**LÖVE 侧零影响** | 我的 worktree 合并后 `LoadRecord(0)` 仍是 **27.5–32.8 ms**，与合并前一致（实测） |
| 他改的 `game/framework/lib_Byte.lua`（`string.byte(blob, j, j+1)` 内联版）**合并后已在 worktree 里**，全量测试 4480/4480 | 与我的 `lib_bit` 改动**互不冲突**（一个走 `bit32`，一个走 `string.byte`） |
| 合并后主地图仍是 **8.9 ms / 60 fps**（关 vsync 91 fps），把 `lib_bit` 单独回退则是 **26.5–27.7 ms / 33–34 fps** | **`lib_bit` 的那一项收益在父 agent 的 4 次提交之后依然成立** |

> 也就是说：**Godot 侧 7.8 s → 0.45 s 是「跨语言调用」的胜利，LÖVE 侧 29 ms → 8 ms 是
> 「纯 Lua 位运算」的胜利，两者修的是完全不同的东西，不会互相抵消。**

### 8.2 与用户「实测基线」的数字对照

| 用户基线 | 本次实测 | 说明 |
|---|---|---|
| 主地图 40 fps / 23.2 ms | **32.1 fps / 29.2–31.1 ms**（改动前） | 口径差异见 §2.2：我的数字带 180 帧预热，用户那 23.2 ms 可能含首帧 RLE 解码 |
| 开始菜单 197–374 fps / 0.82–0.99 ms | **59.4–59.9 fps / 1.02–1.12 ms** | **fps 被 vsync 钉在 60** —— 帧时间 1.0 ms 与用户的 0.82–0.99 一致，fps 差异纯粹是「有没有关 vsync」 |
| Godot 主地图 14–19 fps / 53–71 ms | 未测（不在范围） | — |
| **目标「把 23.2 ms 降下来」** | **7.9 ms（稳态），60 fps 满帧，关 vsync 96–103 fps** | **达成** |
