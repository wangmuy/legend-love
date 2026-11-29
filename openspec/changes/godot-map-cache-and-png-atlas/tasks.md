# Tasks: godot-map-cache-and-png-atlas

> **✅ 当前状态（2026-11-28 第二轮实测后，Stage A + Stage B 均已落地）**：
>
> **Stage B（PNG 图集）已完成并验证**：
> - Task 5 转换工具 ✓（6 档案：mmap/smap/wmap/hdgrp/thing/eft，各 1 张 sheet）
> - Task 6 加载集成 ✓（`SpriteAtlas.load` 指纹命中 → 子区域句柄，未命中 →
>   RLE 回退；单测 test_sprite_atlas_manifest 26 断言全过）
> - Task 7 22B 载荷 ✓（sprite.lua batchAppend + host.gd region 绘制 + LÖVE Quad）
> - **两个排障教训**（严格全局模式）：`loadstring` 裸读在 Godot 严格 _ENV 下
>   抛错炸协程（B64_ENC 同类，改 rawget）；5MB sheet 走 `EA.file.read` 会在
>   PBA→Lua string 转换上耗 ~5s（新增可选契约 `sprite.createSheetFromFile`，
>   Godot 走 ResourceLoader/Image:load 全 C 路径，LÖVE 走 newImage）
> - **性能**：进家首帧 897ms → 369ms；进大地图首帧 1498ms → 309ms
>
> **Stage A（视口缓存）已恢复并验证**：
> - 缓存代码回到 map.lua，此前「流程回归」的根因查明：**`MapCache` 局部量
>   在定义前被引用 → 严格全局模式抛错炸掉 init 协程**（与前述 loadstring
>   同类）—— 前向声明修复
> - 另修三处同类问题：备份代码 `Bridge.*` 大小写（build 参数是 `bridge`）、
>   drawMain 的 `local MR` 作用域越界、partial capture 的 consume 未按
>   clip 剪裁（877 个接缝像素错位，B(x,y)=A(x+2,y-1)）
> - 云不进缓存（半透明像素 blend_rect 与 GPU 合成不一致），缓存帧把云画在
>   quad 之上；drawScene 两趟循环包进瓦片批次（SMAP 才能被捕获 + 稳态 1 次 flush）
> - **验证**：SMAP/MMAP 缓存 diff 门逐像素一致；--inputdiag 38/39 PASS
>
> **顺带的性能根因修复**（用户报「进图慢」的另外两个根因）：
> - `B.toPBA` 逐字节 set（~1.6µs/字节）→ base64 快路径（b64encode +
>   `Marshalls.base64_to_raw`），40KB 64ms → ~2ms
> - `bakeRGBA` O(w×h) 网格拼接 → 按行区间拼接（O(不透明像素数)），
>   云层创建 4995ms → 450ms；进大地图过渡帧 5617ms → 1187ms
>
> **遗留**：物品 selectedIndex 偶发 flake（harness 已改 wait_until）；
> Godot 进程退出段错误（exit 139，Boot.quit 后仍发生，不影响流程）。


> **策略**：Stage A 先落地（不依赖任何资源转换，收益最大），像素 diff 验证门
> 通过后进 Stage B（图集 + 优先读取）。Stage B 的转换工具与加载集成
> 并行推进，最后统一回归。
>
> 两条验收主线：① REQ-MC-003 像素 diff = 0；② 既有全量测试/验证全绿。

## Task 1 [Stage A]：帧像素源——让 impl 能拿到瓦片的 CPU 像素

**Blast Radius**：`game/engine-godot/impl/sprite.lua`（新增内部函数，不改合约）、
`game/engine-godot/engine_godot.lua`（如需在 build 时注入共享表）

**DoD**：
- [ ] impl 内部持有「帧 rgba 源」：从 `SpriteAtlas` 的解码缓存或
      `sprite_decoder` 的产物中取得每帧 `{w,h,xoff,yoff,rgba}`（仅当前
      档案用到的帧，惰性建立）
- [ ] 主地图/SMAP 使用的帧 Image（`Image.create_from_data`）带缓存，
      同一帧不重复建 Image
- [ ] 合约零新增（`grep -cE '^function M\.'` 仍 = 97）
- [ ] 离线单测：`tests/unit/` 新增用例断言帧像素源能取到
      `handle` 对应帧的 RGBA（抽样像素比对 SpriteDecoder 直解结果）

## Task 2 [Stage A]：主地图视口缓存（MMapCache）

**Blast Radius**：`game/engine-godot/impl/map.lua`（drawMain 拦截）、新增
`game/engine-godot/impl/map_cache.lua`

**DoD**：
- [ ] 缓存 Image = 视口 + 边距（边距 ≥ 8 格），黑色底
- [ ] 全量重建：按 `map_render.drawMain` 同款循环顺序
      （BuildingSort 序）`blend_rect` 每个可见帧（含主角项）
- [ ] 增量滚动：边距内移动 → 绘制位置平移 + 只重画新露出条带
      （REQ-MC-002）；越界 → 全量重建
- [ ] 主角合成：位置/贴图变化时重合成主角区域（5×5 格 ∪ 主角包围盒，
      ADR-MC-3）
- [ ] 命中时：1 次缓存四边形绘制，跳过 `map_render.drawMain`（REQ-MC-001）
- [ ] `CleanMemory` / 场景切换时释放缓存（生命周期）
- [ ] 开关：`CONFIG.MapCache`（默认开），关掉即回到现行路线（回退保险）

## Task 3 [Stage A]：SMAP 整场景缓存

**Blast Radius**：`game/engine-godot/impl/map.lua`（drawScene 拦截）、
`game/framework/map_data.lua`（setSceneTile 设脏标记，shared 表通知）

**DoD**：
- [ ] 进场景时整场景一次渲染到缓存（场景尺寸 ≤ 上限，超限回退逐条）
- [ ] `setSceneTile` 设脏 → 下一帧重建（REQ-MC-004）
- [ ] 主角区域合成（与 Task 2 同款）
- [ ] 场景切换/`CleanMemory` 释放

## Task 4 [Stage A]：像素 diff 验证门 + 性能采样

**Blast Radius**：`game/engine-godot/verify_desktop.gd`（新增验证场景与断言）

**DoD**：
- [ ] 验证场景：同镜头渲染「直接路线帧」与「缓存路线帧」，保存两 PNG
- [ ] 逐像素 diff = 0（主地图 + SMAP；含主角遮挡建筑、主角在建筑前两种
      深度关系）（REQ-MC-003）
- [ ] verify_desktop 主地图采样增加缓存路线的 fps 断言（≥55fps，GTX 1060）
- [ ] 回归：verify_desktop 既有 44 条断言全绿

## Task 5 [Stage B]：RLE→PNG 图集转换工具

**Blast Radius**：新增 `game/engine-godot/tools/rle_to_atlas.gd`（+ .tscn），
产物 `data/atlas/`（.gitignore 需评估是否入库）

**DoD**：
- [ ] headless 运行：mmap/smap/wmap/hdgrp/thing → 图集 PNG（4096² 上限，
      超出拆张）+ manifest（Lua 表：source/bytes/frames[{x,y,w,h,xoff,yoff}]）
- [ ] 确定性：重复运行产物字节一致（REQ-PA-003）
- [ ] 转换报告打印：各档案帧数/图集张数/像素填充率
- [ ] 工具不进运行时路径（仅工具目录，不被游戏加载）

## Task 6 [Stage B]：图集加载集成（优先读取 + 回退）

**Blast Radius**：`game/framework/sprite_atlas.lua`（优先图集 + 回退）、
`game/engine-godot/impl/sprite.lua`（handle.src 支持）、
`game/engine-love2d/engine_love2d.lua`（src → Quad）

**DoD**：
- [ ] `SpriteAtlas.load`：查 `data/atlas/<name>.lua` → 指纹校验
      （REQ-PA-001）→ 命中则用 PNG 图集构建句柄（带 src），未命中走 RLE
- [ ] MOD 覆盖场景：MOD 目录无图集 → 自动 RLE 回退（REQ-PA-001）
- [ ] `drawHandle` 尊重 `handle.src`（Godot：`draw_texture_rect_region`；
      LÖVE：Quad）；无 src 句柄行为不变
- [ ] 单测：manifest 校验命中/不匹配回退/MOD 优先级三条用例

## Task 7 [Stage B]：批处理载荷 22B 扩展

**Blast Radius**：`game/engine-godot/impl/sprite.lua`（batchAppend 编码）、
`game/engine-godot/host.gd`（解码 + region 绘制）

**DoD**：
- [ ] 编码：每条追加 `u16 sx, sy, sw, sh`（无 src → 0xFFFF）；14B 旧格式
      不再存在（同一 change 内两侧同步，无兼容窗口）
- [ ] host.gd：`draw_texture_rect_region`；注释更新（14B → 22B 说明）
- [ ] LÖVE 侧：批处理在 LÖVE 不启用（beginBatch=false），无解码路径需要改；
      逐条 `drawHandle` 的 src → Quad
- [ ] 验证：verify_desktop 的像素 diff 门（Task 4）在图集开启后仍然 diff=0

## Task 8：文档与收尾

**Blast Radius**：`AGENTS.md`、`game/engine-godot/README.md`、
`openspec/changes/.../verification.md`（验证报告）

**DoD**：
- [ ] README 记录缓存架构（命中/重建/增量滚动）与图集格式
- [ ] AGENTS.md 提及两阶段与开关
- [ ] 全量回归记录：原生单测 + verify_desktop（含像素 diff 与 fps 数据）
- [ ] 产物入库决策：data/atlas 入 git（约几 MB）——在 verification.md
      记录体积实测与决策
