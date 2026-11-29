# lua-gdextension 安装说明

`game/engine-godot/addons/lua-gdextension/` **不入 git**（203 MB 二进制）。

## 安装

```bash
# 下载
curl -L -o /tmp/lua-gdextension.zip \
  https://github.com/gilzoide/lua-gdextension/releases/download/0.8.2/lua-gdextension.zip

# 解压到 game/engine-godot/（zip 里已经是 addons/lua-gdextension/ 结构）
cd game/engine-godot && unzip -q /tmp/lua-gdextension.zip

# 验证
ls addons/lua-gdextension/luagdextension.gdextension
ls addons/lua-gdextension/build/libluagdextension.android.template_release.arm64.so

# 首次需注册：Godot 只自动发现 res://addons/，本项目放在
# res://engine-godot/addons/，需在编辑器 项目→工具栏→GDExtension 里
# "启用重新加载" 或手动把路径写入 game/.godot/extension_list.cfg：
#   res://engine-godot/addons/lua-gdextension/luagdextension.gdextension
```

## 为什么用这个扩展

- 有 **Android arm64 预编译**（5.4 MB，ELF64 AArch64，实测在 MI MAX 2 / Android 7.1 上跑通）
- Lua **5.4**（不是 LuaJIT）—— 项目 4380 条测试在 5.1/5.3/5.4/5.5 全过，选 5.4 最稳
- 会 patch `require` / `loadfile` / `dofile` 接受 `res://` 前缀

## 实测记录（2026-11-25）

```
桌面 Godot 4.7.2:   Image:create / ImageTexture / FontFile:new / get_string_size  全 OK
                    PackedByteArray 必须 b:set(i,v)（0 起），b[i]=v 会报错
Android arm64:      Lua 5.4 可执行 / 读 res:// / 读绝对路径 / 写 user://
                    协程跨帧恢复（3 帧）OK
                    _draw 渲染 OK（截图可见）
```

⚠️ **静态方法/构造函数必须用 `:` 不是 `.`**：
```lua
Image:create_from_data(...)   -- ✔
Image.create_from_data(...)   -- ✘ 返回 nil
```
