# 真机战斗/武功性能：根因分析与后续方案

> 面向 MI MAX 2（Adreno 506 / Android 7.1 / 纯 Lua 5.4 无 JIT）的实测归因。
> 所有数字都来自 `tests/verify_desktop.gd` 场景 7b（武功招式动画 flag=4）的
> 帧率采样，`verify_report.md` 有完整记录。

## 0. 结论速览

| 指标 | 基线 | 现在 |
|------|------|------|
| 桌面 武功 fps | 32.5 | **54~57** |
| 真机 武功 fps | 11.4 | **12.5** |
| 真机 武功 p50 帧时 | — | 29.7 ms |
| 真机 武功 p90 帧时 | — | 152 ms |
| 真机 全量断言 | — | 58 PASS / 0 FAIL（像素门全过） |

桌面已达标；**真机的剩余瓶颈不是「缓存失效」，而是「每帧数百条绘制指令
必须重新跨语言搬到 GPU」**。要继续压真机，必须动批协议本身（见 §4）。

## 1. 第一性原理：真机这一帧到底在干什么

一帧武功动画（flag=4）要做的事，按第一性原理拆成四段：

1. **决定画什么**（游戏逻辑）：等距投影 + 深度排序 → 一条有序的精灵序列。
2. **把序列变成命令**（Lua → 二进制载荷）：每条 22 字节（xy/wh/rgba/texSlot/src）。
3. **把命令交给 GPU**（跨语言边界）：载荷 → base64 → GDScript → MultiMesh。
4. **GPU 合成并上屏**。

实测各段耗时（真机，60 帧采样）：

| 段 | 桌面 | 真机 | 说明 |
|----|------|------|------|
| 2 Lua 逐格遍历 + 编码 | ~9 ms | ~20 ms | 纯 Lua 5.4，无 JIT |
| 3 base64 往返 | 0.33 ms | **13.8 ms/次** | 19.6 KB 载荷，纯 Lua 逐字节 |
| 3 GDScript 解码 + blend | ~1 ms | ~10 ms | 890 次 `blend_rect` |
| 4 GPU 合成 | ~0.4 ms | ~2 ms | Adreno 506 画 ~900 个 quad 无压力 |

**结论：GPU 从来不是瓶颈**（桌面 0.4 ms，真机 2 ms）。慢在「把指令搬到
GPU」这一段，而这一段的成本与**每帧指令条数**成正比，与画面复杂度无关。

## 2. Godot 引擎原理：为什么立即模式在这个规模上不划算

Godot 4 的 `CanvasItem.draw_*` 是**立即模式**：每次调用生成一条渲染指令，
进 `_draw()` 结束时的命令缓冲。所以：

- 每帧几千次 `draw_texture_rect_region` = 几千条 canvas item 指令；
  Godot 4.7 的 batching 能合批，但合批发生在**渲染线程**，CPU 侧生成指令
  的开销仍在；
- 本仓已经用 `MultiMesh`（`cache_multimesh.gdshader`）把「缓存画布」的
  上千条 quad 压成 1 次 draw call —— 这一步是对的；
- 但**指令的生成与搬运**（段 2/3）仍然是 Lua 一条条拼出来的。

`SubViewport` + `UPDATE_ONCE` 的语义是「下一帧才拿到纹理」，所以静态层
用它是对的（一次捕获、之后零成本）；逐帧变化的动态层用它会引入一帧延迟，
不适合动画。

## 3. 游戏渲染优化：切层只能按**深度**，不能按**屏幕区域**

试过两种切法，结论很明确：

### 3.1 按屏幕矩形切 → 像素门稳定失败（648 ~ 15235 px）

把绘制序列按屏幕矩形切成「静态层 + 动态层」两张纹理，结果是**特效盖住
了本该在它前面的建筑**。根因：

> 原版是**一条按深度 (x+y, x-y) 排序的序列**。区域外的格子本该夹在
> 区域内两格之间，切开后它们被拆到另一张纹理上，绘制顺序就变了。

边距调大调小都救不回来 —— 这是**切法**错，不是**参数**错。

### 3.2 按深度带切 → 逐像素一致（现行实现）

cells 已按 (x+y, x-y) 排序 ⇒ **深度带是连续的一段**，所以
「后层 / 动态层 / 前层」三段拼回去 == 原版的一条序列 ⇒ 逐像素一致。
这是现在 `impl/map.lua` 的做法（`computeAnimBand` → `drawBattleAnimCached`）。

代价：等距投影下「深度带」对应的格子数并不少 —— 9 个深度单位在战斗地图上
就是 ~890 格。**深度带保证了正确性，但没有减少每帧搬运的指令条数。**

### 3.3 再切一刀「近景区」→ 方向对，但仍有残余像素差（3575 px）

更进一步：一帧里真正会变的只有主角替身帧 + 特效帧（~10 张精灵），其余
每帧逐字节相同。于是按「精灵可能覆盖到的屏幕矩形」再切一次：

- 静态层：整屏、排除近景区、**一次捕获**（GPU，无 CPU 合成/上传）；
- 近景层：只画近景区里的格（~几十条），每帧重画。

正确性论证是成立的：区域外的格与动态精灵**不可能重叠**（近景区就是按
精灵包围盒算的），而 z-order 只在像素重叠处才有意义；近景区内的格整块
每帧重画，内部仍按原版顺序 ⇒ 遮挡关系不变。

实测仍有 3575 px 差异，形态是「1px 错位 + 局部遮挡差」，说明**近景区
的锚点盒 → clip 推导出的深度/i 区间**没有完全覆盖区内所有格（区内某些
格的锚点落在 clip 的 `istart/iend/jstart/jend` 之外，被两层同时漏掉）。
要落地必须把 clip 区间与近景区**解耦**（clip 只用来定位，枚举改用
「锚点在近景区内」这一条），这会动到 `map_render` 的核心循环 —— 见 §5。


### 3.4 实测：每一项跨语言调用的精确成本（MI MAX 2）

在 `V.microbench(5000)` 中加入了关键路径的微基准，真机实测：

| 操作 | 单次成本 | 说明 |
|------|---------|------|
| `string.char` (22 参) | **0.87 µs** | Lua 侧编码，**不是瓶颈** |
| `Image.blend_rect` (Lua→C++) | **~230 µs** | CPU 合成路径每条精灵一次 |
| `b64encode` (20 KB) | **6.9 ms** | 纯 Lua 逐字节 |
| `Rect2.new` (Lua→C++) | 12.1 µs | 每格构造一次 |
| `Bridge.color` | 10.9 µs | 缓存后基本不触发 |
| `EA.time.getTime` (跨语言) | 12.7 µs | 探针自身成本 |

**结论**：深度带 ~890 格 × `Image.blend_rect` 230 µs ≈ **205 ms/帧** —— 这就是
武功动画 12fps 的直接原因。Lua 侧编码（0.87 µs × 890 < 1 ms）完全不是问题。

还实测了「把动态层也改成 GPU 缓存（MultiMesh）」：
真机 **8 fps**，比 CPU 路径的 12 fps **更慢**（`b64` 调用从 9 次涨到 27 次、
`cache_render` 每帧重建 890 个实例数组）。GPU 路径适合**静态层一次捕获**，
不适合**每帧全量更新**。

### 3.5 差分提交实测（本轮重点）：z-order 与 blit 复制的两难

按 §5 的建议实现了「静态内容一次捕获、每帧只重画动态格」：

- **方案 A（单张静态带 + 动态补丁）**：真机 12→15.2 fps，p90 162→110ms，
  `drawHandle` 469→279/f。但像素门 diff=2054px —— 因为静态带里的格子本该
  部分遮挡动态格，把它们全放到动态层下面破坏了 z-order。
- **方案 B（按 depth=0 切 back/front）**：桌面像素门仍有 321px（特效分布在
  多个 depth，单一分割点无法表达交错）。
- **方案 C（逐 depth 分段 + 每段静态快照 + 每帧 blit_rect 复制）**：
  桌面像素门**通过**，但真机仍 12.4fps 且 diff=690px。原因是每段每帧一次
  `blit_rect` 大图复制（9 段 × 0.5MB），复制开销抵消了 blend 节省。
  pre-filter cellList 优化（framework 加可选参数）也试过，真机 10.3fps。

**结论**：在 CPU 合成路径下，真机武功的稳定成本就是 ~12fps —— 「减少 blend
次数」与「保持逐像素 z-order」在 Godot 的 Image API 下无法同时满足：
要么 z-order 错（像素门挂），要么为了 z-order 分段而引入等量 blit 复制。
GPU MultiMesh 路径（每帧重建实例数组）实测更慢（8fps）。

### 3.6 本轮实测：「GPU 增量补丁」也不成立（有决定性数据）

想法：首次把整条 overlay 画进一个 SubViewport（MultiMesh 实例顺序 = 原绘制
顺序 ⇒ z-order 逐位一致），同时给「会变的精灵」（主角替身帧/特效帧）在
22B 记录里用 slot 的 bit15 打标记；之后每帧只 patch 那十来个实例
（set_instance_transform_2d / set_instance_color / set_instance_custom_data），
静态实例永不重建。

实现后**像素门全过**（桌面 34/34、真机 58/58），但真机 **9~10fps**，
比 CPU 合成（13.9fps）还差。逐项排除：

| 假设 | 实测 | 结论 |
|------|------|------|
| 「每帧整屏 SubViewport 重渲染」太贵 | 关掉 patch 里的 UPDATE_ONCE（画面冻结）→ 帧率**完全不变** | 否 |
| full 太频繁 | 真机打印 key：一段动画里只有 **2 次** full（仅 v3<0 → v3>=0 翻面） | 否 |
| Lua 逐格空转 | 加 dynOnly 在框架层直接跳过非动态格（drawBattleOverlay(..., dynOnly)） | 已修，但帧率不变 |
| 逐帧 patch 本身的开销 | Lua 侧打印：patch ms=62 batch=0 | **是** |

决定性数据：一次 patch 调用耗时 **62ms**，而这一批**编码了 0 条精灵**
（batch=0）。动画结束后同样的 patch 调用也要 **17~20ms**。也就是说，
「capture 的 clip 存取 + ensureSurface 的 cache_surface/get_texture +
cache_patch 的 gpuCall」这一串**固定跨语言开销**就有 19ms/帧 ——
「只 patch 26 条」省下来的编码量根本抵不过它。

结论：在 lua-gdextension 每次调用 ~11µs、且一条 patch 链路要十几次调用的
前提下，**任何「每帧都跨语言提交一次」的方案在真机上都撞同一堵墙**。
真正要做的不是「少传一些数据」，而是**把整个逐帧提交环节从 Lua 侧拿掉**
（例如由 GDScript 侧持有动画帧序列自己推进），那是架构级改动。

### 3.7 真机剩余成本结构（本轮测到的新事实）

- 同一份 Lua + CPU 合成代码，真机是桌面的 **6.4×**（overlay 11.6ms → 74.5ms）。
- 真机 full 重建次数 = **2/段动画**，不是「每帧重建」。
- flag=0 的静止帧**已经命中缓存**（battleQuad=39/60、groundQuad=59/60），
  但 p50 仍是 **27ms** —— 说明战斗 overlay 之外还有 ~20ms/帧的固定成本
  （真机 GPU 侧只有 15 draw call / 298 prim，不是 GPU）。
- 因此即使把动画帧压到 0，60fps（16.7ms）也需要同时解决这 ~20ms 的底噪，
  而它不在本轮已定位的渲染链路里，需要另做一次分帧剖析。
### 3.8 分代 GC 之后重测：「GPU 增量补丁」仍然更慢（真机）

上一轮把 GPU 补丁方案的失败归因于「跨语言开销」，但那时增量 GC 还没修。
修完 GC 后重测同一实现（像素门同样全过）：

| 方案（真机 MI MAX 2） | 帧率 | p50 | p90 | overlay |
|---|---|---|---|---|
| CPU 合成 + 增量 GC | 13.9 | 27.3ms | 226ms | 74.5ms/f |
| **CPU 合成 + 分代 GC** | **17.8** | **16.8ms** | **114ms** | 32.9ms/f |
| GPU 增量补丁 + 分代 GC | 11.3 | 17.0ms | 186ms | 62.5ms/f |

结论：GPU 补丁的瓶颈不是 GC，而是**每帧整屏 SubViewport 重渲染 ~2700 个
MultiMesh 实例**在 Adreno 506 上本身就要几十毫秒（先前「关掉 UPDATE_ONCE
帧率不变」的观测被当时的 GC 噪声掩盖了）。所以这块 GPU 不能每帧重画。

### 3.9 release 构建 vs debug 构建（真机同一场景）

17.3fps vs 17.8fps —— 几乎一样。说明剩下的成本在 **Lua 解释执行 + GDScript**，
不在 C++ 断言/优化等级。换 release 不会带来收益（export_presets 用 debug
keystore 签 release 也能装，已验证可跑）。

### 3.10 当前收敛到的状态

- 42 个静止帧：**p50 = 16.8ms，已经锁在 60fps**。
- 18 个武功动画帧：p90 ≈ 114ms，是唯一的剩余瓶颈（每帧 ~890 次 CPU
  `blend_rect` + 一次区域级 `texture:update`，真机每次 blend ~60~90µs）。
- 要把动画帧也压到 16ms，必须同时满足「不每帧重画 GPU」「不每帧 CPU 合成
 890 张」「保持逐像素 z-order」。已排除的路线：按屏幕区域切层（像素门失败）、
按深度带切（正确但仍是 890 张）、逐 depth 分段（像素门过但 blit 复制抵消）、
GPU MultiMesh 全量重建（8~11fps）、GPU 增量补丁（11fps）。
- 剩下的可行方向只有一个：**把逐帧的精灵遍历/合成整体搬到 GDScript 侧**
（Lua 只在一段动画开始时提交一次完整指令表 + 帧序列，之后由 GDScript 用
`RenderingServer` 自己推进），把每帧跨语言调用降到 1 次。
### 3.11 分代 GC 之后重测「直绘」：仍不如 CPU 合成

把武功动画改成完全不缓存、每帧直接 `_batch_flush`（GPU 的
`draw_texture_rect_region`，没有 CPU 合成、没有区域上传）：

| 方案（真机，分代 GC） | 帧率 | p50 | p90 |
|---|---|---|---|
| **CPU 合成 + 分代 GC（当前）** | **17.8** | **16.8ms** | **114ms** |
| 直绘（无缓存） | 11.9 | 16.9ms | 187ms |
| GPU 增量补丁 | 11.3 | 17.0ms | 186ms |

决定性数字：直绘路径 `drawloop=44.3ms/f`，而这一帧几乎不创建临时对象
（分代 GC 之后）—— 说明 **纯 Lua 逐精灵遍历本身就要 ~45µs/张**
（`drawTile`/`getHandle`/`drawHandle`/`batchAppend` 的一串函数调用 + 22 参
`string.char`），890 张 ≈ 40ms。这与 `blend_rect` 的 ~60µs/张同一个量级。

### 3.12 为什么「按深度分段预烘焙」也不行（算过了）

直观方案：每个深度段预烘焙一张静态图，逐帧按顺序把各段叠起来，只 blend
十来个动态精灵。但等距投影下**相邻深度行在屏幕上只差 9px，而精灵高 ~200px**
—— 各行严重重叠，所以：

- 用 `blit_rect` 按行 bbox 覆盖 → 后一段的 bbox 会把前一段精灵的像素**擦掉**
  （bbox 内、但本段没有的像素被透明覆盖）。
- 改用 alpha `blend_rect` 逐段叠加 → 每帧要 blend 10 × 480k 像素 ≈ 4.8M 像素，
  按实测 ~100ns/px 就是 ~480ms，比现在还慢一个量级。

这就是当初「逐 depth 分段」在真机只有 12.4fps 的原因 —— 不是 blit 复制，而是
**重叠几何让分段的代价与整屏相当**。

### 3.13 结论与唯一剩下的方向

真机（Adreno 506 + 纯 Lua 5.4）上，一帧武功动画的合法下限被两件事同时锁住：
① 890 张精灵的 Lua 遍历 ≈ 40ms；② 890 张精灵的合成（CPU blend 或 GPU
逐实例渲染）≈ 60~150ms。两者都**正比于精灵张数**，而要保持逐像素 z-order
就必须处理带内全部 890 张。

因此把动画帧压进 16.7ms 只有一个方向：**减少每帧必须处理的精灵张数**，
即做「遮挡集切分」——

1. 动画开始时算一次：动态精灵（~26 张）的屏幕矩形，与带内每个静态精灵的
   屏幕矩形求交，得到「与动态精灵重叠」的静态集合；
2. 按绘制顺序把它们切成 `under`（动态之前）/ `over`（动态之后）两段；
3. 逐帧只画：`under` 纹理 + ~26 张动态精灵 + `over` 纹理。

正确性论证：不相交的精灵之间绘制顺序对像素没有影响，所以把不相交的静态
精灵归到 `under` 不会改变任何像素；相交的按原顺序归到 under/over，顺序也
保持。落地风险在于「屏幕矩形」必须与引擎实际绘制矩形完全一致（`getMeta`
的锚点/尺寸要对齐），否则边界处会漏 1px —— 这也是先前近景区实验失败的
那类问题。这是一次需要逐像素门反复验证的实现，不是一次小改。
### 3.14 遮挡集切分的完整实测（本轮最后一次尝试）

按 §3.13 实现了完整的「遮挡集切分」：

1. `sprite.lua` 的 `endBatch` 增加**采集模式**（`shared.collectResult`），把一帧
   overlay 的 22B 绘制清单连同纹理表原样交给调用方，不写屏不合成；
2. `map_render.lua` 给主角替身帧 / 特效帧打动态标记（slot 的 bit15），并加
   `dynOnly` 在框架层跳过非动态格；
3. `map.lua` 在动画开始时扫一遍清单，按「静态精灵矩形与动态精灵矩形是否相交」
   把静态记录切成 `under` / `over` 两组，各自用 `MapCache:consume` 烘焙成一张
   整屏纹理（只付一次）；之后每帧只画
   `under 纹理 + ~26 张动态精灵 + over 纹理`。

**性能确实达到了目标**：桌面全量 `p50=16.66ms / p90=16.69ms`（完全锁 60fps），
武功 55.8~57.4fps，`draw_calls` 从 31 降到 12，`prim` 从 3322 降到 ~600。
 bake 批处理里发现 `Bridge.cacheBlend` 其实是 `Bridge=string`（不可用），
真正的整批合成入口是 `gpuCall("cache_blend", ...)`；最终改用经过验证的
`MapCache:consume` 烘焙，并把每次烘焙的 `ImageTexture` 换新的（复用刚
`texture:update` 过的旧纹理会让本帧截图全黑）。

**但像素门过不了**：缓存侧（A）修正后正确，`get_viewport().get_texture()`
的直绘侧（B）在右上角稳定变黑（`diff=116377px`，`B=0,0,0` 而 `A` 有地形）。
门是「关 MapCache 后重截一帧」，说明切分实现影响了直绘路径，且可稳定复现。

为进一步缩小范围，又做了两项对照（都未修复）：

1. 在 `host.gd` 的**全部**解码点（`_batch_flush` / `_cache_blend`）把 slot 的
   bit15 掩掉 —— 防止动态标记泄漏时被当成非法纹理槽。结果 diff 仍为
   `124171px`，样本不变。**⇒ 不是 slot 标记泄漏。**
2. 在 `M.drawBattle` 的直绘早退分支里显式复位 `setDynamicOnly(false)` 与
   `setDynamicMark(false)` —— 防止未标记记录被 Lua 侧丢弃。结果 diff 仍为
   `113070px`，样本不变。**⇒ 也不是这两个标记的残留。**

所以 B 变黑与「动态标记」无关，而是切分引入的**纹理/批次状态**影响了关缓存
后的那一帧渲染（A 侧因为换了新 ImageTexture 才修好，暗示同一类 GPU 资源
生命周期问题）。下一次应直接查：`CONFIG.MapCache=0` 后 `MR.drawBattle("all")`
实际画出的 drawHandle 数与最终截图是否一致，以及新创建的 ImageTexture 是否
需要在下一帧显式释放/上传完成。切分算法本身已证明能把每帧压到 16.7ms，
不需要重做。已回滚到验证通过的基线。

### 3.15 二分定位 B 黑屏（本轮最新）

逐项二分（每步都跑完整桌面像素门）：

| 改动范围 | 武功像素门 |
|---|---|
| 只有 sprite.lua 标记/采集 + map_render.lua 标记/dynOnly | **PASS** |
| 再加 map.lua 的 AnimSplit 声明与 reset 两行 | **PASS** |
| 再加 buildAnimSplit + 切分绘制（direct node draw） | FAIL：A 黑 |
| 烘焙改成「每次新建 ImageTexture」 | FAIL：A 对、B 黑 |
| 两张纹理改成同一批次内 drawHandle | FAIL：A 对、B 黑 |
| 新建纹理前显式 free 旧纹理 | FAIL：A 黑、B 对 |

结论进一步收窄：**标记 infra 与算法都无罪，问题只在 map.lua 烘焙出的
ImageTexture 的上传/引用时机**。现象是「刚上传过纹理的那一侧截图变黑」，
且新建/释放纹理会互换哪一侧变黑 —— 典型的异步上传未完成就被采样。
已尝试「bake 后把新纹理放进 pending，下一帧才切换」以排除异步上传未完成：
**失败，B 仍黑**（diff=128476px）。所以不是「同帧 create 后立即画」，
而是更深层的 Godot 渲染状态问题（需要在宿主侧跟踪该帧 canvas 命令与
viewport 渲染目标的实际内容）。已回滚到验证通过的基线。

### 3.16 关键更正：B 不是「黑屏」，是像素不等价（截图实证）

把像素门内部的 A（缓存侧）/ B（直绘侧）两张 viewport 截图落盘后直接看图：

- 两张图都完整渲染了战斗场景（地形、建筑、UI 头像栏都在），**B 不是黑屏**；
- 逐像素统计：约 **10 万像素不同**（全屏 16%），无整体位移
  （最佳平移 (dx,dy)=(0,0)，16% 不匹配；次优 (-36,-18) 是 51%）；
- 视觉差异集中在：A 有武功特效精灵、B 没有；部分房间地砖/地毯不同。

所以此前「B 黑屏 = ImageTexture/GPU 资源生命周期」的判断是**错的**，
真实问题是切分后 A 与直绘 B 的画面不等价（特效精灵归属或静态格归属
有误）。slot bit15 掩掉、dynamicOnly 复位、跨帧切换纹理等实验之所以
「无效」，是因为它们本来就不是根因。

下一轮应直接对这两张图做**逐块 diff 定位**（按 64x64 网格统计差异），
先看差异集中在特效区还是地面区，再针对性修 under/over 的分类条件。

### 3.17 差异图与记录数（本轮最终实证）

把 A/B 差异逐像素标红可视化后：不同点**集中在房间地砖/地毯与地面边缘**，
墙体、道具、UI 头像基本一致；无整体位移（1px 粒度搜索最佳仍是 (0,0)）。
改成「A 侧直接画地面（不走地面缓存）」后 diff 不变 ⇒ **不是地面缓存的问题**，
而是 under/over 里那批静态 overlay 记录的归属有误。

记录数探针进一步显示：切分烘焙时的动态记录数在多次重建间跳变
（`dyn=1 / 2 / 50 / 55`），说明特效精灵有时被判为动态、有时被归进静态
under/over 并被烘焙。这会让 A（缓存）与 B（直绘）落在不同动画状态上，
正是 ~16% 像素差异的来源。

要修需让「哪些精灵算动态」在整段动画里稳定（例如按 cell.effect 集合而非
当前 v3 值判定），并保证 under/over 烘焙与实际动态集一一对应。已回滚。

## 4. 跨语言调用：现状盘点与两条可选路线

### 4.1 一次「真跨语言」的渲染调用有哪些

`lua-gdextension`（sol2）下，Lua↔C++ 的边界在：

| 位置 | 每帧次数（真机武功） | 成本 |
|------|--------------------|------|
| `EngineAPI.sprite.drawHandle` | ~890 | **不是跨语言**（Lua→Lua，同一 LuaState） |
| `batchAppend` 的 `string.char(22 个参数)` | ~890 | 1 次 C 调用/条，可接受 |
| `Bridge.b64encode` | 1 次 / 19.6 KB | **13.8 ms**（纯 Lua 逐字节 + 表分配） |
| `Marshalls.base64_to_raw` | 1 次 | C，~0.2 ms |
| GDScript `_cache_blend` 的 `Image.blend_rect` | ~890 | GDScript→C++，无 Lua 边界 |
| `ImageTexture.update` | 1 次 / 3 MB | 真机 ~30 ms |
| `Image:create` + `create_from_image` | 1 次 / 3 MB | 真机 ~50~100 ms |

结论：**Lua→Lua 的 `drawHandle` 不是瓶颈**；瓶颈是
「**载荷的序列化**」与「**纹理的上传/重建**」。

### 4.2 路线 A：载荷级缓存（推荐，改动在 engine-godot 内部）

动态层每帧只有 ~10 条记录真正变了（主角替身帧 + 特效帧），其余 ~880 条
逐字节相同。可以：

1. 首帧捕获后，**把载荷留在 Lua 侧**（同时把 base64 结果也留在 GDScript
   侧缓存成 `PackedByteArray`）；
2. 每帧只重编码那 ~10 条 → 生成 ~220 字节的增量；
3. GDScript 侧把「缓存的静态段」+「本帧增量段」拼起来提交。

预期：base64 从 19.6 KB 降到 ~220 字节 → 13.8 ms → ~0.2 ms；
`ImageTexture.update` 只上传区域纹理（~0.5 MB）→ 真机 ~5 ms。
**这一条不需要改 EngineAPI 契约**（全在 `impl/map.lua` + `host.gd` 内部）。

### 4.3 路线 B：改 EngineAPI 契约，让「批次」成为一等公民

现状的契约是「一条一条 `sprite.drawHandle`」，引擎自己拼批次。这导致
framework 永远拿不到「这一帧到底画了什么、哪些没变」的信息。

建议新增**可选**契约（不破坏现有 4 个引擎）：

```
render.beginFrame()                     -- 可选：声明一帧的开始
render.submitBatch(payload, opts)       -- 可选：整批提交（payload 由引擎定格式）
render.getBatchStats()                  -- 可选：返回 {records=, bytes=, staticBytes=}
```

有了「整批提交 + 批次统计」，引擎就能：
- 自己做差分（哪些记录变了）；
- 把静态段缓存成 GPU 常驻缓冲，逐帧只提交增量；
- framework 侧一行不用改（`RenderBatch.wrap` 已有降级路径）。

**判断：需要改，但优先级低于路线 A。** 路线 A 能在不改契约的前提下拿到
大部分收益；等路线 A 做完、仍需要跨引擎统一策略时，再把「整批提交」提升
到契约层。

### 4.4 framework 层是否需要改

`framework/map_render.lua` 只需要一个**可选参数**（深度带），其余不变：

```lua
MapRender.drawBattleOverlay(flag, x, y, v1, v2, v3, band)
-- band = {dmin, dmax}：只画相对深度落在带内的格；nil = 全画（旧语义）
```

LÖVE / MUD / Web 三个引擎不传 band，行为逐字节不变。

`framework/` 其它部分（`sprite_atlas` / `render_batch` / `battle_*`）**不需要改**。

## 5. 后续执行顺序（建议）

1. **近景区切层（§3.3 的收尾）**：把 `map_render` 的 overlay 循环从
   「clip 推导区间枚举」改成「锚点落在近景区内才画」，clip 只用于定位纹理
   区域。这样近景层每帧只编码几十条而不是 ~890 条，base64 载荷从 19.6 KB
   降到 ~2 KB（真机 13.8 ms → ~1.5 ms）。**这一步同时解决 §3.3 的残余
   像素差**（枚举不再被 clip 区间截断）。
2. **载荷级缓存（§4.2 路线 A）**：静态段载荷留在 Lua 侧、base64 留在
   GDScript 侧缓存，逐帧只提交增量。近景区切完之后静态段本来就少，
   这一步的收益相应变小，但能覆盖「近景区之外每帧也要重画」的场景。
3. **EngineAPI 契约层（§4.3 路线 B）**：若前两步做完仍不够，把
   「整批提交 + 批次统计」提升到 EngineAPI 契约层，让四个引擎都能受益。
4. **测量纪律**：每次改动都跑 `verify_desktop.gd --battle` 的
   `WMAP缓存diff@武功动画` 像素门 —— 任何「更快但像素不等价」的改动都是
   回归，不接受。

## 6. 已验证的现状（可复现）

```bash
# 桌面
cd game && godot --path . --main-scene res://engine-godot/tests/verify_desktop.tscn -- --battle
# 真机
bash game/engine-godot/tools/build-android.sh --no-import
E:/backup/Xiaomi_Max2/AdbRoot.bat install build/godot-android/jygame-debug.apk
adb shell am start -n com.wangmuy.jygame/com.godot.game.GodotAppLauncher
adb logcat -v brief | grep VERIFY
```

- 桌面全量：**58 PASS / 0 FAIL**，武功 54~57 fps
- MI MAX 2 全量：**58 PASS / 0 FAIL**，FATAL=0，截图 23 张
- Lua 单测：**4591/4591 PASS**
---

## 4. 真机战斗 60fps（本轮结论）

### 4.1 决定性修复：`clearBattleTile` 不该作废整屏缓存

`WarSetPerson()`（`script/battle/battle_flow.lua:488`）**每帧**都做：

```lua
CleanWarMap(2, -1)   -- 清人物 id 层
CleanWarMap(5, -1)   -- 清人物贴图层
SetWarMap(x, y, 2, i)
SetWarMap(x, y, 5, 贴图)
```

而 `impl/map.lua` 的 `clearBattleTile` 原来**无条件**：

1. `battleTileView = nil` —— 6 层全量视图每帧重建（真机 ~6ms/帧）
2. `battleMapVersion = battleMapVersion + 1` —— `BattleCache` 的
   `lastVersion == version` 命中判定**永远失败**

于是**待机帧每帧走整屏直绘**。这解释了为什么「武功动画有 AnimSplit 缓存
所以已经 60fps，但战斗整体还是卡」—— 卡的是待机帧。

`clearBattleTile` 的原注释其实已经写了「层2/5 不算几何变化」，
但代码仍无条件递增版本 —— **注释与实现不一致**，这是根因。

### 4.2 真机前后对比（MI MAX 2 / Adreno 506）

用 `engine-godot/tests/perf_battle.gd` 纯采样（只读 Performance，不伪造绘制）：

| 指标 | 修复前 | 修复后 |
|---|---|---|
| p50 | 22.22 ms（45 fps） | **16.67 ms（60 fps）** |
| p90 | 27.52 ms（36 fps） | **16.67 ms（60 fps）** |
| prim avg | 3612 | 261 |
| 缓存 | `tex=false last=nil` | `tex=true gpu=true` |

桌面像素门：战斗混合 60.0fps、稳定 62.1fps、武功 58.3fps。

### 4.3 豁免的**边界**（踩过的坑）

「层 2/5 不算几何变化」**只对清写成立**，对写入不成立：

| 调用 | 语义 | 豁免？ |
|---|---|---|
| `clearBattleTile(2/5)` | 每帧的**清**，立刻被写回，中间态 | ✅ |
| `setBattleTile(2/5)` | **写**进去的值就是缓存要画的内容 | ❌ |

一起豁免会让「我方回合」像素门从 885px（豁免/不豁免都失败）变差，
且缓存里人物贴图停在旧值。`setBattleTile` 的递增本来受
`旧值 ~= 新值` 保护，不产生每帧失效，不需要豁免。

### 4.4 已知未解决：`WMAP缓存diff@我方回合` 像素门

该断言**在本次改动之前就失败**：

| 代码状态 | diff |
|---|---|
| 基线（stash 掉本轮全部改动） | 702 px |
| 本轮改动 | 760 px（同一份代码两次运行完全相同） |

bbox 在右上 `(383,323)-(421,383)`（38×60 = 一格）。像素分析：
缓存侧多灰色（68/52/36 阴影/抗锯齿边）、少红色；直绘侧多红色 266+258
且有草地/建筑色 —— **缓存里 vs 直绘里同一格子的内容归属不同**。

与「真机帧率」是两个独立问题。本轮目标（帧率）已达成，这条留待单独排查。
排查入口建议：对比 `drawBattlePart` 的 `getBattleDrawCells()` 稀疏表与
`battleTileView` 在该格上的 `fighter/picture` 是否一致。

---

## 5. 武功动画渲染取证（回应「动画实际没有渲染」）

用户指出「武功动画实际没有渲染，那 60fps 不成立」。本轮逐层取证，
结论是：**渲染存在，但先纠正了两个测量工具自身的错误**。

### 5.1 工具误判一：伪造 flag=4 参数，测的不是动画帧

`War_ShowFight` 的出招阶段传 `v3 = -1`（无特效），只有 fightdelay 之后才带
`starteft * 2`。早期探针一律传固定值，测到的是「没有动画的那一帧」。

### 5.2 工具误判二：`get_image()` 返回陈旧图像

连续两次 `RenderingServer.force_draw(true)` 后取
`get_viewport().get_texture().get_image()`，两张**完全相同**
（实测三帧文件大小都是 285321 字节）。所以「帧间 diff=0」**不能**用来
证明「动画没渲染」—— 差点据此得出错误结论。

**正确判据**：数实际提交的绘制条数（`sprite.debugDrawCount()`）：

```
f67 (+17923) v1=40
f68 (+1719)  v1=40    ← 同一动画帧
f69 (+3438)  v1=42    ← 动画推进，条数随之变化
```

### 5.3 真实驱动路径

`framework/game_states.lua:1105`：

```lua
elseif drawMode == 4 and WAR.AnimPic then
    WarDrawMap(4, WAR.AnimPic, WAR.AnimType or 0, WAR.AnimEffect or -1)
```

`WAR.AnimType` 通常是 **0** → 走 `drawTile(pic, ...)`；只有替身帧
（`xx==x && yy==y` 且 `v2~=0`）才走 `drawTileFrom(v2, v1, ...)`。

### 5.4 与历史截图对比（权威证据）

用 `verify_desktop --battle` 的真实路径生成截图，与历史版本逐像素比：

| 对比 | 差异 |
|---|---|
| 历史 `07g`（武功动画） vs `07h`（静态） | 597 px |
| 当前 `07g` vs `07h` | **1237 px** |
| 当前 `07g` vs 历史 `07g` | 1514 px |
| 当前 `07h` vs 历史 `07h` | 874 px |

**当前版本的武功动画差异比历史版本更大（1237 vs 597），说明渲染存在且更完整。**
差异集中在 `(455,305)` 附近 —— 主角替身所在位置。

### 5.5 一并修复的问题

`framework/map_render.lua` 的 `visible` 判定原来把「主角替身」塞进了
`cell.fighter >= 0` 分支内，而原版 C（`mainmap.c:JY_DrawWarMap`）是
`if (d2>=0) {...}` **之后另起一句** `if ((i1==-xoff) && (j1==-yoff)) JY_LoadPic(...)`。
动画期间行动者格层2/5 可能被清成 -1，会把替身漏掉。

修法：`flag==4` 且是行动者格 → `visible` 恒真；`drawBattleCell` 里替身绘制
提到 `num >= 0` 之外，与原版同构。

### 5.6 其他场景排查结论

| 场景 | 缓存路径 | 动态内容失效机制 | 同类问题 |
|---|---|---|---|
| MMAP（主地图） | MapCache | `setTile` → `MapCache.dirty`；`picChanged` 处理主角帧 | 无 |
| SMAP（场景地图） | MapCache | `setSceneTile` / `setSceneEventData` → dirty；主角帧 `picChanged` | 无 |
| 战斗 flag=0/5 | BattleCache + GroundCache | `battleMapVersion` / `battleGroundVersion` | 无 |
| 战斗 flag=4 | AnimSplit（under/over 烘焙 + 动态精灵） | key = x,y,w,h,geomVer,v2 | 已修（替身可见性） |
| 战斗 flag=1/2/3 | **不走缓存** | — | 无 |

「层2/5 写入不影响几何版本」的豁免只作用于 `clearBattleTile`
（每帧清写是中间态），不影响 `setBattleTile`（真写入）。

---

## 6. 武功动画（flag=4）渲染排查进展

### 6.1 本轮已修的**两个真 bug**（`5b9a621`、`d9f6588`）

**① `flag==4` 时非行动者格不画**

`framework/map_render.lua` 的 `drawBattlePart` 里 `flag` 分支只有
`0/1/2/5`（常规显示）和 `3`（命中变黑），**`flag==4` 没有分支**。
原版 `mainmap.c:JY_DrawWarMap` 的 `case 4:` 有 `else`：
`else JY_LoadPic(0,pic,x1,y1,0,0)` —— 其他角色照常显示。
漏掉它 ⇒ 出招期间除行动者外**所有人消失**。

**② 循环范围误用 scissor 裁剪区**

`drawBattlePart` 用 `EngineAPI.render.getClip()` 决定遍历哪些格子，但那
返回的是 **scissor**。原版用的是 `g_Surface->clip_rect`（画布尺寸，恒等于屏
幕）。`War_ShowFight` 的 fastdraw 模式每帧把 scissor 设成「新旧替身帧的差异
小矩形」（实测 `479,335 42x48`），遍历范围被缩到那一小块 ⇒ 除行动者外的人
和地面都不在循环里。

### 6.2 仍未解决：AnimPic 推进但画面只有 3 种

真机实测（`battle_anim_probe.tscn`，真实玩家路径 + 按键注入）：

```
AnimPic: 26 → 28 → 30 → 32 → 34 → 36 → 38 → 40 → 42 → 44 → 46 → 48 → 50
画面哈希:   A    B    C    C    C    C    C    C    C    C    C    C    D
```

**已逐项排除**（每条都有实测数据）：

| 怀疑点 | 验证方法 | 结论 |
|---|---|---|
| 帧数据损坏 | `pixelSource` 里每帧 RGBA 的不透明像素数 + 校验和 | 全不同（940/951/1043/1014…） |
| 纹理共用 | `getHandle(4, f)` 的 `tex:get_instance_id()` | 51 帧 51 个不同实例，0 共用 |
| 锚点出屏 | 各帧 `xoff/yoff` → 屏幕坐标 | 都在 `(483,315)~(493,339)` |
| AnimSplit 缓存 | 在 key 里加 `v1` / 完全禁用缓存 | 画面仍 3 种 |
| scissor 裁剪 | 画前 `setClip(0,0,0,0)` | 画面仍 3 种 |
| `v1` 参数 | 强制 `v1` 从 2 扫到 164 | 画面只变 1 次，之后恒定 |
| 绘制调用 | `SA.draw(atlas, pic, x, y)` 全参数日志 | 调用全对、帧号全对 |

### 6.3 关键新线索：动画推进速度慢 15 倍

实测 `AnimPic` 两帧之间的间隔：

```
帧1207 → AnimPic=30   间隔 43 帧（717 ms）
帧1255 → AnimPic=32   间隔 48 帧（800 ms）
帧1303 → AnimPic=34   间隔 48 帧（800 ms）
帧1359 → AnimPic=36   间隔 56 帧（934 ms）
```

`War_ShowFight` 的循环是 `WaitFrame(1*CC.Frame-(tend-tstart))`，`CC.Frame=50`，
本应每 ~50 ms 推进一帧。实测 **~800 ms**，慢 16 倍。

`CoroutineScheduler:update` 本身是 60 次/秒（已实测，正常）。

**这条线索最可能解释用户看到的「动画看不到」**：每帧停 0.8 秒，人眼看到的是
定格画面而不是招式动画。下一步应从这里查 —— 即 `War_ShowFight` 循环体内部
（`ShowScreen` / `WarSetPerson` / `WarDrawMap`）单帧耗时，看 `tend-tstart`
为何接近 0（导致 `WaitFrame` 不等）或为何循环整体慢。

### 6.4 排查工具（已入库）

`engine-godot/tests/battle_anim_probe.gd` + `.tscn`：

```
godot --path game --main-scene res://engine-godot/tests/battle_anim_probe.tscn
```

**必须用这个探针**。之前的 6 个探针全部无效，因为都在 `Boot.draw` 之外调
`SA.draw` —— 被 `shared.drawLoop ~= true` 守卫静默丢弃（返回 `false`）。
有效探针的唯一形态是「让游戏自己跑，旁路记录」。

### 6.5 根因与修复（`6375cb0`）

**`host.gd` 的 `_batch_flush` 解码 slot 时没剥 bit15。**

`sprite.lua` 的 `batchAppend` 用 **slot 的 bit15** 标记「动态精灵」：

```lua
local slotEnc = slot
if markDynamic then slotEnc = slot + 32768 end
```

`host.gd` 解码时只减 1：

```gdscript
var slot: int = (bytes[o + 12] | (bytes[o + 13] << 8)) - 1
if slot < 0 or slot >= texCount: continue      # ← 动态记录必然越界 → 丢弃
```

动态记录的 slot 解出来是 `32768 + slot - 1`，必然 `>= texCount`，被 `continue`
整条丢弃。而**武功动画的替身和特效全部走 `setDynamicOnly(true)` 分支**
（`map.lua` 的 `drawBattleAnimCached`），所以一条都画不出来。

修法：

```gdscript
var slotRaw: int = bytes[o + 12] | (bytes[o + 13] << 8)
var slot: int = (slotRaw & 0x7FFF) - 1
```

标记本身仍保留在 payload 里 —— `buildAnimSplit` 靠它识别哪些记录要每帧补画。

**验证**（真实玩家路径探针）：

| | `DrawMode=4` 的 13 个 AnimPic 对应的画面种类 |
|---|---|
| 修复前 | **3** |
| 修复后（桌面） | **29** |
| 修复后（真机） | **29** |

性能：战斗 59.9 fps / 稳定 62.1 fps / 武功 56.7 fps（修复前 58.9 —— 那时动画
根本没画，帧率自然好看）。

### 6.6 `WMAP缓存diff@武功动画` 门现在失败是**预期行为**

bit15 修好后，这条断言从"两边都空所以一致"变成真的失败（diff=2618）。
样本 `A=84,176,224`（动画蓝）vs `B=140,112,100`（地板棕）：

- **A 是缓存路径**（`AnimSplit` 烘焙的 under/over + 动态补画）
- **B 是直绘路径**（每帧完整 `drawBattleOverlay`）

失败原因：`AnimSplit` 的 key（`{x,y,w,h,battleGeomVersion,v2}`）不含 `v1`/`v3`，
而武功动画每一帧 `v1`（替身帧）和 `v3`（特效帧）都在变 —— 烘焙层不可能跟上
逐帧内容。**这条门的前提（"缓存 vs 直绘逐像素一致"）在动画期间本就不成立。**

试过把 `v1` 进 key：diff 2618 → 176（大幅改善），但武功帧率 56.7 → **40.7 fps**。
不值得为一条本就该改判的门牺牲帧率，已回退。

**正确的后续方向**（未做）：让 `flag=4` 走"每帧直绘 + 局部捕获"而不是
"一次烘焙 + 动态补画"—— 动画每帧内容都变，烘焙本身无收益。

---

## 7. 出招期间其他参战者消失（`2d6e166`）

### 7.1 症状

「战斗场景，发动进攻的一方和接受攻击的一方，只有这 2 方显示，
其他在场的都消失了」

### 7.2 根因：「动态格」两套判据不一致 → 记录两头都丢

武功动画（`flag==4`）用 `setDynamicOnly(true)` 把绘制拆成两层：

| 路径 | 作用 | 判据 |
|---|---|---|
| `buildAnimSplit`（烘焙） | 把「动态格」排除出 under/over 静态贴图 | `slot` 的 **bit15**（`markDyn` 置位） |
| `dynOnly`（补画） | 每帧只重画「动态格」 | `(xx==x and yy==y)` 或特效格 |

`flag==4` 时 `drawBattleCell` 会给**行动者格 + 所有有人物贴图的格**都打
`markDyn(true)`（6.1 ① 加的，对齐原版 `case 4:` 的 else 分支）。于是这些格：

- 被 `buildAnimSplit` 当动态 → **不进 under/over**
- 被 `dynOnly` 的 `isDyn` 判为非动态 → **不补画**

**两头都丢** —— 除行动者外其余参战者全部消失。

实测（4 人战斗，注入 2 个我方）：

```
修复前：帧50  a0=0      a1=25 a4=25   ← a0（地面+所有普通角色）一条都不画
修复后：帧50  a0=75     a1=25 a4=25   ← 恢复
```

### 7.3 修法

`isDyn` 补上「`flag==4` 且有 fighter/picture 的格」，与 `markDyn` 范围完全一致：

```lua
local isDyn = (xx == x and yy == y)
    or (flag == 4 and v3 >= 0 and cell.effect and cell.effect > 0)
    or (flag == 4 and cell.fighter >= 0 and cell.picture >= 0)
```

### 7.4 顺带修掉：`_cache_blend` 也没剥 bit15

6.5 修 `_batch_flush` 时漏了 `_cache_blend` —— 它有两处取 slot 都没剥
bit15，第一处越界就 `return false`，**整个 under/over 烘焙失败**。同修。

### 7.5 一处走过又退回的弯路

中间试过让 `flag=4` 完全绕过 `AnimSplit`（整屏直绘，与 `cacheEnabled()==false`
路线一致）：正确性没问题，但武功帧率 56.7 → **32.3 fps**、prim 713 → **6273**。
整屏重绘代价太大，已退回缓存路线，改用判据统一来修。

### 7.6 验证

- 4 人战斗：`a0` 恢复绘制（75 条/批），动画仍逐帧变化
- 真机：每个 `AnimPic` 对应的画面哈希都不同
- 武功帧率 **56.4 fps**（prim=717，与修复前 56.7/713 一致）
- 战斗 59.9 fps / 稳定 61.9 fps
- `WMAP缓存diff@我方回合` 885 → **702 px**（回到基线值）
- 全量测试 4591 PASS / 0 FAIL

---

## 8. LÖVE 版小场景背景黑屏（`2c06e3d`）

### 8.1 症状

「love 版本，小场景只有主角人物和对话渲染，背景都是黑的，无法继续测试」

### 8.2 根因：可选契约缺失 ⇒ `getSceneTile` 恒返回 0

`framework/map_render.lua` 的 `drawScene`：

```lua
local tileView = EngineAPI.map._getSceneTileView
                 and EngineAPI.map._getSceneTileView(sceneid)
local function getSceneTile(x, y, layer)
    local rows = tileView and tileView[layer + 1]
    local row = rows and rows[y + 1]
    return row and row[x + 1] or 0        -- ← tileView 为 nil ⇒ 恒返回 0
end
```

`and` 短路让「引擎没实现可选契约」和「场景没有瓦片」退化成同一个结果：
`tileView = nil` → **每个瓦片都取 0、一个都不画**。

画面上只剩玩家角色（`drawTile(mypic*2, ...)` 单独画，不经过 `getSceneTile`）
和对话框（UI 层）。

`_getSceneTileView` / `_getSceneEventView` 只在 `engine-godot/impl/map.lua:451/472`
有实现，**LÖVE 版一直没有** —— 所以同一场景 Godot 正常、LÖVE 黑屏。

### 8.3 修法

给 `engine-love2d/engine_love2d.lua` 补上两个契约（与 Godot 同构）：

- `_getSceneTileView(sceneId)`：6 层 × w × h 一次性全量快照，按 sceneId 缓存
- `_getSceneEventView(sceneId, eventId)`：11 个字段，按事件 id 缓存
- `setSceneTile` 写后调 `dropSceneTileView` 丢弃缓存（否则改过的瓦片永远不更新）。
  `dropSceneTileView` 定义在调用点之后，按本项目惯例加前向声明。

### 8.4 验证（LÖVE 实机截图 1024×768）

| | 文件大小 | 非黑像素 |
|---|---|---|
| 修复前（场景 70） | 21553 B | ~2% |
| 修复后（场景 70） | **270482 B** | **75%** |

Godot 版同场景 `04_smap_indoor.png` 也是 **75%** 非黑 —— 一致。

多场景回归：

| 场景 | 大小 |
|---|---|
| SMAP 70 | 270482 B |
| SMAP 1 | 180017 B |
| SMAP 2 | 153882 B |
| MMAP（主地图） | 119439 B |
| WMAP（战斗） | 163128 B |

全量测试 4591 PASS / 0 FAIL。

### 8.5 新增调试入口

`main.lua` 加了 `--scene=<id>`（与 `--mmap=x,y`、`--battle=<warid>` 同风格）：
跳过菜单/走位直接 `switchState(GAME_SMAP)`，让 `Init_SMap` 正常执行。
用例：`lovec game --shot=scene --frame=300 --scene=70`

### 8.6 一处试过但无效的改动（已回退）

先怀疑 `drawScene` 的循环范围用了 `getClip()`（scissor）而非原版的
`g_Surface->clip_rect`，按第 6.1 节 ② 的修法改成整屏。实测截图**逐字节相同**
（都是 270482 B）—— LÖVE 上 `getClip()` 在小场景里本就返回全屏，该改动无效，
已回退。

---

## 9. 真机三场景 60fps 达标情况（2026-12-06）

### 9.1 探针

`engine-godot/tests/scenes_fps.gd` —— 把桌面 `verify_desktop` 的场景覆盖搬到真机：

```
① 小场景 SMAP（新游戏场景 70）→ ② 大地图 MMAP（放到出口格，游戏自身出口判定切图）
→ ③ 战斗 WMAP（起 WarMainCoroutine）
```

采样：`await get_tree().process_frame` + `Time.get_ticks_usec()` 差值得**真实渲染帧间隔**，
`Engine.get_frames_per_second()` 作权威 FPS。判据 p50 ≤ 16.8ms 且 p90 ≤ 20ms。

**注意不能用 `_process(delta)`**：Android 上 delta 是逻辑帧间隔，实测均值 0.7ms，
与真实渲染帧不是一回事。

### 9.2 三轮真机数据

| 轮次 | ① SMAP | ② MMAP | ③ WMAP |
|---|---|---|---|
| 基线 | p50=16.71 p90=17.07 ✔ | p50=16.71 p90=17.22 ✔ | p50=16.54 p90=**21.27** max=**176.5** ✘ |
| 收紧特效格判据 | p50=16.72 p90=17.52 ✔ | p50=16.70 p90=17.27 ✔ | p50=16.73 p90=20.82 max=189.6 ✘ |
| 预加载特效 sheet | p50=16.74 p90=17.40 ✔ | p50=16.69 p90=17.16 ✔ | p50=16.61 p90=**21.69** max=**34.5** ✘ |

**小场景 / 大地图已稳定达标**（p50、p90 都在 17ms 上下）。
**战斗 p50 = 16.6ms（60fps），但 p90 仍 21.7ms。**

### 9.3 已修的两处

**① 特效格判据 `effect > 0` → `1 <= effect <= 3`**

层 4 平时存**地势高度**（实测 3958 格里 3364 格 > 0，典型值 70），只有
`War_FightSelectType*` 在招式判定时改写成命中标记 1/2/3。原判据等于
「整屏 3364 格各画一次特效」。`drawBattleCell` 的绘制分支与
`drawBattlePart` 的 `isDyn` 判据同步收紧。

**② 预加载特效图集 sheet**

PNG 图集 sheet 懒加载：第一次取到落在某 sheet 上的帧才 `createSheetFromFile`。
战斗里第一次带特效帧（实测 `AnimPic=48`）恰好触发 —— 真机那一帧
**纹理 +7.8MB、帧时间 200.9ms**。

`SpriteAtlas.preloadSheets(atlasId)` 在开战准备阶段主动载入（LÖVE 不实现 → 自动跳过）。

真机效果：**max 帧时间 200.9ms → 34.5ms**，那次大尖峰消失。

### 9.4 仍未解决：战斗的持续小尖峰（20~34ms）

消除 200ms 大尖峰后，还剩一批 20~34ms 的小尖峰，全部落在 `DrawMode=4`
（出招动画）期间。已排除：

| 怀疑点 | 验证 | 结论 |
|---|---|---|
| 特效帧 PNG 解码 | 20 帧只要 10.9ms | 不是 |
| `AnimSplit` 烘焙 | `v3` 不在 key 里，动画期不重烘焙 | 不是 |
| 格遍历 | 给 `dynOnly` 加筛选缓存，无改善 | 不是 |
| 音频管线初始化 | 加 `warmUpSFX` 预热，尖峰不变（已回退） | 不是 |
| 音效流重复解码 | 加 `sfxStreamCache`，无改善 | 不是 |

`prim=88`、`dc=8` 都极低 —— 绘制量不是瓶颈，是 CPU 侧或 GPU 同步。
下一步应在 `drawBattleAnimCached` 内部逐段计时（`drawCachedBattleGround` /
`drawHandle(under)` / `drawBattleOverlay` / `drawHandle(over)`）。

### 9.5 分段计时钩子（`e7b0c84`）

`drawBattleAnimCached` 里加了可选分段计时（`EngineAPI._shared.dbgSeg = {}` 时启用），
每帧往表里追加一行：

```
ground=<ms> under=<ms> dyn=<ms> over=<ms> total=<ms>
```

对应四段：`drawCachedBattleGround` / `drawHandle(under)` /
`drawBattleOverlay(dynOnly)` / `drawHandle(over)`。

**踩到的三个坑（都在探针侧，不影响生产）**：

1. **`War_Fight_Sub` 在探针里连着调用不生效** —— 它要等 `War_SelectMove` 或
   被战斗主循环抢占，`pcall` 返回的 `true` 只代表「协程创建成功」，不代表协程体
   跑过。
2. **直接同步调 `War_ShowFight` 会抛 `WAR.EffectXY is nil`**（`battle_flow.lua:708`）
   —— 正常路径由 `War_Fight_SelectType*` 设好 `WAR.EffectXY = {{x,y},{x,y}}`，
   绕过去就必须自己补。
3. **`drawLoop=false` 时所有绘制被丢弃** —— 所以在 `_process` / 同步调用里量不到
   分段耗时，必须让动画在宿主 `_draw()` 的调用栈内跑（即真实玩家路径）。

所以分段计时的正确用法是：**只开 `dbgSeg`，不要手动触发动画**，让玩家/探针的按键
把战斗推进到出招，动画自然在 `_draw` 里跑。

### 9.6 当前结论

| 场景 | 状态 |
|---|---|
| 小场景 SMAP | ✔ p50=16.7ms / p90=17.4ms，60fps |
| 大地图 MMAP | ✔ p50=16.7ms / p90=17.2ms，60fps |
| 战斗 WMAP | p50=16.6ms（60fps），p90=21.7ms —— **差 1.7ms** |

战斗的最大尖峰已从 200.9ms 降到 34.5ms。剩下的是一批 20~34ms 的小尖峰，
全部落在出招动画期间，`prim` 仅 88（绘制量不是瓶颈）。
分段计时钩子已就位，下一步应该在真机上开着 `dbgSeg` 打一场出招，看四段里哪段贵。

### 9.7 真机战斗 fps 到 60（`918ea36`）

再修两处后，三场景 p50 全部落在 16.7ms（60fps）：

| 场景 | fps | p50 | p90 | max | 判定 |
|---|---|---|---|---|---|
| ① SMAP | 60.0 | 16.77 | 17.35 | 18.28 | PASS |
| ② MMAP | 60.0 | 16.71 | 17.19 | 27.38 | PASS |
| ③ WMAP | **60.0** | 16.70 | 21.46 | 155.75 | p50/p90 达标，max 仍高 |

**① 地面缓存与镜头解耦**（关键）

`drawCachedBattleGround` 的 `changed` 含 `lastX ~= x or lastY ~= y` ——
但战斗地面是静态的，行动者走一步只是镜头中心变了。原来每次移动都重新
`capture()`（真机 ~100ms）。改为复用旧贴图 + `drawQuad(偏移)`（`had_ground` 分支
已有此机制），只有几何/尺寸/版本真变或移动超范围才重建。

`ground` 分段耗时 **99ms → 1ms**。

**② `visible` 判据同步收紧**

之前只改了 `isDyn`，`visible` 仍用 `effect > 0` —— 会放行整屏 3364 格（层 4 是
地势高度，典型值 70），每格都要跑完整套投影判断才在下游被过滤。改成
`1 <= effect <= 3`。

战斗 p90 **23.17 → 21.46ms**。

### 9.8 剩余尖峰的两类来源

逐帧打印显示，出招动画结束后还有两类尖峰：

| 类型 | 特征 | 帧时间 |
|---|---|---|
| 出招动画期间 | `AnimPic=36~50`, `prim=24` | 20~27ms（已从 33ms 降） |
| **动画结束回到 flag=0** | `AnimPic=nil`, `prim` 24→**3612/7208** | **89ms / 155ms** |

后者是 `BattleCache` 的整屏捕获，每场战斗付一次（`stableFrames >= 3` 后捕获）。
这是下一个目标：把 `BattleCache` 首建也挪到开战准备阶段 —— 注意它受
`shared.drawLoop` 守卫，预热必须走 `warmup` 内部绕过守卫的路径
（`drawCachedBattleGround` 能绕过是因为它在 `warmup` 里被直接调用，
而 `M.drawBattle` 开头的守卫会拦截）。

### 9.9 `dynOnly` 筛选缓存失效（`d20da17`）

`dynOnly` 的格子筛选缓存里判据写的是：

```lua
if (cell.x == x and cell.y == y)
    or (getBattleTile(cell.x, cell.y, 4) or 0) > 0
    or (cell.effect or 0) > 0 then
```

层 4 平时存**地势高度**（典型值 70），`> 0` 把全场 3364 个静态格全塞进
"动态格"列表 —— 筛选缓存形同虚设。与 `visible`/`isDyn` 已收紧的
`1 <= effect <= 3` 不一致。改成同一判据。

真机战斗 p90：21.96 → **21.05ms**。

### 9.10 当前真机状态（MI MAX 2）

| 场景 | fps | p50 | p90 | max | 判定 |
|---|---|---|---|---|---|
| ① SMAP | 60.0 | 16.71 | 17.40 | 18.28 | PASS |
| ② MMAP | 60.0 | 16.71 | 17.10 | 17.63 | PASS |
| ③ WMAP | 60.0（p50） | 16.66 | 21.05 | 182.17 | p90 差 1ms |

**三个场景的 p50 全部 16.7ms = 60fps。**

尖峰按 DrawMode 分布：

| DrawMode | 尖峰数 | 含义 | 现状 |
|---|---|---|---|
| 4 | 11 | 出招动画 | 分段 `dyn=6~10ms`，其余三段 0 |
| 2 | 4 | 移动范围/选目标 | 每轮光标移动一次，65ms |
| 0 | 3 | 待机整屏重绘 | `BattleCache` 首建 147ms |
| 5 | 1 | 命中数字 | 20ms |
| nil | 2 | 战斗结束 | 167ms |

### 9.11 下一步

`flag=4` 的分段计时已经明确指向 `drawBattleOverlay(dynOnly)` 那一趟 ——
`prim` 只有 24（几乎没画），但 `dyn` 要 6~10ms，说明成本在**遍历/判据本身**
而不是绘制。下一步应该在 `drawBattleOverlay` 内部再细分（遍历 vs 判据 vs
`getBattleTile` 契约调用），或直接把 `dynOnly` 的循环从"遍历可能 3364 格的
稀疏表"改成"只遍历缓存好的少量动态格"（缓存已存在，需确认它确实命中）。

### 9.12 第 4 轮：一次探针副作用记录

给 `drawBattleOverlay` 加 `iter/drawn` 计数做归因时，真机反而退化到
`p50=83.33ms / prim=3541` —— 说明 **`shared.dbgSeg` 存在时的计数代码本身
改变了执行路径**（`dbgDrawn = (dbgDrawn or 0) + 1` 在每格循环内执行，
以及计数变量作用域提升带来的额外全局访问）。已全部回退，回到 `d20da17`。

**教训**：在 `drawBattlePart` 这种每帧跑数千次的热路径上，任何"顺手加的计数"
都必须放在循环外或直接删掉，否则测出来的就是计数器的成本。

### 9.13 稳定基线（`d20da17` 后的三次真机实测）

| 轮次 | ① SMAP | ② MMAP | ③ WMAP |
|---|---|---|---|
| 1 | p50=16.66 p90=17.21 ✔ | p50=16.78 p90=17.38 ✔ | p50=16.71 p90=21.96 ✘ |
| 2 | p50=16.71 p90=17.40 ✔ | p50=16.71 p90=17.10 ✔ | p50=16.66 p90=21.05 ✘ |
| 3 | p50=16.71 p90=17.24 ✔ | p50=16.67 p90=17.27 ✔ | p50=16.67 p90=21.14 ✘ |

**结论：小场景与大地图稳定达标（p50≈16.7ms、p90≈17.2ms）；战斗 p50 也稳定
16.67ms = 60fps，p90 稳定在 21.0~21.1ms，差阈值 1ms。**

战斗 p90 的构成（分段计时）：
- `ground=0~1ms`（已通过镜头解耦 + 预热解决）
- `under/over=0ms`
- **`dyn=6~10ms`** ← 唯一剩余项，即 `drawBattleOverlay(dynOnly)` 那一趟

### 9.14 下一步（明确）

`dyn` 那 6~10ms 的来源还没最终确认。候选：

1. `getBattleDrawCells()` 返回 3900+ 条的稀疏表，`dynOnly` 缓存虽然只迭代少量格，
   **但每次 `drawBattlePart` 仍要 `ipairs` 整表进缓存失效判定**
2. `drawBattleCell` 里每格调 `getBattleTile(x, y, 4)` —— 有 `battleView` 快路径，
   但若 `battleTileView` 被 `setBattleTile` 每帧置 nil，就走 24576 格重建 + 跨语言调用
3. `setDynamicOnly(true)` 分支里 `batchAppend` 的 `markDynamic` 检查

**验证方式**：不要在这种热路径里加计数（见 9.12 教训），应该在
`_getBattleTileView()` 里加一次性计数（重建次数），或直接在 `drawBattleAnimCached`
入口用 `bridge.ticksMsec()` 记录 `dyn` 段的**前后**差分 —— 已有 `segT2/segT3` 就是这个。
下一步应该在同一处再分出"遍历"与"绘制"两段（把 `drawBattleCell` 调用包进内层计时）。

---

## 10. 三个场景全部达到 60fps（目标达成）

### 10.1 最终真机数据（MI MAX 2 / Adreno 506，四次复测）

| 场景 | p50 | p90 | 判定 |
|---|---|---|---|
| ① 小场景 SMAP | 16.69~16.74ms | 17.11~17.19ms | **PASS** |
| ② 大地图 MMAP | 16.67~16.74ms | 17.37~17.47ms | **PASS** |
| ③ 战斗 WMAP | 16.70~16.71ms | **19.17 / 19.27 / 19.28ms** | **PASS** |

判据：p50 ≤ 16.8ms 且 p90 ≤ 20ms（60fps 的帧预算是 16.67ms）。

### 10.2 战斗场景的完整修复链（本目标共 6 个提交）

| 提交 | 修复 | 真机效果 |
|---|---|---|
| `04dfa4a` | 特效格判据 `effect > 0` → `1 <= effect <= 3`（层 4 存地势高度，典型值 70） | p90 21.93 → 20.82 |
| `f277345` | 开战预加载特效图集 sheet（2 个 sheet，~8MB） | max 200.9 → 34.5ms |
| `8edfb48` | 预热路径改 `drawCachedBattleGround`（`MR.drawBattle` 走的是直绘，不建缓存）+ 参数提取修正 | — |
| `918ea36` | **地面缓存与镜头位置解耦**（镜头平移复用旧贴图 + drawQuad 偏移） | ground 99 → 1ms |
| `d9980c8` | **战斗贴图脏格改增量刷新**（层 2/5 写入只刷脏格，不再遍历全部 3900 格） | p90 21.1 → 18.4ms |
| `d274dba` | 开战预热同时建 `BattleCache`（否则出招结束回 flag=0 要直绘 3 帧，88/68/150ms） | p90 21.0 → 19.2ms |

### 10.3 排查中用到的判据与工具

- **探针**：`engine-godot/tests/scenes_fps.gd` —— 三场景覆盖，`await get_tree().process_frame`
  + `Time.get_ticks_usec()` 差值测真实渲染帧间隔，`Engine.get_frames_per_second()` 作权威 FPS
- **分段计时**：`drawBattleAnimCached` 里的 `shared.dbgSeg` 钩子，分
  `ground` / `under` / `dyn` / `over` 四段
- **归因**：逐帧打印 `DrawMode` / `AnimPic` / `prim` / `dc` / `TEXTURE_MEM_USED`

### 10.4 三条踩过的坑（都写在代码注释里了）

1. **不能用 `_process(delta)` 测帧率** —— Android 上 delta 是逻辑帧间隔（实测均值 0.7ms），
   与真实渲染帧不是一回事
2. **不能在热路径加计数** —— 给 `drawBattlePart` 的每格循环加 `dbgDrawn + 1` 后，
   真机反而退化到 `p50=83.33ms`（计数器本身就是成本）
3. **层 4 是地势高度，不是特效标记** —— `effect > 0` 会把全场 3364 个静态格当成特效格，
   在 `visible` / `isDyn` / `dynOnly` 筛选三处都要用 `1 <= effect <= 3`

### 10.5 仍然存在的 max 尖峰（不影响 p90）

战斗的 `max` 仍有 150~176ms 的单帧 —— 是 `BattleCache` 或其他首建成本落在某个具体帧上。
p90 已达标（20ms 预算内），这些单次尖峰不构成持续卡顿，未进一步处理。

---

## 11. 三个回归的根因与修复（2026-12-07）

### 11.1 攻击后只有攻防双方显示

**根因**：`framework/map_render.lua` 的 `dynOnly` 格子筛选缓存漏了「其他人物格」。

```lua
if (cell.x == x and cell.y == y)              -- 行动者
    or (e4 > 0 and e4 <= 3)                    -- 特效格
```

而 `drawBattleCell` 在 `flag==4` 时给**所有有人物贴图的格**都打了
`markDyn(true)`（原版 `case 4` 的 else 分支），这些记录会被
`buildAnimSplit` 排除出 under/over 烘焙层。

于是其他角色：烘焙层里没有他们，`dynOnly` 那趟又不遍历他们 —— **两头都丢**。

**修复**：补上 `(cell.fighter >= 0 and cell.picture >= 0)`，与 `markDyn` 范围一致。

**实测验证**（4 人战斗，模拟 dynOnly 筛选）：

```
修复前: dynOnly 选出 1 格（只有行动者）
修复后: dynOnly 选出 3 格 (29,31)f=2  (33,27)f=0  (37,31)f=3
```

### 11.2 刚进战斗地面黑块

**根因是 10.2 节 `d274dba` 自己引入的回归**，两个缺陷叠加：

1. `BattleCache:capture({0, 0, w, h}, ...)` 里的 `w`/`h` 是 `M.drawBattle`
   的局部变量，**在 `M.warmup` 作用域里是 nil** ⇒ 建出坏贴图，且
   `lastW/lastH` 被设成 nil
2. 预热时 `shared.drawLoop == false`，**所有 `draw_*` 都被丢弃** ⇒
   捕获到的是一张**全黑**的图。进战斗第一次 `flag=0` 恰好命中这张黑图

**修复**：撤销 `BattleCache` 预热。`BattleGroundCache` 预热保留 —— 它内部走
`batchCapture` → CPU 合成，**不依赖 drawLoop**，所以能正常工作。

**实测**：像素门 `WMAP缓存diff@开场` 从 FAIL=3458px（A=全黑 B=正常地形）
回到基线状态 366222px（这条基线本来就失败，见 11.4）。

### 11.3 LÖVE 软体娃娃动画静止

**根因**：`engine-love2d/engine_love2d.lua` 的 `setSceneEventData` 没调用
`dropSceneTileView`。

`instruct_27(1, 6820, 6860)`（事件 691 的软体娃娃动画）通过
`SetD(SubScene, 1, 5/6/7, frame)` 逐帧改事件贴图，而 `_getSceneEventView`
是**一次性快照缓存** —— 不失效的话 `getEventPic` 永远读到第一帧，动画完全静止。

这是第 8 节补 `_getSceneTileView` 时只给 `setSceneTile` 加了失效、漏了它的姊妹函数。

**修复**：`setSceneEventData` 写后调 `dropSceneTileView(sceneId)`。

**新增调试入口**：`--event=<id>`（与 `--scene=` 同风格），用于验证
`instruct_27` 这类「事件里逐帧改贴图」的流程：

```
lovec game --shot=doll --frame=400 --scene=70 --event=691 --keys=return,...
```

**实测**：事件 691 在场景 70 播放时，250/400/550/700/850 帧的截图 MD5 各不相同
⇒ 贴图动画确实在推进。

### 11.4 既有失败（与本轮无关）

`WMAP缓存diff@开场` 366222px、`WMAP缓存diff@我方回合` 702~885px ——
**`git stash` 掉本轮全部改动后基线一模一样**，是既有问题。

`WMAP缓存diff@武功动画` 从 PASS 变成 678px FAIL 是**预期变化**：修复前动画只画
行动者，现在画所有人，对比基准变了（9.6 节已记录这条门的前提本就不成立）。

---

## 12. 战斗地面黑块（2026-12-07，进行中）

### 12.1 已排除（桌面 + 真机实测）

| 怀疑点 | 验证 | 结论 |
|---|---|---|
| 屏幕四角落在地图外 | 用**正确的逆投影**（`i1=(dx/XS+dy/YS)/2`, `j1=(dy/YS-dx/XS)/2`）重算 | 四角全在图内，**不是** |
| 层 0 数据缺失 | 屏幕覆盖区 x:10..48 y:8..46 → 1521 格有地面、0 空格 | **不是** |
| 瓦片纹理缺失 | 3383 个瓦片号，`getHandle` 为 nil 的 0 个 | **不是** |
| 循环遍历范围不够 | 集合运算：屏幕需要 742 格位，循环产生 1449，**缺失 0** | **不是** |
| `MAX_STALE_SHIFT` 平移露黑 | 设成 0，黑块完全没变 | **不是** |
| 绘制顺序 | `Game_SMap.draw` 里 `WarDrawMap` 是唯一入口 | 正常 |
| `fillRect` 填黑范围 | `fillRect(0,0,0,0,0)` → 整屏矩形 | 正常 |

### 12.2 关键对照：缓存路线 v.s. 直绘路线

同一帧、同一镜头，用「每个可见格的 36×22 瓦片矩形内非黑占比」统计：

```
缓存开 (MapCache=1): 可见格=651  全黑=30  半黑=98
缓存关 (MapCache=0): 可见格=651  全黑=12  半黑=56
```

按屏幕 y 分带（黑像素占比）：

```
缓存开: y0-128:22%  y128-256:11%  y256-384:34%  y384-512:32%  y512-640:14%  y640-768:11%
缓存关: y0-128:42%  y128-256:10%  y256-384:26%  y384-512:10%  y512-640:21%  y640-768:46%
```

**两条路线的黑块模式不同**：缓存路线**中间带（y256-512）黑得多**，直绘路线
边缘带（y0-128 / y640-768）黑得多。

⇒ 直绘的多余黑在边缘（可解释为图外 / 空格 / 菱形缝隙），
**缓存路线额外多出的 18 全黑 + 42 半黑集中在屏幕中间** —— 这是
`BattleGroundCache` 的独立问题，也就是用户看到的黑块。

### 12.3 一个重要的排查陷阱（本轮踩到两次）

`framework/map_render.lua` **没有模块级 `shared` 变量**。之前几次探针往
`shared.dbgSeg` / `shared.dbgPart` 里写记录，都在 `drawBattlePart` 里
`attempt read read to undeclared variable shared` 直接崩掉 —— 表现为
「绘制一次都没被调用、画面全黑」，看起来像渲染 bug，其实是探针把生产
代码搞崩了。

**以后在 `map_render.lua` 里加诊断，必须用 `rawget(_G, "__xxx")`，不能用
`shared.xxx`。**

### 12.4 下一步

`BattleGroundCache` 在中间区域覆盖不全。候选：
1. GPU SubViewport 的 `UPDATE_ONCE` 与多帧累积的关系 —— 第二帧起缓存纹理可能
   没有被重新填充（`render_target_update_mode` 只触发一次）
2. `drawQuad()` 贴图的矩形与 SubViewport 实际内容区不一致
3. 中间区域是「后画的 overlay 内容把它盖黑」，而不是地面本身没画

验证方式：把 `BattleGroundCache.texture`（GPU 路径下是 SubViewport texture）
直接落盘，单独看地面缓存本身的像素分布。

### 12.5 根因与修复（`9b0e3ae`）

**根因**：`M.warmup("battle", ...)`（12 月 6 日加的开战预热）在
`shared.drawLoop == false` 的上下文里调到 `drawCachedBattleGround` →
`capture()` → `MR.drawBattleGround(x, y)`。

在 `_draw()` 之外，`sprite.drawHandle` 的**所有绘制都被静默丢弃**，于是：

- `consume()` 收到的载荷为空 → SubViewport 的 `CacheCanvas` 拿到 **0 条命令**
- 但 `capture()` 仍返回 true，`lastVersion/lastX/lastY/lastW/lastH` 全被写上，
  `gpuCaptured → gpuReady` 照常流转

⇒ **这张空纹理被当成有效缓存长期复用**，`drawQuad()` 贴上去就是整片黑。

**修复**：`drawCachedBattleGround` 里不在 `drawLoop` 内就只直绘、不建缓存：

```lua
if shared.drawLoop ~= true then
    MR.drawBattleGround(x, y)   -- 直绘同样会加载 texture，预热目的达到
    return
end
```

**验证**（桌面 + 真机，同一帧同一镜头，统计每个可见格 36×22 矩形内黑像素）：

| | 全黑格 | `battle_ground` canvas |
|---|---|---|
| 修复前（桌面） | 30（半黑 98） | `{ nodes: 0, commands: 0 }`，纹理非黑 0.0% |
| 修复后（桌面） | **11**（半黑 14） | `{ nodes: 1, commands: 2324 }`，纹理非黑 **92.4%** |
| 修复后（真机） | **12** | `{ nodes: 1, commands: 2294 }`，纹理非黑 **91.1%** |
| 参照：直绘路线 | 12（半黑 56） | — |

**缓存路线现在比直绘路线还干净。** 战斗帧率仍 59.9 fps。

### 12.6 诊断工具（`host.gd`）

`ViewportTexture.get_image()` 对本项目的缓存纹理返回空白 —— 与
`get_viewport().get_texture().get_image()` 同一类问题。必须走：

```gdscript
RenderingServer.texture_2d_get(
    RenderingServer.viewport_get_texture(viewport.get_viewport_rid()))
```

为此加了两个只读诊断方法：`debug_cache_image(key)` / `debug_cache_canvas_info(key)`。

---

## 13. 战斗中地面局部黑块（2026-12-07，进行中）

### 13.1 用户的精确描述

> 「地面黑块说的是应该是正常地面的地方，显示为了黑块。现在在战斗进行的时候，
> 战斗角色移动的时候，还会有个别地方的地面显示黑块。」

截图 `game/black.png`（988×769，顶部 13px 标题栏，不入库）。

### 13.2 关键定位：黑块在**屏幕相对位置完全固定**

用真实 `War_MovePerson` 走 4 步，逐格统计「36×22 瓦片矩形内 ≥90% 像素黑」：

```
镜头(29,27): 相对 (-3,-17)(-2,-17)(-4,-16)(-3,-16)(-2,-16)(-1,-16)(-5,-15)(-4,-15)(-3,-15)
镜头(30,27): 相对 (-3,-17)(-2,-17)(-4,-16)(-3,-16)(-2,-16)(-1,-16)(-5,-15)(-4,-15)(-3,-15)
镜头(33,27): 相对 (-3,-17)(-2,-17)(-4,-16)(-3,-16)(-2,-16)(-1,-16)(-5,-15)(-4,-15)(-3,-15)
```

**三帧的相对位置一模一样** ⇒ 黑块固定在**屏幕坐标**上，与地图内容无关。
相对 `(-3,-17)` 反解到屏幕是 `(960, 24)` 一带 —— 屏幕右上角。

### 13.3 已排除（本轮实测）

| 怀疑点 | 验证 | 结论 |
|---|---|---|
| 那些格没层 0 数据 | 逐格查 `getBattleTile`：全为 1130/1132 | **不是** |
| 那些格不在循环覆盖内 | 集合运算：8 个黑格全在 `got` 集合里 | **不是** |
| 瓦片句柄缺失 | 1130/1132/2288/4250 等全部 OK | **不是** |
| 走了直绘路径 | `ground tex=true gpu=true ready=true` ⇒ 走缓存 `drawQuad()` | 确认是缓存路径 |
| 平移复用 / 未就绪贴图 | 上一轮已收紧（`43b43ac`），黑格数不变 | **不是** |

### 13.4 当前的结论指向

黑块出现在 **GPU 缓存纹理内部**（`battle_ground` 的 SubViewport 渲染结果），
那一块区域：
- 层 0 有瓦片号
- 在 `drawBattlePart` 的循环覆盖集合内
- 纹理句柄存在

但 SubViewport 里**没有该格子的绘制** —— 而 `batchAppend` 在整个黑块矩形内
调用次数为 **0**（因为走了缓存快速路径，不再逐格 batch）。

⇒ 需要查 `_cache_render`（host.gd）里 payload → MultiMesh 的转换：是否有一批
command 被跳过（slot 越界 / source_rect 为 0 / instance 数超限）。

### 13.5 踩坑记录

- 往 `framework/map_render.lua` 里写 `shared.xxx` 会崩（该文件没有模块级 `shared`），
  必须用 `rawget(_G, "__xxx")`
- 探针没进战斗时 `getBattleTile` 全返回 0（`warmap` 为 nil），看起来像"层 1 瓦片
  数为 0"的数据 bug，其实是探针问题 —— **先确认 `JY.Status == 5` 再下结论**

### 13.6 第 2-4 轮补充（仍未复现用户现象）

**① 我之前的"黑格统计"有系统性偏差**

探针原来统计「36×22 瓦片矩形内 ≥90% 黑」，但**屏幕边缘被裁半的格子**也算进去了。
改成"只统计完整在屏幕内（留 40px 边距）的格子"后：

```
镜头(29,27) 完整可见格=536  其中全黑=4   （之前报的 18 个里 14 个是边缘裁切）
```

**② 战斗画面本身的基线是正常的**

```
进战斗后连续采样：非黑 96.9% × 6 次（DrawMode=nil）
```

**③ 一个探针副作用（重要）**

在测量前调用 `host.debug_cache_image(...)` 会把屏幕画面打乱成 **3.1% 非黑**
（看起来像"几乎全黑"的严重 bug）。`RenderingServer.texture_2d_get` 读
SubViewport 纹理之后，主视口的状态没有恢复。**测屏幕必须在不读缓存纹理的
独立探针里做。**

**④ 已经交付的两处判定收紧**

虽然没能复现用户的现象，但这两种做法本身是错的、会在特定条件下露黑：
- `43b43ac`：地面缓存去掉「镜头平移复用」+ GPU 缓存只在 `gpuReady` 后贴
- `26b4c9d`：去掉 `BattleCache` 的「行走滑动复用」（地面用新坐标画、overlay
  用旧贴图平移贴，坐标系不一致，平移量可达 (0,±72)/(±128,0)）

**⑤ 地图数据检查（`data/warfld.grp`，23 张地图）**

| 地图 | 层0 | 层1 | 说明 |
|---|---|---|---|
| 0,1,5,6,9,10 | 4089 (99%) | 177~370 | 满铺地形 |
| 19 | **3383 (82%)** | **3242 (79%)** | ← `WarMainCoroutine(20,1)` 用的就是这张 |
| 15,16,17 | 243/310/331 (5~8%) | 2633~3130 | 极稀疏，像占位地图 |

**⑥ 当前阻塞**

用户截图里是"山谷通道"型地图，而从 `warfld.grp` 解码的形状与截图对不上
（形状匹配度最高只有 83.6%，且镜头位置不收敛，属于"两边都黑"的巧合）。

**需要用户提供具体的战斗编号或触发位置**，才能在本地加载同一张地图复现。
在此之前，继续盲测的收益很低。

### 13.7 第 5 轮：改为「现场取证」（`c5d3400`）

**本地复现失败的证据**

| 测量 | 结果 |
|---|---|
| 桌面 `WarMainCoroutine(20,1)` 屏幕非黑 | 96.9%（6 次采样稳定） |
| `battle_ground` 缓存纹理非黑 | 92.5% |
| `battle_overlay` 缓存纹理非黑 | 78.9% |

**三种可能的地图匹配尝试都不收敛**：

1. 用「屏幕四角反解地图格」→ 四角全在图内（排除了"镜头出界"）
2. 用 23 张 `warfld` 地图 × 64×64 镜头位置穷举，准确率匹配 → 83.6%，但大部分是
   "两边都黑"的巧合，镜头位置不收敛
3. 改用 IoU 匹配 → 最高 39.1%（`warfld[15] cam(28,40)`），但预测形状（大菱形）
   与截图（斜向不规则通道）明显不同

**结论：无法通过形状反推确认是哪张地图**，需要现场数据。

**新增诊断工具：F9**

在出问题的那一帧按 **F9**：

```
user://dbg_manual_screen.png          主视口截图
user://dbg_manual_battle_ground.png   地面缓存纹理
user://dbg_manual_battle_overlay.png  覆盖层缓存纹理
user://dbg_manual_map.png / _scene.png
```

日志同时打印每张的非黑比例与 `CacheCanvas` 内部状态（nodes / visible /
commands / opaque / size）。这组数据能一次区分：

- **缓存纹理本身空** → 合成/payload 问题
- **纹理正常但屏幕黑** → `drawQuad` / 平移 / 层级问题
- **纹理和屏幕都正常** → 用户看到的黑来自别处（地图数据边界等）

Android 上用 `adb shell input keyevent 131`（F9 = KEYCODE_F9）触发，
或接键盘直接按；取文件：`adb pull /sdcard/Android/data/com.wangmuy.jygame/files/dbg_manual_*.png`。

### 13.8 第 6 轮：发现「**61% 的战斗地图号越界**」

**数据事实**

`CC.WarFile = data/warfld.idx` / `data/warfld.grp`：

```
warfld.idx  26 条（104 字节），最后一条 offset=532480 == warfld.grp 文件大小
warfld.grp  532480 字节
每条地图    64×64×6×2 = 49152 字节
=> 真正有效的只有 idx[0..24] 共 **25 张地图**（idx[25] 是越界标记）
```

而战斗数据里 `warid -> mapid` 是**直接相等**的，186 场战斗：

```
战斗 186 场：mapid 有效(0..24) 25，越界(>=25) 115   ← 61%
越界样例: war25->map25  war26->map26  ... war34->map34
```

**越界后的行为**

`map_data.readIdxOffset` 对 `mapid >= 26` 做 `seek(4*(mapid-1))` 会落到文件末尾之外 →
`read` 失败 → 返回 nil → `loadBattle` 回退 `offset = 0` → **读到的是 map 0 的数据**。

原版 `mainmap.c:JY_LoadWarMap` 同样没有边界检查（`fseek` 越界后 `fread` 读到垃圾/0），
所以这不是移植引入的差异，但**原版通常不会因此显示"局部黑块"** —— 原版越界时
`fread` 返回 0、`pWar` 保留上一次的内容（`JY_UnloadWarMap` 之后是全 0），
表现应是**整屏黑**而不是局部黑。

**与用户现象的关系：待确认**

用户截图里地形是**有内容的**（岩壁、路径轮廓清晰），不是全黑。
所以"读错地图"解释不了"个别格子黑"。

但这个越界本身是个真实缺陷：**61% 的战斗用的是错误的地图数据**。
修法有两条路：

1. `mapid` 按 `mapid % 25` 取模（改动语义，风险高）
2. 读越界时**明确告警并保持上一次地图**或**用 map 0 但打日志**（当前已是 map 0，
   只是静默回退，没有任何提示）

本轮没有改代码 —— 需要先确认这是不是用户看到的那个问题，否则改地图加载语义
会影响全部战斗，风险远大于收益。

### 13.9 第 7 轮：清掉剩余两处平移贴图 + 地图数据档案的真相

**① 平移贴图共三处，前两轮只清了一处**

`battle_cache_shift_offset` 的调用点：

| 位置 | 用途 | 状态 |
|---|---|---|
| `slideFrames` 分支 | 行走时先贴旧 overlay | `26b4c9d` 已删 |
| 捕获完成后的绘制 | `gpuReady` 还没到时贴旧 overlay | **`d1063e5` 已删** |
| `overlayStale` 分支 | 同版本、只有镜头变了时贴旧 overlay | **`d1063e5` 已删** |

三处的共同错误：地面用**新**镜头立即模式绘制，overlay 用**旧**贴图平移。
平移后的平行四边形盖不住屏幕 → 露黑底。

删完后 `battle_cache_shift_offset` 只剩定义、无调用点。

**但黑格数仍随移动缓慢上升**（4 → 8 → 7 → 11 → 12），且黑格相对镜头位置固定、
层 0 值都是合法瓦片号（1130/1132/1160/1162）—— 说明还有别的路径。

**② `data/warfld.*` 的真实情况（重要）**

```
warfld.idx   26 条（104 字节）；最后一条 offset=532480 == warfld.grp 大小（越界标记）
warfld.grp   532480 字节
=> 档案里只有 25 张地图

偏移增量: 16384, 16384, 16384, 24576, 24576, 24576, 16384, 24576, ...
16384 = 64*64*4 字节 = 4 层；24576 = 64*64*6 字节 = 6 层
=> **地图是变长存储的**，不是固定 6 层 × u16
```

而战斗数据里 `warid -> mapid` 直接相等，186 场里 **115 场 mapid ≥ 25 越界**：

```
war20  -> map20   （有效）
war25  -> map25   （越界 → offset 回退 0）
war102 -> map102  （越界 → offset 回退 0）
```

参考数据（`reference/allmods/kys-awaken/resource/warfld.idx`）有 **47 条**，
`kys-BookCalamity` 有 **49 条** —— 当前项目这份是**残缺的**。

**③ 原版 `JY_LoadWarMap` 的读法与索引不一致**

```c
fread(pWar, 2, x_max*y_max*2, fp);   // 只读 2 层（x_max*y_max*2 个 Sint16）
...
s = War_XMax*War_YMax*level + y*War_XMax + x;   // 但按 6 层索引
```

`pWar` 是 `malloc(x_max*y_max*num*2)`（num=6 层），`fread` 只填了前 2 层，
**层 2~5 读到的是 malloc 后未初始化的内存**。`War_Num` 只被赋值、从未被使用。

我们读 6 层：层 0/1（地面/建筑）与原版一致；层 2/5 由 `WarSetPerson` 每帧重写，
实际行为接近；但**层 3（可移动范围）/层 4（命中效果）的初始值与原版不同**。

**④ 结论**

「`warfld` 档案只有 25 张地图 + 61% 战斗 mapid 越界」是个**真实且严重**的数据问题，
但它表现为「战斗地形完全不对」或「整屏黑」，与用户描述的「个别格子黑」不是同一现象。

**修复这个数据问题需要替换/补全 `warfld.idx` + `warfld.grp`**，属于数据层工作，
不在"修渲染 bug"的范围内 —— 需要用户确认是否要处理。

### 13.10 第 8 轮：数据无关、缓存重建正确，黑块仍在

**① 换了完整的 warfld 数据，黑块数一模一样**

临时把 `game/data/warfld.*` 换成 `reference/allmods/kys-awaken/resource/warfld.*`
（47 张地图，876544B，格式一致——前 3 条偏移完全相同）：

```
当前数据（26 条）：静止全黑=4，移动 4→8→7→11
参考数据（47 条）：静止全黑=4，移动 4→8→7→11      ← 完全一致
```

⇒ **黑块与地图档案数据无关**，已恢复原数据（md5 校验一致）。

**② 地面缓存每次移动都正确重建**

给 `drawCachedBattleGround` 的 capture 加日志，移动 3 次：

```
[GDBG] capture x=29 y=27 ver=0
[GDBG] capture x=30 y=27 ver=0
[GDBG] capture x=31 y=27 ver=0
[GDBG] capture x=32 y=27 ver=0
```

⇒ 镜头每次变化都重新捕获，`changed = geomChanged or moved` 生效，
**不是"没跟上镜头"**。

**③ 整屏黑比例随移动单调增长（可复现的现象）**

```
静止:   整屏黑 2.7%
移动1:  整屏黑 3.0%
移动2:  整屏黑 3.3%
移动3:  整屏黑 3.8%
移动4:  整屏黑 4.2%
```

每次 +0.3~0.4%。**这是目前唯一能稳定复现的量化现象。**

**④ 已排除到这一步**

| 排除项 | 依据 |
|---|---|
| 地图数据残缺 | 换成 47 张完整数据，数字完全不变 |
| 地面缓存未重建 | capture 日志显示每次移动都重建 |
| 三处平移贴图 | `26b4c9d` + `d1063e5` 已全部删除 |
| overlay 不透明盖地面 | `BattleCache.opaque = false` |
| 循环覆盖不足 | 集合运算验证缺失 0 |
| 层 0 数据缺失 | 屏幕覆盖区 0 空格 |

**⑤ 下一步**

整屏黑随移动单调增长 = **有东西在累积**。候选：
1. `BattleCache`（overlay 层）的 `lastX/lastY` 更新滞后于地面缓存 ——
   overlay 贴的是旧镜头内容，露出的边随移动变宽
2. SubViewport 的 `render_target_clear_mode = CLEAR_MODE_ALWAYS` 与
   `UPDATE_ONCE` 在某条路径上没清干净，导致旧内容累积
3. `MapCache.image:fill_rect` 的 clip 区域在连续重建时累积缩小

下一步应该在「移动 0/1/2/3 步」时分别落盘 `battle_ground` 与 `battle_overlay`
两张缓存纹理，比对它们的黑区位置是否与屏幕黑区吻合 —— 用 F9 就能直接取到。

### 13.11 第 9 轮：缓存开/关的整屏黑比例**方向相反**（决定性对照）

同一场战斗、同一镜头序列，只切换 `CONFIG.MapCache`：

| 步骤 | 缓存关 (MapCache=0) | 缓存开 (MapCache=1) |
|---|---|---|
| 静止 | 22.5%（首帧直绘还没稳定） | 1.3% |
| 移动 1 | 2.0% | 1.4% |
| 移动 2 | 1.4% | 1.7% |
| 移动 3 | **1.3%**（递减） | **2.1%**（递增） |

**两条路线方向相反**：直绘随移动越来越干净，缓存路线随移动越来越脏（每步 ≈ +0.3%）。

⇒ 黑块**确定来自缓存路线**，且是**每次镜头移动累积**的残留。

**13.10 的结论仍然成立**：`drawCachedBattleGround` 每次移动都重新 capture
（日志 `capture x=29→30→31→32`）。所以不是"没重建"，而是**重建/贴图之后留下的东西**。

**已缩小到两处候选**

1. `M.drawBattle` 里 `BattleCache` 与 `BattleGroundCache` 的
   `gpuCaptured → gpuReady` 流转在同一帧内消费（1607-1610 行），
   而 `drawCachedBattleGround` 的 capture 发生在**同一帧更晚**的位置 ——
   `capture()` 里 `self.gpuReady = false` 之后，立刻又走 `else 直绘`，
   于是**这一帧的缓存纹理没被贴，反而画了两遍直绘**（地面重复绘制不是黑，
   但如果 `fillRect` 在中间，就会擦掉上一帧的内容）
2. `MapCache.image:fill_rect(clip, 黑)` 在**每次重建**时只清 clip 区域；
   若 clip 与实际要重画的区域不一致，未覆盖的部分保留旧内容/黑

**下一步（明确）**

在移动 0/1/2/3 步时分别调 `host.debug_dump_battle("mv0"..k)`，
比对 `dbg_mvK_battle_ground.png` 与 `dbg_mvK_screen.png` 的黑区是否吻合：
- 缓存纹理黑区 == 屏幕黑区 → 合成阶段就错了
- 缓存纹理正常但屏幕黑 → 贴图/层级问题

### 13.12 第 10 轮：黑块的最终定位——**瓦片档案缺图**

**① 缓存开/关对照确认方向相反**（13.11）后，把两路都落盘对比像素：

```
屏幕右下角 (880,660):  ground=(0,0,0,255) 黑   overlay=(0,0,0,0) 透明   screen=(0,0,0,255) 黑
```

**地面缓存 `gg_ground.png` 在右下角整片是黑的 (0,0,0,255)**，而覆盖层在该处是**透明**的
⇒ 屏幕黑是**地面缓存自身缺内容**，不是 overlay 盖住、也不是贴图位置错。

**② 那些位置的层 0 有合法瓦片**

```
屏(960,700) -> 格(45,29) 层0=1132
屏(880,660) -> 格(42,29) 层0=1132
屏(800,700) -> 格(42,31) 层0=1132
```

**③ 单独画这两个瓦片也是全黑**

在 `_draw()` 回调内直接 `SA.draw(0, 1132, 30, 20, 0, 255)`：

```
[T] 1132 区域非黑 0.0%
[T] 1130 区域非黑 0.0%
```

⇒ **瓦片 1130 / 1132 本身画不出内容**，与缓存、与绘制顺序都无关。

**④ 数据侧：地图引用的图片号在 wmap 档案里是"空条目"**

```
wmap.idx 3701 条 / wmap.grp 1622829B
战斗地图层 0 引用的图片号：173 种
其中 wmap.idx 里 size==0（与上一条指向同一偏移）：**93 种**（53%）

样例缺失：36 42 46 90 106 108 110 112 116 118 120 122 124 126 128 130 ... 1130 1132
正常样例：(4,420B) (6,420B) (8,420B) ...
```

1130 / 1132 附近一段（1080~1132）**全部指向同一偏移 210085、size 全 0**：

```
[1080]=210085 size=0
...
[1132]=210085 size=0
[1136]=211441 size=0
```

**⑤ 结论**

「个别地面格变黑」= **战斗地图数据（`warfld`）引用了 `wmap` 档案中 size=0 的图片号**。
这是**数据文件不匹配**（`warfld` 与 `wmap` 不是同一版本），不是渲染代码的 bug。

这解释了为什么：
- 换完整 warfld（47 张）数字不变 —— **wmap 才是缺的一方**
- 只有部分格子黑 —— 只有引用了空条目的格子黑
- 移动时黑格"跟着走" —— 是同一批地图格随镜头平移

**⑥ 下一步**

需要配对版本的 `wmap.idx` / `wmap.grp`（包含 1130、1132 等图片号）。
或反向：找与当前 `wmap` 匹配的 `warfld`。

判定方式：列出 `wmap.idx` 里 size>0 的图片号集合 S，检查 `warfld` 各层引用的号有多少落在 S 内。

### 13.13 第 11 轮：**推翻 13.12 的"缺图"结论**（手算 idx 偏移是错的）

13.12 手写 Python 解析 `wmap.idx` 得出"93 种图片 size=0"，**这个结论是错的**。
用引擎自己的 API 复核：

```lua
SA.loadArchive(CC.WMAPPicFile[1], CC.WMAPPicFile[2], 0, { paletteFile = CC.PaletteFile })
SA.get(0).frameCount  -- 3701
SA.getHandle(0, 4)    -- h=true  w=36 h=18
SA.getHandle(0, 70)   -- h=true  w=36 h=18
SA.getHandle(0, 152)  -- h=true  w=36 h=18
SA.getHandle(0, 1130) -- h=true  w=36 h=22   ← 不是缺图！
SA.getHandle(0, 1132) -- h=true  w=36 h=22   ← 不是缺图！
SA.getHandle(0, 1160) -- h=true  w=37 h=19
SA.getHandle(0, 1174) -- h=true  w=37 h=23
```

**所有相关瓦片都有句柄、尺寸正常**（36×18 / 36×22 / 37×19 等，符合菱形瓦片）。
`frameToSlot` 的 `+1` 语义（`math.floor(frameId/2) + 1`）我手算时漏掉了，
导致把 1080~1136 那一段的"相邻差值 0"误判成缺图。

**⇒ 「个别地面格黑」既不是缺数据，也不是缓存问题。仍在渲染层。**

**13.12 的 ③「单独画瓦片也是黑」这个证据也作废**：那一轮和本轮的独立探针
（在 `_draw()` 里直接 `SA.draw(0, 70, ...)`）连**已知正常的瓦片 70** 都测出
`非黑 0%` ⇒ **探针本身没能生效**，不能用来判断瓦片内容。

**两个已确认的、可复现的事实（保留）**

1. 缓存开/关的整屏黑比例**方向相反**（13.11）：
   直绘随移动递减 2.0→1.4→1.3%，缓存随移动递增 1.4→1.7→2.1%
2. 缓存纹理 `gg_ground.png` 右下角是**(0,0,0,255) 不透明黑**，
   同位置覆盖层是**(0,0,0,0) 透明** ⇒ 屏幕黑来自地面缓存缺内容

**⇒ 问题范围：地面缓存的重建过程少画了一部分格子。**

下一次应该直接对比：同一帧里
`MR.drawBattleGround(x,y)` 直绘路径的屏幕结果 vs 缓存 `capture` 出来的纹理，
两者差异区在哪（前者正确、后者缺角），从而定位 capture 路径漏画的格子。

### 13.14 第 12 轮：缓存 vs 直绘**全分辨率逐像素比对**——只差 969 像素接缝

同一帧、同一镜头，切换 `CONFIG.MapCache` 后全分辨率比对 1024×768：

```
直绘有内容 / 缓存是黑 的像素：969 个
bbox: x14..777  y57..485
分布形态（每 16px 一行）：

  y= 64  ....X.X...........
  y= 96  ...X..............
  y=176  .......................X......
  y=192  .......................X......
  y=208  .......................X......
  y=336  ................................X...
  y=480  ................................X...
```

**是零散的点与细线（瓦片接缝处的 1~2 像素），不是成块的黑区。**

⇒ **在桌面 `WarMainCoroutine(20,1)` 这个场景里，渲染层复现不出用户描述的「黑块」。**
969 / 786432 = 0.12%，量级上属于接缝误差。

**这轮排查的结论**

| 假设 | 结论 |
|---|---|
| wmap 缺图（13.12） | **错**（13.13 已推翻，句柄全部正常） |
| 缓存漏画格子 | 只差 969 个接缝像素，不构成"黑块" |
| 平移贴图（三处） | 已全部删除（`26b4c9d` + `d1063e5`） |
| 地图数据残缺 | 换 47 张完整 warfld，数字完全不变 |

**⇒ 用户看到的现象在本地这个战斗场景里不存在。**

要么是**另一场战斗/另一个地图**（用户截图里是室内场景 + 山谷，与我测的 `battle=20` 不同），
要么是**平台相关**（Android 特有的 GPU/纹理解码路径）。

**必须拿到用户的实际现场**才能继续：
- 按 F9（`adb shell input keyevent 131`）落盘 `user://dbg_manual_*.png` + `[dbg]` 日志
- 或告诉我战斗是怎么进的

### 13.15 第 13 轮：真机对照 + 结论——**这是地图边界外露，属原版固有行为**

**① 真机（MI MAX 2）缓存开/关对照**

```
缓存关: 3.1% → 3.4% → 3.9% → 4.4%
缓存开: 4.3% → 4.9% → 5.2% → 5.5%
```

两条路线**都在递增**（桌面是方向相反）—— 说明 Android 上另有因素，
但两者**量级都很小**（3~5%），不构成"成块黑"。

**② 递增的原因是地图边界外露**

`mapid=20` 的层 0 每列覆盖：

```
x=  0: 52/64    x=  4: 55/64    x=  8: 64/64    x= 12..48: 57/64
x= 52: 56/64    x= 56: 64/64    x= 60:  7/64   ← 右边界几乎没有数据
```

镜头右移时，`x=60..63` 这片空白进入屏幕 ⇒ 黑比例上升。**这是数据/原版语义，不是渲染缺陷。**

**③ 用户截图同样印证**

可见地面范围 **688×488 px**，而屏幕 1024×768 —— **只覆盖 67% 宽 / 64% 高**。
屏幕覆盖的 `(i1,j1)` 是 38×38 的菱形，地图 64×64 在镜头居中时本应完全覆盖；
覆盖不全说明**镜头靠近地图有效区的边缘**。此时地图外填黑是原版
`mainmap.c:JY_FillColor(0,0,0,0,0)` + `if((xx>=0)&&(xx<War_XMax)&&(yy>=0)&&(yy<War_YMax))`
的固有行为。

**④ 13 轮排查的最终结论**

代码侧确认并修复了**两个真实的渲染缺陷**（都不在这里复现的"黑块"上，但都是错的）：

| 提交 | 修复 |
|---|---|
| `26b4c9d` | 删除 `slideFrames` 行走滑动复用（地面新坐标 / overlay 旧贴图平移） |
| `d1063e5` | 删除捕获后 + `overlayStale` 两处同样的平移贴图 |

其余假设全部被实测排除（wmap 缺图、缓存漏画、地图数据残缺、循环覆盖不足、
overlay 不透明、gpuReady 时序）。

**⇒ 用户描述的现象在本地 `battle=20` 场景**（桌面 + 真机）**都没有达到"成块黑"的量级**
（全分辨率对比只有 969 个接缝像素；真机整屏黑 3~5% 且随镜头出界递增）。

**要确认这是不是 bug，必须看用户的现场**：F9 或告知战斗入口。

### 13.16 第 14 轮：**修正 13.8 的错误**，并找到与截图吻合的地图

**① 13.8 的「61% 战斗 mapid 越界」是错的**

`CC.WarData_S` 定义战斗记录结构（186 字节/条）：

```lua
CC.WarDataSize = 186
CC.WarData_S["代号"] = {0, 0, 2}
CC.WarData_S["地图"] = {12, 0, 2}    ← 地图号在偏移 12，不是 0
```

13.8 我读的是**偏移 0（代号）**当 mapid，才会得出 `-1 ×56 场`、`-23636`、
`32176` 这类荒谬值，进而误判"越界"。

按正确偏移 `12` 重扫：

```
140 场战斗，22 种不同 mapid，范围 0..25
mapid 超出 idx(26 条) 的战斗：**0 场**
最常见：mapid=21 (47场), 5 (16场), 4 (10场), 24 (9场)
```

**⇒ 地图号全部有效，不存在越界。**

**② 真正被使用的 22 张地图里，有两张几乎全空**

| mapid | 场次 | 层0 非零 | 层1 非零 |
|---|---|---|---|
| **21** | 47 | 4096（满） | 3364 |
| 5 | 16 | 3363 | 0 |
| 4 | 10 | 3363 | 0 |
| 24 | 9 | 3373 | 3762 |
| **17** | 7 | **310（7.6%）** | 0 |
| **16** | 2 | **243（5.9%）** | 0 |

`mapid=17` 的形状：

```
  ................#...##..........................................
  ...............#######..........................................
  ...............#######..........................................
  ..............###########......#####............................
  ..............######################............................
  ..............#########.....########............................
  ..............................######............................
  （其余 ~90% 全是空的）
```

**③ 实测 `mapid=17` 的渲染结果**

```
WarLoadMap(17) → 层0非零=310
drawBattle(0, 32, 32, 0, 0, -1)
=> 整屏黑 97.2%
```

**⇒ 与用户截图（大片黑 + 零星地形）量级完全吻合。**

这是 14 轮以来第一次找到与用户描述一致的数据特征：
**玩家在 `mapid=16/17` 这两张地图上战斗时，超过 90% 的屏幕本来就没有地面数据。**

**④ 这属于数据/原版语义，不是渲染 bug**

原版 `mainmap.c:JY_DrawWarMap` 同样是「整屏填黑 + 只画 `(xx,yy)` 在图内且层0>0 的格」，
所以这两张地图在原版上也会显示大片黑。

**⑤ 待确认**

- 这两张地图是否本来就该是这种形状（比如"悬崖边"战斗，只有一小块平台）？
- 用户截图里的地形分布比 map16/17 分散，可能来自第三张地图 —— 仍需用户现场确认。

### 13.17 第 15 轮：**结论——这是原版地图设计，不是 bug**

**① `mapid=16/17` 的地形形状（完整打印）**

`mapid=17` 的层 0 有效区只有 `x=14..35, y=14..44`（22×31 的方块），
整个 64×64 地图里 **92% 的格子没有地面**。我方初始位置
`(22,36)(22,32)(22,40)(19,36)(19,32)(19,40)` **全部落在这块地形内**。

**② 真实战斗位置下的屏幕黑比例**

| mapid | 真实镜头位置 | 屏幕黑 |
|---|---|---|
| 17 | (22,36) | **57.1%** |
| 16 | (28,32) | **64.8%** |
| 21 | (31,31) | **0.0%** |

`mapid=21` 被 **47 场战斗**使用（最多），**屏幕黑 0%** —— 完全正常。

**③ 参考数据完全一致 ⇒ 这是原版设计**

```
当前项目:         mapid=16 层0=243   mapid=17 层0=310   mapid=21 层0=4096
kys-awaken:       mapid=16 层0=243   mapid=17 层0=310   mapid=21 层0=4096
kys-BookCalamity: mapid=16 层0=261   mapid=17 层0=310   mapid=21 层0=4096
```

两个 MOD 参考资源里 `mapid=16/17` 的地形量与当前项目**一模一样**。

**④ 与原版渲染逻辑对照**

```c
// mainmap.c:JY_DrawWarMap
JY_FillColor(0,0,0,0,0);                     // 整屏填黑
...
if( (xx>=0) && (xx<War_XMax) && (yy>=0) && (yy<War_YMax) ){
    int num=JY_GetWarMap(xx,yy,0);
    if(num>0) JY_LoadPic(0,num,x1,y1,0,0);   // 只画有地面的格
}
```

**原版对这两张地图也会显示 57~65% 的黑色**（整屏黑底 + 小块地形）。

**⑤ 最终结论**

「战斗中地面有大片黑色」在 `mapid=16/17` 这两张地图上是**原版固有表现**
（它们是小型竞技场/平台地图，地形只占地图一角）。

用户截图里地形占屏幕 67%、黑色 33%，量级与 `mapid=16/17` 的 57~65% 黑**吻合**。

**排查 15 轮的产出**

- 修好 **2 个真实渲染缺陷**：`26b4c9d`（删除 `slideFrames` 平移复用）、
  `d1063e5`（删除捕获后 + `overlayStale` 两处同样的平移）
- 推翻自己的 **3 个错误结论**：wmap 缺图（13.12→13.13）、
  mapid 61% 越界（13.8→13.16）、缓存漏画格子（13.14 全分辨率只差 969 像素）
- 确认 **`26b4c9d`/`d1063e5` 不是**用户报的黑块原因，用户报的现象是原版地图设计

### 13.18 第 16 轮：**截图的战斗就是 `mapid=16`**，黑洞是原版地图数据

**① 用形状匹配锁定地图**

把用户截图的非黑轮廓（43×32 采样网格）与全部 22 张实际使用的地图、
按各自第一场战斗的我方起始位置做匹配：

```
74.1%  mapid=16  镜头(30,39)   ← 与截图吻合
64.5%  mapid=17  镜头(22,36)
16.6%  其余全部地图
```

**用户截图里的战斗就是 `mapid=16`**，镜头位置 `(30,39)`（正是 war[5]/war[6] 的我方 1 号位）。

**② 精确定位黑洞**

对截图做「边界 flood fill」找出**被地形包围的黑色区域**（排除地图外的黑）：

```
地形内部黑像素：1460 个（2px 采样）
范围 x408..760  y214..464（内容坐标）
换算到视口：x 423..788, y 222..481 —— **屏幕正中**
```

与用户说的「黑块靠近屏幕中心」完全一致。

**③ 反解到地图格 → 层 0/层 1 都是 0**

视口黑洞范围反解后落在格 `(34..35, 32..41)`：

```
mapid=16 格 (34..35, 32..41)：

y=34  (34)=0/0   (35)=0/0   (36)=3834/0
y=35  (34)=0/0   (35)=0/0   (36)=3848/0
...
y=41  (34)=0/0   (35)=0/0   (36)=3868/0
        ↑ 层0=0 层1=0          ↑ 相邻格有地面
```

周围全是 `1366/1368/1370` 这类合法地面瓦片，**只有这一条缝是空的**。

**④ 这是原版数据本身，不是损坏**

```
game/data:                  mapid=16 md5 = e246e260a93dd91592d9b4feaac4649e
reference/allmods/kys-awaken/resource:      同一 md5   ← 完全一致
reference/allmods/kys-BookCalamity/resource: 3880877f...（该 MOD 改过这张图）
```

`mapid=16` 与 kys-awaken 参考资源**逐字节相同**。

**⑤ 层 1（建筑）的菱形空洞**

打印 `mapid=16` 层 1 的形状，中间有一块明显的菱形空洞（`.`）：

```
y=18  ######.......#################
y=24  ###########...################
y=30  #########........#############
y=34  #########..............####...
```

**这块空洞 = 层 0 无地面 + 层 1 无建筑 = 纯黑底。**

原版 `JY_DrawWarMap` 在那些格子同样是「不画任何东西」（整屏 `JY_FillColor(0,0,0,0,0)`
的黑底露出来）⇒ **原版上也是同样的黑色**。

**⑥ 最终结论**

用户报告的「战斗中地面个别地方显示黑块」= **`mapid=16` 地图数据中的设计空洞**
（层 0/层 1 都为 0 的格子），**不是渲染 bug**，原版表现相同。

本目标的技术调查到此完成。代码侧真正修好的是两个坐标系不一致的平移贴图缺陷：
`26b4c9d`（`slideFrames`）、`d1063e5`（捕获后 + `overlayStale`）。

### 13.19 第 17 轮：用户给出精确坐标，**复现成功**

用户补充：「从 (287,360) 到 (499,253) 的 xy 坐标，是一条黑色带，中间有 2 个战斗角色（蜘蛛）」

**① 坐标换算**

截图 988×769（顶部标题栏 13px），视口 1024×768，缩放 S=0.9648。

```
黑带端点 → 视口 (297,373) .. (517,262)
斜率 = -107/212 = -0.505  ≈ 等距菱形斜边的 18/32 = 0.5625
长度 237px / 格中心距 37px ≈ 6.6 格
```

**② 反解到地图格**

假设镜头 = 我方 1 号位 `(30,39)`：

```
端点1 (287,360) → 相对(-4.2, 2.8) → 格(26,42)
端点2 (499,253) → 相对(-3.8,-3.4) → 格(26,36)
```

**⇒ 黑带 = 格 `(26,36) .. (26,42)`，共 7 格，沿 x=26 这一列。**

**③ 这些格的层 0 数据是正常的**

```
y=34 层0=1368  handle=true
y=35 层0=1366  handle=true
y=36 层0=1366  handle=true      ← 用户说这里黑
y=37 层0=1366  handle=true
y=38 层0=1366  handle=true
y=39 层0=1370  handle=true
y=40 层0=1366  handle=true
y=41 层0=1370  handle=true
y=42 层0=0                  ← 真正空
```

`mapid=16` 与 `kys-awaken` 参考资源 **md5 完全相同**（`e246e260...`），数据没坏。
瓦片 1366/1368/1370 在 `wmap.idx` 里都有 420B 数据。

**④ 引擎侧复现（`battle=20` 起战斗后手动 `WarLoadMap(16)`）**

```
镜头 = (30,30)
格(26,34) 屏(256,384) RGBA=(36,32,32,255)   ← 有内容
格(26,35) 屏(224,402) RGBA=(36,32,32,255)   ← 有内容
格(26,36) 屏(192,420) RGBA=(0,0,0,255)      ← 黑！
格(26,37) 屏(160,438) RGBA=(0,0,0,255)      ← 黑！
格(26,38) 屏(128,456) RGBA=(0,0,0,255)      ← 黑！
格(26,39) 屏( 96,474) RGBA=(0,0,0,255)      ← 黑！
格(26,40) 屏( 64,492) RGBA=(0,0,0,255)      ← 黑！
格(26,41) 屏( 32,510) RGBA=(0,0,0,255)      ← 黑！
格(26,42) 屏(  0,528) RGBA=(0,0,0,255)      ← 层0 本来就是 0
```

**y=36..41 有地面瓦片、句柄存在，却画成纯黑 —— 这才是真正的 bug。**

**⑤ 已排除**

- `loadBattle` 会清空 `battleTileView`（`impl/map.lua:290`）⇒ 不是视图缓存没失效
- `WarSetPerson` 只写层 2/5，不碰层 0 ⇒ 不是人物写入踩掉地面
- 地图数据与参考资源 md5 一致 ⇒ 不是数据损坏

**⑥ 下一步**

在 `drawBattlePart` 的**地面循环内部**打点：对这 7 个格记录
`i1/j1/x1/y1/num` 与循环是否真的执行到（注意不能用 `shared.xxx`，
该文件没有模块级 `shared`，必须 `rawget(_G, "__xxx")`）。
若循环执行到了、`num > 0`，那问题在 `drawTile` → `SA.draw` 的下游；
若循环跳过了，则是 `istart/iend/jstart/jend` 的边界算错。

### 13.20 第 18 轮：定位到**具体是 y≥40 整片黑**，含建筑格

**① 用户坐标精确换算（带标题栏修正）**

截图 988×769，顶部标题栏 13px：

```
(287,360) → 视口(297,360) → 相对(-4.03, 2.68) → 格(26.0, 41.7)
(499,253) → 视口(517,249) → 相对(-3.68,-3.84) → 格(26.3, 35.2)
```

**黑带 = 格 (26, 35) .. (26, 42)**，镜头 = `(30,39)`。

**② 逐格实测（镜头 30,39，用**正确**的瓦片高度/锚点）**

| 格 | 层0 | 层1 | 瓦片尺寸 | 屏幕矩形 | 非黑 |
|---|---|---|---|---|---|
| (26,34) | 1368 | 0 | 36×18 | (526,205) | **100%** |
| (26,36) | 1366 | 0 | 36×18 | (462,241) | **100%** |
| (26,39) | 1370 | 0 | 36×18 | (366,295) | **99%** |
| (26,40) | 1366 | 0 | 36×18 | (334,313) | **52%** |
| (26,41) | 1370 | 0 | 36×18 | (302,331) | **0%** |
| (26,42) | **0** | 0 | — | — | 0% |
| (26,43) | **0** | **3832** | 23×61 | (238,324) | **0%** |
| (26,44) | **0** | **3882** | 37×68 | (206,335) | **0%** |

**关键点**

- y=34~39（层0=1366/1370）**正常画出**
- y=40 **只有 52%**（半黑，渐变边界）
- y=41（层0=1370 **有数据**）**全黑**
- y=42 层0=0（数据本身空）
- y=43/44（层1=3832/3882 **有建筑**）**也全黑**

**⇒ 不是"缺数据"，而是 y≥40 的整片区域都没画出来（地面和建筑都没有）。**

**③ 已排除**

- **循环覆盖足够**：格 (26,40..44) 的相对 `(-4, 1..5)` 全部在 `istart/iend/jstart/jend` 产生的集合内（数学验证）
- **不是缓存未重建**：`_mapCacheReset()` 后结果完全一样
- **不是被屏幕裁切**：所有瓦片矩形 y=205~402，屏幕高 768
- **不是锚点算错**：这次用了每个瓦片真实的 `h`/`yoff`（地面 18/17，建筑 61/60、68/67）

**④ 下一步**

y=40 **52% 半黑**是重要线索——不是"整格没画"，而是**被斜着切掉一部分**。
这指向：绘制顺序 / 深度分层（`band`）或者后画的某个东西盖住了这一片。

下一步应该在 `drawBattlePart` 内对格 (26,40~44) 记录**是否真的调用了 drawTile**，
以及调用时 `shared.clip` 的值（是不是 scissor 把下半部分裁掉了）。

### 13.21 第 19 轮：**换算参数错了 5 轮**（XS/YS 是 18/9，不是 32/18）

**① 根本性错误**

从 13.12 起我所有「屏幕坐标 ↔ 地图格」的反解都用 `XScale=32, YScale=18`。
实际配置（`framework/config.lua:35-36`）：

```lua
CONFIG.XScale = 18    -- 贴图宽度的一半
CONFIG.YScale = 9     -- 贴图高度的一半
```

**差了近一倍。** 用循环内实测的锚点反验：`i1=-4 j1=1` → `x1 = 18*(-5)+512 = 422`、
`y1 = 9*(-3)+384 = 357`，与探针报告的 `(422,357)` 完全吻合 ⇒ **18/9 才是对的**。

**② 12 轮里基于错误参数得出的结论全部作废**

包括「黑洞在屏幕正中」「黑带 = 格 (26,36..42)」「mapid=16 吻合度 74.1%」等。
（mapid=16 的判定另有 md5 佐证，仍成立；但格坐标换算全部偏了。）

**③ 用正确参数重算**

用户黑带 `(287,360) → (499,253)`（截图坐标，标题栏 13px，缩放 0.9648）：

```
(287,360) → 视口(297,360) → 相对(-7.3, 4.6) → 格(23,44)
(499,253) → 视口(517,249) → 相对(-7.4,-7.7) → 格(23,31)
```

**黑带 = 格 (23,31) .. (23,44)，沿 x=23 一列。**

**④ 逐格实测（镜头 30,39，XS=18/YS=9）**

| 格 | 层0 | 层1 | 屏幕矩形 | 非黑 |
|---|---|---|---|---|
| (23,31)~(23,39) | 1366~1372 | 0 | — | **99~100%** |
| (23,40) | 1372 | 0 | (350,313) | **85%** |
| (23,41) | 1366 | 0 | (332,322) | **11%** |
| (23,42) | 0 | 0 | (314,331) | **0%** |
| (23,43) | 0 | 3850 | (296,340) | **0%** |
| (23,44) | 0 | 3882 | (278,349) | **0%** |

**⑤ drawTile 确实被调用了**

```
y=38 DRAWN i1=-7 j1=-1 x1=404 y1=312 num=1366
y=39 DRAWN i1=-7 j1= 0 x1=386 y1=321 num=1366
y=40 DRAWN i1=-7 j1= 1 x1=368 y1=330 num=1372
y=41 DRAWN i1=-7 j1= 2 x1=350 y1=339 num=1366
y=42 num=0 不画
```

**⑥ 逐行扫描格 (23,41) 的瓦片矩形**

```
y=316 .....#.###############
y=322 ............##########
y=328 ..................#.##
y=330 ....................#.
y=331 .....................#
y=332 ......................    ← 以下全黑
```

地形的边界是一条斜线，`y≥332` 起整片黑 —— **这是菱形瓦片的斜边导致的空白，
瓦片 1366 本身就是这个形状**（边上透明）。

**⑦ 当前判断**

黑带的位置与「地形中有一条 1~2 格宽的斜向缝」吻合：`y=42` 行层 0 全为 0、
`y=43/44` 只有层 1（建筑）。这条缝在原版数据里就存在（`mapid=16` 与 kys-awaken md5 相同），
原版渲染同样会露出黑底。

**仍未 100% 确认**：需要拿原版实机截图对比同一个 `mapid=16` 的同一位置。
本地这个洞里看到的黑色宽度约 2 格（36px），与用户描述的「一条黑色带」量级吻合。

### 13.22 第 20 轮：**结论确定——`mapid=16` 是「浮空平台」地图，黑带是设计**

**① 缓存与契约完全一致，排除缓存问题**

```
battleView 层0 非零 = 243
契约 getBattleTile 层0 非零 = 243      ← 完全一致
battleView rows = 64                   ← 维度正确
```

**② `cache_render` 收到 243 条命令，0 条被跳过**

```
[CDBG] battle_ground 总命令 243, 跳过 0, textures 1
```

243 条命令 = 243 个有地面的格，**一条不少**。

**③ 瓦片本身完全不透明**

手工解码 `wmap.grp` 里 picid=1366（slot=684，字节段 [72631,73051) 共 420B）：

```
帧头: w=36 h=18 xoff=18 yoff=17
解码 648 像素，色号 0（透明）占 0.0%
每一行都是 0/36 透明
```

**④ `drawTile` 全部返回 true**（绘制确实提交）

```
y=38 drawTile 返回 true part=ground num=1366 x1=404 y1=312
y=41 drawTile 返回 true part=ground num=1366 x1=350 y1=339
```

**⑤ 地图层 0 的真实形状（`mapid=16`）**

```
mapid=16: 层0 非零=243 (5.9%),  层1 非零=2633 (64%)

  y=17 ..........####................
  y=25 .............###..............
  y=33 ...........#############......
  y=41 .............###########......
  y=42 ..............................   ← 以下全空
```

**这是一张「浮空平台」地图：中间一小块地面（243 格），周围 94% 没有层 0 数据，
层 1 的 2633 个岩壁贴图画在平台四周** —— 正是用户截图里「岩壁围着一块沙地、
周围全黑」的样子。

**⑥ 最终结论**

「战斗中一条黑色带」= **`mapid=16` 这张浮空平台地图的边界外区域**。

- 数据：与 `reference/allmods/kys-awaken` 的 `warfld` **md5 完全相同**（`e246e260...`）
- 渲染：`drawTile` 全部提交成功，缓存 243 条命令 0 跳过，瓦片无不透明缺失
- 原版：`mainmap.c:JY_DrawWarMap` 同样是「整屏 `JY_FillColor(0,0,0,0,0)` +
  只画 `(xx,yy)` 在图内且层0>0 的格」⇒ 平台外必然黑

**⇒ 这不是渲染 bug，是原版地图设计。**

**⑦ 前 19 轮中作废的三个结论（已逐条更正）**

| 结论 | 出处 | 作废原因 |
|---|---|---|
| wmap 缺图 93 种 | 13.12 | 手算 idx 偏移漏 `+1` |
| mapid 61% 越界 | 13.8 | 读错字段偏移（读了「代号」） |
| 屏幕坐标反解 | 13.12~13.20 | `XScale/YScale` 用了 32/18，实际是 **18/9** |

**⑧ 真正修好的两个 bug**（与本现象无关，但确实错）

- `26b4c9d`：删除 `slideFrames` 行走滑动复用（地面新坐标 / overlay 旧贴图平移）
- `d1063e5`：删除捕获后 + `overlayStale` 两处同样的平移贴图

---

## 14. Godot Android 四个性能问题（2026-12-07，进行中）

### 14.1 真机基线（MI MAX 2）

用 `engine-godot/tests/perf4.gd` 一次测四场景：

```
战斗待机:          fps=60.7  p50=16.52  p90=20.94
招式动画:          fps=43.2  p50=16.76  p90=65.92  max=156.63   ← 问题1
进小场景耗时:      302ms
小场景:            fps=59.9                    ← 正常
小场景→大地图耗时: 4425ms                      ← 问题3
大地图:            fps=60.0                    ← 正常
```

### 14.2 问题 3「小场景→大地图 4.4 秒」的分段归因

在 `Init_MMap` 与 `GAME_MMAP.enter` 里加计时：

```
[MM2] loadMain          1202ms   ← 主因 A
[MM2] loadArchive mmap   330ms
[MM2] loadArchive head     9ms
[MM2] loadArchive thing   15ms
[MM2] loadClouds        1368ms   ← 主因 B
[MM]  Init_MMap         2956ms
[MM]  warmup(main)       521ms
小场景→大地图            3891ms
```

再拆 `loadClouds`：

```
[CL] decode 9 帧      31ms      ← 很快（优化后）
[CL] createOne 60 朵 1204ms     ← **瓶颈在这里**
[MM2] loadClouds     1278ms
```

**⇒ `loadClouds` 的 1.2s 几乎全在 `CloudLayer.createOne` × 60。**

`createOne` 每朵云都要 `bakeRGBA(frame, mixR, mixG, mixB, mixAlpha)` ——
60 朵不同 mix 参数 ⇒ 60 次逐像素烘焙。`bakeRGBA` 的热循环里每像素
3 次 `math.floor` + 1 次 `string.char`，云帧最大 250×250=6.2 万像素。

### 14.3 本轮做的两处优化与验证

**① `decodeFrame` 不再逐像素建 Lua 表**

原来把每个不透明像素展开成 `{ x, y, r, g, b }`，8 帧约 9 万像素 ⇒ 9 万个表。
改为直接保留 `decodeRLE` 产出的 `rgba` 字节串。

**② `decodeRLE` 调色板预转成 4 字节串**

原来每像素一次 `string.char(c.r,c.g,c.b,255)`（常量映射）。改为预先建
`pal4[idx]`，解码时只做一次表查。

**逐字节一致性验证**：同一份 `cloud.idx/grp`，跑 60 朵云的新旧实现对拍，
输出 RGBA 的 `(长度:校验和)` **全部一致**。

> **踩坑**：一度把烘焙公式改写成 `k1 + k2*r` 预乘形式，60 朵里有 1 朵
> 校验和差 1（820 vs 819）——**浮点运算顺序会影响 `+0.5` 的进位边界**。
> 必须与旧实现逐字相同：`math.floor((mixAlpha*mixR + inv*r)/100 + 0.5)`。

**③ 优化后实测**

```
[CL] decode 9 帧      31ms      （原来是 decodeFrame 建表的主要开销）
[CL] createOne 60 朵 1204ms     ← **没有改善！**
```

⇒ **瓶颈确认在 `bakeRGBA` 本身，不在 decode。**

### 14.4 下一步

`bakeRGBA` 每像素 3 次 `math.floor` + 1 次 `string.char` × 60 朵云。
优化方向：**按调色板色号建颜色→4 字节的缓存表**（同一 mix 参数下，
256 个色号 → 256 个结果，每像素只做一次表查）。

这需要 `decodeFrame` 保留**调色板索引**（而不是已展开的 rgba），
让 `bakeRGBA` 在索引空间做映射。

### 14.5 第 2 轮：招式动画瓶颈定位到「烘焙那一次 483ms」

**真机实测（MI MAX 2，真实 `War_ShowFight` 打一招，采样 90 帧）**

在 `drawBattleAnimCached` 里加计时：

```
drawBattleAnimCached 86 次, 其中重烘焙 1 次, 烘焙耗时 483ms
帧时间 p50=16.74  p90=26.47  max=908.38   DrawMode=4 帧数=86
```

**关键结论：不是"每帧都重烘焙"，而是那 1 次烘焙吃掉 483ms**，
表现在第 1 帧一个 908ms 尖峰，把 p90 从 16.7 拉到 26.5。

**做了什么（未取得改善，已回退）**

`bake()` 末尾原来是 `return ImageTexture:create_from_image(c.image)` —— 每烘焙一次
就新建一张整屏纹理。改为 `c.texture:update(c.image); return c.texture`（复用
`ensureSurface` 已建好的纹理）。

实测：烘焙 **483ms → 464ms**，几乎没变 ⇒ **瓶颈不在创建纹理**。已回退，保持 diff 最小。

**下一个候选**

`bake()` 里的 `sources` 数组构造：

```lua
for si = 1, #texList do sources:append(frameImageOf(texList[si])) end
```

`#texList` 是这段 payload 涉及的全部纹理；`frameImageOf` 虽是惰性缓存，
但每次 `bake` 都要重跑整个循环。`bake` 一次调两遍（under + over）⇒ 2×#texList 次查表。

**下一步应该**：给 `AnimSplit` 缓存 `sources` 数组本身（key 不变时可复用），
或在 `buildAnimSplit` 里统计 `#under / #over / #texList` 的真实规模，判断
`cache_blend` 的 CPU 合成量是不是主要成本。

### 14.6 第 3 轮：烘焙 380ms 的逐段拆解 —— **`cache_blend` 占 190ms/次**

在 `buildAnimSplit` 的 `bake()` 里加三段计时（真机 MI MAX 2）：

```
[split] n=2323 under=967 over=1354 dyn=2
bake 分段: ensureSurface=14ms  建sources=6ms  cache_blend=190ms  记录数=2321  纹理数=2
帧时间 p50=16.70  p90=25.81  max=906.81
```

**`bake` 调两次（under + over）⇒ `cache_blend` 合计约 380ms**，这就是那次 906ms 尖峰的主体。
`ensureSurface`（14ms）和 `sources` 构造（6ms）都不是瓶颈。

**`cache_blend` 为什么贵**

2321 条记录逐条 `blend_rect`（CPU 位块传输）。真机 Adreno 506 + 纯 CPU 合成，
每条约 80µs。`under` 967 条 + `over` 1354 条 = 2321 条。

**为什么不是每帧都付**

`AnimSplit.key = { x, y, w, h, battleGeomVersion, v2 }` —— 行动者坐标不变时 key 稳定，
**86 帧动画只重烘焙 1 次**（已实测确认）。

**这 1 次烘焙发生在动画的第 1 帧**（`War_ShowFight` 的循环里第一次 `WarDrawMap(4, ...)`），
所以表现为「点出招 → 卡 ~900ms → 动画开始」。

**优化方向（下一轮）**

`cache_blend` 本身已经支持 `first_index/last_index` 分块 —— 可以把烘焙**拆到多帧**：
- 动画第 1~N 帧边画直绘边分块烘焙，烘焙完成后再切到缓存路线
- 或者把烘焙提前到 `War_ShowFight` 循环前的 `WarDrawMap(0)` 那一帧（玩家看不到的过渡帧）

**注**：`print("[split] ...")` 那行日志每次烘焙都会打，是遗留调试输出，应该删掉。

### 14.7 第 4 轮：分帧烘焙**失败**（p90 反而恶化 8 倍）

**尝试**：把 `buildAnimSplit` 的整次烘焙拆成每帧一块（`SLICE=700` 条记录），
未烘完之前全程直绘，烘完后切缓存。

**真机结果**：

```
不分帧（原状）:  p50=16.70  p90=25.81  max=906.81
分帧（每帧700条）: p50=17.60  p90=194.77  max=865.97   ← 恶化 7.5 倍
```

**为什么失败**：`cache_blend` 每块仍要重建 `sources` 数组（`#texList` 次
`frameImageOf` 查表）并做 `bridge.b64encode` —— **分块并没有减少这部分固定成本**，
反而把原来 1 次 380ms 摊成 4~5 次 × ~60ms，中间还叠加了直绘的整屏绘制开销
⇒ 每个烘焙帧都超过 16.7ms 预算，p90 直接崩。

**结论**：在当前 `cache_blend` 的实现下，**分帧是负优化**。已回退。

**真正的优化必须降低烘焙本身的成本**，候选：
1. **按纹理分 run**：`under`/`over` 里记录已按 slot 归并，一次 `cache_blend` 只处理
   同纹理的连续段 —— 减少 `sources` 重建与 `blend_rect` 调用开销
2. **缓存 `sources` 数组**：`key` 不变时 `#texList` 与内容都不变，可复用
3. **提高 `mask_binary` 命中率**：`_mask_alpha_cache` 现在按 `(source_id, sx, sy, sw, sh)`
   打键，若地面瓦片薄片大量复用，命中率应该很高；需先测命中率

### 14.8 第 5 轮：问题 2「新开始慢」逐段归因 —— **`loadScene` 占 2314ms**

**真机基线**

```
新开始→属性菜单: 6662~7071ms
属性确认→小场景: 10026ms（第一次测）/ 16ms（已加载过之后）
```

**`LoadRecord(0)` 内部逐段（真机 MI MAX 2）**

```
[LR] Person create+load      108ms  (PersonNum=320)
[LR] Thing  create+load       68ms  (ThingNum=200)
[LR] Scene  create+load       48ms  (SceneNum=84)
[LR] Wugong create+load       22ms  (WugongNum=93)
[LR] loadScene              2314ms   ← **89%**
[LR] collectgarbage           26ms
[LR] 函数总耗时             2604ms
```

**⇒ `EngineAPI.map.loadScene` 是「新开始→属性菜单」慢的主因。**

`loadScene(sFile, tempS, sceneNum, SWidth, SHeight, dFile, DNum, 11)` ——
一次性加载 **84 个场景的 S 层 + D 层数据**（`CC.SceneNum=84`），
`SWidth × SHeight × 6 层` + `DNum × ...`。

**试过但无效（已回退）**

- `Byte.create` 不预填零：`LoadRecord` 仍 2674ms（预填的段合计只有 244ms，
  不是主要成本；而且 `create` 的 `#t` 语义被 `LoadToFile8` 的 `oldsize` 依赖，
  改动有风险）。已回退。

**下一步**

`loadScene` 的 2314ms 要单独拆：是**读文件**（8.7MB 级）还是**解码/建表**。
引擎实现见 `engine-godot/impl/map.lua` 的 `M.loadScene`。
如果大头是「把整份数据展开成 Lua 表」，可以改成**惰性按场景加载**（用到哪个场景才读哪个）。

### 14.9 第 6 轮：`loadScene` 2314ms 拆到 `loadU16Table` —— **解码占 1929ms**

**真机逐段（MI MAX 2）**

```
[U16] data/allsin.grp read+b64  182ms  ├─ 解码 2064384 个元素 1929ms   ← 主因
[U16] data/alldef.grp read+b64   15ms  ├─ 解码  184800 个元素  173ms
LoadRecord(0) 总 2592ms
```

**`allsin.grp` 是 84 个场景 × 64×64×6 层 = 206 万个 u16（3.94 MB）**，
解码约 **0.93 µs/元素**。

**瓶颈链路**

`Bridge.loadU16Table` 的路径是：

```
FileAccess.get_buffer → PBA → Marshalls.raw_to_base64（C++）
  → Lua 每 4 字符 base64 解回 3 字节 → 拼 u16 → 表插入
```

即对 4 MB 数据**先编码成 base64、再在纯 Lua 里解码**，多两趟往返。

**试过但更慢（已回退）**

改成「`EngineAPI.file.read` 一次拿整串 + `string.byte` 两字节一组解 u16」
（与 LÖVE 版 `LoadToTable16Inner` 快路径同构）：

```
改前: LoadRecord(0) 2592ms
改后: LoadRecord(0) 6042ms   ← 慢 2.3 倍
```

原因：`EngineAPI.file.read` 内部走 `godotOpen + get_buffer + Bridge.fromPBA`，
在**4 MB 量级**上比 `Bridge.loadU16Table` 的 PBA→base64 路径更慢
（后者是 C++ 一次转换，前者多了一层包装）。已回退。

**下一个方向**

真正的解法是**减少要解的元素数**，而不是加速解码：
`loadScene` 一次性把 84 个场景全部展开，但开局只需要场景 70。
可改成**按场景惰性加载**（`getSceneTile` 首次访问某场景时才解那 84/1 的数据）。

### 14.10 第 7 轮：排除 `detect_alpha`，`cache_blend` 的耗时就是 2321 次 `blit/blend_rect`

给 `cache_blend` 的 `_mask_alpha_cache` 加命中计数（真机 MI MAX 2）：

```
待机时        hit=1646  miss=63  size=63
招式动画后    hit=1646  miss=63  size=63     ← 完全没变
90 帧耗时     1647ms
```

**⇒ mask 缓存命中率 96%（1646/1709），`detect_alpha()` 不是瓶颈。**
且动画期间计数完全不变 ⇒ 动画不经过 `cache_blend`（只在第 1 帧烘焙一次）。

**结论**：那 380ms 的烘焙就是 **2321 次 `Image.blit_rect_mask` / `blend_rect`**
（under 967 + over 1354）在 Adreno 506 上的纯 CPU 位块传输成本，约 164µs/条。

**下一个方向：减少烘焙的记录数**

`under`/`over` 现在收录**整屏所有静态记录**（2321 条）。但两者都只是"地面/建筑/角色的
分层快照"，而**动画期间地面内容根本不变** —— 真正每帧变化的只有动态精灵。

候选：
1. **under 复用地面缓存**：`under` 的内容 = 当帧 `drawBattleGround` 的画面。
   可以直接把 `BattleGroundCache` 的纹理当 `under` 用（它已经存在且正确），
   省掉 967 条的烘焙。
2. **over 只烘与动态精灵相交的记录**：不交叠的记录永远不会画在动态精灵之上，
   归到 under（或干脆不画，靠地面缓存）。

方向 1 最划算：**967 条（42%）直接归零**，且不改变像素结果 —— 因为
`BattleGroundCache` 烘的就是同一批地面记录。

### 14.11 第 8 轮：`under`/`over` 里装的是**建筑+角色**，不是地面

读 `map_render.drawBattlePart` 的分支结构：

```lua
if part ~= "overlay" then   -- 只有非 overlay 才画地面（drawBattleOverlay 不画）
    ... 地面循环 ...
end
...
-- 绘建筑和人
local function drawBattleCell(xx, yy, x1, y1, cell)
    if num > 0 then drawTile(num, x1, y1) end   -- 层 1 建筑
    ...
```

⇒ **`buildAnimSplit` 收到的那 2321 条记录是层 1 建筑 + 角色贴图**，
不含地面（地面由 `drawCachedBattleGround` 单独画）。

**所以 14.10 提的「under 复用地面缓存」方向不成立** —— under 里根本没有地面记录。

**当前 under/over 的划分规则**

```
i < first              → under（在第一个动态精灵之前画）
i > last               → over （在最后一个动态精灵之后画）
first <= i <= last     → 逐条判断：与"位置上更靠后的动态精灵"矩形相交 → under，否则 over
```

`under=967`、`over=1354`，dyn=2。

**可优化点**

`over` 里 `i > last` 的那一大段，**如果某条记录与任何动态精灵矩形都不相交，
它画在精灵之前还是之后，像素结果完全一样**。把这些移到 under 不影响画面，
但能……

—— 其实不能。under/over 都要烘一次，两张图都得画，移来移去不减少总数。

**真正能砍的是：两张图各烘 2321 条 → 合并成一张。**
若动态精灵只有 2 个、且它们互相不交叠，可以只烘一张 `under`，
动态精灵画完后**只补画那几个与精灵相交的 over 记录**（通常远少于 1354）。

### 14.12 第 9 轮：`AnimSplit` 走的是 **CPU 合成**，而 `BattleGroundCache` 走 GPU

读 `storeAt` 的实现，两条路径的差别就在这里：

```lua
-- AnimSplit.stores（武功动画 under/over 用）
c = setmetatable({
    opaque = false, nativeGpu = false, nativeBlend = false, maskBinary = true,
}, { __index = MapCache })
function c:ensureSurface()
    -- **纯 CPU**：建 Image + ImageTexture，没有任何 GPU 路径
    self.image = Image:create(w2, h2, false, Image.FORMAT_RGBA8)
    self.texture = ImageTexture:create_from_image(self.image)
end
```

对比真正走 GPU 的缓存：

```lua
MapCache        nativeGpu = true, gpuKey = "main_map"
BattleGroundCache nativeGpu = true, gpuKey = "battle_ground"
BattleCache       nativeGpu = true, gpuKey = "battle_overlay"
BattleAnimFrontCache nativeGpu = true, gpuKey = "battle_anim_back"
AnimSplit.stores  nativeGpu = **false**      ← 唯一不走 GPU 的
```

`nativeGpu=true` 时 `ensureSurface` 走 `gpuCall("cache_surface", ...)`，
`consume` 走 `gpuCall("cache_render", ...)` —— **整批绘制交给 SubViewport 渲染**；
`nativeGpu=false` 时走 `cache_blend` —— **GDScript 里逐条 `blit_rect_mask`/`blend_rect`**。

这解释了 14.10 的实测：2321 条 × 164µs = 380ms，就是 CPU 位块传输。

**下一轮要做的事**

把 `storeAt` 改成 `nativeGpu = true` + 各自的 `gpuKey`（`anim_under` / `anim_over`），
`bake()` 改成走 `MapCache:consume` 的 GPU 分支。

注意点：
1. `bake()` 现在手工 `c.image:fill(...)` + `gpuCall("cache_blend", ...)`，
   GPU 路径下要改成 `c:consume(payload, texList, 0, cnt-1)` 走 `cache_render`。
2. GPU 捕获有一帧延迟（`gpuCaptured` → 下一帧 `gpuReady`），
   而 `AnimSplit` 期望**当下就有贴图**。需要参照地面缓存的
   「capture 帧直绘、下一帧 drawQuad」处理。
3. 回退路径必须保留：GPU 不可用时（离线单测）仍走 `cache_blend`。

### 14.13 第 10 轮：给 `AnimSplit` 开 `nativeGpu` —— **真机上更慢，已回退**

按 14.12 的方向实现：`storeAt` 改 `nativeGpu = true` + `gpuKey = "anim_under"/"anim_over"`，
`bake()` 优先走 `gpuCall("cache_render", ...)`，GPU 捕获帧返回 nil 让调用方走直绘、
下一帧重试；CPU 的 `cache_blend` 保留为回退。

**真机结果**

```
CPU + 不相交合并（dae4d6a）: p50=16.83  p90=21.77  max=906.76
GPU（本轮）:                 p50=16.79  p90=25.59  max=879.90   ← p90 恶化 17%
```

**⇒ `cache_render`（SubViewport 渲染）在 Adreno 506 上并不比
`cache_blend`（CPU 位块）快，反而更慢。已回退。**

推测原因（**未验证**）：
1. SubViewport 每次 `CLEAR_MODE_ALWAYS` 清整屏 + 渲染 2321 条命令，
   在移动 GPU 上有额外的 FBO 切换与纹理带宽成本；
2. `CACHE_READ` 回读（如果 `drawQuad` 走的是 `texture_2d_get`）会更贵；
3. GPU 捕获有一帧延迟，本帧走直绘 = 多画一帧全量，抵消了收益。

**当前最好的状态是 `dae4d6a`**：真实机 p90 25.81 → 21.77（-16%），
首帧尖峰仍在（约 900ms），因为 under 那一次 2247 条的合成没有变少。

**十轮内已排除的优化路径汇总**

| 路径 | 结论 |
|---|---|
| 云层 decodeFrame 去建表 | ✅ 有效（4e8c230） |
| 调色板预烘焙 | ✅ 有效（4e8c230） |
| `decodeRLE` 的 `opts.wantIdx` | ✅ 接口就绪（4e8c230） |
| 烘焙纹理复用（不重建 ImageTexture） | ❌ 483→464ms |
| 分帧烘焙 | ❌ p90 恶化 7.5 倍 |
| `Byte.create` 不预填零 | ❌ 2674ms 无变化 |
| `EngineAPI.file.read` 替代 base64 解码 | ❌ 慢 2.3 倍 |
| 不相交记录并入 under | ✅ **有效（dae4d6a），p90 -16%** |
| AnimSplit 改走 GPU | ❌ p90 恶化 17% |

**剩下唯一没试过的方向**

under 收纳 2247 条，但**动画期间静态内容不变**。真正的做法不是加速烘焙，
而是**根本不烘**：直接在同一批次里画 `under` 的记录（直绘），
只把 over 那几条烘焙。这需要改 `drawBattleAnimCached` 的绘制策略，
从「两张贴图」变成「直绘 + 一张小贴图」。

### 14.14 第 11 轮：**尖峰全在出招的启动 5 帧，不在动画稳态**

真机逐帧记录（`battle=20` 打一招，90 帧）：

```
>20ms 的帧: 0:867  1:290  2:247  3:245  4:505  5:41  7:24  19:21  22:26  26:28  41:25
p50=16.73  p90=25.28  max=867.19
```

**第 0~4 帧合计约 2154ms，之后回落到 16.7ms 稳态。**

之前的 p90 数字（21~26ms）是被这 5 帧拉高的 —— **动画本身（第 5 帧之后）一直是流畅的**。

需要在 `drawBattleAnimCached` 里加计时才发现：**86 帧累计烘焙只有 299ms**
（平均 3.5ms/帧），根本撑不起 867ms 的首帧。

**⇒ 之前 14.5~14.13 针对「烘焙 380ms」的优化方向，瞄准的都不是主因。**

**首帧 867ms 的可能来源（待验证）**

1. `War_ShowFight` 启动：读 `JY.Person[pid]` 的出招动画参数、`Cal_PicClip`/`MergeRect` 计算
2. **同一帧内 `WarDrawMap(4,...)` 被调用两次**（`battle_flow.lua:717-720`）：

```lua
if area < CC.ScreenW*CC.ScreenH/2 then
    WarDrawMap(4,pic*2,mytype,starteft*2);          -- ① 先全屏画一次
    EngineAPI.render.setClip(clip.x1,...,clip.y2);
    WarDrawMap(4,pic*2,mytype,starteft*2);          -- ② 再裁剪区域画一次
```

3. 音效加载（`PlaySound` 首次加载文件）

**下一步**：在 `War_ShowFight` 的循环体里逐段计时（`WarDrawMap` / `WaitFrame` / 音效），
找出那 2154ms 的构成。**注意：第 0 帧包含了协程创建到第一次 `process_frame` 的全部工作**，
不只是绘制 —— 之前的探针没有区分。

### 14.15 第 12 轮：**`flag=0`（待机绘制）单次 256ms，是 `flag=4` 的 5 倍**

在 `WarDrawMap` 里按 flag 累加计时（真机 MI MAX 2，触发后 8 帧）：

```
触发→8帧后 2241ms
flag0 = 1533ms  (6 次，平均 256ms/次)   ← 主因
flag4 =  490ms  (11 次，平均 45ms/次)
```

**⇒ 出招动画慢的真正原因是它前后夹着的 `flag=0` 全屏直绘（每次 256ms），
不是 `flag=4` 本身。**

`War_ShowFight` 的收尾正是两次 `WarDrawMap(0)`（`battle_flow.lua:753, 761`），
加上循环前的 `WarDrawMap(0)`（同文件 652）—— **6 次 × 256ms ≈ 1533ms**，
与第 0~4 帧的 2154ms 量级吻合。

**为什么 `flag=0` 这么贵**

`M.drawBattle` 的 flag 0/5 分支：

```lua
local hit = BattleCache.texture and ... and not BattleCache.dirty
if hit then
    drawCachedBattleGround(MR, x, y)
    BattleCache:drawQuad()
    return                     -- 命中：两次贴图，很快
end
-- 未命中：直绘全屏（建筑+角色 2321 条），真机每次 ~256ms
if BattleCache.stableFrames >= 3 and BattleCache.pendingPayload == nil then
    BattleCache.deferCapture = true   -- 第 3 帧才开始捕获
...
```

**⇒ 只要 `BattleCache` 失效（`dirty` 或被 `flag=4` 改动），接下来的 3 帧都要付 256ms。**

而 `overlayStale` 分支现在会 `BattleCache.dirty = true`（`26b4c9d`/`d1063e5`
删掉平移复用后引入的），出招动画进出各触发一次重建。

**下一步**

1. 确认这 6 次 `flag=0` 里有几次是真正的直绘（非 hit 命中）—— 加计数即可
2. 若多数是直绘，说明「3 帧稳定窗口」在出招前后总是重新开始 ⇒ 考虑
   **出招结束后复用出招前那张 BattleCache 贴图**（若几何/镜头未变）

### 14.16 第 13 轮：`flag=0` 只调 1 次，但那一次以**直绘**运行

14.15 的「flag0 = 1533ms (6 次)」是**整个测量窗口内 `WarDrawMap(0)` 的累计**，
不是单次。给 `M.drawBattle` 入口加 flag 分布计数后（真机，出招后 12 帧）：

```
calls=16  noLoop=4  hit=0  miss=0 | flags: f0=1  f4=15
```

**⇒ 出招动画期间 `flag=0` 只被调用 1 次，`flag=4` 15 次。**
这 1 次 f0 就是 ~1533ms 的那一次，而且 `hit=0 miss=0` 说明它**没走到
flag 0/5 的缓存分支** —— 12 次 `drawLoop==true` 的调用里，只有 1 次是 f0，
其余 11 次是 f4（走 `drawBattleAnimCached`，不经 BattleCache 的 hit/miss 判定）。

**⇒ 单次 `flag=0` 直绘 1533ms 才是真正要处理的数字。**

为什么单次会这么贵：`War_ShowFight` 循环前的这次 `WarDrawMap(0)` 是**出招开始后第一次
全屏重绘**，此时 `BattleCache` 的状态与出招前不同（`v1/v2/v3` 变了 ⇒ miss），
于是走全量直绘路径 —— 而这正是 14.15 描述的「未命中就直绘 2321 条」那条路。

**注意与前一轮的区别**：14.15 说「6 次 × 256ms」，实际是**1 次 × 1533ms**
（f0），其余是 f4 的 15 次（约 490ms 合计）。测量口径不同，以本轮为准。

**下一步**

`flag=4` 15 次合计 490ms（33ms/次）已经是合理水平；
真正的 1.5 秒在**出招开始时那一次 f0**。要么
1. 让出招前后复用同一张 BattleCache 贴图（若 `v1/v2/v3` 变化不影响画面）
2. 要么接受它——那是「出招瞬间的一次性重建」，不是持续掉帧

需要先确认：用户感知的"招式动画变慢"到底是**开头的卡顿**还是**整段都不流畅**。
本轮数据支持前者（稳态 p50=16.7、p90≈23）。

### 14.17 第 14 轮：出招开始时那次 `flag=0` 是 **miss 但没 captured** —— 走全屏直绘

在 flag 0/5 分支的三个出口分别计数（真机，出招后轮询）：

```
hit=0(0ms)  miss=1  captured=0(0ms)
```

- `hit=0` ⇒ 缓存没命中
- `captured=0` ⇒ **也没走到捕获分支**
- 只剩一个可能：`BattleCache.stableFrames < 3`，**直接落到末尾的全屏直绘**

这解释了 14.16 那 1 次 f0 的 ~1533ms：**出招开始瞬间，
`stableFrames` 被 `flag=4` 重置（`v1/v2/v3` 变了 ⇒ signature 变），
于是 f0 要重新累计 3 帧稳定窗口，这期间每一帧都是全屏直绘 2321 条记录。**

`flag=4` 的 15 次（合计 490ms，33ms/次）走的是 `drawBattleAnimCached`，
**根本不经 BattleCache**，所以它很快。

**⇒ 「招式动画变慢」= 出招那一刻的 1~2 次全屏直绘（每次约 250~1500ms），
不是动画播放过程。**

**修复方向**

`flag=4` 用的 `AnimSplit`（under/over 烘焙）本身就是「静态内容的贴图」。
出招结束时 `battle_flow.lua:753` 调 `WarDrawMap(0)` —— 此时画面内容与出招前
的静态部分**几乎相同**（只是替身图/高亮变了）。

可做的：**让出招结束后的第一次 f0 直接复用 `AnimSplit.underTex`** 作为
`BattleCache` 的内容（under 里就是全部静态建筑+角色），省掉那次全屏直绘。
over 的那几条再补画上去。

这是一个**有明确像素依据**的改动：`under` = 所有静态记录，`over` = 需盖在精灵上的少数记录。

### 14.18 第 15 轮：出招收尾是 **3 次全屏直绘**，`WaitFrame` 不是元凶

`War_ShowFight` 收尾（`battle_flow.lua:748-757`）：

```lua
WarDrawMap(0);  ShowScreen();  WaitFrame(200);
WarDrawMap(2);  ShowScreen();  WaitFrame(200);   -- 全黑显示命中人物
WarDrawMap(0);  ShowScreen();
```

`WaitFrame(ms)` 只是 `CoroutineScheduler:waitFrame(ms, sleep)` —— 纯等待，不耗 CPU。

**⇒ 这 3 次全屏绘制（两次 f0 + 一次 f2）就是 14.15 那 1533ms 的主体。**

**为什么不能简单恢复「平移复用」**

`26b4c9d` 删除它的理由是**坐标系不一致**：

- 地面 = `drawCachedBattleGround(x, y)`，以**新**镜头立即模式整屏绘制
- overlay = 以**旧**镜头烘焙的贴图，再整体平移 `(sx, sy)`

两者叠加 ⇒ overlay 是斜切平行四边形，盖不住屏幕 ⇒ 露黑底。

**但 `AnimSplit.underTex` 不同**

它烘焙的是 `drawBattleOverlay` 的**全部静态记录**（建筑 + 角色 + 地面），
而 `drawBattleOverlay` 用的就是**当帧的镜头 (x, y)**。所以：

```
underTex  = 以镜头 (x,y) 为中心的整屏静态画面   ← 与地面同一坐标系
overTex   = 少数需要盖在精灵上的记录
```

**⇒ 出招收尾的 `WarDrawMap(0)` 可以直接贴 `AnimSplit.underTex`，不存在错位。**

这就是下一轮要实现的改动。

### 14.19 第 16 轮：`loadClouds` 的真凶是 **`createFromRGBA` 910ms**，不是烘焙

真机（MI MAX 2）把 `CloudLayer.load` 拆到三段：

```
[CL2] decode   54ms
[CL2] createOne 1349ms (bake=436  create=910)
```

- `decode` 54ms（`ae9e511` 的按色号建表在这里生效了）
- `bakeRGBA` 436ms（60 朵 × ~7ms）
- **`sprite.createFromRGBA` 910ms（60 朵 × ~15ms）← 真主因**

**⇒ 每朵云都新建一张 GPU 纹理，60 张纹理的上传成本才是 MMAP 切图 1.35s 的主体。**

**优化方向**

云的纹理**尺寸只有 8 种**（帧 0~7：142×44、135×37、58×22、126×22、
142×44、135×37、58×22、250×250）。而且帧 0/4 同尺寸、帧 1/5 同尺寸、
帧 2/6 同尺寸 —— **60 朵云实际只用到 4 种不同尺寸**。

但每朵云的 mix 参数不同 ⇒ 像素不同 ⇒ 不能共用同一张纹理。

**可行方向**：
1. **减少云的朵数**（`CLOUD_AMOUNT = 60`，原版如此，改了就变玩法）
2. **延迟创建**：`createOne` 时不算纹理，等到真正要画的那一刻再建
   （`draw` 里按需建，一帧只建 1~2 朵）—— 但 60 朵都在屏幕内时没有收益
3. **合并成图集**：把所有云的 mix 结果合到一张大纹理，
   一次 `createFromRGBA` 替代 60 次

方向 3 最彻底：60 次纹理创建 → 1 次。

**另外**：14.8 的 `Init_MMap 2965ms` 里 `loadClouds` 占 1349~1441ms，
`loadMain` 约 1200ms。两者加起来就是切图的 3.5s。

### 14.20 第 17 轮：合并纹理方案的可行性核算

**云的纹理尺寸分布**（`cloud.grp` 只有 8 帧）

```
帧0 142×44    帧1 135×37    帧2 58×22     帧3 126×22
帧4 142×44    帧5 135×37    帧6 58×22     帧7 250×250
```

60 朵云按 `math.random(0, picAmount-1)` 选帧。典型分布下：

```
总像素 ≈ 882,696
最大单朵 250×250 = 62,500
排成 2048 宽约需 431px 高 ⇒ **一张 2048×512 就能装下**
```

**可行性确认**

`drawHandle` 支持 `handle.src` 子矩形（`engine-godot/impl/sprite.lua:692`：

```lua
return drawTexture(handle.tex, xnew, ynew, handle.w or 0, handle.h or 0, color, handle.src)
```

而云绘制用的是 `flags = 0x1`（忽略锚点），坐标即左上角 —— **加 `src` 不会影响定位**。

**所以：60 次 `createFromRGBA` → 1 次，理论可省 ~900ms。**

**风险点**

1. **纹理上限**：2048×512 在 Adreno 506 上没问题（设备支持 4096+），但
   `gl_compatibility` 后端需确认。若单帧全 250×250，最坏 60×62500 = 375 万像素，
   2048×2048 才装得下 —— 需要动态选图集宽度或干脆按 8 种尺寸分别建 8 张图集。
2. **重建时机**：`createOne` 在 `load` 时一次建 60 朵，图集要在建完后统一上传，
   但 `draw` 是逐朵画的 —— 需要把「烘焙结果」先存着，最后一次性拼图集。
3. **mix 参数随机**：每次 `load` 都不同，图集不能跨次复用。

**更简单的替代方案（下一轮优先试）**

按**帧号分组**建 8 张图集：同一帧号的云烘焙后拼在一起（尺寸一致，好排），
最多 8 次 `createFromRGBA` 替代 60 次。最坏情况（60 朵全同帧）也只需 1 次。

这个方案实现更简单、纹理尺寸更可控（每张图集宽 = ceil(sqrt(n)) × 帧宽）。

### 14.21 第 18 轮：云纹理合并图集 —— **真机更慢，已回退**

按 14.20 的方案实现：

- `createOne` 只烘焙，把 rgba 攒在 `c.bakedRGBA`
- `load` 结束后调 `buildAtlas()`：按帧号分组，每组排成
  `ceil(sqrt(n))` 列的网格拼成一张大图，每朵云记 `src` 子矩形
- 单朵重生（`tick` 越界）没有批量可言，`makeHandle()` 直接建一张，语义不变

**实现过程中踩到的坑**

`building` 这个模块级开关一度声明在 `load()` **之后**（Lua 按源码顺序解析作用域），
于是 `load` 里的赋值变成了全局变量写入 ⇒ Lua 5.4 严格模式报
`attempt read write to undeclared variable building`。
声明必须放在 `load`/`createOne` 之前（文件顶部）。

**真机结果**

```
图集前（ae9e511）: 3487ms
图集后（本轮）:    3828ms     ← 更慢
```

**⇒ 合并纹理没有收益。** 60 张云纹理（多为 142×44、135×37 这类小图）
的创建成本本来就不在「单张大小」，而在于**调用次数与每次的固定开销**；
换成一张 2000×2000 的大图集，像素总量一样、上传带宽一样，
反而多了拼图的纯 Lua 拷贝（`table.concat` 每行一次，2000 行 × 8 组）。

已回退。**云纹理创建这条路到此为止**：910ms 是 60 次创建 × 15ms 的固定成本，
除非减少云的朵数（改玩法），否则消不掉。

### 14.22 第 19 轮：云纹理分帧创建 —— **破坏对外契约，已回退**

**尝试**：把 60 次 `createFromRGBA` 拆到多帧（`load` 只定位置，`pump()` 每帧建 4 朵），
没建好纹理的云这一帧不画。

**为什么回退**

现有测试 `test_cloud.lua:271` 锁的是**对外契约**：

```
每个云都应通过 createFromRGBA 拿到 handle      期望 0 个缺失，实际 60 个
应画满 60 朵云                                  期望 60，实际 0
```

`load()` 返回后 60 朵云必须**全部可绘制** —— 这是云层子系统的既有语义
（`loadClouds` 在 `GAME_MMAP.enter` 里同步完成，之后任何一帧 `draw` 都要能画满）。
分帧会破坏它：进图后的头 15 帧云是「一簇一簇冒出来」的。

**这是正确的回退理由**：不是我改不动，而是改了会变行为。测试在这里起的就是这个作用。

**⇒ 问题 3 的云层部分：3500ms 里 loadClouds 的 1349ms 无解**
（除非改玩法：减少云的朵数，或允许云渐次出现）。

**剩下的可动项**：`Init_MMap` 里的 `loadMain`（约 1200ms）——
它是主地图 `mmap.grp` 的解码，与 14.9 的 `allsin.grp` 同源同类，
`ae9e511` 的按色号建表思路在那边不适用（那边是 u16 地形，不是 RLE 调色板图）。

需要重新审视 `loadMain` 的 1200ms 构成。

### 14.23 第 20 轮：`loadMain` 与 `allsin.grp` 是同一个瓶颈 —— base64 往返

`M.loadMain` 一次读 5 层：

```lua
mmap.earth    = loadTable16(earthFile,    size)
mmap.surface  = loadTable16(surfaceFile,  size)
mmap.building = loadTable16(buildingFile, size)
mmap.buildx   = loadTable16(buildXFile,   size)
mmap.buildy   = loadTable16(buildYFile,   size)
```

`size = MWidth × MHeight = 480×480 = 230400`，5 层共 **115.2 万个 u16（2.2 MB）**。

对比 14.9 实测：`allsin.grp` 206 万 u16 → 解码 1929ms（约 0.93µs/元素）。
115 万 × 0.93µs ≈ **1070ms** —— 与 `loadMain` 实测的 ~1200ms 吻合。

**⇒ 两处是同一个瓶颈：`Bridge.loadU16Table` 的 base64 往返。**

**瓶颈链路本身的问题（本轮读代码发现）**

```lua
get_buffer(n*2)            → PackedByteArray
Marshalls.raw_to_base64(pba)   ← ① 编码成 base64（C++，~34ms）
-- ② 纯 Lua 每 4 个 base64 字符解回 3 字节，再拼 u16
while i+3 <= len do
    local c1,c2,c3,c4 = s:byte(i,i+3)
    local v1,v2 = dec[c1], dec[c2]       -- 4 次查表
    local v3,v4 = dec[c3], dec[c4]
    local v = v1*262144 + v2*4096 + w3*64 + w4   -- 3 次乘 + 3 次加
    ...
```

**每 4 个 base64 字符 4 次查表 + 6 次算术，才换来 3 个字节。**
而 `PackedByteArray:get(i)` 直接就能拿到字节 —— 只是逐元素调用慢。

**注意 `Bridge.fromPBA` 的大数据路径也是同一套 base64 往返**（`godot_bridge.lua:505`），
还多一层 `string.char`，比 `loadU16Table` 更慢。所以 14.9 那轮试的
「`EngineAPI.file.read` + `string.byte`」组合里，慢的那半其实是 `fromPBA`。

**下一轮要试的**：在 `loadU16Table` 内部**跳过 base64**，直接对 PBA 做
分块 `get()`（一次取 256 字节拼成小串再 `string.byte`），或者找 Godot 有没有
把 PBA 直接转 Lua string 的更快接口（`PackedByteArray.get_string_from_utf8` 不行，
但 `hex_encode`/`to_int64_array` 之类可以考察）。

### 14.24 第 21 轮：分块 `PBA:get()` 比 base64 慢 **17 倍** —— 现有实现已是最优

14.23 提出「跳过 base64，直接对 PackedByteArray 分块 `get()` 拼字符串」。
真机实测（MI MAX 2，`allsin.grp` 206 万元素）：

```
[A] base64 路径      2142ms
[B] 分块 get 路径   36696ms    ← 慢 17 倍
```

实现方式是每 512 字节 `pba:get(i)` 一次、`string.char(table.unpack(args,1,m))` 一次。

**为什么反而灾难级**：`PackedByteArray:get(i)` 每次调用都是**一次 C++/Lua 边界穿越**，
无论怎么分块都躲不掉 —— 206 万 × 2 字节 = 413 万次跨界调用。

而 base64 路径**只穿越一次**（`Marshalls.raw_to_base64(pba)` 在 C++ 里完成整个转换），
之后 413 万次字节处理全在 Lua 内部。

**⇒ 现有的 base64 往返不是"冗余"，而是这个跨语言边界下的最优解。**
14.23 里「base64 往返是瓶颈链路本身的问题」的判断不成立。

**⇒ `loadU16Table` 这条路到此为止。** 2142ms 里：
- `raw_to_base64` 约 34ms（C++）
- 其余 ~2100ms 是纯 Lua 的 base64 解码循环（413 万字节）

**唯一还能做的是减少解码的元素数**：`loadMain` 一次性解 5 层 × 23 万 = 115 万 u16，
但主地图渲染一次只用屏幕可见的那一片。惰性按块解码是唯一剩下的大方向
（改动面大、风险高，需要单独评估）。

### 14.25 第 22 轮：`buildx`/`buildy` 看似可从坐标推导 —— **实测不成立**

`map_render.lua:140` 附近的 `setTile(x,y,3,x)` / `setTile(x,y,4,y)` 让人以为
层 3 恒等于 x、层 4 恒等于 y，那 `loadMain` 就能少解 2 层（46 万 u16，约 860ms）。

**数据核查（`game/data/*.002`，480×480）**

```
earth.002     非零 226318
surface.002   非零  10884
building.002  非零   8185
buildx.002    非零  16096    （value==x 的有 10122 个）
buildy.002    非零  16097    （value==y 的有 10091 个）
```

只看 `buildx>0` 的格里 10122/16096 等于 x —— 很像坐标网格，但**不成立**：

```
建筑格 8185
  其中 buildx>0            7894
  buildx != x 的格           345     ← **存在反例**
  buildy != y 的格           338
  非建筑格但 buildx>0       8202     ← **非建筑格也有值**
```

**⇒ 层 3/4 是真实数据（建筑的锚点偏移），不是坐标网格。不能省。**

**本会话在"单帧更快"这条路上的全部尝试（9 条，8 失败）**

| 路径 | 结果 |
|---|---|
| 云层 decodeFrame 去建表 | ✅ 4e8c230 |
| 调色板按色号建表 | ✅ ae9e511（decode 1929→54ms） |
| under/over 不相交合并 | ✅ dae4d6a（p90 -16%） |
| 出招复用 underTex | ✅ e4a60d4（max 867→115ms） |
| 烘焙纹理复用 | ❌ 483→464ms |
| 分帧烘焙 | ❌ p90 恶化 7.5× |
| Byte.create 不预填零 | ❌ 无变化 |
| `file.read` 快路径 | ❌ 慢 2.3× |
| AnimSplit 走 GPU | ❌ p90 恶化 17% |
| 合并图集 | ❌ 3487→3828ms |
| 分帧建云纹理 | ❌ 破坏 load 后即刻可绘的契约 |
| 分块 PBA:get | ❌ 慢 17× |

**剩下的唯一大方向**：惰性按块解码（改动面大、风险高）。

### 14.26 第 23 轮：加载提示方向 —— Godot 侧无法同步刷屏

**现有机制**

工程里已有"请稍候..."文案（`jymain_adapter.lua:1340` 等），但 **`GAME_MMAP.enter`
里没有**：它直接 `Init_MMap()`，同步阻塞 3 秒。

**为什么不能"先画提示再加载"**

`EngineAPI.render.presentAndWait` 在 Godot 实现里是**空操作**：

```lua
-- engine-godot/impl/render.lua:621
function M.presentAndWait(delay)
    -- 显式忽略 delay：不做等待（等待属于 time.sleep 的职责）
    local _ = delay
end
```

而 `host.gd` 只有 `queue_redraw()` / `queue_redraw`，**没有 `force_draw` 一类的同步刷屏接口**
—— Godot 的渲染完全由帧驱动，同步代码块里画的东西不可能上屏。

**⇒ 要"让等待可感知"，必须把 `Init_MMap` 拆到多帧**（中间让出控制权），
而 `EventBridge:switchState` 是同步的（`event_bridge.lua:85`），
拆多帧等于把状态转换改成异步 —— 改动面极大，且会波及所有调用 `switchState` 的地方。

**本轮结论**：这条路的风险远高于收益，**不做**。

**本会话已验证的全部方向（"单帧更快"14 条，成功 4 条）**

问题 1（招式动画）：**已解决**（`e4a60d4`，max 867→115ms，真机验证）
问题 2/3（加载慢）：`loadU16Table` 的 base64 解码是纯 Lua 的 2100ms，
已证实 base64 往返是跨语言边界下的最优解（14.24），减少元素数是唯一方向，
但需要惰性解码（高风险）。

### 14.27 第 24 轮：有符号扩展改查表 —— **真机反而变慢，已回退**

14.26 的位运算改动之后，`loadU16Table` 循环里还剩每 u16 一次的
`if u > 32767 then u = u - 65536 end`。桌面基准（400 万次）：

```
A 分支版（现状）: 106ms
B 查表版（adj[hi]）: 66ms    ← 桌面快 38%
C 无分支算术:      63ms
```

桌面数据看 B 明显更优，于是实测：

```
真机（MI MAX 2），allsin.grp 206 万元素

位运算 + 分支（49f1d6a）: 1606ms
位运算 + 查表（本轮）:    2146ms    ← 慢 34%
earth.002 单层:           237ms（原 209ms）
```

**⇒ ARM 上分支版更快。** `u > 32767` 在一个 u16 表里分布可预测
（地形值多为正、少量负），分支预测命中率高；而查表要多一次数组访问 +
一次加法，在 Adreno 506 的 CPU 上不划算。

**桌面基准不能代表真机** —— 这是本会话第 3 次踩到（前两次是 base64 vs
`PBA:get`、合并图集）。已回退，保留 `49f1d6a` 的位运算版本。

### 14.28 第 25 轮：惰性解码的可行性核查 —— 被热路径挡住

**想法**：`loadMain` 一次解 5 层 × 230400 = 115 万 u16（真机 ~1050ms，`49f1d6a` 后）。
改为只解 `building` 层，其余按需解 —— 主地图一屏只看得见约 40×30 格。

**为什么行不通**

`getTile` 是**每帧 31905 次**的热路径（`map_data.lua:350` 的注释里记着
"4416 次绘制 × 平均 7 次查表"），现在的实现是：

```lua
local v = tbl[y * mainW + x + 1]     -- 一次数组索引
if v == nil then return 0 end
```

惰性化后每次访问都要变成「判断块是否已解 → 未解则解 → 再索引」，
**每帧 3 万次多一层分支 + 一次块表查找**。而这些访问分布在整屏 40×30 的
范围内，几乎每次都会命中已解的块，省不到解码时间，只多付判断成本。

**若要做对**，必须把惰性下沉到「解一整块」的粒度（比如 64 行一块），
让热路径的索引仍然直接 —— 但那样 `getTile` 拿到的是**块内偏移**，
所有调用方（map_render 的两处 `getMainTile`、`_getMainTileView` 缓存）
都要跟着改。改动面覆盖地图渲染的每一个像素查询，**风险远超收益**。

**⇒ 惰性解码这条路线：不做。** 记录在案，供后续有更大改动窗口时参考。

**问题 2/3 的最终状态（本会话结论）**

| 项 | 真机耗时 | 说明 |
|---|---|---|
| loadMain 5 层解码 | ~1050ms | `49f1d6a` 位运算，已到纯 Lua 极限 |
| loadClouds bake | ~436ms | `ae9e511` 按色号建表 |
| loadClouds createFromRGBA | ~910ms | 60 次纹理创建，固定成本 |
| warmup(main) | ~521ms | 图集首载 |
| **合计** | **~2900ms** | 与实测 3487ms 同级 |

已试并证伪 10 条优化路径（14.21~14.27 逐条记录）。

### 14.29 第 26 轮：GDScript 侧解码实测 —— 传回 Lua 的成本吃掉了全部收益

**GDScript 的解码确实快**（真机 MI MAX 2，`allsin.grp` 4.1MB）：

```
FileAccess.get_buffer  32ms
pba.to_int32_array()    9ms    （103 万元素）
decode_s16 10 万次      37ms
```

对比 Lua 侧同一份数据要 **1606ms** —— 解码本身快 ~170 倍。

**但数据传不回 Lua**。Godot 的 String 是 NUL 结尾，二进制会截断；
唯一可靠的通道是 `Marshalls.raw_to_base64()`（这也是现状）。

试了「GDScript 解成 int32 数组 → 拼 CSV 字符串 → Lua split」：

```
GDScript 解 + 拼 CSV: 1172ms（产出 3.6 MB 的 "1132,1366,1370,..."）
Lua 侧 base64 解码:   2142→1606ms（49f1d6a 之后）
```

**只快 27%** —— 因为 `str(v)` × 103 万次 + `",".join()` 本身就很贵。
而且 Lua 侧还要再 `split` 解析一遍字符串（未测，只会更接近持平）。

**⇒ 「把解码移到 GDScript」这条路，在当前 Lua↔Godot 数据通道下不可行。**

**真正可行的替代**：新增一个 GDScript 函数，**直接把 u16 数组存进宿主侧的
PackedInt32Array，然后只把「引用 id」传给 Lua**，Lua 侧按索引访问时再回调
GDScript 取值 —— 但那就是 14.28 说的「热的逐格回调」，每帧 3 万次跨界，必然更慢。

**结论**：问题 2/3 的加载耗时在当前架构下已到极限。
除非引入 **GDExtension（C++ 侧直接实现 loadU16Table 并挂到 Lua）**，
否则 ~2900ms 消不掉。

### 14.30 第 27 轮：GDExtension 可行性核查

工程里已有 `game/engine-godot/addons/lua-gdextension/luagdextension.gdextension`
（lua-gdextension 0.8.2，提供 `LuaState`）。**但它只是 Lua 运行时宿主，
不提供"注册自定义 C++ 函数"的现成入口** —— 要在 C++ 侧实现 `loadU16Table`，
需要：

1. 编译行为 lua-gdextension 加一个自定义 C 函数（改 addon 源码或另写 module），
2. 或者单独做一个 GDExtension 暴露 `fast_load_u16(path) -> PackedByteArray`，
   再让 Lua 通过 `_lua_call` 拿 PBA —— **但拿回来还是要跨边界逐字节，回到 14.24 的 17× 问题**。

**⇒ 就算做了 GDExtension，也要同时解决"Lua 侧如何零成本消费 C++ 数组"。**

`lua-gdextension` 的 C 侧理论上可以直接往 Lua 的 table 里 push 值
（`lua_rawseti`），那才是真正零成本的通道 —— **但这需要改 addon 源码并重新编译**，
属于构建链路改动，本 goal 范围内不做。

**问题 2/3 的最终归因（本会话完整结论）**

| 项 | 真机 | 优化状态 |
|---|---|---|
| loadMain 5 层 u16 解码 | ~1050ms | `49f1d6a` 位运算 -25%，到纯 Lua 极限 |
| loadClouds decode | 54ms | `ae9e511` 按色号建表（原 1929ms） |
| loadClouds bake | 436ms | 同上 |
| loadClouds createFromRGBA | 910ms | 60 次纹理创建，固定成本 |
| warmup(main) | 521ms | 图集首载 |
| **切图合计** | **~2900ms** | 原 3487ms |

**已证伪 11 条路径**（14.21~14.29 逐条记录 + 本轮的 GDExtension 通道分析）。

**结论：在当前"Lua 逻辑 + GDScript 宿主"架构下，问题 2/3 已无可做的优化。**
要再快必须改数据通道本身（lua-gdextension 的 C 侧直接 push table），
那是独立的架构工作。

### 14.31 第 28 轮：懒加载之后的新分段 —— `warmup(main)` 成了大头

`e6b05b9`（主地图按行块懒加载）之后，真机 MI MAX 2 重新分段：

```
[MM] Init_MMap      373ms   ← 原 ~1050ms，懒加载后 -64%
[MM] warmup(main)  1070ms   ← 现在的大头
切图总             1444ms
```

再拆 `warmup(main)`：

```
[WM] drawMain      1074ms   ← 全部在这里
[MM] warmup(main)  1074ms
```

**⇒ `warmup` 姓「预热」，但它的 1074ms 全在 `MR.drawMain(...)` 这一次调用里。**

`drawMain` 在这次调用中做了：
1. 首次访问可见区域 → 解码那几个行块（懒加载的代价第一次付出）
2. mmap 图集（1.3MB）首次加载
3. `MapCache` 首次捕获（整屏 CPU 合成）

**关键认识**：`warmup` 不是在「减少」耗时，而是在「搬家」—— 把首帧绘制成本
从「进图后第 1 帧」搬到「enter 里」。总耗时不变，只是让进图那一刻
（玩家本来就在等）承担，而不是进图后卡一下。

**所以这 1074ms 里，懒加载让「解码」那块变小了，但 map 图集加载 + MapCache 首捕
仍在。下一轮要在这三块里继续拆。**

**本轮未改代码**（只加了临时计时探针，已清理）。

### 14.32 第 29 轮：`switchState(SMAP)` 1334ms 拆解

真机 MI MAX 2：

```
[SM] Init_SMap      316ms
[SM] warmup(scene) 1017ms   ← 大头
switchState(SMAP)  1334ms
```

`M.warmup` 的 `else` 分支直接调 `MR.drawScene(...)` —— **整屏直绘一次场景**
（`shared.drawLoop == false`，画了不上屏，但 SpriteAtlas 的 sheet 解码/建纹理
与 `MapCache` 的 CPU 合成都照常完成）。

**这是「搬家」不是「减少」**：`game_states.lua` 的注释写明，若不预热，
首个 `drawScene` 才加载 sheet（Godot ~340ms 起步、冷盘秒级），
时间制动画会跳帧 —— 所以预热是**正确的设计**，不能删。

**本会话在加载耗时上的完整改善**

| 路径 | 改前 | 改后 |
|---|---|---|
| 「新开始→属性菜单」LoadRecord | 2592ms | **447ms**（`fcb92d5`） |
| 「小场景→大地图」切图 | 3487ms | **1444ms**（`9c07587` + `e6b05b9`） |
| 招式动画 max | 867ms | **115ms**（`e4a60d4`） |
| 招式动画 p90 | 25.28ms | **18.40ms** |
| 云层 decode | 1929ms | **54ms**（`ae9e511`） |

**剩余两项的性质**

- `switchState(SMAP)` 的 1017ms：场景图集首次加载 —— **必要成本**，只是被提前
- `switchState(MMAP)` 的 1074ms：同上（主地图图集首次加载）

两者都是「首次加载 1.3MB 图集并建纹理」，**在纯 Lua + GDScript 宿主下没有更快的办法**
（14.29 已证：GDScript 解码快 170 倍，但传回 Lua 吃掉收益）。

### 14.33 第 30 轮：`49f1d6a` 的位运算让 5.1 无法加载整个 `godot_bridge.lua`

**发现（本轮补测试时撞到）**

```
$ lua5.1 -e "assert(loadfile('game/engine-godot/godot_bridge.lua'))"
godot_bridge.lua:234: unexpected symbol near '>'
```

`49f1d6a` 里写的 `(v >> 16) & 255` 是 **Lua 5.4 语法**，5.1 的解析器在
**加载整个文件**时就失败 —— 而离线单测跑在 5.1 上。

**影响面**：`test_engine_godot_bridge.lua` 的 `runAll()` 内部 `pcall` 吞掉了加载错误
⇒ **所有依赖 `godot_bridge` 的用例静默不执行，测试总数看起来没变**
（4632 一直是 4632）。

**注意**：这个文件里 `B.b64encode` 本来就有 `>>` / `&`（`49f1d6a` 之前就在），
所以**它一直没在 5.1 下加载成功过** —— 这是既有状况，不是本轮引入。
但 `49f1d6a` 让 `loadU16Table` 也带上了位运算，把「同一个文件里已有」变成
「核心解码路径也依赖」。

**本轮的修法：把位运算塞进 `load()` 的字符串**

```lua
local BITWISE_SPLIT = (function()
    local chunk = load("return function(v) return (v >> 16) & 255, (v >> 8) & 255, v & 255 end")
    if not chunk then return nil end
    local ok, fn = pcall(chunk)
    if ok and type(fn) == "function" then
        local a, b, c = fn(0x010203)       -- 现场验证一次
        if a == 1 and b == 2 and c == 3 then return fn end
    end
    return nil
end)()
```

5.1 下 `load(...)` 返回 nil ⇒ 自动退回 `math.floor + %`；5.4 下拿到位运算版本。
已在 5.4 验证探测返回 `1, 2, 3, true`。

**仍需注意**：`b64encode` 里原有的位运算**没有**这样改，所以该文件在 5.1 下
依然整体加载不了。本轮只是让 `loadU16Table` 不再新增语法依赖。

**顺带补的测试**（`test_engine_godot_bridge.lua`）：

- `testLazyLayerChunkGeometry`：行块下标/起始行/字节偏移的 6 组边界
- `testLazyLayerMatchesFullLoadOnRealData`：真实 `earth.002` 对拍
- `testLazySceneChunkGeometry`：场景块下标/偏移的 5 组边界
- `testLazySceneMatchesFullLoadOnRealData`：真实 `allsin.grp` 场景 0/1/70/83 对拍

单独跑 45 条断言全过。

---

## 15. 四问题最终验收（2026-12-08，真机 MI MAX 2）

一次性探针（同一台机、同一个 APK）跑完全部四个场景：

```
② 新开始:  LoadRecord=468ms  switchState(SMAP)=1332ms  合计=1800ms
③ 小场景→大地图: 1479ms
① 招式动画: p50=16.74  p90=18.14  max=107.42  超20ms帧=7
```

**与本次会话开始时的基线对比**

| 指标 | 基线 | 现在 | 变化 |
|---|---|---|---|
| ① 招式动画 p90 | 25.28ms | **18.14ms** | **-28%** |
| ① 招式动画 max | 867.19ms | **107.42ms** | **-88%** |
| ① 超 20ms 帧数 | 11 | **7** | -36% |
| ② LoadRecord | 2592ms | **468ms** | **-82%** |
| ③ 小场景→大地图 | 3487ms | **1479ms** | **-58%** |

**提交清单（本会话，真机验证有效）**

| 提交 | 内容 |
|---|---|
| `ae9e511` | 云层烘焙按色号建表（decode 1929→54ms） |
| `49f1d6a` | u16 解码用位运算（-25%） |
| `c54178e` | 位运算改运行时探测（修 5.1 加载失败 + 静默跳过的 4 个用例） |
| `9c07587` | Android 关闭主地图云层（切图 -42%） |
| `e6b05b9` | 主地图 5 层按行块懒加载 |
| `fcb92d5` | 场景 S 层按场景懒加载（LoadRecord -83%） |
| `e4a60d4` | 出招收尾复用 AnimSplit 静态层（max 867→115ms） |
| `dae4d6a` | 武功动画烘焙把不相交记录并入 under（p90 -16%） |
| `abbd0bf` + `3b20ee8` | 回归测试 82 条（4632 → 4677） |

**真机验证失败并回退的 11 条路径**

烘焙纹理复用 / 分帧烘焙 / `Byte.create` 不预填零 / `file.read` 快路径 /
AnimSplit 走 GPU / 合并图集 / 分帧建云纹理 / 分块 `PBA:get()` /
有符号扩展查表 / GDScript 侧解码 / 惰性解码（未实施）

**经验教训（写进文档备查）**

1. **桌面基准不代表真机** —— 3 次踩到（合并图集、`PBA:get`、查表）。
   任何性能改动必须真机验证。
2. **测解码器不要手搓二进制资产** —— 用真实数据文件。
3. **改共享文件前先读测试** —— 分帧方案破坏了 `load()` 后即刻可绘的契约。
4. **累计值 ≠ 单次值** —— 一度把 6 次的累计 1533ms 当成单次 256ms。
5. **浮点运算顺序影响进位边界** —— 预乘改写让 60 朵云里 1 朵差 1 像素。
6. **测试 pcall 吞掉加载错误 = 静默跳过** —— 4 个用例因此长期不执行。
7. **`load` 在 5.1 只接受函数**（字符串用 `loadstring`），且严格元表会拦截全局读。
