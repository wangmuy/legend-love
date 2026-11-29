-- test_sprite_atlas_manifest.lua
-- SpriteAtlas PNG 图集（Stage B Task 6）的 manifest 逻辑测试
--
-- 守的契约（REQ-PA-001）：
--   ① 指纹命中 → pngMode 加载，帧句柄 = sheet 子区域（每 sheet 只建一次纹理）
--   ② 指纹不匹配（.grp 被 MOD 覆盖 / 图集过期）→ 回退 RLE
--   ③ 转换失败的帧（manifest 里是 nil 洞）→ getHandle 返回 nil，不越界
--
-- 引擎桩不做真文件 I/O：read/getSize 全部内存态，测试聚焦 manifest 逻辑。

local TestHelper = require("tests.test_helper")
local TestSpriteAtlasManifest = {}

local function fresh()
    package.loaded["framework.sprite_atlas"] = nil
    local SA = require("framework.sprite_atlas")
    SA.clear()
    return SA
end

--- 装内存态引擎桩
--
-- @param opts {
--   grpSize    number .grp 的真实大小（指纹比对基准）
--   manifest   string|nil 图集 manifest 的 Lua 文本；nil = 无图集
--   pngW/pngH  number sheet 尺寸
-- }
-- @return calls { created, rgbaCreated }
local function installEngineStub(opts)
    opts = opts or {}
    local calls = { created = 0, rgbaCreated = 0 }

    rawset(_G, "EngineAPI", {
        file = {
            read = function(path)
                if path == "data/atlas/x.lua" then
                    return opts.manifest
                end
                if path == "data/atlas/x_1.png" then
                    return "FAKEPNGDATA"
                end
                -- RLE 回退路径读的容器
                if path == "data/x.idx" then
                    -- 2 帧的 idx：头 + 偏移（SpriteDecoder.parseIdx 只看长度）
                    return string.rep("\0", 4 * 3)
                end
                if path == "data/x.grp" then
                    return string.rep("\0", opts.grpSize or 0)
                end
                return nil
            end,
            getSize = function(path)
                if path == "data/x.grp" then
                    return opts.grpSize or 0
                end
                return nil
            end,
        },
        sprite = {
            createFromEncoded = function(bytes, fmt)
                calls.created = calls.created + 1
                return {
                    tex = "sheettex",
                    img = "sheetimg",
                    w = opts.pngW or 4096,
                    h = opts.pngH or 4096,
                }
            end,
            createFromRGBA = function(w, h)
                calls.rgbaCreated = calls.rgbaCreated + 1
                return { w = w, h = h }
            end,
            drawHandle = function() return true end,
            drawHandleTinted = function() return true end,
        },
        debug = { log = function() end },
    })
    return calls
end

local function manifestText(frames)
    local lines = {
        'return {',
        '  source = "x.grp",',
        '  bytes = 1234,',
        '  sheets = { { file = "data/atlas/x_1.png" } },',
        '  frames = {',
    }
    -- **不能用 ipairs**：frames 里故意放 nil 洞（转换失败帧），
    -- ipairs 会在洞处停下 —— 与转换工具（for k = 1, n）的写法不一致。
    for k = 1, #frames do
        local f = frames[k]
        if f then
            lines[#lines + 1] = string.format(
                '    { x = %d, y = %d, w = %d, h = %d, xoff = %d, yoff = %d, sheet = %d },',
                f.x, f.y, f.w, f.h, f.xoff or 0, f.yoff or 0, f.sheet or 1)
        else
            lines[#lines + 1] = '    nil,'
        end
    end
    lines[#lines + 1] = '  },'
    lines[#lines + 1] = '}'
    return table.concat(lines, "\n")
end

-- ------------------------------------------------------------ ① 指纹命中 → 图集模式

function TestSpriteAtlasManifest.testHitBuildsSubRectHandles()
    print("\n=== Test: 指纹命中 → pngMode + 子区域句柄 ===")
    local SA = fresh()
    local mf = manifestText({
        { x = 0,  y = 0,  w = 36, h = 18, xoff = 18, yoff = 17 },
        { x = 36, y = 0,  w = 36, h = 18, xoff = 18, yoff = 17 },
    })
    local calls = installEngineStub({ grpSize = 1234, manifest = mf })

    local atlas = SA.loadArchive("data/x.idx", "data/x.grp", 7, {})
    TestHelper.assertNotNil(atlas, "命中时应能加载")
    TestHelper.assertEquals(true, atlas.pngMode == true, "应是 pngMode")
    TestHelper.assertEquals(2, atlas.frameCount, "frameCount 应取最大非 nil 槽位")

    -- 两帧同 sheet → sheet 纹理只创建一次
    local h1 = SA.getHandle(7, 0)   -- frameId 0 → slot 1
    local h2 = SA.getHandle(7, 2)   -- frameId 2 → slot 2
    TestHelper.assertNotNil(h1, "slot 1 句柄")
    TestHelper.assertNotNil(h2, "slot 2 句柄")
    TestHelper.assertEquals(1, calls.created, "同 sheet 两帧只应创建一次纹理")
    TestHelper.assertEquals(36, h1.w, "帧 w 来自 manifest")
    TestHelper.assertEquals(18, h1.h, "帧 h 来自 manifest")
    TestHelper.assertEquals(18, h1.xoff, "锚点 xoff 来自 manifest")
    TestHelper.assertEquals(17, h1.yoff, "锚点 yoff 来自 manifest")
    TestHelper.assertNotNil(h1.src, "应有 src 子区域")
    TestHelper.assertEquals(0, h1.src.x, "slot 1 的 src.x = 0")
    TestHelper.assertEquals(36, h2.src.x, "slot 2 的 src.x = 36")

    -- getMeta 不解码纹理也该给出 manifest 值
    local meta = SA.getMeta(7, 0)
    TestHelper.assertNotNil(meta, "pngMode 的 getMeta 不应为 nil")
    TestHelper.assertEquals(36, meta.w, "meta.w 来自 manifest")
end

-- ------------------------------------------------------------ ② 指纹不匹配 → RLE 回退

function TestSpriteAtlasManifest.testFingerprintMismatchFallsBack()
    print("\n=== Test: 指纹不匹配（MOD 覆盖 .grp）→ RLE 回退 ===")
    local SA = fresh()
    local mf = manifestText({
        { x = 0, y = 0, w = 36, h = 18 },
    })
    -- manifest 声称 1234 字节，实际 .grp 是 2000（被 MOD 换掉）
    local calls = installEngineStub({ grpSize = 2000, manifest = mf })

    local atlas = SA.loadArchive("data/x.idx", "data/x.grp", 7, {})
    TestHelper.assertNotNil(atlas, "回退路径应照常加载")
    TestHelper.assertEquals(false, atlas.pngMode == true, "不应是 pngMode")
    TestHelper.assertNotNil(atlas.offsets, "应是 RLE atlas（有 offsets）")
    TestHelper.assertEquals(0, calls.created, "不应创建 sheet 纹理")
end

-- ------------------------------------------------------------ ③ 无图集 → RLE；nil 洞帧 → nil

function TestSpriteAtlasManifest.testNoManifestFallsBack()
    print("\n=== Test: 无 manifest → RLE 回退 ===")
    local SA = fresh()
    local calls = installEngineStub({ grpSize = 1234, manifest = nil })

    local atlas = SA.loadArchive("data/x.idx", "data/x.grp", 7, {})
    TestHelper.assertNotNil(atlas, "无图集时 RLE 路径照常")
    TestHelper.assertEquals(false, atlas.pngMode == true, "不应是 pngMode")
    TestHelper.assertEquals(0, calls.created, "不应创建 sheet 纹理")
end

function TestSpriteAtlasManifest.testNilHoleFrameReturnsNil()
    print("\n=== Test: 转换失败帧（nil 洞）→ getHandle nil，不越界 ===")
    local SA = fresh()
    local mf = manifestText({
        { x = 0, y = 0, w = 36, h = 18 },
        nil,                                    -- slot 2 转换失败
        { x = 72, y = 0, w = 36, h = 18 },      -- slot 3 正常
    })
    installEngineStub({ grpSize = 1234, manifest = mf })

    SA.loadArchive("data/x.idx", "data/x.grp", 7, {})
    TestHelper.assertEquals(3, SA.get(7).frameCount, "frameCount = 3（最大非 nil 槽位）")
    local h2 = SA.getHandle(7, 2)   -- frameId 2 → slot 2（nil 洞）
    TestHelper.assertNil(h2, "nil 洞帧应返回 nil")
    local h3 = SA.getHandle(7, 4)   -- frameId 4 → slot 3
    TestHelper.assertNotNil(h3, "洞后的正常帧应可用")
    local h9 = SA.getHandle(7, 99)  -- 越界
    TestHelper.assertNil(h9, "越界帧应返回 nil")
end

-- ------------------------------------------------------------ 套件入口

function TestSpriteAtlasManifest.runAll()
    print("\n" .. string.rep("=", 60))
    print("SpriteAtlas PNG 图集 manifest（REQ-PA-001 Stage B Task 6）")
    print(string.rep("=", 60))
    TestHelper.setup()
    TestHelper.resetCounts()

    TestSpriteAtlasManifest.testHitBuildsSubRectHandles()
    TestSpriteAtlasManifest.testFingerprintMismatchFallsBack()
    TestSpriteAtlasManifest.testNoManifestFallsBack()
    TestSpriteAtlasManifest.testNilHoleFrameReturnsNil()

    return TestHelper.printSummary()
end

if arg and arg[0]:match("test_sprite_atlas_manifest.lua$") then
    TestSpriteAtlasManifest.runAll()
end

return TestSpriteAtlasManifest
