-- mod_dir.lua
-- MOD 根目录的**纯逻辑**层：取/设/列/解析（零引擎依赖）
--
-- 为什么要有这一层
-- ----------------
-- 在此之前 MOD 根目录是 `ModData.MODS_DIR = "mods/"` 这个**常量**，写死在
-- mod_data.lua 里。桌面版能跑，因为 `mods/` 经 EngineAPI.file 解析成
-- `user://mods/`；但 Android 上玩家根本无法访问 app 私有目录，
-- 「不内置 MOD、让玩家自己选 MOD 目录」这个需求无从实现。
--
-- 分层（与 settings / settings_store 同一套思路）：
--
--   ModDir（本文件）        路径规范化 / slug 枚举 / 解析   ← 零 IO、零引擎
--      ▼ 只调 EngineAPI.file
--   EngineAPI.file          exists / listDirectory / parses
--      ▼
--   engine-godot/impl/file.lua  （user:// / res:// / 绝对路径 / content:// 透传）
--
-- 直接依赖 `rawget(_G, "EngineAPI")` 而不是 require：
--   framework 层不允许 require 引擎实现（会成环），也需要能在纯 Lua 单测里
--   用注入的假 file 表跑。所以 IO 一律走 `ModDir.io()`，测试用
--   `ModDir.setIo(...)` 换掉。
--
-- 支持的根目录形态（三种都能工作，玩家按平台各取所需）：
--   ① ""（默认）           → "mods/"，经引擎解析到 user://mods/（桌面/Android 都行）
--   ② 绝对路径             → "/storage/emulated/0/Android/data/<pkg>/files/mods"
--   ③ content:// 树 URI     → Android SAF 选出来的目录（见 README「MOD 目录」）
--
-- ③ 的关键限制（实测，不是猜）：Godot 的 DirAccess **不支持 content://**，
-- 所以 SAF 根目录**无法枚举子目录**。于是约定：
--   · 玩家在 Android 上选的是**某个 MOD 目录本身**（不是它们的父目录）；
--   · 本模块从 URI 末段反推 slug，把根改写成「父目录 URI」并把 slug 记进
--     `mod.root.slugs`（settings 持久化），列表就由这份 hint 提供。
--   · 文件读写走 `父URI#slug/相对路径`（实测 FileAccess 支持该形态，读写皆可）。

local ModDir = {}

-- 设置键（由 ModDir.define() 声明；Settings 不可用时本模块退化为「仅内存」）
ModDir.SETTINGS_KEY = "mod.root"
ModDir.SLUGS_KEY = "mod.slugs"

-- 兜底默认根：未设置时与改造前**逐字节一致**（零回归）
--
-- 注意这只是**兜底**：真正的默认值由引擎给（`EngineAPI.file.defaultModsRoot`），
-- 因为只有引擎知道平台 —— 桌面该用 `mods/`（→ user://mods/），
-- Android 该用应用专属外部目录（user:// 玩家根本进不去）。见 ModDir.defaultRoot。
ModDir.DEFAULT_ROOT = "mods/"

-- ============================================================
-- IO 适配（可在测试中替换）
-- ============================================================

local ioOverride = nil   -- 测试注入的假 IO 表

--- 取文件系统原语
--
-- 优先序：测试注入 → EngineAPI.file（需具备 exists / listDirectory）。
-- 返回 nil 表示「完全没有 IO 能力」，调用方必须当成「什么都读不到」。
-- @return table|nil
function ModDir.io()
    if ioOverride then return ioOverride end
    local api = rawget(_G, "EngineAPI")
    if type(api) == "table" and type(api.file) == "table" then
        local f = api.file
        if type(f.exists) == "function" then return f end
    end
    return nil
end

--- 注入/清除 IO 实现（测试专用）
-- @param impl table|nil
function ModDir.setIo(impl)
    ioOverride = impl
end

-- 日志：走 EngineAPI.debug.log，没有就静默（纯逻辑层不该 print 刷屏）
local function log(msg)
    local api = rawget(_G, "EngineAPI")
    if type(api) == "table" and type(api.debug) == "table"
        and type(api.debug.log) == "function" then
        pcall(api.debug.log, "[ModDir] " .. tostring(msg))
    end
end

-- ============================================================
-- 路径规范化
-- ============================================================

--- 是否 content:// 树 URI（SAF）
-- @param p any
-- @return boolean
function ModDir.isUri(p)
    return type(p) == "string" and p:sub(1, 10) == "content://"
end

--- 是否是「根」的绝对形态（URI 或 / 开头或盘符）
-- @param p string|nil
-- @return boolean
function ModDir.isAbsolute(p)
    if type(p) ~= "string" or p == "" then return false end
    if ModDir.isUri(p) then return true end
    if p:sub(1, 1) == "/" then return true end
    if p:match("^%a:/") then return true end
    return false
end

-- 拆出 URI 的「方案 + 前缀」，剩下的部分才可以安全地折叠斜杠。
-- 为什么必须拆：`content://` / `user://` 本身含 `//`，无脑 gsub("/+","/")
-- 会把 `content://` 变成 `content:/`，接口当场失效。
local function splitScheme(s)
    local scheme = s:match("^([%a][%w+.-]*://)")
    if scheme then
        return scheme, s:sub(#scheme + 1)
    end
    return "", s
end

--- 规范化根目录
--
-- 做四件事（都是实测踩过的）：
--   ① 反斜杠 → 正斜杠（Windows 版 FileDialog 返回的是 `E:\game\mods`）
--   ② 去掉 "./" 前缀与结尾多余的 "/"
--   ③ 折叠重复斜杠，但**保留 scheme 的 "//"**（见 splitScheme）
--   ④ 空串/null → 默认根 `mods/`
--
-- 注意返回**带结尾斜杠**：所有调用点都按 `<root><slug>/<rel>` 拼接，
-- 结尾斜杠缺失会造成 `modsmingdong/...` 这种静默错路径。
--
-- @param p string|nil
-- @return string 带结尾 "/" 的根目录
function ModDir.normalize(p)
    if type(p) ~= "string" then return ModDir.DEFAULT_ROOT end
    local s = p:gsub("\\", "/")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    s = s:gsub("^%./", "")
    if s == "" then return ModDir.DEFAULT_ROOT end

    local scheme, rest = splitScheme(s)
    -- 折叠重复斜杠（只动 scheme 之后的部分）
    rest = rest:gsub("//+", "/")
    -- 去尾斜杠，后面统一补一个
    rest = rest:gsub("/+$", "")
    if rest == "" and scheme == "" then return ModDir.DEFAULT_ROOT end
    s = scheme .. rest
    -- scheme 单独成根（"user://"）时不能补成 "user:///"：Godot 不认
    if rest == "" then return s end
    return s .. "/"
end

--- 去掉结尾斜杠（需要拼文件名时用）
-- @param p string|nil
-- @return string
function ModDir.trim(p)
    local s = ModDir.normalize(p)
    if ModDir.isUri(s) or s:match("^%a[%w+.-]*://$") then return s end
    return (s:gsub("/+$", ""))
end

-- ============================================================
-- URI ⇄ slug（Android SAF 的核心换算）
-- ============================================================
--
-- SAF 选目录返回的是树 URI：
--   content://com.android.externalstorage.documents/tree/primary%3AJYMODS%2Fmingdong
-- `/tree/` 后面那段是**百分号编码**的 document id（`primary:JYMODS/mingdong`）。
-- 玩家选的是「MOD 目录本身」，所以：
--   · slug        = document id 的最后一段（"mingdong"）
--   · 父树 URI    = 同一个 authority + "/tree/" + 编码后的父 document id
-- 之后所有文件访问都写 `父URI#slug/相对路径`（实测 Godot FileAccess 认这个形态）。

-- 百分号解码（只处理 SAF 会用到的字符，够用且不引入依赖）
local function uriDecode(s)
    return (s:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

-- 百分号编码：只保留 RFC3986 的 unreserved，其余全部 %XX。
-- 为什么不用「只编 : 和 /」：document id 里可能出现中文（玩家自己起的目录名），
-- 不编码会让 URI 变成非法字符序列，FileAccess 直接打开失败。
local function uriEncode(s)
    return (s:gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

ModDir._uriDecode = uriDecode
ModDir._uriEncode = uriEncode

--- 从 SAF 树 URI 里取出 document id（已解码）
-- @param uri string
-- @return string|nil 例如 "primary:JYMODS/mingdong"
function ModDir.uriDocumentId(uri)
    if not ModDir.isUri(uri) then return nil end
    local enc = uri:match("/tree/([^/?#]+)")
    if not enc then return nil end
    return uriDecode(enc)
end

--- 从 SAF 树 URI 反推具体目录名（玩家选中的那一层）
--
-- document id 形如 `primary:JYMODS/mingdong`，冒号前是**卷名**（primary / home /
-- 或 SD 卡的 UUID），不属于目录名，所以要剥掉 —— 否则菜单里会显示
-- `primary:JYMODS` 这种对玩家毫无意义的东西。
--
-- @param uri string
-- @return string|nil
function ModDir.uriLeaf(uri)
    local doc = ModDir.uriDocumentId(uri)
    if not doc then return nil end
    local leaf = doc:match("([^/]+)$")
    if not leaf then return nil end
    -- 只有「整串只有一个冒号且冒号前没有斜杠」时才是卷名前缀
    local vol, rest = leaf:match("^([^:]+):(.+)$")
    if vol and rest and rest ~= "" then return rest end
    return leaf
end

--- 把 SAF URI 拆成「父根 URI + slug」
--
-- 玩家选 `.../tree/primary%3AJYMODS%2Fmingdong` 时得到
--   root = ".../tree/primary%3AJYMODS"，slug = "mingdong"
-- 已经指向卷根（`primary:` 后面没有层级）时返回 nil（那不是某个 MOD）。
--
-- @param uri string
-- @return string|nil root, string|nil slug
function ModDir.splitUri(uri)
    if not ModDir.isUri(uri) then return nil, nil end
    local doc = ModDir.uriDocumentId(uri)
    if not doc then return nil, nil end
    local head, leaf = doc:match("^(.-)/([^/]+)$")
    if not head or head == "" or leaf == nil or leaf == "" then
        return nil, nil
    end
    local prefix = uri:match("^(content://[^/]+/tree/)")
    if not prefix then return nil, nil end
    return prefix .. uriEncode(head), leaf
end

-- ============================================================
-- slug 合法性 / 枚举
-- ============================================================

--- 是否是合法 slug（目录名）
--
-- 拒绝条件都是「会破坏路径拼接或指向奇怪位置」的：
--   · 空 / 含分隔符（会逃出根目录）
--   · "." / ".."（同上）
--   · 以 "." 开头（隐藏目录不是 MOD）
-- @param slug any
-- @return boolean
function ModDir.isValidSlug(slug)
    if type(slug) ~= "string" or slug == "" then return false end
    if slug == "." or slug == ".." then return false end
    if slug:find("/", 1, true) or slug:find("\\", 1, true) then return false end
    if slug:sub(1, 1) == "." then return false end
    -- 控制字符（文件名里出现必然是坏数据）
    if slug:find("[%z\1-\31]") then return false end
    return true
end

--- 解析 `<root><slug>/<rel>`
--
-- @param slug string MOD 目录名
-- @param rel string|nil 相对路径（可含子目录）；nil/"" 表示 MOD 根
-- @return string|nil 失败（非法 slug）返回 nil
function ModDir.resolveAt(root, slug, rel)
    if not ModDir.isValidSlug(slug) then
        log("resolve: 非法 slug: " .. tostring(slug))
        return nil
    end
    local base = ModDir.normalize(root)
    local tail = slug
    if type(rel) == "string" and rel ~= "" then
        tail = tail .. "/" .. (rel:gsub("\\", "/"):gsub("^/+", ""))
    end

    -- SAF：根是树 URI，文件访问必须写成 `treeUri#<相对路径>`
    if ModDir.isUri(base) then
        local uri = base:gsub("/+$", "")
        return uri .. "#" .. tail
    end
    return base .. tail
end

--- 解析当前根下的 `<slug>/<rel>`
-- @param slug string
-- @param rel string|nil
-- @return string|nil
function ModDir.resolve(slug, rel)
    return ModDir.resolveAt(ModDir.get(), slug, rel)
end

-- ============================================================
-- 当前根目录（内存 + Settings 持久化）
-- ============================================================

local cached = nil          -- 规范化后的根（nil = 尚未从 Settings 读）
local slugHints = nil       -- SAF 根下已知 slug（数组，保持顺序）
local engineDefaultRoot = nil   -- 引擎给的平台默认根（惰性缓存）

local function settingsModule()
    local ok, S = pcall(require, "framework.settings")
    if ok and type(S) == "table" then return S end
    return nil
end

--- 声明设置键（幂等；Settings 不可用时静默失败）
--
-- 为什么 mod_dir 自己声明而不是让 jymain_adapter 声明：
--   「MOD 根目录」是本模块唯一的状态，键名/默认值/类型放在一起才不会漂移。
--   声明后 Settings.keys() 能枚举到，通用设置界面将来可直接用。
-- @return boolean ok
function ModDir.define()
    local S = settingsModule()
    if not S then return false end
    local ok1 = S.define(ModDir.SETTINGS_KEY, {
        default = "",
        type    = "string",
        label   = "MOD 目录",
    })
    local ok2 = S.define(ModDir.SLUGS_KEY, {
        default = "",
        type    = "string",
        label   = "MOD 目录内的 MOD 列表",
    })
    return (ok1 and ok2) and true or false
end

-- 读 slugs hint（逗号分隔），过滤非法项
local function parseHints(text)
    local out = {}
    if type(text) ~= "string" then return out end
    local seen = {}
    for item in text:gmatch("[^,]+") do
        local s = item:gsub("^%s+", ""):gsub("%s+$", "")
        if ModDir.isValidSlug(s) and not seen[s] then
            seen[s] = true
            out[#out + 1] = s
        end
    end
    return out
end

--- 引擎给的平台默认根（不存在该能力时回落 `mods/`）
--
-- 为什么问引擎而不是在这里判平台：
--   framework 层不允许直接问平台（那会让它依赖具体引擎），平台名只有一个
--   来源：EngineAPI。engine-godot 提供 `file.defaultModsRoot`（扩展能力），
--   LÖVE / MUD / 纯 Lua 没有这个函数 → 回落 `mods/`，行为与改造前一致。
--
-- @return string 带结尾 "/"
function ModDir.defaultRoot()
    if engineDefaultRoot == nil then
        local api = rawget(_G, "EngineAPI")
        local f = type(api) == "table" and api.file or nil
        if type(f) == "table" and type(f.defaultModsRoot) == "function" then
            local ok, v = pcall(f.defaultModsRoot)
            if ok and type(v) == "string" and v ~= "" then
                engineDefaultRoot = ModDir.normalize(v)
            else
                engineDefaultRoot = ModDir.DEFAULT_ROOT
            end
        else
            engineDefaultRoot = ModDir.DEFAULT_ROOT
        end
    end
    return engineDefaultRoot
end

-- 是否已从 settings.ini 回填过
--
-- **为什么需要它**：Settings.load() 只会给**已声明**的键赋值（它遍历 schema）。
-- 而 ModDir.define() 的调用时机在 jymain_adapter 的 Settings.load 之后
-- （boot 链里 mod_dir 是被 ModData 惰性 require 的），所以那一刻 settings.ini
-- 里的 [mod] root= 根本没进 user 层 —— 表现是「选了目录，重启又回到默认」。
--
-- 修法不能是「改 jymain_adapter 的启动顺序」（那文件不在本 change 的范围内），
-- 而是本模块自己补一次回填：首次访问时读一次 store 的 [mod] 段。
-- Settings._readSections() 是它的公开辅助（见 settings.lua），只读不写。
local hydrated = false

--- 首次访问时把 settings.ini 的 [mod] 段回填进 user 层（幂等）
--
-- 只在「本会话还没写过值」时回填，避免覆盖玩家刚做的选择。
local function hydrate()
    if hydrated then return end
    hydrated = true
    local S = settingsModule()
    if not S or type(S._readSections) ~= "function" then return end
    local okS, sections = pcall(S._readSections)
    if not okS or type(sections) ~= "table" then return end
    local kv = sections["mod"]
    if type(kv) ~= "table" then return end
    -- 键名在 INI 里是小写（settings_store 解析时统一 lower）
    local root = kv["root"]
    if type(root) == "string" and root ~= "" and S.get(ModDir.SETTINGS_KEY) == "" then
        pcall(S.set, ModDir.SETTINGS_KEY, root)
    end
    local slugs = kv["slugs"]
    if type(slugs) == "string" and slugs ~= "" and S.get(ModDir.SLUGS_KEY) == "" then
        pcall(S.set, ModDir.SLUGS_KEY, slugs)
    end
end

--- 取当前 MOD 根目录（带结尾 "/"）
--
-- 未设置时返回**引擎给的平台默认根** —— 桌面是 `mods/`（与改造前完全一致），
-- Android 是应用专属外部目录（玩家能放文件进去）。
-- @return string
function ModDir.get()
    if cached ~= nil then return cached end
    local S = settingsModule()
    if S then
        -- 声明 + 回填：两者都幂等，放在这里保证「无论谁先访问」都成立
        pcall(ModDir.define)
        hydrate()
    end
    local raw = ""
    if S then
        local ok, v = pcall(S.get, ModDir.SETTINGS_KEY)
        if ok and type(v) == "string" then raw = v end
    end
    if raw == "" then
        -- 未设置 ≠ 空根：交给引擎定平台默认值
        cached = ModDir.defaultRoot()
    else
        cached = ModDir.normalize(raw)
    end
    return cached
end

--- 取「玩家显式设置过」的原始值（未设置返回 ""）
-- @return string
function ModDir.rawGet()
    local S = settingsModule()
    if S then
        local ok, v = pcall(S.get, ModDir.SETTINGS_KEY)
        if ok and type(v) == "string" then return v end
    end
    return ""
end

--- 设置 MOD 根目录并持久化
--
-- @param path string|nil nil/"" 表示恢复默认根
-- @return boolean ok, string root
function ModDir.set(path)
    local root = ModDir.normalize(path)
    cached = root
    hydrated = true      -- 本会话已由玩家决定，禁止再用文件里的旧值覆盖
    -- "" 表示默认根：Settings 里也存 ""，方便「恢复默认」时回读一致
    local stored = (root == ModDir.DEFAULT_ROOT) and "" or root
    local S = settingsModule()
    if S then
        pcall(S.set, ModDir.SETTINGS_KEY, stored)
        -- 根变了，旧根下的 slug hint 必须清掉（否则列表里会出现别的根里的 MOD）
        slugHints = nil
        pcall(S.set, ModDir.SLUGS_KEY, "")
        local okSave, err = pcall(function()
            local ok = S.save()
            return ok
        end)
        if not okSave then
            log("set: Settings.save 抛错（仅本会话生效）: " .. tostring(err))
        end
    end
    log(string.format("set: root=%s", root))
    return true, root
end

--- 当前根是否是 Android SAF 树 URI
-- @return boolean
function ModDir.isUriRoot()
    return ModDir.isUri(ModDir.get())
end

--- 当前根目录的「末段名」，给菜单显示用
--
-- 为什么不直接显示完整根：菜单一行放不下 `/storage/emulated/0/Android/data/
-- com.wangmuy.jygame/files/mods/`（70 字符），整行会被挤成两行，
-- 菜单布局按定长算的会错位。末段足够区分「默认 mods」与「玩家选的目录」。
--
-- @return string
function ModDir.rootLabel()
    local root = ModDir.get()
    if ModDir.isUri(root) then
        -- SAF 树 URI：末段是百分号编码的 document id
        local leaf = ModDir.uriLeaf(root)
        if leaf and leaf ~= "" then return leaf end
        return "SAF"
    end
    local trimmed = root:gsub("/+$", "")
    if trimmed == "" then return root end
    local leaf = trimmed:match("([^/]+)$")
    if leaf == nil or leaf == "" then return trimmed end
    -- 相对根 "mods" 显示 "mods"；Windows 盘符根 "E:" 不做特殊处理
    return leaf
end

-- ============================================================
-- 枚举
-- ============================================================

-- 读 slug hints（惰性；只对 URI 根有意义）
local function hints()
    if slugHints ~= nil then return slugHints end
    hydrate()
    local S = settingsModule()
    if not S then
        slugHints = {}
        return slugHints
    end
    local ok, v = pcall(S.get, ModDir.SLUGS_KEY)
    slugHints = parseHints(ok and v or "")
    return slugHints
end

--- 记一个 slug 到 hint 表（Android SAF 选完目录后调用）
-- @param slug string
-- @return boolean 是否新增
function ModDir.addSlug(slug)
    if not ModDir.isValidSlug(slug) then return false end
    local list = hints()
    for _, s in ipairs(list) do
        if s == slug then return false end
    end
    list[#list + 1] = slug
    local S = settingsModule()
    if S then
        pcall(S.set, ModDir.SLUGS_KEY, table.concat(list, ","))
        pcall(function() S.save() end)
    end
    return true
end

--- 清空 slug hints
function ModDir.clearSlugs()
    slugHints = {}
    local S = settingsModule()
    if S then
        pcall(S.set, ModDir.SLUGS_KEY, "")
        pcall(function() S.save() end)
    end
end

--- 判断某个 slug 的 MOD 是否真的存在（有 data/ 目录或 kysmod.ini）
--
-- 为什么两道判据：`kysmod.ini` 是 MOD 的权威标记（mod_data 的 LoadIni 认它）；
-- 但少数 MOD 产物只搬了数据文件、没带 ini，此时 `data/` 目录也算存在。
-- @param slug string
-- @return boolean
function ModDir.exists(slug, root)
    if not ModDir.isValidSlug(slug) then return false end
    local io = ModDir.io()
    if io == nil then return false end

    local iniPath = ModDir.resolveAt(root or ModDir.get(), slug, "data/kysmod.ini")
    if iniPath then
        local ok, r = pcall(io.exists, iniPath)
        if ok and r == true then return true end
    end
    local dataDir = ModDir.resolveAt(root or ModDir.get(), slug, "data")
    if dataDir then
        local ok, r = pcall(io.exists, dataDir)
        if ok and r == true then return true end
    end
    return false
end

-- 把一个目录名数组过滤成合法 slug 并排序
local function finishSlugs(names)
    local out, seen = {}, {}
    for _, n in ipairs(names) do
        if ModDir.isValidSlug(n) and not seen[n] then
            seen[n] = true
            out[#out + 1] = n
        end
    end
    table.sort(out)
    return out
end

--- 列出某个根下的候选 MOD slug（排序后）
--
-- 三种根的处理（都实测过）：
--   ① 相对/绝对路径 → 交给 EngineAPI.file.listDirectory（真实枚举）
--   ② content:// URI → Godot 的 DirAccess 不支持，无法枚举；
--      退化为 `mod.root.slugs` 里的记录（玩家逐个选过的 MOD）
--   ③ 目录不存在 / 空目录 → 空表 + 明确日志（**绝不崩**）
--
-- @param root string|nil 默认取 ModDir.get()
-- @return table slug 数组（可能为空）
function ModDir.list(root)
    local base = ModDir.normalize(root or ModDir.get())
    local io = ModDir.io()
    if io == nil then
        log("list: 无 EngineAPI.file 能力，返回空表")
        return {}
    end

    -- ② SAF 根：先试真实枚举（将来 Godot 支持了就直接生效），再退 hint
    if ModDir.isUri(base) then
        local names = ModDir.listRaw(base)
        if #names > 0 then return finishSlugs(names) end
        local out = {}
        for _, slug in ipairs(hints()) do
            if ModDir.exists(slug, base) then
                out[#out + 1] = slug
            end
        end
        if #out == 0 then
            log("list: SAF 根无法枚举且无 slug 记录: " .. base)
        end
        return finishSlugs(out)
    end

    local names = ModDir.listRaw(base)
    if #names == 0 then
        log("list: 目录为空或不存在: " .. base)
        return {}
    end
    -- 只保留「真有 MOD 内容」的子目录，过滤掉 _audit 之类的工具目录
    local out = {}
    for _, n in ipairs(names) do
        if ModDir.isValidSlug(n) and ModDir.exists(n, base) then
            out[#out + 1] = n
        end
    end
    return finishSlugs(out)
end

--- 只枚举目录名（不做 MOD 有效性过滤）
--
-- 单测与调试用：能看到「目录里有东西但都不像 MOD」这种情况，
-- 否则 list() 的空表无法区分「空目录」与「有目录但没有 MOD」。
-- @param root string|nil
-- @return table 名字数组（原样，已排序）
function ModDir.listRaw(root)
    local base = ModDir.normalize(root or ModDir.get())
    local io = ModDir.io()
    if io == nil then return {} end
    if type(io.listDirectory) ~= "function" then return {} end

    local ok, items = pcall(io.listDirectory, ModDir.trim(base))
    if not ok or type(items) ~= "table" then
        log("listRaw: 枚举失败: " .. base.. " -> " .. tostring(items))
        return {}
    end
    -- 只留目录名。契约的 listDirectory 返回「文件 + 目录混排」，
    -- 这里用 exists(<name>/data) 或 exists(<name>/<name>) 都不可靠，
    -- 所以交给上层 ModDir.exists 判断，本函数只做排序去重。
    local out, seen = {}, {}
    for _, n in ipairs(items) do
        if type(n) == "string" and n ~= "" and n ~= "." and n ~= ".." and not seen[n] then
            seen[n] = true
            out[#out + 1] = n
        end
    end
    table.sort(out)
    return out
end

-- ============================================================
-- 选目录（桌面 FileDialog / Android SAF）
-- ============================================================

--- 拉起系统目录选择器
--
-- 实现委托给引擎：`EngineAPI.file.pickDirectory(cb)`（engine-godot 里用
-- DisplayServer 的系统原生对话框；桌面是资源管理器样式，Android 是 SAF）。
-- 本模块只做「拿到结果后怎么落库」：
--   · 路径形态 → 直接当根目录
--   · SAF 树 URI → 拆成「父根 URI + slug」，把 slug 记进 hint，
--     这样玩家选的是「某个 MOD 目录」也能立即出现在列表里
--
-- 回调签名 `cb(ok: boolean, root: string|nil, err: string|nil, slug: string|nil)`。
-- **一定要检查 ok**：用户取消时 ok=false，此时不得改动已保存的根。
--
-- @param cb function|nil
-- @return boolean 是否成功发起（false = 引擎不支持）
function ModDir.pick(cb)
    cb = cb or function() end
    local api = rawget(_G, "EngineAPI")
    local f = type(api) == "table" and api.file or nil
    if type(f) ~= "table" or type(f.pickDirectory) ~= "function" then
        log("pick: 当前引擎不支持目录选择（EngineAPI.file.pickDirectory 缺失）")
        cb(false, nil, "unsupported")
        return false
    end

    f.pickDirectory(function(ok, path, err)
        if not ok or type(path) ~= "string" or path == "" then
            log("pick: 取消或失败: " .. tostring(err))
            cb(false, nil, err or "cancelled")
            return
        end

        if ModDir.isUri(path) then
            local root, slug = ModDir.splitUri(path)
            if root and slug then
                -- 玩家选的是某个 MOD 目录：根记父目录，slug 记 hint
                ModDir.set(root)
                ModDir.addSlug(slug)
                log(string.format("pick: SAF root=%s slug=%s", root, slug))
                cb(true, root, nil, slug)
                return
            end
            -- 选到了卷根：能读文件但没法枚举，仍然记下来（配合 hint 用）
            ModDir.set(path)
            log("pick: SAF 卷根（无法枚举子目录，需逐个选 MOD 目录）: " .. path)
            cb(true, ModDir.get(), nil, nil)
            return
        end

        ModDir.set(path)
        local n = #ModDir.list()
        log(string.format("pick: root=%s mods=%d", ModDir.get(), n))
        cb(true, ModDir.get(), nil, nil)
    end)
    return true
end

--- 清空本模块的进程内缓存（测试与「恢复默认」用）
function ModDir.reset()
    cached = nil
    slugHints = nil
    ioOverride = nil
    engineDefaultRoot = nil
    hydrated = false
end

return ModDir
