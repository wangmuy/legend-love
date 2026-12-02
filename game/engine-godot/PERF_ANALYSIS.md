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

## 3. 游戏渲染优化：为什么「按屏幕区域切层」是错的

试过把绘制序列按**屏幕矩形**切成「静态层 + 动态层」两段，结果像素门
稳定失败（648 ~ 15235 px）。根因：

> 原版是**一条按深度 (x+y, x-y) 排序的序列**。按屏幕区域切开后，
> 区域外的格子本该夹在区域内两格之间，现在被拆到另一张纹理上，
> 绘制顺序就变了 —— 特效会盖住本该在它前面的建筑。

正确的切法是**按深度带切**：cells 已按 (x+y, x-y) 排序 ⇒ 深度带是
**连续的一段**，所以「后层 / 动态层 / 前层」三段拼回去 == 原版的一条序列，
**逐像素一致**。这也是现在 `impl/map.lua` 的做法
（`computeAnimBand` → `drawBattleAnimCached`）。

代价：等距投影下「深度带」对应的格子数并不少 —— 9 个深度单位在 64×64
的战斗地图上就是 ~890 格。所以深度带保证了正确性，但**没有**减少每帧
搬运的指令条数。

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

1. **路线 A-1**：动态层载荷留在 Lua 侧、base64 留在 GDScript 侧缓存，
   逐帧只提交增量。预期真机武功 p50 → ~12 ms。
2. **路线 A-2**：动态层纹理改成「只上传脏矩形」或缩小到带内最小矩形。
3. **路线 B**：若 A 做完仍不够，把「整批提交」提升到 EngineAPI 契约层，
   让四个引擎都能受益。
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
