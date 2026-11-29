---
status: active
created: 2026-11-28
abandoned:
  reason: ""
  date: ""
  replaced_by: ""
---
## Context

主地图每帧 4416 次 `drawHandle`（批处理后仍需 4616 次原生 `draw_texture_rect`），
Godot 实测 frame 41.3ms。原生 draw 调用 ≈5µs/次是地板 —— 必须改变「每帧全量
重画」的模型。探索期实测确认了三个事实：

1. **主地图 3 层只引用 147 个唯一帧（0.1 MPx）**——地图图形集极小；
2. **空帧 ≈ 0%**——跳过透明帧无收益；
3. **等距投影是纯像素函数**（`x1 = XScale*(i1-j1) + W/2`，`y1 = YScale*(i1+j1) + H/2`），
   每走一步镜头平移 (±18, ±9)px —— 平移前后画面**只差一条新露出的边**。

SMAP 是静态室内场景（整场景可放入一张缓存），动画通过 `SetD` 改瓦片数据。

## Goals / Non-Goals

**Goals**
- 主地图 / SMAP 在 Godot 上 ≥55fps
- 渲染输出与现行实现逐像素一致
- 不破坏 framework/script 的引擎无关性（Stage A 不改 framework；Stage B 只加
  可选字段与回退）
- MOD 数据（不带图集）行为零变化

**Non-Goals**
- Godot TileMap 节点（ADR-1）
- MultiMesh（图集就位后的后续 change）
- MUD/Web 引擎的缓存实现
- 战斗地图缓存

## Design Decisions

### ADR-MC-1：不用 Godot TileMap 节点，用「视口缓存纹理」

**Context**：TileMap 能把每帧成本降到 ~0，但需要 `.tres` 场景资源、绑死 Godot 的
tile shape 系统；LÖVE/Web/MUD 无法实现同一契约，framework 将出现引擎分叉。

**Decision**：视口缓存纹理（viewport cache）——把「静态地形」合成到一张
`Image`（视口 + 边距，约 1312×912），命中时每帧只画 1 个 quad。镜头移动走
**增量滚动**（移位缓存 + 重画新露出的条带）。

**Alternatives**：
- TileMap：性能最好但绑死引擎，否决（见 Out of Scope）。
- MultiMesh：需要单图集纹理 + 自定义 shader 做 per-instance UV，复杂度高且
  仍需每帧 4416 次实例更新（~4.4ms），不如缓存（~1ms）。
- 全图合成纹理：480×480 格 × 36×18px = 17280×8640px，不可行。

**Consequences**：
- ✓ 主地图/SMAP 都到 60fps；✓ framework 零改动；✓ 合约零新增
- ✗ 缓存重建（边距耗尽时全量重合成 ≈ 4416 次 `Image.blend_rect`）有 ~10ms
  峰值，每走 4-8 步发生一次；缓解：边距取 8 格（每 ~8-16 步一次）
- ✗ 实现复杂度集中在 engine-godot/impl（约 300-400 行），需要像素级验证门

### ADR-MC-2：缓存实现落在 `engine-godot/impl`，命中时跳过 `map_render`

**Context**：`Image.blend_rect` / `ImageTexture.update` 是引擎能力；framework
不得依赖引擎。

**Decision**：`engine-godot/impl/map.lua` 的 `drawMain` / `drawScene` 入口拦截：

```
drawMain(x, y, mypic):
    cache = MMapCache.get()                    -- 单例，内部持有 Image/Texture
    if cache:isValidFor(x, y, mypic) then
        cache:compositeHero(x, y, mypic)       -- 主角区域重合成（仅变化时）
        node:draw cache quad                   -- 1 次调用
        return true                            -- 跳过 MR.drawMain
    cache:rebuild(x, y)                        -- 全量合成（进图/越界）
    node:draw cache quad
    return true
```

`drawMain(x, y, mypic)` 的合约语义是「画出本帧主地图」——用缓存实现是合约
允许的实现自由度；`map_render.lua` 一行不改。SMAP 同理（`drawScene`，
整场景缓存 + `SetD` 脏标记：`map_data.setSceneTile` 设置脏位）。

**Alternatives**：把缓存做进 framework（需要新增 Image 合成契约，4 引擎都要
实现，MUD/Web 根本没有像素概念）——否决。

**Consequences**：
- ✓ 合约 97 个不变；✓ map_render 不动；✓ LÖVE 走原路径不受影响
- ✗ Godot impl 多一个有状态模块（生命周期：CleanMemory 时释放）
- ✗ `map_data.setSceneTile` 需要设置 SMAP 脏标记（framework 侧一行，通过
  shared 表通知 impl —— 不新增合约）

### ADR-MC-3：主角合成进缓存，区域 = 主角帧包围盒 ∪ 5×5 格邻域

**Context**：原版 `BuildingSort` 把主角作为深度项与建筑一起排序（主角可以
被南侧建筑遮挡）。缓存若不含主角、每帧另画，会破坏遮挡关系。

**Decision**：主角变化（位置或贴图帧）时，重合成主角周围区域：
`区域 = max(主角帧包围盒, 5×5 格) ∪ 参与该区域深度排序的所有建筑/事件帧`。
区域内按 `BuildingSort` 的 depth 序依次 `blend_rect`（主角作为普通项插入）。
区域外建筑不受主角深度影响（原版排序性质：深度差 > 1 格的项互不遮挡）。

**Consequences**：
- ✓ 遮挡关系与逐帧渲染逐像素一致（有验证门，见 REQ-MC-003）
- ✗ 每步 ~60 次 blend（≈1ms），可接受

### ADR-PA-1：图集 = PNG + Lua 表 manifest，按源档案指纹校验

**Context**：RLE 三件套（idx/grp/col）单一共享调色板、8 字节帧头（w,h,xoff,yoff）、
行式 RLE。MOD 可覆盖 data 文件。

**Decision**：
- 产物：`data/atlas/<name>.png`（4096² 上限，超出拆多张）+ `data/atlas/<name>.lua`
  （`return { source="mmap.grp", bytes=1572545, frames={ {x,y,w,h,xoff,yoff}, ... } }`）
- 校验：加载时比对 manifest 的 `bytes` 与实际 `.grp` 字节数，不一致 → 回退 RLE
- 优先级：`MOD 图集 > MOD RLE > 基础图集 > 基础 RLE`（MOD 目录同规则查找）

**Alternatives**：JSON manifest（Godot Lua 侧无 JSON 解析、LÖVE 侧也要引库）；
贴图集打 spline/超参（过度设计）。

**Consequences**：
- ✓ 引擎无关（LÖVE/Godot 都能读 Lua 表 + PNG）
- ✓ MOD 兼容：不带图集的 MOD 自动走 RLE 回退，行为零变化
- ✗ 需要工具链纪律：data 换代后必须重跑转换器（指纹校验会自动回退兜底）

### ADR-PA-2：`handle.src` 可选字段 + 批处理载荷 14 → 22 字节

**Context**：现有 `drawHandle(handle,...)` 画整张纹理；图集帧是纹理中的一个
区域。

**Decision**：
- handle 增加可选 `src = {x, y, w, h}`（无 src = 旧语义，整张纹理）；
  合约注释扩展，签名不变，4 引擎中只有 Godot/LÖVE 需要响应（MUD/Web 无图形）
- 批处理载荷：`i16 x, i16 y, u16 w, u16 h, u8 r,g,b,a, u16 texSlot`（14B）
  → 追加 `u16 sx, u16 sy, u16 sw, u16 sh`（+8B = 22B）；无 src 时
  sw/sh = 0xFFFF 表示整纹理。宿主 `draw_texture_rect_region`。
- LÖVE：`love.graphics.draw(tex, quad, ...)`，Quad 按 src 建立（缓存于 handle）

**Consequences**：
- ✓ 旧数据路径（无 src）逐字节兼容
- ✗ 宿主 `_batch_flush` 的解码循环多 8 字节/条（4616 条 ≈ +0.4ms，可接受）

## Risks / Trade-offs

- **缓存正确性**（最大风险）：遮挡/边缘出错是最难肉眼定位的回归。缓解：
  REQ-MC-003 的像素级 diff 验证门（缓存开/关同帧截图 diff = 0）+ verify_desktop
  的截图留档。
- **Image 合成性能**：blend_rect 实测未知，若全量重建 >30ms 会造成走步顿挫。
  缓解：边距加大摊薄频率；必要时把重建拆帧（每帧最多合成 1/4 区域）。
- **图集 VRAM**：4096² × 4B = 67MB/张。缓解：按档案惰性加载 + CleanMemory 释放；
  mmap 图集只有实用帧集（147 帧 → 512² 即可，全量 8731 帧也只需 2 张）。
- **暖启动顺序**：图集加载（PNG 解码 ~10-30ms/张）发生在档案加载时，与现在
  RLE 逐帧懒解码相比是**前置一次性成本**，总量更低。

## Open Questions

- Image.blend_rect 对半透明边缘的混合公式是否与 GPU 的 src-over 逐位一致？
  → 验证门 REQ-MC-003 用逐像素 diff 回答；不一致则调整合成顺序或改用
  离屏 SubViewport 合成（GPU 路径，已列为备选）。

## Review Checklist

- [ ] Stage A 是否确实不需要新增 EngineAPI 契约？
- [ ] 缓存生命周期与 CleanMemory 的交互是否覆盖（MOD 切换/读档/切场景）？
- [ ] Stage B 的指纹校验是否覆盖 MOD 覆盖 base 图集的场景？
- [ ] 批处理 22B 扩展是否同步更新 host.gd 注释与 LÖVE 侧解码？
