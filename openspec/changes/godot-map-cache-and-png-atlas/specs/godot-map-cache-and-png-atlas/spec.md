# godot-map-cache-and-png-atlas Delta

## ADDED Requirements

### Requirement: REQ-MC-001 主地图视口缓存必须在命中时以单次四边形绘制完成

`engine-godot/impl/map.lua` 的 `drawMain(x, y, mypic)` SHALL 在缓存有效时：
以**一次**缓存纹理四边形绘制完成本帧地图渲染（不含云层/UI），SHALL NOT 调用
`framework/map_render.lua` 的 `drawMain`，SHALL NOT 发生逐瓦片的
`drawHandle` 调用。

缓存无效（首次进入 / 越出边距 / 脏标记）时 SHALL 重建缓存后再绘制。

#### Scenario: 缓存命中帧

- **GIVEN** 主地图状态（GAME_MMAP）且缓存与当前镜头匹配
- **WHEN** 一帧 `drawMain(x, y, mypic)` 执行
- **THEN** 本帧对瓦片图形的原生绘制调用 SHALL 为 1 次（缓存四边形）
- **AND** `map_render.drawMain` SHALL NOT 被调用
- **AND** 画面内容 SHALL 与逐帧渲染路线逐像素一致（见 REQ-MC-003）

#### Scenario: 缓存重建

- **GIVEN** 缓存与当前镜头的偏移超出边距（或首次进入）
- **WHEN** `drawMain` 执行
- **THEN** 缓存 SHALL 以当前镜头为中心全量重建（含黑色底与全部可见瓦片层）
- **AND** 重建后本帧 SHALL 立即以缓存四边形绘制（不回退到逐条路线超过 1 帧）

### Requirement: REQ-MC-002 镜头移动必须采用增量滚动

镜头平移（每步 (±18, ±9)px）SHALL 优先使用「缓存移位 + 重画新露出条带」，
SHALL NOT 每步全量重建。

#### Scenario: 单步移动

- **GIVEN** 缓存有效且本次移动仍在边距内
- **WHEN** 主角移动一格
- **THEN** 新合成绘制 SHALL 限于新露出的条带（≤ 2 列/行 × 可见格数 × 层数）
- **AND** 缓存重建（全量）SHALL NOT 发生

#### Scenario: 边距耗尽

- **GIVEN** 连续同方向移动累计超出边距
- **WHEN** `drawMain` 检测到越界
- **THEN** SHALL 触发一次全量重建（以新镜头为中心），之后恢复增量模式

### Requirement: REQ-MC-003 缓存渲染必须与逐条渲染逐像素一致

同一镜头、同一主角贴图下，缓存路线与现行逐条路线的帧输出 SHALL 逐像素
一致（nearest 过滤下 diff = 0）。

#### Scenario: 像素 diff 验证门

- **GIVEN** 验证场景依次渲染「直接路线帧」与「缓存路线帧」并保存 PNG
- **WHEN** 对两图逐像素比较
- **THEN** 差异像素 SHALL 为 0（允许坐标对齐误差为 0 的严格比较）
- **AND** 该验证 SHALL 覆盖主地图与 SMAP 两类场景
- **AND** SHALL 覆盖「主角被建筑遮挡」与「主角在建筑之前」两种深度关系

### Requirement: REQ-MC-004 SMAP 缓存必须响应瓦片数据变化

SMAP 整场景缓存 SHALL 在 `setSceneTile`（含事件动画 `SetD`）时标记脏，
下一帧重建；主角贴图/位置变化 SHALL 只触发主角区域重合成。

#### Scenario: 事件动画期间

- **GIVEN** SMAP 上 `instruct_27` 每 150ms 修改事件人物的贴图字段
- **WHEN** 动画推进
- **THEN** 缓存 SHALL 在下一帧重建并呈现新贴图
- **AND** 非动画帧 SHALL NOT 重建

### Requirement: REQ-PA-001 图集加载必须带源指纹校验并支持全量回退

图集 manifest SHALL 记录源 `.grp` 的字节数；加载时 SHALL 校验指纹，
不一致 SHALL 回退到 RLE 逐帧解码路径，且行为与现状完全一致。

#### Scenario: 指纹匹配

- **GIVEN** `data/atlas/mmap.lua` 的 bytes 与 `data/mmap.grp` 一致
- **WHEN** 加载 mmap 档案
- **THEN** SHALL 使用图集（PNG 区域句柄），SHALL NOT 逐帧解码 RLE

#### Scenario: 指纹不匹配（MOD 换代 / 数据更新）

- **GIVEN** bytes 与实际 `.grp` 不一致
- **WHEN** 加载该档案
- **THEN** SHALL 回退 RLE 路径且 SHALL NOT 报错

#### Scenario: MOD 覆盖

- **GIVEN** MOD 目录提供 `data/mmap.grp` 且未提供图集
- **WHEN** MOD 激活加载
- **THEN** SHALL 使用 MOD 的 RLE（基础图集 SHALL NOT 用于 MOD 数据）

### Requirement: REQ-PA-002 句柄区域字段与批处理载荷扩展

`handle` SHALL 支持可选 `src = {x, y, w, h}`；无 `src` 的句柄 SHALL 保持
现有语义（整张纹理）。批处理载荷 SHALL 从 14B 扩展到 22B（追加源矩形
u16×4；无 src 时 sw/sh = 0xFFFF）。宿主 SHALL 使用
`draw_texture_rect_region`。

#### Scenario: 图集句柄进入批处理

- **GIVEN** 图集句柄（带 src）在批次内 `drawHandle`
- **WHEN** 批次 flush
- **THEN** 宿主 SHALL 以源矩形绘制对应区域
- **AND** 画面与逐条路线一致

#### Scenario: 旧句柄兼容

- **GIVEN** 无 src 的句柄（RLE 路径）
- **WHEN** 批次 flush
- **THEN** 行为与 14B 时代完全一致（sw/sh = 0xFFFF → 整纹理）

### Requirement: REQ-PA-003 转换工具必须可重复运行并产出校验清单

转换工具 SHALL 以 Godot headless 运行，输入 RLE 三件套，输出图集 PNG 与
manifest；重复运行对相同输入 SHALL 产出字节一致的产物。

#### Scenario: 全量转换

- **GIVEN** 基础数据目录
- **WHEN** 运行转换工具
- **THEN** SHALL 为 mmap/smap/wmap/hdgrp/thing 产出图集与 manifest
- **AND** manifest 的帧数 SHALL 与 .idx 条目数一致
- **AND** 重复运行 SHALL 产出字节一致（确定性）
