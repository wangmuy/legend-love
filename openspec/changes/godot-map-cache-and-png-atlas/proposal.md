---
status: active
created: 2026-11-28
abandoned:
  reason: ""
  date: ""
  replaced_by: ""
---
## Why

主地图在 Godot 上实测 **24 fps（frame 41.3ms）**，距离 60fps 还差一倍多。批处理
（port-render-batching）已经把跨语言调用压到极限，但渲染模型仍是「每帧 4416 次
原生 `draw_texture_rect`」，实测原生调用 ≈5µs/次 —— 这是当前架构的**地板**：

```
frame 41.3ms = update 0.9ms + draw 33.6ms
draw 33.6ms ≈ Lua 循环+getTile 11ms + 批处理编码 6.6ms
            + 宿主 flush 16ms（base64 解码 + 4616 次原生 draw ≈ 5µs/次）
```

探索期实测数据（2026-11-28，headless 解码统计）：

| 事实 | 数值 | 含义 |
|---|---|---|
| 主地图 3 层实际引用的唯一帧 | **仅 147 个 / 共 0.1 MPx** | 图集化后一张 512² 纹理就装下 |
| mmap 档案总帧数 | 8731 帧 / 2.3 MPx（avgW=6，大量碎片装饰） | 懒解码 = 进图后的暖启动卡顿来源 |
| 全部 RLE 档案合计 | ~11.3 MPx（mmap/smap/wmap/hdgrp/thing） | 2-3 张 4096² PNG 图集即可全量覆盖 |
| 空帧（全透明帧） | ≈ 0% | 「跳过透明帧」无收益，不作为任务 |

同时，暖启动卡顿（进场景后前 ~80 帧逐帧懒解码 RLE）与内存（解码全部帧的
RGBA 缓存）都是 RLE 逐帧解码的固有代价。

## What

两个**正交、可独立交付**的阶段：

### Stage A：视口瓦片缓存（不转换任何资源格式）

主地图 / SMAP 的静态地形一次性合成到**缓存纹理**，之后每帧只画 1 个 quad：

```
每帧（缓存命中）：
  draw(缓存纹理 quad)  ← 1 次调用（GPU 采样 1312×912 ≈ 0.1ms）
  draw(云层)           ← ~60 次小 quad（漂移动画，本来就有）
  UI 文字              ← 照旧

镜头移动（主角每走一步，(±18,±9)px）：
  增量滚动：缓存整体移位 + 只重画新露出的 ~1 列条带（≈60 次 tile 合成）
  主角合成：主角所在 5×5 格区域重合成（建筑深度排序，主角参与）
```

- 主地图缓存 = 视口 + 边距（约 1312×912 Image），边距内移动只平移绘制位置
- SMAP 整场景一次渲染 + `SetD` 脏标记（动画改瓦片数据时重建）+ 主角合成
- **落点：`engine-godot/impl`（Image 合成是引擎能力）**，`framework/map_render.lua`
  与 EngineAPI 合约不动 —— 缓存命中时 impl 跳过 `map_render` 调用，这是
  `drawMain(x, y, mypic)` 合约语义（「画出本帧地图」）允许的实现自由度
- 仅 Godot 实现；LÖVE 保持逐条绘制（LÖVE 已达 60fps，且 love API 无 Image
  blend 合成的高效路径）

预期：主地图 draw 33.6ms → **~3ms**，Godot 主地图/SMAP 达 60fps。

### Stage B：RLE→PNG 图集 + 兼容优先读取

- 转换工具（Godot headless 场景，复用游戏自己的 `SpriteDecoder`）：解码 RLE →
  合成图集 `Image` → `Image.save_png` + Lua 表 manifest（帧矩形 + 锚点 +
  源 `.grp` 字节数指纹，防止图集与被改过的 .grp 错配）
- 读取优先级：**MOD 专属图集 > MOD RLE > 基础图集 > 基础 RLE**
  （不携带图集的 MOD 与现有行为完全一致）
- handle 增加可选 `src` 区域字段（合约注释扩展，签名不变）；批处理载荷
  14 → 22 字节携带源矩形；宿主 `draw_texture_rect_region`；LÖVE 映射 Quad
- 收益：进场景免逐帧 RLE 解码（暖启动卡顿消失）、加载提速、VRAM 从
  2.3 MPx 全量解码降到实用帧集、为将来 MultiMesh 渲染铺路

## In Scope

- Stage A：`engine-godot/impl` 内的主地图/SMAP 瓦片缓存 + 增量滚动 + 主角合成
  + 像素级一致性验证场景（缓存帧 vs 直接渲染帧逐像素 diff）
- Stage B：RLE→PNG 图集转换工具、manifest 格式、加载集成与回退、
  批处理载荷扩展（Godot + LÖVE 两侧）、单测
- 文档：AGENTS.md / engine-godot/README.md 的架构说明更新

## Out of Scope

- **不使用 Godot TileMap 节点**（ADR-1：绑死 Godot 场景资源系统，
  LÖVE/Web/MUD 无法复用，违背 framework/script 零引擎依赖的根基）
- MultiMesh 渲染（图集就位后可作为后续 change，本 change 不做）
- 其它引擎（MUD/Web）的瓦片缓存实现
- 战斗场景（drawBattle）的缓存（武功特效层每帧变化，收益不确定；批处理
  已覆盖其性能）
- LÖVE 侧的 Stage A（LÖVE 已 60fps）

## 父上下文

- 前置：`2026-11-23-port-render-batching`（已归档）—— 批处理契约与本 change
  的缓存构建共用同一条 `drawHandle` 路径
- 关联：`2026-11-22-port-map-render-native`（map_render 在 framework，
  本 change 的 impl 拦截点在其调用方）

## 验收基线

- 渲染输出**逐像素一致**：缓存开启 vs 关闭，同帧截图 diff = 0（nearest 过滤下
  应完全一致）
- 主地图 ≥ 55 fps（GTX 1060，1024×768），SMAP ≥ 55 fps
- 不带图集的 MOD 数据：加载与渲染行为与现在完全一致（RLE 回退路径）
- 4904+ 条单测与既有 verify_desktop 断言全绿
