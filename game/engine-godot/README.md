# engine-godot —— Godot 4.7 的 EngineAPI 实现

**97 个契约，全部实现。** 与 `engine-love2d` 一一对应，可逐行对照。

## 一句话架构

```
Godot 只做「渲染 + 输入 + 音频 + 文件 + 窗口」的哑终端；
游戏逻辑（framework/ + script/ + 27808 个事件脚本）全部跑在 Lua。
```

```
game/
├── project.godot                ← Godot 项目（res:// = game/）
└── engine-godot/
    ├── main.tscn / host.gd      ← 宿主：持有节点、_draw、_process、输入泵
    ├── boot_godot.lua           ← 入口装配（对称于 main.lua 的 4 个转发）
    ├── tests/                   ← run_tests.lua + verify_*.gd/.tscn + verify_report.md
    │                               （桌面内容、Android 输入、性能/MOD 验证）
    ├── probes/                  ← 一次性像素取证脚本，可随时删除
    ├── engine_godot.lua         ← 组装 19 个模块
    ├── godot_bridge.lua         ← 原子能力（唯一碰 Godot API 的 Lua 层）
    ├── map_data.lua             ← 地图数据（纯 Lua，从 lib_love 移植）
    └── impl/*.lua               ← 13 个模块
```

## 为什么要 `res:// = game/`

`lua-gdextension` 把 `require` 的路径基准 patch 成 `res://`。而
`framework/config.lua` 必须以 `"framework.config"` 被 require，
所以 `res://` 必须等于 `game/`。LÖVE 的 `main.lua` / `conf.lua` 与本项目共存。

## 跑起来

```bash
# 一次性：装 lua-gdextension（203MB 二进制，不入 git）
#   见 engine-godot/addons_install.md

# 桌面运行
godot --path game

# 跑测试（A 方案：复用 LÖVE 的那 4380 条）
godot --headless --path game -- --test
godot --headless --path game -- --test input_manager    # 只跑一个模块

# Android debug（从仓库根目录运行）
bash game/engine-godot/tools/build-android.sh
# 产物：build/godot-android/jygame-debug.apk
```

Android 构建脚本会检查 Godot 4.7.x、对应版本的 `android_debug.apk` 导出模板和
lua-gdextension 的 arm64 debug 库；可用 `GODOT=/path/to/godot` 指定编译器。
已有导入缓存时可加 `--no-import` 跳过资源导入。

`tests/verify_android_input.tscn` 是真机输入/动画计时回归场景，直接实例化生产
`host.gd`，验证虚拟手柄长按连发、松开重置与长帧动画一次更新到末帧。导出前临时把
`project.godot` 的 `run/main_scene` 指向该场景，安装启动后用
`adb logcat -d | grep 'VERIFY-ANDROID'` 读取断言；验证后恢复主场景并重新导出游戏 APK。

## 实测结果（2026-11-25）

| 项 | 桌面 (Windows) | Android (MI MAX 2 / 7.1 / Adreno 506) |
|---|---|---|
| Lua 5.4 执行 | ✔ | ✔ |
| 读 `res://` | ✔ | ✔ |
| 读绝对路径 | ✔ | ✔ `/storage/emulated/0` |
| 写 `user://` | ✔ | ✔ |
| 协程跨帧恢复（3 帧） | ✔ | ✔ |
| `_draw` 渲染 | ✔ | ✔（截图可见） |
| `Boot.install` | ✔ | — |
| 全量测试 | **2169 断言 / 0 失败** | — |
| 与纯 Lua 5.1 对比 | **逐条一致**（2169/0 两边相同） | — |

## 六个 Godot 特有的坑（都踩过，都记在这儿）

### 1. 静态方法/构造函数用 `:` 不是 `.`

```lua
Image:create_from_data(...)        -- ✔
Image.create_from_data(...)        -- ✘ 返回 nil
FileAccess:open(path, flags)       -- ✔
```
sol2 把静态方法绑成「第一个参数是类本身」。`local f = FileAccess.open; f(FileAccess, p, n)`
等价于冒号，也可以。

### 2. `PackedByteArray` 索引 0 起，只能 `set`/`get`

```lua
b:set(0, 255)   -- ✔
b[0] = 255      -- ✘ "Could not set value for key '0'"
```

### 3. 静态方法必须**精确元数**调用

sol2 严格校验参数个数，多传一个就报
`ClassDB::class_call_static: Method expected 2 argument(s), but called with 5`
并返回 nil。**不能**「统一多传几个再试」—— 那不叫兼容。

### 4. Godot 全局类在 `_G` 的 metatable 里，不在 `_G` 真表

```lua
rawget(_G, "Image")   -->  nil       ← 错
Image                 -->  Image     ← 对（经 __index 函数）
```
且 lua-gdextension 给脚本文件装的 `_ENV` 带**严格全局检查**：模块里出现未声明的
全局名会直接抛 `attempt read read to undeclared variable Image`（不是 nil，是硬错误）。

→ `boot_godot.lua` 的 `exportGodotGlobals()` 在入口脚本里把这些名字 `rawset`
进 `_G` 真表，之后任何 chunk 都能用。

### 5. `package.path` 里必须是 `res://` 最前

Lua 自带的 `./?.lua` 会先命中（Godot 的 CWD = 项目目录），于是 chunk 从
**原生文件系统**加载 —— 那种 chunk 的 `_ENV` 没有 Godot 全局，直接崩。
所以 `boot_godot.lua` 把 `res://?.lua` 插到 `package.path` 最前面。

### 6. 从 GDScript 不能直接 `call()` LuaFunction

```gdscript
f.call()        # ✘ Invalid call. Nonexistent function 'install (via call)'
f.call(1, 2)    # ✘ Cannot convert argument 2 from int to StringName
f.callv([1,2])  # ✘ Expected 2 argument(s)
```
唯一可靠方式：**在 Lua 侧求值**。
```gdscript
lua.do_string("return __DISPATCH_CALL('update', _HOST_ARG)")
```

## 设计决策

### present / presentAndWait 是空操作（ADR-GD-3）

LÖVE 版里这两个在 `lib.ShowSurface` 内被 `if inDrawLoop` 拦着，而 9 处调用点
全在 update/协程/enter/exit 回调里 → `inDrawLoop` 恒 false → **现状就是空操作**。
所以 Godot 实现成空函数是**逐帧等价**的，零风险。

### beginBatch 返回 false（与 LÖVE 一致）

Godot 的 `CanvasItem` 在同一 `_draw` 内的连续 `draw_texture_rect` 由
RenderingServer 自动合批，显式 SpriteBatch 反而要处理纹理切换。

### 存档格式与 LÖVE 逐字节一致

`rN.idx`（24 字节 = 6×uint32 分段偏移）+ `rN.grp`（分段二进制）+ `rN.ovr`（文本）。
纯二进制、零引擎依赖 → 两边存档可以直接互拷。

### 路径映射

```
save/  → user://     (可写)
mods/  → user://     (默认；实际根由 ModDir 决定，可以是绝对路径或 SAF 树 URI)
data/ sound/ pic/ script/  → res://   (随 APK 发)
content://...  → 原样透传（Android SAF，见「MOD 目录」章节）
```

## MOD 目录（Android SAF / 桌面 FileDialog）

MOD **不内置**，玩家自选目录加载。根目录由 `framework/mod_dir.lua` 管理
（`ModDir.get/set/list/resolve`），不再是 `ModData.MODS_DIR` 常量 ——
`ModData.modsRoot()` 现在读它，未设置时仍是 `mods/`（= `user://mods/`，
与改造前逐字节一致）。

### 四条实测结论（Godot 4.7.2 / lua-gdextension 0.8.2 / MI MAX 2 Android 7.1 API 25）

探针（一次性，结论已固化到本节，探针本身按任务要求**已删**）：
`probe_saf.gd` / `probe_saf.tscn` / `probe_saf_lua.lua`。
复现方式（当前仓库里保留的是三个**可重跑**的验证脚手架）：

```bash
# ① 桌面：起内置 FileDialog → 选 game/mods → 列出 20 个 slug → 读 mingdong/data/kysmod.ini
godot --path game res://engine-godot/tests/verify_mod_dir_desktop.tscn -- --verify-mod-dir

# ② 菜单接线：系统菜单第 6 项 → 状态框 → pick → 结果框（消息框/pick 用桩，纯接线）
godot --path game res://engine-godot/tests/verify_mod_dir_menu.tscn -- --verify-mod-dir-menu

# ③ Android：默认根 = 应用专属外部目录 → 枚举 → 读 kysmod.ini；顺带验 SAF 树 URI 读
#    （导出时把 run/main_scene 指向 verify_mod_dir_android.tscn 再 export-debug）
godot --path game res://engine-godot/tests/verify_mod_dir_android.tscn
adb logcat -d | grep 'VMOD|'
```

Android 上「把树 URI 直接授给应用」的写法（绕开坏掉的 DocumentsUI）：

```bash
adb shell "am force-stop com.wangmuy.jygame"
adb shell "am start -a android.intent.action.MAIN   -c android.intent.category.LAUNCHER   -n com.wangmuy.jygame/com.godot.game.GodotAppLauncher   -d 'content://com.android.externalstorage.documents/tree/primary%3AJYMODS'   --grant-read-uri-permission --grant-write-uri-permission --grant-persistable-uri-permission"
adb logcat -d | grep 'PROBE\|'
```

#### ① `DisplayServer.file_dialog_show(..., FILE_DIALOG_MODE_OPEN_DIR, ...)` 可用，能拉起 SAF

```
PROBE|FEATURE_NATIVE_DIALOG_FILE=true
PROBE|FILE_DIALOG_MODE_OPEN_DIR=2
PROBE|dialog: file_dialog_show returned 0 (OK)
（logcat）ActivityManager: Displayed com.android.documentsui/.DocumentsActivity
```

返回 `Error.OK`，系统拉起 `com.android.documentsui` 的目录选择器；
GDScript 侧回调签名 `(status: bool, paths: PackedStringArray, filter_index: int)`。
**Lua 侧同形态可用**（`probe_saf_lua.lua`）：

```lua
local DS  = load("return DisplayServer")()
local PSA = load("return PackedStringArray")()   -- 注意：PSA() 而不是 PSA:new()
local cb  = Callable(function(ok, paths, idx) ... end)  -- lua-gdextension 0.8.1+
DS:file_dialog_show("选择 MOD 目录", start, "", false,
                    DS.FILE_DIALOG_MODE_OPEN_DIR, PSA(), cb)     --> 0
```

⚠️ 本机 MIUI 的 DocumentsUI 有故障（正文恒为「无任何文件」，抽屉/根目录列表
加载不出来，logcat 只有 `miui.contentcatcher` 的 NameNotFound，无 provider 异常），
**无法在这台机器上通过 UI 点选完成一次选择**；所以 ② 的验证改用
`am start --grant-*-uri-permission` 直接把树 URI 授给应用后灌进 `user://content_uri.txt`。

#### ② `FileAccess` 认 `树URI#相对路径`（可读**可写**），但 `DirAccess` 完全不认

```
PROBE|uri: raw=content://com.android.externalstorage.documents/tree/primary%3AJYMODS is_content=true
PROBE|uri: dir_exists_absolute=false
PROBE|uri: file_exists(uri)=false
PROBE|list plain: FAIL (null)                       ← DirAccess.open(树URI) → null
PROBE|list hash-mingdong: FAIL (null)               ← DirAccess.open(树URI#子目录) → null
PROBE|read hash-kysmod.ini: OK [system]\nWALK_speed = 28\n[music]\nVOLUME = 22\n
PROBE|write hash-write: OK readback=probe-saf-ok
PROBE|probe: file_exists(hash)=true
PROBE|probe: dir_exists_abs(hash)=false
```

结论：
- **读/写**：`FileAccess` 用 `树URI#<相对路径>` 完全可用（`#` 是 URI fragment，
  Godot 的 `SAFData.resolvePath` 正是从 fragment 取相对路径）。
- **查存在性**：`FileAccess.file_exists(树URI#p)` == true；但
  `DirAccess.dir_exists_absolute()` 对 URI **恒 false**。
- **枚举**：`DirAccess` 对 `content://` **一律打不开**（`open` 返回 null），
  所以 **SAF 根无法枚举子目录** —— 这是 Godot 的硬限制，不是配置问题。
- `file_exists(树URI)`（不带 `#`）是 false，`file_exists(树URI#单层名)` 而实际
  是两层时也是 false —— **相对路径必须完整**。

因此 SAF 方案只能**按已知相对路径读写**，无法像普通目录那样 `listDirectory`。

#### ③ `AndroidRuntime` 从 GDScript 可用，**从 Lua 调用会 SIGSEGV**；`updatePersistableUriPermission` 用不了

```
GDScript: PROBE|AndroidRuntime=<JNISingleton#2952790176>
          PROBE|AndroidRuntime.context=<JavaObject:android.app.Application "android.app.Application@f059fa8">
          PROBE|AndroidRuntime.activity=<JavaObject:com.godot.game.GodotApp "com.godot.game.GodotApp@90ea0f9">
          PROBE|JavaClassWrapper=<JavaClassWrapper#2902458523>
```

GDScript 侧 `Engine.get_singleton("AndroidRuntime").call("getApplicationContext")` 正常；
**Lua 侧（`probe_saf_lua.lua`）**：

```
PROBE|lua-step| get_singleton ok=true v=<JNISingleton#2952790176>
PROBE|lua-step| ...（下一行就是崩溃）
F libc : Fatal signal 11 (SIGSEGV), code 1, fault addr 0x0 in tid (GLThread)
   #00 pc .../libluagdextension.android.template_debug.arm64.so
```

`ar:call("getApplicationContext")` / `ar:call("getActivity")` /
`ar:call("updatePersistableUriPermission", ...)` 在 Lua 里**任一调用都崩**，
所以 Android 侧**不能**从 Lua 走 Java 桥。后果：

- `updatePersistableUriPermission` 无法调用 → **SAF 授权在应用重启后失效**，
  玩家要重新选一次目录（见「已知限制」）。
- `JavaClassWrapper` 的 `DocumentFile`（能真正枚举 SAF 目录）只用 GDScript 验证过
  可用，但业务的文件读写全在 Lua，**没有可行的桥**把它接进来。

#### ④ `OS.get_system_dir()` 与绝对路径：只有**应用专属外部目录**能枚举能写

```
PROBE|sysdir DESKTOP   shared=/storage/emulated/0                 app=/storage/emulated/0/Android/data/com.wangmuy.jygame/files
PROBE|sysdir DOCUMENTS shared=/storage/emulated/0/Documents        app=.../files/Documents
PROBE|sysdir DOWNLOADS shared=/storage/emulated/0/Download          app=.../files/Download
PROBE|user_data_dir=/data/data/com.wangmuy.jygame/files
PROBE|abspath /storage/emulated/0         dir_exists=true
PROBE|list abs /storage/emulated/0: OK count=0 items=[]            ← 枚举恒 0 条
PROBE|read abs /storage/emulated/0/JYMODS/...: FAIL exists=true err=File not found
PROBE|write abs-write: FAIL err=File not found
PROBE|abspath /storage/emulated/0/Android/data/com.wangmuy.jygame/files/mods dir_exists=true
PROBE|write .../files/mods/probe.txt: OK readback=probe-saf-ok
PROBE|list  .../files/mods: OK count=1 items=["probe.txt"]
```

- `OS.get_system_dir()` **有 `shared_storage` 参数**（默认 true）：
  `true` → 共享存储；`false` → 应用专属外部目录。
- API 25 上 `/storage/emulated/0` 的 `dir_exists_absolute` 为 true，但
  `DirAccess.open()` 能开却**数出 0 条**，`FileAccess` 读写都 `File not found`
  —— Godot 的 Android `DirAccessJAndroid` 对 shared storage 加了作用域限制。
- **`/storage/emulated/0/Android/data/<pkg>/files/` 完全可用**（免权限、可枚举、可读写），
  这是 Android 侧唯一「玩家能放文件、程序能枚举」的目录。
- ⚠️ **API 30+ 未实测**：`shared` 分支在 Android 11+ 受分区存储约束更严
  （`StorageScope` 里 `DOWNLOADS`/`DOCUMENTS` 仍算 `APP`，其余算 `SHARED`）；
  `/storage/emulated/0/Android/data/<pkg>/files/` 在 API 30+ 依然应用专属可用。
  本报告的 API 30+ 结论**仅为源码推断，未真机验证**。

### 最终方案：三条根并存，按平台给默认值

| 根形态 | 桌面 | Android | 枚举 | 读写 |
|---|---|---|---|---|
| `mods/` → `user://mods/` | ✔ 默认 | ✔ 兜底 | ✔ | ✔ |
| 绝对路径（如 `.../files/mods/`） | ✔ | ✔ **Android 默认** | ✔ | ✔ |
| `content://` 树 URI（SAF） | — | ✔ 可选（高级） | ✘ 不可枚举 | ✔ 需完整相对路径 |

- **桌面**：内置 `FileDialog`（`FILE_MODE_OPEN_DIR`，`use_native_dialog=false`），
  选中后 `ModDir.set(path)` 存进 `settings.ini` 的 `[mod] root=`。
- **Android 默认根**（无需任何操作即可用，玩家自己放文件）：
  ```
  /storage/emulated/0/Android/data/com.wangmuy.jygame/files/mods/
  ```
  真机实测（`VMOD|` 前缀）：
  ```
  VMOD| platform=Android | defaultModsRoot=/storage/emulated/0/Android/data/com.wangmuy.jygame/files/mods/ |
        root=/storage/emulated/0/Android/data/com.wangmuy.jygame/files/mods/ |
        slugs=1 | [1] mingdong | with-ini=mingdong | iniParsed=true | walk_speed=28 |
        Resolve(ranger.idx)=data/ranger.idx | Resolve startsWith-root=true
  ```
- **Android SAF（高级选项）**：`DisplayServer:file_dialog_show(..., OPEN_DIR, ...)`
  拉起 SAF。玩家必须选到**某个 MOD 目录本身**（`.../mingdong`），
  `ModDir.splitUri` 反推出「父树 URI + slug」，slug 记进 `mod.slugs`。
  真机实测（把恰好指向 mingdong 的树 URI 灌进 `user://content_uri.txt`）：
  ```
  saf-uri=content://...documents/tree/primary%3AJYMODS%2Fmingdong
  saf-split=content://...documents/tree/primary%3AJYMODS / mingdong
  saf-ini=content://...documents/tree/primary%3AJYMODS#mingdong/data/kysmod.ini
  saf-exists=true | saf-read=true len=45
  ```
  也就是说 **SAF 这条路「读写」是真的通了**，只是「枚举」不通（见上面②）。

**slug 记录的来源（问得对，这里写清楚）**：

| 根形态 | slug 从哪来 |
|---|---|
| 普通目录（桌面 / Android 默认） | `ModDir.list()` 真实枚举 `<root>/*/`，再用 `data/kysmod.ini` 或 `data/` 过滤 |
| SAF 树 URI | **不能枚举** → 玩家每选一次「某个 MOD 目录」，就把该目录名（URI 末段的 document id 解码后最后一段）追加进 `mod.slugs`；列表 = hint 里有、且 `data/kysmod.ini` 或 `data/` 真的存在的那些 |

- **SAF 的 slug 取法**（`ModDir.uriLeaf`）：`/tree/` 后是百分号编码的 document id，
  形如 `primary:JYMODS%2Fmingdong`；解码得 `primary:JYMODS/mingdong`，
  取最后一段 `mingdong`，并剥掉 `primary:` 这种**卷名前缀**。
  ```lua
  ModDir.uriLeaf("content://.../tree/primary%3AJYMODS%2Fmingdong")  -->  "mingdong"
  ModDir.uriLeaf("content://.../tree/primary%3AJYMODS")             -->  "JYMODS"
  ```
- **重名怎么处理**：slug 只是**列表里的显示名与子路径**，同名不会冲突
  （同一个根下不可能有两个 `mingdong`）。但**换根时旧 hint 必须清空**
  （`ModDir.set` 会清），否则 A 目录的 `mingdong` 会被当成 B 目录的 ——
  那条路径在 B 下不存在，`ModDir.exists` 会把它过滤掉，所以表现是
  「换根后列表变空」而不是「读错 MOD」；这是有意的安全侧失败。

### 玩家操作

**桌面**

1. 系统菜单 →「MOD 目录」→ 弹出内置目录选择框（先弹一屏「当前 MOD 目录 + 识别到 N 个 MOD」）。
2. 选到 `game/mods`（或任意装着 `<slug>/data/` 的目录），点「确定」。
3. 再弹一屏「MOD 目录已更新 + 识别到 N 个 MOD」；系统菜单那行末尾会变成该目录末段名。

**Android（推荐：免权限，可枚举）**

```bash
# 整个 MOD 目录推上去（示例：mingdong 122M）
adb push mods/mingdong /sdcard/Android/data/com.wangmuy.jygame/files/mods/mingdong
```
游戏里不用做任何设置 —— 默认根就是那个目录。系统菜单 →「MOD 目录」可确认
「识别到 N 个 MOD」。（`adb shell ls .../files/mods/` 应能看到 `mingdong/data/`）

> ⚠️ 卸载 APK 会连带删掉这个目录（Android 的约定）。
> ⚠️ Android 11+ 用文件管理器访问 `Android/data/` 受限，用 USB/adb 即可。

**Android（高级：SAF，无需 USB）**

1. 系统菜单 →「MOD 目录」→ 拉起系统文件管理器（SAF）。
2. 选到**某一个 MOD 目录**（例如 `Download/mingdong`，里面有 `data/`）→「使用此文件夹」。
3. 该 MOD 立刻出现；再选别的 MOD 目录会**追加**。
4. ⚠️ 重启后授权失效（`updatePersistableUriPermission` 在 Lua 里会 SIGSEGV，
   见上面③），需要重新选一次；且 SAF 根**无法自动枚举**，只能显示选过的。

## 已知限制

- **MIDI 不支持**：Godot 无内建合成器。游戏已有 25 首 `.ogg` 预渲染版，
  `playSequence` 的候选顺序 `{.ogg, .mp3, .mid}` 保证 ogg 优先，所以实际不受影响。
- **`res://` 导出后无法枚举**：`listDirectory` 对基础游戏目录返回空表。
  MOD 在 `user://` 所以可枚举。
- **SAF 根无法枚举**：Godot 的 `DirAccess` 不支持 `content://`（实测恒 null），
  所以 SAF 目录只能按已知相对路径读写，列表靠 `mod.slugs` 记录。
- **SAF 授权不持久**：`updatePersistableUriPermission` 在 Lua 里调会 SIGSEGV
  （见「MOD 目录」③），重启后需要重新选一次目录。
- **Android 共享存储不可用**：`/storage/emulated/0` 能 `dir_exists` 但枚举 0 条、
  `FileAccess` 读不到（API 25 实测）。放 MOD 请用
  `/sdcard/Android/data/com.wangmuy.jygame/files/mods/`。
- **SAF 根下三件事不工作**（都是上面那些硬限制的推论，不是新 bug）：
  1. **MOD 脚本覆盖**（`mods/<slug>/script/*.lua`）：`EngineAPI.script.load` 的
     路径解析与 `impl/file.lua` 是两份独立副本，那边不认 `content://`。
     `ModData.ScriptFile` 检测到 SAF 根时**主动回退原版脚本**并记日志
     （宁可少一个覆盖，也不要抛一条永远打不开的路径）。
  2. **MOD 音效 / 音乐**：`RewriteConstants` 用 `dirExists` 判定，而
     `dir_exists_absolute(content://…)` 恒 false → 音频回退原版。
  3. **MOD 存档**（`<slug>/save/`）：单次会话内读写都正常（`FileAccess` 认
     `树URI#…`，`file_exists` 也返回 true，实测 `saf-read=true len=45`），
     但**重启后**因为持久化 URI 授权拿不到，会读不到旧存档
     （见上一条「SAF 授权不持久」）。桌面 / Android 默认根没有这个问题。
- **`--export` 后主场景必须是 `main.tscn`**：验证脚手架（`verify_mod_dir_*.tscn`）
  只用于本地 `godot --path game res://...` 直跑，别把它们设成
  `run/main_scene` 再导出。
- **视频不支持**：`playVideo` 返回 `false`（原本 3 处调用都是死代码）。
