---
status: active
created: 2026-11-25
---
# Tasks: engine-godot-port

## Blast Radius

**新增**
```
game/engine-godot/engine_godot.lua          组装 19 模块
game/engine-godot/godot_bridge.lua          原子能力层
game/engine-godot/map_data.lua              地图数据（纯 Lua）
game/engine-godot/impl/{render,sprite,font,map,input,audio,file,
                        script,misc,time,app,system,color}.lua
game/engine-godot/README.md                 架构 + 六个坑
game/engine-godot/IMPL_CONTRACT.md          impl 模块形态规范
game/project.godot                          Godot 项目
game/main.tscn                              主场景
game/host.gd                                宿主
game/boot_godot.lua                         入口装配
game/run_tests.lua                          测试复用
game/export_presets.cfg                     Android 导出预设
game/addons_install.md                      lua-gdextension 安装说明
```

**修改**
```
game/framework/input_manager.lua    init 重置 keyRepeatEnabled + fromTouchPad 白名单
game/framework/input_bindings.lua   keyCodeFor 改确定性遍历
game/framework/jymain_adapter.lua   VirtualPad.init + 绘制挪进回调 + source 改 key
game/tests/unit/test_virtual_pad_wiring.lua   source 断言更新
.gitignore                          排除 addons / .godot / build / verify_shots
```

## 任务

### 阶段 0：Spike（风险前置）

- [x] 0.1 选型：`gilzoide/lua-gdextension` 0.8.2（Lua 5.4）
      DoD：桌面跑通 Hello + 读文件 + 协程跨帧
- [x] 0.2 装 export templates 到 `4.7.2.stable.mono`
      DoD：`android_debug.apk` / `android_release.apk` 就位
- [x] 0.3 最小 Godot 项目（1024×768 / `gl_compatibility` / 横屏）
- [x] 0.4 导出 APK → 真机启动
      DoD：Android 上看到 `[host]` 日志
- [x] 0.5 ★ **协程跨帧验证**（生死线）
      DoD：3 帧连续 resume 成功
- [x] 0.6 Godot 全局可见性摸底
      DoD：知道 `Image` / `FileAccess` / `KEY_UP` 通过 metatable 提供

### 阶段 1：契约层（97 个）

- [x] 1.1 `godot_bridge.lua` —— 原子能力层
      DoD：`normalizePath` / `textureFrom{File,RGBA,Encoded}` / `font` / `color` / `toPBA`
- [x] 1.2 render(15) + color(2)
      DoD：离线单测 105 断言过
- [x] 1.3 sprite(8) + font(2)
      DoD：离线单测 127 断言过
- [x] 1.4 map(22) + `map_data.lua`
      DoD：与 `lib_love` 逐元素对比（128000 瓦片 + 15210 场景 + 1760 事件字段）
- [x] 1.5 input(11) + 4 个注入入口
      DoD：离线单测 93 断言过
- [x] 1.6 audio(9) + file(12) + script(1)
      DoD：离线单测 167 断言过（含真实 `oldtalk.grp` 2977 行逐行比对）
- [x] 1.7 time(4) + app(5) + system(1) + misc(5)
      DoD：离线单测 112 断言过
- [x] 1.8 `engine_godot.lua` 组装
      DoD：脚本核对 **97 契约 0 缺失**

### 阶段 2：宿主与入口

- [x] 2.1 `host.gd` —— 节点 / `_draw` / `_process` / 输入泵
      DoD：`Boot.install` 返回 true，帧循环跑起来
- [x] 2.2 `boot_godot.lua` —— 入口装配
      DoD：`patchPackagePath` + `exportGodotGlobals` + `__DISPATCH`
- [x] 2.3 解决「GDScript 不能 call LuaFunction」
      DoD：所有跨语言调用走 `lua.do_string("return __DISPATCH_CALL(...)")`

### 阶段 3：测试复用（A 方案）

- [x] 3.1 `run_tests.lua` —— 在 Godot 里跑 LÖVE 的测试套件
      DoD：`godot --headless --path game -- --test <module>` 能跑通单模块
- [x] 3.2 全量在 Godot 里跑通
      DoD：与纯 Lua 5.1 **逐条一致**

### 阶段 4：桌面验证

- [x] 4.1 修纯黑屏（`Rect2`/`Color` 是 userdata）
      DoD：截图看到标题画面
- [x] 4.2 修 `settings.ini` 读不到
      DoD：把 LÖVE 版 settings.ini 拷到 `user://` 后读得到 music=5/sfx=10
- [x] 4.3 截图验证
      DoD：标题 → 开始菜单 → 属性 → 主地图 → 场景 → 对话 → 主菜单

### 阶段 5：Android 验证

- [x] 5.1 `engine-godot/.gdignore` 导致整目录不打包 → 删
      DoD：APK 里能看到 `assets/engine-godot/*.lua`
- [x] 5.2 资源走 `ResourceLoader`
      DoD：真机上中文正常、无 `Error opening file`
- [x] 5.3 路径补 `res://` 前缀（`Bridge.normalizePath`）
- [x] 5.4 横屏（`orientation=0`）
      DoD：真机 1920×1080 横屏铺满
- [x] 5.5 输入用 `_input` 而非 `_unhandled_input`
      DoD：`InputEventScreenTouch` 稳定到达
- [x] 5.6 触摸补「事件通道」（快速点击同一帧按下+抬起）
      DoD：`getTouches` 合并 `touchFresh`
- [x] 5.7 `VirtualPad.init()` 补上（**从未被调用**）
      DoD：Android 上 `isEnabled=true`
- [x] 5.8 虚拟手柄绘制挪进绘制回调
      DoD：真机看到 D-pad / A / B / ≡
- [x] 5.9 虚拟手柄动作 `source` 改 `"key"`
      DoD：点 ▼ 菜单高亮跟随

### 阶段 6：收尾

- [x] 6.1 framework 的 3 个隐性缺陷（5.4 暴露的）
      DoD：`keyRepeatEnabled` 重置 / `keyCodeFor` 确定性 / `fromTouchPad` 白名单
- [x] 6.2 全量测试跨版本
      DoD：Lua 5.1 → 4805/0，Lua 5.5 → 4804/0
- [x] 6.3 门禁全过
      DoD：`gate_input_actions` / `gate_engine_contract` / `gate_ascii`
- [ ] 6.4 桌面游戏内容完整验证（主地图性能、战斗、物品/状态）
      DoD：`game/verify_report.md`（另一 agent 在做）
- [ ] 6.5 Android MOD 目录 SAF（另一 agent 在做）
- [ ] 6.6 归档本 change

## 验收（Definition of Done）

```bash
# 1. 契约
cd /e/github/legend-love && /d/lua/lua5.1.exe /tmp/verify_contracts.lua
#   期望：缺失: 0

# 2. 层规则
grep -rn 'love\.' game/framework/*.lua | grep -v '^\S*:--'   # 0
grep -rn 'VK_'    game/framework/*.lua | grep -v '^\S*:--'   # 0

# 3. 全量测试（约 6 分钟，别用 timeout 300 会被杀）
cd game && /d/lua/lua5.1.exe tests/test_runner.lua
#   期望：4805 passed, 0 failed

# 4. 门禁
bash game/tests/gate_input_actions.sh    # [ ok ] 全部通过
bash game/tests/gate_engine_contract.sh  # [ ok ] 全部通过

# 5. 桌面 Godot
cd game && /e/godot/Godot_v4.7.2-stable_mono_win64_console.exe --path .
#   期望：标题画面 + 开始菜单，中文正常

# 6. Android
cd game && mkdir -p build && /e/godot/Godot_v4.7.2-stable_mono_win64_console.exe \
  --headless --path . --export-debug "Android" build/jygame.apk
cd /e/backup/Xiaomi_Max2 && OXYGEN_NOPAUSE=1 cmd //c \
  "AdbRoot.bat install E:\github\legend-love\game\build\jygame.apk"
#   期望：横屏 + 中文 + 虚拟手柄 + 点按钮有反应
```
