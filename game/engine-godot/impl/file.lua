-- impl/file.lua
-- file 模块（12 个契约）
--
-- 契约（engine_api.lua）：
--   file.open(filename, mode)          → 适配句柄 | nil（lib_Byte / lib_file 用）
--   file.openFile(filename, mode)      → 同上（引擎原生句柄的同义入口）
--   file.remove(filename)
--   file.getSize(filename)             → 字节数；失败 -1
--   file.exists(filename)              → boolean
--   file.getInfo(filename)             → {size=, modtime=, type=} | nil
--   file.read(filename)                → string | nil
--   file.write(filename, content, mode)
--   file.lines(filename)               → iterator
--   file.createDirectory(dirpath)
--   file.directoryExists(dirpath)
--   file.listDirectory(dirpath)        → {name, ...}（文件 + 目录，混在一起）
--
-- ===========================================================================
-- 路径解析：本模块最关键的部分
-- ===========================================================================
--
-- Godot 只有两个虚拟文件系统前缀：
--   res://   只读（导出后打包进 PCK/APK，运行时不可写、不可枚举）
--   user://  可写（桌面在 ~/.local/share/<自定义目录>/，Android 在应用私有目录）
--
-- 而 framework 传进来的是**相对 game/ 的路径**（"data/xyz.grp"、"save/r1.grp"、
-- "mods/x/data/y"）。所以必须有一层确定的映射，否则每个调用点都要猜。
--
-- 规则（resolvePath）：
--   ① 已带 res:// / user:// / 绝对路径（"/..." 或 "X:/..."） → 原样返回
--   ② "save/" 前缀                                        → user://save/...
--   ③ "mods/" 前缀                                        → user://mods/...
--   ④ 其余（data/ sound/ pic/ script/ 等）                 → res://...
--
-- 为什么 save/ 是 user:// 而 data/ 是 res://：
--   存档是玩家写出来的、必须持久化的数据；基础游戏的 .grp/.idx/.png 是随包发行的
--   只读资源。把存档写进 res:// 在 Android/导出包上必然失败（PCK 只读）。
-- 为什么 mods/ 也是 user://：
--   MOD 不在 APK 里 —— 玩家自己下载后放进可写目录。这与 openspec 的 engine-godot
--   设计一致：**基础游戏在 res://，MOD 与存档在 user://**。
--   未来若 MOD 目录改走 Android SAF（用户自选任意目录），这里会接受系统给的
--   绝对路径（规则 ① 已经放行），调用方无需改动。
--
-- 已知边界（不隐藏，写在这里给后来者）：
--   · 根目录下的运行时文件（settings.ini / active_mod.txt / debug.txt / perf.txt）
--     按规则 ④ 落到 res://，导出包上写入会失败。Settings 模块对写失败有降级
--     （仅本会话生效），日志模块会回退 io.write，所以不会崩；但如果希望这些
--     文件在 Godot 上真正持久化，需要由 app/misc 批次把它们重定向到 user://。
--   · res:// 在导出后**无法枚举**（Godot 已知限制，PCK 里没有目录索引）。
--     所以 listDirectory 对基础游戏目录会返回空表。这不影响玩法：需要枚举的
--     只有 MOD 目录与 fight 文件，而 MOD 在 user://（可枚举）；fight 文件列表
--     另有 ModData 的兜底逻辑。
--
-- ===========================================================================
-- 句柄形态：为什么必须做适配，而不是直接返回 FileAccess
-- ===========================================================================
--
-- framework 的 lib_Byte / lib_file 是按 **Lua io / LÖVE File** 的接口写的：
--   f:read(n)          读 n 字节（io 语义：EOF 返回 nil）
--   f:seek("set", n)   绝对定位（lib_Byte.LoadToTable16Inner 就这么调）
--   f:write(str) / f:close()
-- Godot 的 FileAccess 两处都不一样：
--   read(n)      → get_buffer(n) 返回 PackedByteArray，不是 string
--   seek("set")  → 只有 seek(position)，没有 whence 概念
--
-- 所以 file.open / file.openFile 返回一个**纯 Lua 适配对象**：
--   read / write / seek（同时兼容 3 参数与单参数形态）/ tell / getSize /
--   close / eof / flush / lines
-- 并且它带 `loveStream = true` 与 `file = 自己` 两个字段：
-- framework/lib_file.lua 的 FileUtil.wrapHandle(raw, true) 认的是
-- `raw.loveStream` 与 `raw.file.read(...)`（那是 LÖVE 引擎传回的形态），
-- 这两个字段让适配对象**同时**满足直接调用者与 wrapHandle，零改动复用。
--
-- 纯 Lua 单测（没有 Godot）时，FileAccess 不可用 —— 此时回退到 Bridge 上的
-- 同名小写函数（Bridge.fileExists / fileRead / fileWrite / fileGetSize /
-- fileRemove / fileOpen / dirExists / listDir / makeDir / fileInfo）。这是
-- **仅用于离线测试**的兜底，生产环境走 Godot 分支。

-- 装配约定兼容（与 impl/input.lua 同一套，两种都支持）：
--   约定 A（IMPL_CONTRACT.md）：loadfile(path)(Bridge, shared) → 参数在 vararg
--   约定 B（engine_godot.lua 现状）：require(path) 得到表，再 (Bridge, shared) 调用
--
-- 为什么不在文件顶层直接 `local Bridge, shared = ...`：engine_godot.lua 走的是
-- 约定 B —— require 那一刻还没有实参，Bridge 会是 nil，所有闭包静默捕获 nil，
-- 表现成「模块加载成功、一调就崩」，而且堆栈全指向 impl 内部，极难定位。
-- 所以把整个模块体包进 build()，两种装配方式都能拿到真的 Bridge/shared。
local A, B = ...

local function build(Bridge, shared)
    shared = shared or {}

    local M = {}

    -- ---------------------------------------------------------------------------
    -- 小工具
    -- ---------------------------------------------------------------------------

    local function log(msg)
        local api = rawget(_G, "EngineAPI")
        if type(api) == "table" and type(api.debug) == "table"
            and type(api.debug.log) == "function" then
            pcall(api.debug.log, msg)
            return
        end
        pcall(print, "[engine-godot/file] " .. tostring(msg))
    end

    local function fa()
        return Bridge.global("FileAccess")
    end

    local function dirAccess()
        return Bridge.global("DirAccess")
    end

    -- 调 Godot 的**静态**方法。IMPL_CONTRACT 实测：静态方法/构造要用冒号
    -- （`Image:create_from_data`），但个别版本/方法只认点形态。两种都试。
    -- @return boolean ok, any result
    -- 调用 Godot 的静态方法
    --
    -- **两个必须遵守的约束**（都来自实测，不遵守就静默失败）：
    --
    -- ① **冒号形态**：sol2 把静态方法绑成「第一个参数是类本身」的形式。
    --    `FileAccess:open(p, n)` ✔     `FileAccess.open(p, n)` ✘（返回 nil）
    --    用 `local f = FileAccess.open; f(FileAccess, p, n)` 等价于冒号。
    --
    -- ② **精确元数**：sol2 严格校验参数个数，多传一个就报
    --    `ClassDB::class_call_static: Method expected 2 argument(s),
    --     but called with 5` 并返回 nil。
    --
    --   所以**不能**「统一多传几个再试」—— 那不叫兼容，那叫给每个方法都塞错参数。
    --   本函数只按调用方给的实际参数个数调用，且只走冒号形态
    --   （点形态会往 Godot 日志里喷 "use ':' instead"，那是噪声不是回退）。
    --
    -- @return boolean ok, any result
    local function callStatic(cls, method, a, b)
        if cls == nil then return false, nil end
        local okGet, f = pcall(function() return cls[method] end)
        if not okGet or f == nil then return false, nil end

        local ok, r
        if b ~= nil then
            ok, r = pcall(f, cls, a, b)
        elseif a ~= nil then
            ok, r = pcall(f, cls, a)
        else
            ok, r = pcall(f, cls)
        end
        if ok and r ~= nil then return true, r end
        return false, nil
    end

    -- 取 Bridge 上的离线兜底函数（只有测试用的假 Bridge 才会提供）
    local function bridgeFn(name)
        local f = Bridge and Bridge[name]
        if type(f) == "function" then return f end
        return nil
    end

    -- 读 Godot 数组（PackedStringArray / PackedByteArray）的长度与元素
    local function arraySize(arr)
        if arr == nil then return 0 end
        local ok, n = pcall(function() return arr:size() end)
        if ok and type(n) == "number" then return n end
        local ok2, n2 = pcall(function() return #arr end)
        if ok2 and type(n2) == "number" then return n2 end
        return 0
    end

    local function arrayGet(arr, i)
        local ok, v = pcall(function() return arr:get(i) end)
        if ok and v ~= nil then return v end
        local ok2, v2 = pcall(function() return arr[i] end)
        if ok2 then return v2 end
        return nil
    end

    -- ---------------------------------------------------------------------------
    -- 路径解析（规则见文件头）
    -- ---------------------------------------------------------------------------

    --- 把 framework 的相对路径解析成 Godot 路径
    -- @param p string|nil
    -- @return string
    --- 路径首段是否是可写目录（save / mods）
    --
    -- 必须同时接受 `"save/r1.grp"` 与**裸目录名** `"save"`：
    -- framework/mod_data.lua 的 EnsureSaveDir 会先 `gsub("[/\\]+$", "")` 去掉
    -- 结尾斜杠再调 createDirectory("save") —— 只匹配 "save/" 前缀会让这一步
    -- 落到 res://（只读），存档目录在导出包上永远建不出来。
    local function isWritableRoot(s, root)
        local lower = s:lower()
        return lower == root or lower:sub(1, #root + 1) == root .. "/"
    end

    local function resolvePath(p)
        if type(p) ~= "string" or p == "" then return p end

        -- 统一分隔符：framework 内部一律 "/"，但 Windows 来的绝对路径可能是 "\"
        local s = p:gsub("\\", "/")
        -- 去掉 "./" 前缀（测试与部分调用点会带）
        s = s:gsub("^%./", "")

        -- ① 已经是 Godot 前缀或绝对路径 → 原样
        if s:sub(1, 6) == "res://" or s:sub(1, 7) == "user://" then return s end
        -- ①b Android SAF 的 content:// 树 URI → **必须原样**
        --
        -- Godot 4.4+ 让 FileAccess 认两种 content:// 形态：
        --   content://authority/tree/<treeDocId>                    （树根本身）
        --   content://authority/tree/<treeDocId>#<相对路径>          （树内文件）
        -- 第二种里的 `#` 是 URI 的 **fragment** 分隔符，Java 层正是靠它
        -- 拆出「相对路径」的（SAFData.resolvePath 读 uri.fragment）。
        --
        -- 所以这里不仅要放行，还**不能做任何折叠/去尾**：
        --   · 折叠斜杠会把 `content://` 变成 `content:/`，接口当场失效；
        --   · 去掉结尾 `/` 或改写 `#` 会破坏 fragment。
        -- 判据放在 `s:sub(1,1) == "/"` 之前也无所谓（content:// 不以 / 开头），
        -- 但顺序上更靠近其他前缀判定，便于后来者一眼看到。
        if s:sub(1, 10) == "content://" then return s end
        if s:sub(1, 1) == "/" then return s end          -- POSIX 绝对路径
        if s:match("^%a:/") then return s end            -- Windows 盘符（E:/...）

        -- ② ③ 可写目录 → user://（大小写不敏感：存档路径历史上出现过 "Save/"）
        if isWritableRoot(s, "save") or isWritableRoot(s, "mods") then
            return "user://" .. s
        end

        -- ③b **根目录的运行时状态文件** → user://
        --
        -- 这些是游戏运行时写下、下次启动要读回来的状态，**不是**随包发的资源：
        --   settings.ini     玩家音量/鼠标开关（framework/settings_store.lua FILENAME）
        --   active_mod.txt   当前激活哪个 MOD（framework/mod_data.lua）
        --   debug.txt        JY_Error 日志（CONFIG.Debug=1 时）
        --   error.txt        JY_Error 错误汇总
        --   perf.txt         性能日志（framework/perf_log.lua）
        --
        -- 不特判的后果（实测）：`res://` 在导出包上**只读**，
        --   · 读：设置永远是默认值 —— 玩家在菜单里调的音量、鼠标开关，
        --         重启后全部丢失；
        --   · 写：静默失败（FileAccess 打开写模式返回 nil），日志一条不落。
        -- 桌面未导出时可写，所以这个 bug 只在导出后/Android 上显形 —— 正是最难发现的形态。
        local RUNTIME_ROOT_FILES = {
            ["settings.ini"] = true,
            ["active_mod.txt"] = true,
            ["debug.txt"] = true,
            ["error.txt"] = true,
            ["perf.txt"] = true,
        }
        if RUNTIME_ROOT_FILES[s:lower()] then
            return "user://" .. s
        end

        -- ④ 其余（基础游戏资源）→ res://
        return "res://" .. s
    end

    -- 暴露给离线单测（不是契约；生产代码不应依赖）
    M._resolvePath = resolvePath

    -- ---------------------------------------------------------------------------
    -- Godot 能力封装（FileAccess / DirAccess）
    --
    -- 所有 Godot 调用都 pcall：单个 API 在某版本缺失时只让该操作失败，
    -- 不能让 framework 启动时因为文件系统探测而崩。
    -- ---------------------------------------------------------------------------

    local function godotFileExists(path)
        local F = fa()
        if F == nil then return nil end
        local ok, r = callStatic(F, "file_exists", path)
        if ok then return r == true end
        return nil
    end

    local READ_FLAGS = function()
        local F = fa()
        if F ~= nil and F.READ ~= nil then return F.READ end
        return 1
    end

    local WRITE_FLAGS = function()
        local F = fa()
        if F ~= nil and F.WRITE ~= nil then return F.WRITE end
        return 2
    end

    local READ_WRITE_FLAGS = function()
        local F = fa()
        if F ~= nil and (F.READ_WRITE ~= nil or F.WRITE_READ ~= nil) then
            return F.READ_WRITE or F.WRITE_READ
        end
        return 3
    end

    --- 打开 Godot FileAccess（内部用）
    -- @param path string 已解析路径
    -- @param flags number
    -- @return FileAccess|nil
    local function godotOpen(path, flags)
        local F = fa()
        if F == nil then return nil end
        local ok, f = callStatic(F, "open", path, flags)
        if ok and f ~= nil then return f end
        -- 老版本/特殊绑定：先 new 再 :open()
        local okNew, inst = pcall(function() return F:new() end)
        if okNew and inst ~= nil then
            local okO, r = pcall(function() return inst:open(path, flags) end)
            if okO and r ~= nil then return inst end
        end
        return nil
    end

    -- ---------------------------------------------------------------------------
    -- 适配句柄
    -- ---------------------------------------------------------------------------

    local Handle = {}
    Handle.__index = Handle

    -- 逐行读取的缓冲块大小。
    --
    -- **为什么需要缓冲**：Godot 的 FileAccess 没有「读一行」的可靠方法
    -- （get_line 对「末尾空行」与 EOF 都返回 ""），逐字节 get_buffer(1) 是
    -- 语义正确但极慢 —— 实测 280KB / 2800 行要 0.6s，而 script/oldtalk.grp
    -- 就是 280KB、启动时 GenTalkIdx 会全量遍历一次，等于每次进游戏白等 0.6s。
    -- 改为按 8KB 取块 + Lua 内切分后同一文件降到几十毫秒。
    local READ_CHUNK = 8192

    --- 丢弃缓冲并把底层游标退回「逻辑位置」
    --
    -- 缓冲里的字节是已经读出来但调用方还没消费的。一旦调用方改走 seek 或
    -- read(n)（lib_Byte 的 LoadToTable16/8 就是这么用），必须先把游标退回去，
    -- 否则物理位置会比逻辑位置多出整个缓冲，读到的数据整体偏移。
    function Handle:_dropLineBuffer()
        local b = self._linebuf
        if b ~= nil and #b > 0 then
            -- tell() 报告的**已经是**逻辑位置（它自己扣掉了缓冲长度），
            -- 所以这里不能再减 #b —— 减两次会让游标倒退一个缓冲块。
            local pos = self:tell()
            if pos < 0 then pos = 0 end
            pcall(function() self.f:seek(pos) end)
        end
        self._linebuf = nil
        self._lineEof = nil
    end

    --- 往行缓冲里再填一块；没有更多数据时返回 false
    function Handle:_fillLineBuffer()
        if self._lineEof then return false end
        local ok, pba = pcall(function() return self.f:get_buffer(READ_CHUNK) end)
        if not ok or pba == nil then
            self._lineEof = true
            return false
        end
        local n = arraySize(pba)
        if n == 0 then
            self._lineEof = true
            return false
        end
        local s = nil
        if Bridge and type(Bridge.fromPBA) == "function" then
            local okS, v = pcall(Bridge.fromPBA, pba)
            if okS then s = v end
        end
        if s == nil then
            self._lineEof = true
            return false
        end
        self._linebuf = (self._linebuf or "") .. s
        -- 读不满一块 = 已经到文件末尾（下一轮会拿到 0 字节），提前标记省一次调用
        if n < READ_CHUNK then self._lineEof = true end
        return true
    end

    --- 读一行（内部；返回不含 "\n"，EOF 返回 nil）
    function Handle:_readLine()
        while true do
            local buf = self._linebuf or ""
            local nl = buf:find("\n", 1, true)
            if nl ~= nil then
                local line = buf:sub(1, nl - 1)
                self._linebuf = buf:sub(nl + 1)
                return line
            end
            -- 缓冲里没有换行：先记下已有内容（可能是最后一行且无结尾换行）
            if not self:_fillLineBuffer() then
                self._linebuf = ""
                if buf == "" then return nil end
                return buf
            end
        end
    end

    --- 当前游标位置（io.tell / LÖVE File:tell 同义）
    --
    -- 行缓冲里已读出的字节要扣掉：对外语义必须是「下一个未消费字节的位置」，
    -- 否则 lib_file.wrapHandle 的 "*a" 分支算 remain 会算少、seek("cur") 会跳。
    function Handle:tell()
        if self.closed or self.f == nil then return 0 end
        local ok, p = pcall(function() return self.f:get_position() end)
        if ok and type(p) == "number" then
            return p - #(self._linebuf or "")
        end
        return 0
    end

    --- 文件总长度（LÖVE File:getSize 同义；lib_file.wrapHandle 的 "*a" 分支要用）
    function Handle:getSize()
        if self.f == nil then return 0 end
        local ok, n = pcall(function() return self.f:get_length() end)
        if ok and type(n) == "number" then return n end
        return 0
    end

    --- 是否已读到末尾
    function Handle:eof()
        if self.closed or self.f == nil then return true end
        -- 行缓冲里还有未消费的字节 → 一定没到 EOF
        if (self._linebuf or "") ~= "" then return false end
        if self._lineEof then return true end
        local ok, r = pcall(function() return self.f:eof_reached() end)
        if ok then return r == true end
        return self:tell() >= self:getSize()
    end

    --- 读 n 字节；n 为字符串时按 io 语义解释 "*a" / "*l" / "*n"
    --
    -- 返回 string；EOF 返回 nil（lib_Byte 有 `or ""` 兜底，与 io.read 一致）。
    -- @param n number|string|nil
    -- @return string|nil
    function Handle:read(n)
        if self.closed or self.f == nil then return nil end
        if n == nil then n = 1 end

        if type(n) == "string" then
            if n == "*a" or n == "a" then
                -- 先把行缓冲退回底层，再按剩余长度一次性读，避免内容重复/丢失
                self:_dropLineBuffer()
                local remain = self:getSize() - self:tell()
                if remain <= 0 then return nil end
                n = remain
            elseif n == "*l" or n == "l" or n == "*line" or n == "line" then
                -- 逐行读有缓冲（见 READ_CHUNK 的注释）。为什么不直接用
                -- FileAccess:get_line()：它对「末尾空行」与 EOF 都返回 ""，
                -- 无法区分；io 语义要求 EOF 返回 nil，而 lib_file / jymain 的
                -- `for line in p:lines()` 依赖 nil 终止。
                return self:_readLine()
            elseif n == "*n" or n == "n" then
                local line = self:_readLine()
                if line == nil then return nil end
                return tonumber(line)
            else
                n = 1
            end
        end

        if type(n) ~= "number" then n = 1 end

        -- 按长度读之前必须先丢弃行缓冲（否则物理游标超前，数据会错位）
        self:_dropLineBuffer()
        if n <= 0 then return "" end

        local ok, pba = pcall(function() return self.f:get_buffer(n) end)
        if not ok or pba == nil then return nil end
        local got = arraySize(pba)
        if got == 0 then return nil end
        if Bridge and type(Bridge.fromPBA) == "function" then
            local okS, s = pcall(Bridge.fromPBA, pba)
            if okS and type(s) == "string" then return s end
        end
        return nil
    end

    --- 定位
    --
    -- 同时兼容两种调用形态：
    --   f:seek("set", n) / f:seek("cur", n) / f:seek("end", n)   ← lib_Byte、jymain
    --   f:seek(n)                                               ← lib_file.wrapHandle
    -- @return number 新位置
    function Handle:seek(whence, offset)
        if self.closed or self.f == nil then return 0 end

        -- 逻辑位置要在丢弃缓冲**之前**算（tell 会扣掉缓冲长度）
        local cur = self:tell()
        local size = self:getSize()

        local pos
        if type(whence) == "number" then
            -- 单参数：绝对位置
            pos = whence
        else
            whence = whence or "cur"
            offset = tonumber(offset) or 0
            if whence == "set" then
                pos = offset
            elseif whence == "cur" then
                pos = cur + offset
            elseif whence == "end" then
                pos = size + offset
            else
                return cur
            end
        end
        if pos < 0 then pos = 0 end

        -- 定位后行缓冲失效（里面有旧位置的字节）
        self._linebuf = nil
        self._lineEof = nil
        pcall(function() self.f:seek(pos) end)
        return pos
    end

    --- 写（支持多参数拼接，与 io.write 一致）
    -- @return boolean
    function Handle:write(...)
        if self.closed or self.f == nil then return false end
        local n = select("#", ...)
        local parts = {}
        for i = 1, n do parts[i] = tostring((select(i, ...))) end
        local data = table.concat(parts)
        if data == "" then return true end
        -- 行缓冲里有「已读未消费」的字节，物理游标超前于逻辑游标。
        -- 写之前必须先退回去，否则会写到未消费数据之后（内容错位）。
        self:_dropLineBuffer()
        local okP, pba = pcall(Bridge.toPBA, data)
        if not okP or pba == nil then return false end
        local ok = pcall(function() self.f:store_buffer(pba) end)
        return ok
    end

    --- 刷盘
    function Handle:flush()
        if self.closed or self.f == nil then return false end
        pcall(function() self.f:flush() end)
        return true
    end

    --- 关闭（幂等：lib_Byte 在某些分支里可能重复 close）
    function Handle:close()
        if self.closed then return true end
        self.closed = true
        if self.f ~= nil then
            pcall(function() self.f:close() end)
        end
        return true
    end

    --- 迭代器（供 `for line in f:lines() do`）
    function Handle:lines()
        if self.closed or self.f == nil then
            return function() return nil end
        end
        return function()
            return self:read("*line")
        end
    end

    --- 包一层适配对象
    -- @param fobj FileAccess|nil
    -- @param path string
    -- @param mode string
    -- @return table|nil
    local function wrap(fobj, path, mode)
        if fobj == nil then return nil end
        local h = setmetatable({
            f = fobj,
            path = path,
            mode = mode or "r",
            closed = false,
            -- 下面两个字段是给 framework/lib_file.lua 的 wrapHandle 认的：
            -- 它按 LÖVE 引擎的形态（{ file = <File>, loveStream = true }）访问，
            -- 让适配对象自指即可两个世界通吃（见文件头说明）。
            loveStream = true,
        }, Handle)
        h.file = h
        return h
    end

    --- 把「引擎原生句柄」变成契约句柄
    --
    -- 两种来源：
    --   ① 真 Godot FileAccess → 有 get_buffer/get_length/get_position，必须适配
    --   ② 离线测试的假 Bridge   → 已提供 :read/:seek 等 io 方法，直接用
    -- 用能力探测区分，而不是靠环境判断（环境判断会在混合场景下错）。
    -- @param fobj table|userdata|nil
    -- @param path string
    -- @param mode string
    -- @return table|nil
    local function adaptHandle(fobj, path, mode)
        if fobj == nil then return nil end
        local has, val = pcall(function() return fobj.get_buffer end)
        if not has or val == nil then
            -- 没有 get_buffer → 不是 Godot FileAccess；若它自己有 read 就当已适配
            -- （注意 pcall 成功不代表取到东西：必须显式判 nil，
            --  否则一个既无 get_buffer 又无 read 的表也会被当成句柄返回）
            local okRead, readFn = pcall(function() return fobj.read end)
            if okRead and readFn ~= nil then return fobj end
            return nil
        end
        return wrap(fobj, path, mode)
    end

    -- ---------------------------------------------------------------------------
    -- 打开
    -- ---------------------------------------------------------------------------

    --- 把 io / LÖVE 的 mode 映射成 Godot FileAccess flags
    --
    -- 两个必须认识的方言：
    --   ① **LÖVE 的 "c"**：framework/lib_file.lua 的 toLoveOpenMode 把任何带 "+"
    --      的 io mode 都翻成 "c"（c = 读写、不截断，等价 "r+"）。不认识 "c" 就会
    --      退化成只读 —— 表现是 lib_Byte.SaveFromTable16 写档**静默失败**
    --      （它先试 "r+b" 覆盖写，返回 true 但内容一个字节没变）。
    --   ② **追加不能直接用 WRITE**：Godot 的 FileAccess.WRITE 会**截断**文件，
    --      所以 "a" 必须先按不截断的 READ_WRITE 打开再 seek_end（见 M.open / M.write）。
    --      文件不存在时 READ_WRITE 也会创建，无需特判。
    -- @param mode string
    -- @return number flags, boolean append
    local function flagsFor(mode)
        mode = tostring(mode or "r")
        local plus = mode:find("+", 1, true) ~= nil
        local lovRw = mode == "c"
        if mode:find("a", 1, true) then
            return READ_WRITE_FLAGS(), true
        end
        if mode:find("w", 1, true) then
            return (plus or lovRw) and READ_WRITE_FLAGS() or WRITE_FLAGS(), false
        end
        return (plus or lovRw) and READ_WRITE_FLAGS() or READ_FLAGS(), false
    end

    --- 打开文件（返回适配句柄）
    -- @param filename string
    -- @param mode string "r"/"rb"/"w"/"wb"/"a"/"ab"/"r+b" ...
    -- @return table|nil
    function M.open(filename, mode)
        if type(filename) ~= "string" or filename == "" then return nil end
        mode = mode or "r"
        local path = resolvePath(filename)

        -- ① 测试兜底：没有 Godot 时用 Bridge 提供的假实现
        if fa() == nil then
            local bOpen = bridgeFn("fileOpen")
            if bOpen then
                local ok, h = pcall(bOpen, path, mode)
                if ok and h ~= nil then return adaptHandle(h, path, mode) end
            end
            return nil
        end

        local flags, append = flagsFor(mode)
        local fobj = godotOpen(path, flags)
        if fobj == nil then return nil end
        if append then
            pcall(function() fobj:seek_end() end)
        end
        return adaptHandle(fobj, path, mode)
    end

    --- 同义入口（契约要求与 open 一致）
    --
    -- LÖVE 版这里返回带 `.file` 的包装表；本实现直接返回适配对象，
    -- 适配对象自带 `.file = 自己`，因此 framework 两种用法都能接。
    -- @return table|nil
    function M.openFile(filename, mode)
        return M.open(filename, mode)
    end

    -- ---------------------------------------------------------------------------
    -- 探测 / 读取 / 写入
    -- ---------------------------------------------------------------------------

    --- 文件是否存在
    --
    -- **目录也算存在**：LÖVE 版的 exists 是「getInfo(p) 非 nil」，
    -- 对目录同样返回 true（getInfo 带 type 字段）。framework 里有调用点依赖这个
    -- 宽泛语义（先 exists 再 getInfo 判断类型），所以这里补一次目录探测，
    -- 只在 file_exists 返回 false 时才多付一次 DirAccess 调用。
    -- @param filename string
    -- @return boolean
    function M.exists(filename)
        if type(filename) ~= "string" or filename == "" then return false end
        local path = resolvePath(filename)

        local r = godotFileExists(path)
        if r == true then return true end
        if r == false then
            local D = dirAccess()
            if D ~= nil then
                local okD, isDir = callStatic(D, "dir_exists_absolute", path)
                if okD then return isDir == true end
            end
            return false
        end

        local b = bridgeFn("fileExists")
        if b then
            local ok, v = pcall(b, path)
            return ok and v == true
        end
        return false
    end

    --- 文件大小（字节），失败 -1
    -- @param filename string
    -- @return number
    function M.getSize(filename)
        if type(filename) ~= "string" or filename == "" then return -1 end
        local path = resolvePath(filename)

        local F = fa()
        if F ~= nil then
            local fobj = godotOpen(path, READ_FLAGS())
            if fobj ~= nil then
                local ok, n = pcall(function() return fobj:get_length() end)
                pcall(function() fobj:close() end)
                if ok and type(n) == "number" then return n end
            end
            -- 目录或不存在都返回 -1（与 LÖVE 版 getInfo 语义一致）
            return -1
        end

        local b = bridgeFn("fileGetSize")
        if b then
            local ok, n = pcall(b, path)
            if ok and type(n) == "number" then return n end
        end
        return -1
    end

    --- 文件信息
    -- @param filename string
    -- @return table|nil { size, modtime, type }
    function M.getInfo(filename)
        if type(filename) ~= "string" or filename == "" then return nil end
        local path = resolvePath(filename)

        local F = fa()
        if F ~= nil then
            -- 先判目录：FileAccess:file_exists 对目录返回 false，所以顺序不冲突
            local D = dirAccess()
            if D ~= nil then
                local okD, isDir = callStatic(D, "dir_exists_absolute", path)
                if okD and isDir == true then
                    return { size = 0, modtime = nil, type = "directory" }
                end
            end
            if not M.exists(path) then return nil end
            local size = M.getSize(path)
            if size < 0 then return nil end
            -- 修改时间：Godot 4 有 FileAccess.get_modified_time(path)
            local modtime = nil
            local okT, t = callStatic(F, "get_modified_time", path)
            if okT and type(t) == "number" and t > 0 then modtime = t end
            return { size = size, modtime = modtime, type = "file" }
        end

        local b = bridgeFn("fileInfo")
        if b then
            local ok, info = pcall(b, path)
            if ok then return info end
        end
        return nil
    end

    --- 读整个文件（二进制安全）
    -- @param filename string
    -- @return string|nil
    function M.read(filename)
        if type(filename) ~= "string" or filename == "" then return nil end
        local path = resolvePath(filename)

        local F = fa()
        if F ~= nil then
            local fobj = godotOpen(path, READ_FLAGS())
            if fobj == nil then return nil end
            local out = nil
            local okLen, len = pcall(function() return fobj:get_length() end)
            if okLen and type(len) == "number" and len > 0 then
                local okBuf, pba = pcall(function() return fobj:get_buffer(len) end)
                if okBuf and pba ~= nil and arraySize(pba) == len
                    and Bridge and type(Bridge.fromPBA) == "function" then
                    local okS, s = pcall(Bridge.fromPBA, pba)
                    if okS and type(s) == "string" then out = s end
                end
            elseif okLen and len == 0 then
                out = ""
            end
            pcall(function() fobj:close() end)
            return out
        end

        local b = bridgeFn("fileRead")
        if b then
            local ok, data = pcall(b, path)
            if ok then return data end
        end
        return nil
    end

    --- 写文件
    --
    -- 模式语义（与 io 对齐）：
    --   "w"/"wb"  截断写（默认）
    --   "a"/"ab"  追加写（Godot 的 WRITE flag 会截断，所以走 READ_WRITE + seek_end）
    --
    -- 父目录不存在时**自动补建**再重试一次：调用方（存档、MOD 写盘、日志）
    -- 通常只传路径，不该被迫先 createDirectory；而「目录不存在」与「只读挂载」
    -- 在 FileAccess 这一层无法区分，多试一次成本极低。
    -- @param filename string
    -- @param content string
    -- @param mode string|nil
    -- @return boolean
    function M.write(filename, content, mode)
        if type(filename) ~= "string" or filename == "" then return false end
        if content == nil then content = "" end
        mode = mode or "w"
        local path = resolvePath(filename)

        local F = fa()
        if F ~= nil then
            local flags, append = flagsFor(mode)

            local fobj = godotOpen(path, flags)
            if fobj == nil then
                local parent = path:match("^(.*)/[^/]+$")
                if parent ~= nil and parent ~= "" then
                    M.createDirectory(parent)
                    fobj = godotOpen(path, flags)
                end
            end
            if fobj == nil then
                log("file.write: 打开失败（只读挂载或目录不可建）: " .. path)
                return false
            end

            if append then
                pcall(function() fobj:seek_end() end)
            end

            local okP, pba = pcall(Bridge.toPBA, content)
            if not okP or pba == nil then
                pcall(function() fobj:close() end)
                return false
            end
            local ok = pcall(function() fobj:store_buffer(pba) end)
            pcall(function() fobj:flush() end)
            pcall(function() fobj:close() end)
            return ok
        end

        local b = bridgeFn("fileWrite")
        if b then
            -- 离线测试兜底：假 Bridge 自己负责建目录
            local ok, r = pcall(b, path, content, mode)
            return ok and r ~= false
        end
        return false
    end

    --- 删除文件
    -- @param filename string
    -- @return boolean
    function M.remove(filename)
        if type(filename) ~= "string" or filename == "" then return false end
        local path = resolvePath(filename)

        local D = dirAccess()
        if D ~= nil then
            local ok, err = callStatic(D, "remove_absolute", path)
            if ok then
                -- Godot 的 remove_absolute 返回 Error 枚举（0 = OK）
                if type(err) == "number" then return err == 0 end
                return true
            end
            return false
        end

        local b = bridgeFn("fileRemove")
        if b then
            local ok, r = pcall(b, path)
            return ok and r ~= false
        end
        return false
    end

    -- ---------------------------------------------------------------------------
    -- 目录
    -- ---------------------------------------------------------------------------

    --- 创建目录（含中间层级）
    -- @param dirpath string
    -- @return boolean
    function M.createDirectory(dirpath)
        if type(dirpath) ~= "string" or dirpath == "" then return false end
        local path = resolvePath(dirpath)

        local D = dirAccess()
        if D ~= nil then
            -- 已存在也算成功（与原版 mkdir -p 语义一致）
            local okExist, isDir = callStatic(D, "dir_exists_absolute", path)
            if okExist and isDir == true then return true end
            local ok, err = callStatic(D, "make_dir_recursive_absolute", path)
            if ok and err ~= nil then
                -- Godot 返回 Error 枚举：0 = OK
                if type(err) == "number" then return err == 0 end
                return true
            end
            return false
        end

        local b = bridgeFn("makeDir")
        if b then
            -- 已存在也算成功（与 Godot 分支、原版 mkdir -p 语义一致）。
            -- 离线测试的假 makeDir 往往直接返回底层 mkdir 的结果，目录已存在时会
            -- 报失败 —— 这不是契约语义，所以这里统一先探测。
            if M.directoryExists(path) then return true end
            local ok, r = pcall(b, path)
            return ok and r ~= false
        end
        return false
    end

    --- 目录是否存在（必须与文件存在区分：MOD 音效回退依赖它）
    -- @param dirpath string
    -- @return boolean
    function M.directoryExists(dirpath)
        if type(dirpath) ~= "string" or dirpath == "" then return false end
        local path = resolvePath(dirpath)

        local D = dirAccess()
        if D ~= nil then
            local ok, isDir = callStatic(D, "dir_exists_absolute", path)
            return ok and isDir == true
        end

        local b = bridgeFn("dirExists")
        if b then
            local ok, v = pcall(b, path)
            return ok and v == true
        end
        return false
    end

    --- 列出目录条目名（文件 + 目录混排，仅名字不含路径，不含 "." / ".."）
    --
    -- 契约没有区分文件与目录 —— 与 LÖVE 的 getDirectoryItems
    -- 行为一致（basis：framework/mod_data.lua 的 listDir 靠 pattern 过滤文件名）。
    -- 目录不存在 / 无法枚举时返回空表（不是 nil，便于 ipairs）。
    --
    -- **content:// 特殊**：Godot 的 DirAccess 只有「打开文件」支持 SAF，
    -- 目录枚举没有实现（实测 `DirAccess.open("content://...")` 恒返回 null，
    -- `dir_exists_absolute` 也恒 false —— 见 README「MOD 目录」的实测记录）。
    -- 所以 SAF 根无法枚举，这里如实返回空表并记一条日志，
    -- 由 framework/mod_dir.lua 用「玩家选过的 slug 记录」兜底。
    -- @param dirpath string
    -- @return table 名字数组
    function M.listDirectory(dirpath)
        local names = {}
        if type(dirpath) ~= "string" or dirpath == "" then return names end
        local path = resolvePath(dirpath)

        if path:sub(1, 10) == "content://" then
            log("listDirectory: content:// 无法枚举（Godot DirAccess 不支持 SAF 目录）: " .. path)
            return names
        end

        local D = dirAccess()
        if D ~= nil then
            -- DirAccess:open 是静态方法
            local okOpen, dir = callStatic(D, "open", path)
            if not okOpen or dir == nil then
                return names
            end
            local okF, files = pcall(function() return dir:get_files() end)
            if okF and files ~= nil then
                for i = 0, arraySize(files) - 1 do
                    local n = arrayGet(files, i)
                    if type(n) == "string" and n ~= "" and n ~= "." and n ~= ".." then
                        names[#names + 1] = n
                    end
                end
            end
            local okD, dirs = pcall(function() return dir:get_directories() end)
            if okD and dirs ~= nil then
                for i = 0, arraySize(dirs) - 1 do
                    local n = arrayGet(dirs, i)
                    if type(n) == "string" and n ~= "" and n ~= "." and n ~= ".." then
                        names[#names + 1] = n
                    end
                end
            end
            return names
        end

        local b = bridgeFn("listDir")
        if b then
            local ok, list = pcall(b, path)
            if ok and type(list) == "table" then return list end
        end
        return names
    end

    -- ---------------------------------------------------------------------------
    -- 目录选择（MOD 根目录）
    -- ---------------------------------------------------------------------------
    --
    -- 契约层没有「选目录」这个能力（engine_api.lua 里没有），但 framework 的
    -- framework/mod_dir.lua 需要它 —— 于是作为**扩展能力**挂在这里：
    -- 引擎不支持时该函数不存在，ModDir.pick() 会明确返回 unsupported，
    -- 不会静默失败（这比返回空路径安全得多）。
    --
    -- 两个平台两条路，理由都不只是「好看」：
    --
    --   Android → DisplayServer:file_dialog_show(OPEN_DIR)
    --     这是 Godot 4.4+ 内建的 SAF 入口（Java 层走 ACTION_OPEN_DOCUMENT_TREE），
    --     返回 **树 URI**，不是文件系统路径。实测（MI MAX 2 / API 25）：
    --       file_dialog_show 返回 0(OK)，系统拉起 com.android.documentsui，
    --       选中后回调给 `content://<authority>/tree/<百分号编码的 document id>`。
    --     拿到 URI 之后 FileAccess 用 `树URI#相对路径` 读写（实测可读可写），
    --     但 DirAccess **无法枚举** content://（实测恒 null）—— 见 listDirectory。
    --
    --   桌面 → 内置 FileDialog（Godot 自己的 UI，不是系统原生）
    --     为什么不也用 file_dialog_show：Windows/Linux 的原生对话框
    --     （FEATURE_NATIVE_DIALOG_FILE=true）对 `_draw` 全屏立即模式游戏会
    --     遮住画面且无法自定义主题；内置 FileDialog 是场景内嵌窗口，
    --     与我们的渲染/输入栈一致（实测 add_child + popup 正常）。
    --
    -- 回调契约：cb(ok: boolean, path: string|nil, err: string|nil)
    --   · 取消时 ok=false、err="cancelled"
    --   · 平台不支持时 ok=false、err="unsupported"，**且本函数返回 false**

    -- 同时只允许一个选择器（否则两次 popup 会互相抢回调）
    local pendingDirPick = nil

    --- 取回调地址（lua-gdextension 0.8.1+ 的 `Callable(function)`）
    -- @return userdata|nil
    local function makeCallable(fn)
        local C = Bridge.global("Callable")
        if C == nil then return nil end
        local ok, c = pcall(function() return C(fn) end)
        if ok then return c end
        return nil
    end

    --- 取 OS 名（判平台用；取不到时按桌面处理）
    local function osName()
        local OS = Bridge.global("OS")
        if OS == nil then return "" end
        local ok, n = pcall(function() return OS:get_name() end)
        if ok and type(n) == "string" then return n end
        return ""
    end

    --- 拉起系统/内置目录选择器（**扩展能力**，不是 97 契约之一）
    -- @param cb function cb(ok, path, err)
    -- @return boolean 是否成功发起
    function M.pickDirectory(cb)
        if type(cb) ~= "function" then cb = function() end end
        if pendingDirPick ~= nil then
            log("pickDirectory: 已有选择器在等待结果，忽略重复调用")
            return false
        end

        local function finish(ok, path, err)
            local f = pendingDirPick
            pendingDirPick = nil
            if f ~= nil then pcall(f, ok, path, err) end
        end

        -- ① Android：SAF（返回 content:// 树 URI）
        if osName() == "Android" then
            local DS = Bridge.global("DisplayServer")
            local PSA = Bridge.global("PackedStringArray")
            if DS == nil or PSA == nil then
                log("pickDirectory: 缺 DisplayServer/PackedStringArray，无法拉起 SAF")
                cb(false, nil, "unsupported")
                return false
            end
            local okPsa, psa = pcall(function() return PSA() end)
            if not okPsa or psa == nil then
                log("pickDirectory: PackedStringArray 构造失败")
                cb(false, nil, "unsupported")
                return false
            end
            -- filters 传空：OPEN_DIR 模式 Android 端不接受 MIME 过滤
            local callable = makeCallable(function(okSel, paths, _filterIndex)
                if okSel ~= true or paths == nil then
                    finish(false, nil, "cancelled")
                    return
                end
                local first = nil
                local okGet, n = pcall(function() return paths:size() end)
                if okGet and type(n) == "number" and n > 0 then
                    local okAt, v = pcall(function() return paths[0] end)
                    if okAt then first = v end
                end
                if type(first) ~= "string" or first == "" then
                    finish(false, nil, "empty")
                    return
                end
                finish(true, first, nil)
            end)
            if callable == nil then
                log("pickDirectory: Callable 构造失败（lua-gdextension < 0.8.1？）")
                cb(false, nil, "unsupported")
                return false
            end

            -- 初始目录用 Documents（Android 上必有；shared=true）
            local startDir = ""
            local OS = Bridge.global("OS")
            if OS ~= nil then
                local okDir, d = pcall(function() return OS:get_system_dir(OS.SYSTEM_DIR_DOCUMENTS) end)
                if okDir and type(d) == "string" then startDir = d end
            end

            pendingDirPick = cb
            local mode = DS.FILE_DIALOG_MODE_OPEN_DIR or 2
            local okShow, err = pcall(function()
                return DS:file_dialog_show("选择 MOD 目录", startDir, "", false, mode, psa, callable)
            end)
            if not okShow or (type(err) == "number" and err ~= 0) then
                log("pickDirectory: SAF 拉起失败: " .. tostring(err))
                finish(false, nil, "show-failed")
                return false
            end
            return true
        end

        -- ② 桌面：内置 FileDialog（Godot 自己的 UI）
        local FD = Bridge.global("FileDialog")
        local node = nil
        local okNode, n = pcall(function() return Bridge.node() end)
        if okNode then node = n end
        if FD == nil or node == nil then
            log("pickDirectory: 缺 FileDialog 或宿主节点，无法选目录")
            cb(false, nil, "unsupported")
            return false
        end

        local okNew, dlg = pcall(function() return FD:new() end)
        if not okNew or dlg == nil then
            log("pickDirectory: FileDialog 构造失败")
            cb(false, nil, "unsupported")
            return false
        end

        local function dispose()
            pcall(function() dlg:queue_free() end)
        end

        pcall(function() node:add_child(dlg) end)
        -- FILE_MODE_OPEN_DIR = 2，ACCESS_FILESYSTEM = 2（Godot 4 的枚举值）
        pcall(function() dlg:set_file_mode(2) end)
        pcall(function() dlg:set_access(2) end)
        -- **显式关掉系统原生对话框**：内置 UI 才能保证与立即模式渲染共存
        pcall(function() dlg:set_use_native_dialog(false) end)
        pcall(function() dlg:set_title("选择 MOD 目录") end)
        -- 尺寸给足：MOD 目录里通常一串英文 slug，窗口太窄看不全
        local V2 = Bridge.global("Vector2")
        if V2 ~= nil then
            pcall(function() dlg:set_size(V2(900, 600)) end)
        end

        local okSel, selCb = pcall(function() return makeCallable(function(path)
            dispose()
            if type(path) ~= "string" or path == "" then
                finish(false, nil, "empty")
                return
            end
            finish(true, path, nil)
        end) end)
        local okCan, canCb = pcall(function() return makeCallable(function()
            dispose()
            finish(false, nil, "cancelled")
        end) end)
        if not okSel or selCb == nil then
            log("pickDirectory: dir_selected 的 Callable 构造失败")
            dispose()
            cb(false, nil, "unsupported")
            return false
        end
        pcall(function() dlg:connect("dir_selected", selCb) end)
        if okCan and canCb ~= nil then
            pcall(function() dlg:connect("canceled", canCb) end)
        end

        pendingDirPick = cb
        local okPop, err = pcall(function() dlg:popup_centered_ratio(0.75) end)
        if not okPop then
            log("pickDirectory: FileDialog popup 失败: " .. tostring(err))
            dispose()
            finish(false, nil, "show-failed")
            return false
        end
        return true
    end

    -- ---------------------------------------------------------------------------
    -- MOD 默认根目录（平台相关）
    -- ---------------------------------------------------------------------------
    --
    -- 为什么要引擎给这个答案：**只有引擎知道平台**（framework 层禁止直接问
    -- 平台，只能走 EngineAPI）。而「默认 MOD 放哪」在桌面与 Android 上答案不同：
    --
    --   桌面   → "mods/"（→ user://mods/，与改造前逐字节一致）
    --   Android → /storage/emulated/0/Android/data/<pkg>/files/mods/
    --
    -- Android 为什么不用 user://mods：
    --   user:// 是 `/data/data/<pkg>/files`，**普通玩家根本进不去**（要 root）。
    --   实测（MI MAX 2 / API 25）能「玩家放得进去 + 程序能枚举 + 能读写」的
    --   只有应用专属外部目录（`OS.get_system_dir(..., false)` 的上级）：
    --     PROBE|abspath .../files/mods dir_exists=true
    --     PROBE|write .../files/mods/probe.txt: OK readback=probe-saf-ok
    --     PROBE|list  .../files/mods: OK count=1 items=["probe.txt"]
    --   而共享存储 `/storage/emulated/0` 在 API 25 上「能判存在但枚举 0 条、
    --   FileAccess 读写都 File not found」—— 不能当默认。
    --
    -- 该函数是**扩展能力**（不在 97 契约里）：不存在时 framework/mod_dir 回落
    -- "mods/"，所以纯 Lua 测试与 LÖVE 引擎完全不受影响。
    --
    -- @return string 带结尾 "/" 的默认 MOD 根（相对或绝对）
    function M.defaultModsRoot()
        if osName() ~= "Android" then
            return "mods/"
        end
        local OS = Bridge.global("OS")
        if OS == nil then return "mods/" end
        -- shared_storage=false → 应用专属外部目录（.../files）
        local ok, base = pcall(function()
            return OS:get_system_dir(OS.SYSTEM_DIR_DOCUMENTS, false)
        end)
        if not ok or type(base) ~= "string" or base == "" then
            log("defaultModsRoot: 取不到应用专属外部目录，回落 user://mods")
            return "mods/"
        end
        -- base 形如 .../files/Documents → 取上一级 .../files
        local parent = base:gsub("/+$", ""):match("^(.*)/[^/]+$")
        if parent == nil or parent == "" then
            return "mods/"
        end
        local root = parent .. "/mods/"
        -- 首次访问时建目录：玩家 adb push 之前目录就得存在，
        -- 否则「文件管理器里看不到这个文件夹」会让人以为放错了地方。
        pcall(function() M.createDirectory(root) end)
        return root
    end

    -- ---------------------------------------------------------------------------
    -- 逐行迭代
    -- ---------------------------------------------------------------------------

    --- 返回逐行迭代器（`for line in file.lines(path) do`）
    --
    -- 实现说明：打开句柄 → 每次读一行 → EOF 时关闭。调用方不 close（io.lines 语义）。
    -- 读不到文件时返回空迭代器（不报错，原实现也是这么降级的）。
    -- @param filename string
    -- @return function iterator
    function M.lines(filename)
        if type(filename) ~= "string" or filename == "" then
            return function() return nil end
        end
        local h = M.open(filename, "r")
        if h == nil then
            return function() return nil end
        end
        local done = false
        return function()
            if done then return nil end
            local line = h:read("*line")
            if line == nil then
                done = true
                h:close()
                return nil
            end
            return line
        end
    end

    return M
end

if type(A) == "table" then
    return build(A, B)
end

-- 约定 B：返回可调用表，engine_godot 的 `(...)(Bridge, shared)` 会触发 build
return setmetatable({}, {
    __call = function(_, bridge, shared)
        return build(bridge, shared)
    end,
})
