# Spec: engine-godot

## REQ-GD-001 契约完整性

**系统 SHALL 实现 EngineAPI 全部 97 个契约。**

### Scenario: 逐个核对

```
Given `game/engine-love2d/engine_api.lua` 定义了 97 个 `function M.<mod>.<fn>`
When 执行 `require("engine-godot.engine_godot")` 并逐个检查
Then 每个契约名在返回表里都是 function
And 缺失数为 0
```

### Scenario: 不引入多余契约

```
Given engine_godot 返回 15 个模块表
When 统计所有（不在 engine_api.lua 里的）函数
Then 它们必须以下划线开头或是明确的非契约 helper
   （当前 9 个：app.getMusicTemplate / file._resolvePath /
    input._injectKey / _injectMouseButton / _injectMouseMotion /
    _injectTouch / _keyMap / godotKeyToSDL / script._resolvePath）
```

## REQ-GD-002 帧驱动

**系统 SHALL 由宿主每帧调用 `Boot.update(dt)` 与 `Boot.draw()`。**

### Scenario: cos 协程跨帧

```
Given Lua 侧创建了一个每帧 yield 的协程
When 宿主连续 3 帧调用 update
Then 每次 resume 都能拿到上一次 yield 后的值
And 第 3 帧后协程 status 变为 dead
```

> 这是 `CoroutineScheduler` 的生死线 —— 事件协程、对话、战斗全靠它。

### Scenario: 绘制只在 _draw 内

```
Given 宿主的 _draw() 调用 Boot.draw()
When Boot.draw() 内调用 EngineAPI.render.text
Then 文字出现在屏幕上
```

**反向**：
```
When 在 _process() 里调用 EngineAPI.render.text
Then Godot 丢弃该绘制命令（不报错、不警告）
And shared.drawLoop 为 false（供排障）
```

## REQ-GD-003 资源加载

**系统 SHALL 通过 `ResourceLoader` 读取所有随包发布的资源。**

### Scenario: 导出后的贴图

```
Given APK 里 pic/title.png 已被导入成 .godot/imported/title.png-<hash>.ctex
   （原始 .png 不在包里）
When 调用 sprite.drawPictureFile("pic/title.png", -1, -1)
Then ResourceLoader:load("res://pic/title.png") 返回 CompressedTexture2D
And 纹理被绘制
```

### Scenario: 中文文本

```
Given CONFIG.FontName = "simsun.ttf"（相对路径）
When 调用 font.get("simsun.ttf", 24)
Then ResourceLoader:load("res://simsun.ttf") 返回 FontFile
And 汉字正常显示（不是方块）
```

### Scenario: 音频

```
Given sound/atk00.wav 被导入成 sound/atk00.wav.import
When 调用 audio.playSFX("sound/atk00.wav")
Then ResourceLoader:load 返回 AudioStreamWAV
And 音效播放
```

### Scenario: 路径规范化

```
Given framework 传进来的是相对路径
When 调用 Bridge.normalizePath(p)
Then "pic/title.png"     → "res://pic/title.png"
And  "res://already/x"    → 原样
And  "user://x"           → 原样
And  "/storage/emulated/0/x" → 原样（Android 绝对路径）
And  "E:/x"               → 原样（Windows 盘符）
```

## REQ-GD-004 输入

**系统 SHALL 把 Godot 的 InputEvent 转成 InputManager 的键/动作队列。**

### Scenario: 键盘

```
Given 玩家按下方向键上
When Godot 派发 InputEventKey(keycode=KEY_UP, pressed=true)
Then 键队列入队 SDL keycode 1073741906
And 动作队列入队 "ui.up"（source="key", keyCode=1073741906）
```

### Scenario: 触摸（Android 虚拟手柄）

```
Given 虚拟手柄已启用（Android 默认开）
When 玩家点 D-pad 的 ▼
Then getTouches() 返回该点
And hitTest 命中 down 按钮
And 动作队列入队 "ui.down"（source="key", fromTouchPad=true）
```

> **`source` 是 "key" 而不是 "touch"**：虚拟手柄上的按钮在语义上就是按键。
> 框架里所有消费方读 `getActionKeyOnly()`，只接受 `source=="key"`。
> 用 "touch" 会导致动作入队但没人消费（菜单不动、人物不走）。

### Scenario: 快速点击不丢失

```
Given 玩家快速点一下（按下与抬起在**同一帧**到达）
When 下一次 update 读 getTouches()
Then 仍能拿到这次按下的点（事件通道）
And 再下一次读时为空（读过即清）
```

### Scenario: 非协程环境不阻塞

```
Given 当前不在协程里
When 调用 input.waitForKey()
Then 立即返回 -1
And 不冻结主线程
```

## REQ-GD-005 存档兼容

**系统 SHALL 与 LÖVE 版使用逐字节相同的存档格式。**

### Scenario: 互拷

```
Given LÖVE 版写出的 r1.idx（24 字节 = 6×uint32 小端）+ r1.grp
When 把它拷到 Godot 版的 user://save/
Then Godot 版能读出相同的游戏进度
```

### Scenario: 路径映射

```
Given framework 写 "save/r1.grp"
When 经 resolvePath
Then 落到 user://save/r1.grp
```

## REQ-GD-006 运行时状态文件

**系统 SHALL 把根目录的运行时状态文件映射到 `user://`。**

### Scenario: 设置持久化

```
Given user://settings.ini 里有 [audio] music=5 sfx=10
When 游戏启动
Then Settings.get("audio.music") == 5
And EngineAPI.audio.getMusicVolume() == 5
```

**反向**：
```
Given settings.ini 被映射到 res://（只读）
When 玩家在菜单里改音量
Then 写盘静默失败，重启后丢失
```

文件清单：`settings.ini` / `active_mod.txt` / `debug.txt` / `error.txt` / `perf.txt`。

## REQ-GD-007 渲染器

**系统 SHALL 使用 `gl_compatibility` 渲染器。**

### Scenario: Adreno 506

```
Given 设备 Vulkan 硬件等级 < 1（Adreno 506 + Android 7.1）
When 用 gl_compatibility 启动
Then OpenGL ES 3.2 可用，画面正常
```

**反向**：
```
When 用 Forward+（Vulkan）启动
Then 黑屏或启动失败
```

## REQ-GD-008 屏幕与朝向

**系统 SHALL 以 1024×768 横屏、`keep` 宽高比渲染。**

### Scenario: 1920×1080 设备

```
Given 设备物理分辨率 1920×1080
When 游戏启动
Then 游戏画面按 4:3 居中（左右或上下留黑边，不拉伸）
And 引擎报告的逻辑尺寸仍是 1024×768
```

### Scenario: 触摸坐标一致

```
Given 设备 1920×1080，游戏画布 1024×768 居中
When 玩家点在物理 (451, 953)
Then InputEventScreenTouch.position == (150, 678)
And virtual_pad.hitTest(150, 678, 1024, 768) 命中 down 按钮
```

## REQ-GD-009 测试复用

**系统 SHALL 能在 Godot 里跑 LÖVE 版的同一套测试。**

### Scenario: 单模块

```
Given host.gd 收到 --test input_manager
When 启动
Then 跑 tests/unit/test_input_manager.lua
And 输出 "Results: 4 tests, 4 passed, 0 failed"
```

### Scenario: 全量一致性

```
Given 纯 Lua 5.1 跑全量得 4805 PASS / 0 FAIL
When 在 Godot（Lua 5.4）里跑同一套
Then 结果逐条一致（0 FAIL）
```

## REQ-GD-010 层规则

**系统 SHALL 保持 framework 的引擎无关性。**

### Scenario: 红线

```
Given framework/ 下 21,588 行代码
When 统计 love.* / VK_* / require engine-* / lib.*
Then 全部为 0
```
