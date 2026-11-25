-- test_mod_dir.lua
-- framework/mod_dir.lua 的单元测试
--
-- 覆盖（change: mod-dir-saf 的 DoD）：
--   · 路径规范化（Windows 反斜杠 / 尾斜杠 / 空值 / URI 的 // 不能被折叠）
--   · SAF 树 URI ⇄ (父根, slug) 的换算
--   · slug 枚举（有 MOD / 空目录 / 目录不存在 / 非法名过滤）
--   · resolve 拼接（相对根 / 绝对根 / URI 根三种形态）
--   · 空根 / 非法路径 / 无 IO 时**不得崩**
--
-- 本模块是纯逻辑（零引擎依赖），IO 通过 ModDir.setIo 注入假实现，
-- 所以这些测试在纯 Lua 5.1 下可跑，不需要 Godot / LÖVE。

local TestHelper = require("tests.test_helper")
local TestModDir = {}

local ModDir = require("framework.mod_dir")

-- ============================================================
-- 测试脚手架
-- ============================================================

--- 造一个假文件系统（只有目录树 + 文件集合，够 mod_dir 用）
--
-- @param dirs table { ["path"] = { "childName", ... } }
-- @param files table { ["path"] = true }
local function fakeIo(dirs, files)
    return {
        exists = function(p)
            if files and files[p] then return true end
            if dirs and dirs[p] ~= nil then return true end
            return false
        end,
        listDirectory = function(p)
            if dirs and dirs[p] ~= nil then return dirs[p] end
            return {}
        end,
    }
end

--- 每个测试前重置：Settings schema/值 + ModDir 缓存
local function reset()
    local Settings = require("framework.settings")
    Settings.reset()
    ModDir.reset()
    ModDir.define()
end

-- ============================================================
-- 路径规范化
-- ============================================================

function TestModDir.testNormalizeRelative()
    TestHelper.assertEquals("mods/", ModDir.normalize(nil), "nil → 默认根")
    TestHelper.assertEquals("mods/", ModDir.normalize(""), "空串 → 默认根")
    TestHelper.assertEquals("mods/", ModDir.normalize("mods"), "缺尾斜杠要补")
    TestHelper.assertEquals("mods/", ModDir.normalize("mods/"), "已有尾斜杠不变")
    TestHelper.assertEquals("mods/", ModDir.normalize("./mods/"), "去 ./ 前缀")
    TestHelper.assertEquals("mods/", ModDir.normalize("  mods  "), "去首尾空白")
end

function TestModDir.testNormalizeAbsolute()
    TestHelper.assertEquals("/sdcard/mods/", ModDir.normalize("/sdcard/mods"),
        "POSIX 绝对路径")
    TestHelper.assertEquals("/sdcard/mods/", ModDir.normalize("/sdcard//mods"),
        "折叠重复斜杠")
end

-- Windows 反斜杠：桌面版 FileDialog 返回的就是这种形态。
-- 不转换会拼出 `E:\game\mods\mingdong/data/x`，Godot 认，但纯 Lua 的文件
-- 系统与测试桩不认，且日志里两种分隔符混排极难排查。
function TestModDir.testNormalizeWindowsBackslash()
    TestHelper.assertEquals("E:/game/mods/",
        ModDir.normalize("E:\\game\\mods\\"), "反斜杠转正斜杠 + 补尾斜杠")
end

-- Godot 的虚拟前缀本身含 "//"，无脑折叠会变成 "user:/" 并让所有 IO 失效。
function TestModDir.testNormalizeKeepsSchemeSlashes()
    TestHelper.assertEquals("user://mods/", ModDir.normalize("user://mods"),
        "user:// 的 // 不能被折叠")
    TestHelper.assertEquals("user://mods/", ModDir.normalize("user://mods///"),
        "尾部的多余斜杠仍要折叠成一个")
    TestHelper.assertEquals("res://x/", ModDir.normalize("res://x/"),
        "res:// 同理")
end

function TestModDir.testNormalizeUri()
    local uri = "content://com.android.externalstorage.documents/tree/primary%3AJYMODS"
    TestHelper.assertEquals(uri .. "/", ModDir.normalize(uri),
        "content:// 原样保留，只补尾斜杠")
    -- 折叠斜杠只能作用于 scheme 之后：`content://` 必须完好
    TestHelper.assertTrue(ModDir.normalize(uri):sub(1, 10) == "content://",
        "content:// 前缀不得被破坏")
end

-- ============================================================
-- SAF 树 URI ⇄ (父根, slug)
-- ============================================================

function TestModDir.testSplitUri()
    local leaf = "content://com.android.externalstorage.documents/tree/"
        .. "primary%3AJYMODS%2Fmingdong"
    local root, slug = ModDir.splitUri(leaf)
    TestHelper.assertEquals("mingdong", slug, "末段是 slug")
    TestHelper.assertEquals(
        "content://com.android.externalstorage.documents/tree/primary%3AJYMODS",
        root, "父根是去掉 slug 后的树 URI")
end

function TestModDir.testSplitUriVolumeRoot()
    -- 卷根（`primary:` 后面没有层级）不是某个 MOD → 必须返回 nil
    local root, slug = ModDir.splitUri(
        "content://com.android.externalstorage.documents/tree/primary%3A")
    TestHelper.assertNil(root, "卷根没有父目录")
    TestHelper.assertNil(slug, "卷根没有 slug")
end

function TestModDir.testSplitUriNonUri()
    local root, slug = ModDir.splitUri("/sdcard/mods/mingdong")
    TestHelper.assertNil(root, "普通路径不是 SAF URI")
    TestHelper.assertNil(slug, "普通路径没有 slug")
end

-- 中文 / 空格目录名：document id 是百分号编码的，解码后再拆分才有意义
function TestModDir.testSplitUriEncodedName()
    local uri = "content://authority/tree/primary%3A%E6%A8%A1%E7%BB%84%2Fmingdong"
    local root, slug = ModDir.splitUri(uri)
    TestHelper.assertEquals("mingdong", slug, "编码的父目录 + ASCII slug")
    TestHelper.assertTrue(root:find("primary%%3A", 1, false) ~= nil,
        "父根重新编码后应含 primary%3A")
end

function TestModDir.testUriRoundTrip()
    -- encode → decode 必须还原（这是 URI 方案能工作的前提）
    local raw = "primary:模组 1/mingdong"
    local enc = ModDir._uriEncode(raw)
    TestHelper.assertEquals(raw, ModDir._uriDecode(enc), "encode/decode 往返一致")
    TestHelper.assertTrue(enc:find(":", 1, true) == nil, "冒号必须被编码")
    TestHelper.assertTrue(enc:find("/", 1, true) == nil, "斜杠必须被编码")
end

-- ============================================================
-- slug 合法性
-- ============================================================

function TestModDir.testIsValidSlug()
    TestHelper.assertTrue(ModDir.isValidSlug("mingdong"), "普通名字合法")
    TestHelper.assertTrue(ModDir.isValidSlug("MI_MAX2"), "下划线/大写合法")
    TestHelper.assertTrue(ModDir.isValidSlug("金庸"), "中文合法")
    TestHelper.assertFalse(ModDir.isValidSlug(""), "空串非法")
    TestHelper.assertFalse(ModDir.isValidSlug(nil), "nil 非法")
    TestHelper.assertFalse(ModDir.isValidSlug("."), "单个点非法")
    TestHelper.assertFalse(ModDir.isValidSlug(".."), "双点非法")
    TestHelper.assertFalse(ModDir.isValidSlug("a/b"), "含 / 非法（会逃出根）")
    TestHelper.assertFalse(ModDir.isValidSlug("a\\b"), "含 \\ 非法")
    TestHelper.assertFalse(ModDir.isValidSlug(".hidden"), "隐藏目录不是 MOD")
end

-- ============================================================
-- resolve 拼接
-- ============================================================

function TestModDir.testResolveRelativeRoot()
    reset()
    ModDir.set("mods/")
    TestHelper.assertEquals("mods/mingdong/data/kysmod.ini",
        ModDir.resolve("mingdong", "data/kysmod.ini"), "相对根拼接")
    TestHelper.assertEquals("mods/mingdong",
        ModDir.resolve("mingdong", nil), "rel 为 nil 时只有 slug")
    TestHelper.assertEquals("mods/mingdong/data/x",
        ModDir.resolve("mingdong", "/data/x"), "rel 开头的 / 要去掉")
end

function TestModDir.testResolveAbsoluteRoot()
    reset()
    ModDir.set("/storage/emulated/0/Android/data/pkg/files/mods")
    TestHelper.assertEquals(
        "/storage/emulated/0/Android/data/pkg/files/mods/mingdong/data/kysmod.ini",
        ModDir.resolve("mingdong", "data/kysmod.ini"), "绝对根拼接")
end

-- SAF 根必须拼成 `树URI#相对路径`（Godot FileAccess 只认这个形态）
function TestModDir.testResolveUriRoot()
    reset()
    local uri = "content://com.android.externalstorage.documents/tree/primary%3AJYMODS"
    ModDir.set(uri)
    TestHelper.assertEquals(uri .. "#mingdong/data/kysmod.ini",
        ModDir.resolve("mingdong", "data/kysmod.ini"), "URI 根用 # 分隔")
end

function TestModDir.testResolveRejectsBadSlug()
    reset()
    ModDir.set("mods/")
    TestHelper.assertNil(ModDir.resolve("", "data/x"), "空 slug → nil")
    TestHelper.assertNil(ModDir.resolve("../etc", "passwd"), "逃逸 slug → nil")
    TestHelper.assertNil(ModDir.resolve(nil, "data/x"), "nil slug → nil")
end

-- ============================================================
-- 枚举
-- ============================================================

function TestModDir.testListWithMods()
    reset()
    ModDir.set("mods/")
    ModDir.setIo(fakeIo({
        ["mods"] = { "mingdong", "Dragon", "notes.txt" },
        ["mods/mingdong"] = { "data" },
        ["mods/mingdong/data"] = { "kysmod.ini" },
        ["mods/Dragon"] = { "data" },
        ["mods/Dragon/data"] = { "kysmod.ini" },
    }, {
        ["mods/notes.txt"] = true,
    }))
    local list = ModDir.list()
    TestHelper.assertEquals(2, #list, "只保留真有 MOD 内容的子目录")
    TestHelper.assertEquals("Dragon", list[1], "按字典序（大写在前）")
    TestHelper.assertEquals("mingdong", list[2], "第二个")
end

function TestModDir.testListEmptyDir()
    reset()
    ModDir.set("mods/")
    ModDir.setIo(fakeIo({ ["mods"] = {} }, {}))
    local list = ModDir.list()
    TestHelper.assertNotNil(list, "空目录返回空表而不是 nil")
    TestHelper.assertEquals(0, #list, "空目录零条")
end

function TestModDir.testListMissingDir()
    reset()
    ModDir.set("mods/")
    ModDir.setIo(fakeIo({}, {}))
    local list = ModDir.list()
    TestHelper.assertNotNil(list, "目录不存在也要返回空表")
    TestHelper.assertEquals(0, #list, "不存在零条")
end

-- 完全没有 IO 能力（纯 Lua 无 EngineAPI）时，必须返回空表而不是崩
function TestModDir.testListWithoutIo()
    reset()
    ModDir.setIo(nil)
    local saved = rawget(_G, "EngineAPI")
    rawset(_G, "EngineAPI", nil)
    local ok, list = pcall(function() return ModDir.list() end)
    rawset(_G, "EngineAPI", saved)
    TestHelper.assertTrue(ok, "无 IO 时不得抛错")
    TestHelper.assertEquals(0, #(list or {}), "无 IO 时返回空表")
end

function TestModDir.testListRawKeepsEverything()
    reset()
    ModDir.set("mods/")
    ModDir.setIo(fakeIo({
        ["mods"] = { "mingdong", "_audit", "z.js" },
    }, {}))
    local raw = ModDir.listRaw()
    TestHelper.assertEquals(3, #raw, "listRaw 不按 MOD 有效性过滤")
end

-- ============================================================
-- SAF 根的枚举兜底（Godot 无法枚举 content://）
-- ============================================================

function TestModDir.testListUriRootUsesHints()
    reset()
    local uri = "content://authority/tree/primary%3AJYMODS"
    ModDir.set(uri)
    -- 假 IO：URI 根枚举不到任何东西（模拟真实行为），但文件读得到
    local existsSet = {
        [uri .. "#mingdong/data/kysmod.ini"] = true,
        [uri .. "#Dragon/data"] = true,
    }
    ModDir.setIo({
        exists = function(p) return existsSet[p] == true end,
        listDirectory = function() return {} end,
    })
    ModDir.addSlug("mingdong")
    ModDir.addSlug("Dragon")
    ModDir.addSlug("gone")
    local list = ModDir.list()
    TestHelper.assertEquals(2, #list, "只列出确有内容的 hint")
    TestHelper.assertEquals("Dragon", list[1], "排序后 Dragon 在前")
    TestHelper.assertEquals("mingdong", list[2], "mingdong 在后")
end

function TestModDir.testAddSlugIdempotent()
    reset()
    ModDir.clearSlugs()
    TestHelper.assertTrue(ModDir.addSlug("mingdong"), "首次加入返回 true")
    TestHelper.assertFalse(ModDir.addSlug("mingdong"), "重复加入返回 false")
    TestHelper.assertFalse(ModDir.addSlug("../x"), "非法 slug 拒绝")
end

-- ============================================================
-- 菜单显示用的末段名
-- ============================================================

function TestModDir.testRootLabel()
    reset()
    TestHelper.assertEquals("mods", ModDir.rootLabel(), "默认根显示 mods")
    ModDir.set("/storage/emulated/0/Android/data/pkg/files/mods")
    TestHelper.assertEquals("mods", ModDir.rootLabel(), "绝对根显示末段")
    ModDir.clearSlugs()
    ModDir.set("content://authority/tree/primary%3AJYMODS")
    TestHelper.assertEquals("JYMODS", ModDir.rootLabel(), "URI 根显示解码后的末段")
end

-- ============================================================
-- 根目录的持久化（走 Settings，内存层）
-- ============================================================

function TestModDir.testDefaultRoot()
    reset()
    TestHelper.assertEquals("mods/", ModDir.get(), "未设置时是默认根")
    TestHelper.assertFalse(ModDir.isUriRoot(), "默认根不是 URI")
end

-- 平台默认根由引擎给：Android 该拿到应用专属外部目录，桌面是 mods/
function TestModDir.testEngineDefaultRoot()
    reset()
    local saved = rawget(_G, "EngineAPI")
    -- 必须用 rawset：全量运行里 _G 可能带严格元表
    rawset(_G, "EngineAPI", {
        file = {
            defaultModsRoot = function()
                return "/storage/emulated/0/Android/data/pkg/files/mods"
            end,
        },
    })
    ModDir.reset()
    ModDir.define()
    TestHelper.assertEquals(
        "/storage/emulated/0/Android/data/pkg/files/mods/",
        ModDir.get(), "未设置时用引擎给的平台默认根")
    -- 显式设置之后必须压过平台默认
    ModDir.set("/sdcard/mymods")
    TestHelper.assertEquals("/sdcard/mymods/", ModDir.get(),
        "玩家显式选择压过平台默认根")
    rawset(_G, "EngineAPI", saved)
    ModDir.reset()
end

function TestModDir.testSetPersists()
    reset()
    ModDir.set("/data/mods")
    TestHelper.assertEquals("/data/mods/", ModDir.get(), "set 后 get 立刻反映")
    -- 清缓存后从 Settings 读回来（模拟重启）
    ModDir.reset()
    ModDir.define()
    TestHelper.assertEquals("/data/mods/", ModDir.get(), "从 Settings 回读")
end

function TestModDir.testResetToDefault()
    reset()
    ModDir.set("/data/mods")
    ModDir.set("")
    TestHelper.assertEquals("mods/", ModDir.get(), "空串恢复默认根")
end

-- settings.ini 里的 [mod] root= 必须能被回填
--
-- 回归背景（真机踩到）：Settings.load() 只给**已声明**的键赋值，而
-- ModDir.define() 在 boot 链里晚于 Settings.load → 玩家的选择重启后丢失。
-- 修法是 ModDir 首次 get 时自己读一次 store 的 [mod] 段。
function TestModDir.testHydrateFromStore()
    reset()
    local S = require("framework.settings")
    -- 模拟「settings.ini 里已有 [mod] root=」，user 层为空
    S.clearLayer("user")
    S.setStore({
        read = function()
            return { mod = { root = "/saved/mods", slugs = "mingdong,Dragon" } }
        end,
        write = function() return true end,
    }, "settings.ini")
    ModDir.reset()
    ModDir.define()
    TestHelper.assertEquals("/saved/mods/", ModDir.get(), "首次访问时回填 root")
    S.setStore(nil, nil)
    S.clearLayer("user")
end

-- 玩家本会话显式选过之后，必须压过 settings.ini 里的旧值
function TestModDir.testSetBeatsStore()
    reset()
    local S = require("framework.settings")
    S.clearLayer("user")
    S.setStore({
        read = function() return { mod = { root = "/old/root" } } end,
        write = function() return true end,
    }, "settings.ini")
    ModDir.reset()
    ModDir.define()
    ModDir.set("/new/root")
    -- 清掉 ModDir 的内存缓存（模拟同一会话里后续访问），user 层仍是新值
    ModDir.reset()
    ModDir.define()
    TestHelper.assertEquals("/new/root/", ModDir.get(),
        "user 层的新值压过文件里的旧值（hydrate 不覆盖已有值）")
    S.setStore(nil, nil)
    S.clearLayer("user")
end

-- 换根时必须清掉旧根下的 slug hint，否则列表会串根
function TestModDir.testSetClearsSlugs()
    reset()
    ModDir.addSlug("mingdong")
    ModDir.set("/new/root")
    ModDir.setIo(fakeIo({ ["/new/root"] = {} }, {}))
    TestHelper.assertEquals(0, #ModDir.list(), "换根后旧 hint 不生效")
end

-- ============================================================
-- 菜单接线（源码级，守 `numItem` 与菜单项数一致）
-- ============================================================
--
-- 为什么这条要在这里：`MenuStateMachine:createMenu` 只遍历 `for i = 1, numItem`
-- （menu_state_machine.lua:117）。加了「MOD 目录」这一项却没同步 numItem，
-- **最后一项会整项消失且不报错** —— 菜单里悄悄少了「离开游戏」。
-- 这个坑已经踩过一次（加项时 numItem 仍是 6）。
function TestModDir.testSystemMenuNumItemMatches()
    local function readSrc(rel)
        for _, p in ipairs({ rel, "game/" .. rel, "../game/" .. rel }) do
            local f = io.open(p, "rb")
            if f then local c = f:read("*a"); f:close(); return c end
        end
        return nil
    end
    local src = readSrc("framework/jymain_async.lua")
    TestHelper.assertNotNil(src, "应能读到 jymain_async.lua")
    -- 取 Menu_System 的函数体（到下一个 function 声明或文件尾）
    local body = src:match("function JyMainAsync%.Menu_System%(%)(.-)\nfunction ")
    TestHelper.assertNotNil(body, "应能切出 Menu_System 函数体")
    -- 菜单表里的项数：以 `{"` 开头、逗号结尾（MouseMenu.buildToggleItem() 另算）
    local n = 0
    for _ in body:gmatch('\n%s*{"') do n = n + 1 end
    -- MouseMenu.buildToggleItem() 也是菜单项，但不以 {" 开头
    local toggles = 0
    for _ in body:gmatch("MouseMenu%.buildToggleItem%(%)") do toggles = toggles + 1 end
    local total = n + toggles
    local declared = body:match("ShowMenuCoroutine%(%s*menu%s*,%s*(%d+)")
    TestHelper.assertNotNil(declared, "应能读到 ShowMenuCoroutine(menu, N, ...) 的 N")
    TestHelper.assertEquals(total, tonumber(declared),
        "numItem 必须等于菜单项数（否则最后一项静默消失）")
    TestHelper.assertTrue(total >= 7, "系统菜单应有 7 项（含 MOD 目录），实测 " .. total)
end

-- ============================================================
-- 入口
-- ============================================================

function TestModDir.runAll()
    print("\n" .. string.rep("-", 60))
    print("运行 MOD 目录（ModDir）测试...")
    print(string.rep("-", 60))

    TestModDir.testNormalizeRelative()
    TestModDir.testNormalizeAbsolute()
    TestModDir.testNormalizeWindowsBackslash()
    TestModDir.testNormalizeKeepsSchemeSlashes()
    TestModDir.testNormalizeUri()

    TestModDir.testSplitUri()
    TestModDir.testSplitUriVolumeRoot()
    TestModDir.testSplitUriNonUri()
    TestModDir.testSplitUriEncodedName()
    TestModDir.testUriRoundTrip()

    TestModDir.testIsValidSlug()

    TestModDir.testResolveRelativeRoot()
    TestModDir.testResolveAbsoluteRoot()
    TestModDir.testResolveUriRoot()
    TestModDir.testResolveRejectsBadSlug()

    TestModDir.testListWithMods()
    TestModDir.testListEmptyDir()
    TestModDir.testListMissingDir()
    TestModDir.testListWithoutIo()
    TestModDir.testListRawKeepsEverything()
    TestModDir.testListUriRootUsesHints()
    TestModDir.testRootLabel()
    TestModDir.testAddSlugIdempotent()

    TestModDir.testDefaultRoot()
    TestModDir.testEngineDefaultRoot()
    TestModDir.testSetPersists()
    TestModDir.testResetToDefault()
    TestModDir.testSetClearsSlugs()
    TestModDir.testHydrateFromStore()
    TestModDir.testSetBeatsStore()
    TestModDir.testSystemMenuNumItemMatches()

    -- 收尾：把全局状态还原，避免污染后面的模块
    ModDir.reset()
    return TestHelper.printSummary()
end

if arg and arg[0] and arg[0]:match("test_mod_dir.lua$") then
    TestModDir.runAll()
end

return TestModDir
