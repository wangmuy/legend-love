-- impl/audio.lua
-- audio 模块（9 个契约）
--
-- 契约（engine_api.lua）：
--   audio.playMusic(filename)         完整文件名，不推测不回落
--   audio.playSFX(filename)           音效（即用即弃）
--   audio.stopMusic()                 停止 BGM
--   audio.playSequence(id, opts)      游戏音乐编号：模板 + 扩展名候选 + sound/ 回落
--   audio.playVideo(filename, skipKey) Godot 无视频能力 → 恒 false（游戏里 3 处都是死代码）
--   audio.setMusicVolume / getMusicVolume
--   audio.setSFXVolume   / getSFXVolume
--
-- 与 LÖVE 实现的分工（port-audio-semantics）必须保持一致：
--   playSequence(id)     按**编号**播 —— 模板 + {ogg,mp3,mid} 候选 + sound/ 回落 + 循环
--   playMusic(filename)  按**完整文件名**播 —— 不推测扩展名、不回落
-- 这两个语义在原实现里长期重叠，正是「换引擎靠猜」的根源，所以这里逐分支对齐。
--
-- **模板来自 shared**（不是本模块的契约）：
--   shared.musicTemplate     string|nil  由 impl/app.lua 的 app.setMusicTemplate 写入
--   shared.musicStartOffset  number      同上
--   audio.lua 只读不写。之所以走 shared 而不是 require app 模块：
--   impl 之间不得互相 require（IMPL_CONTRACT 的硬规定），否则必然循环依赖。
--
-- Godot 侧能力与已知限制：
--   · OGG → AudioStreamOggVorbis:load_from_file（Godot 4.3+ 的静态方法）
--   · WAV → AudioStreamWAV:load_from_file（4.4+；缺失时退回 load_from_buffer）
--   · MIDI → **Godot 没有内建 MIDI 合成器**，本实现明确返回 false 并记日志。
--           游戏自带 25 首预渲染 .ogg（game/sound/gameNN.ogg），扩展名候选
--           里 .ogg 排第一，所以正常路径永远不会落到 .mid 上；只有 MOD 只带
--           .mid 时才会命中这个限制。
--   · 播放节点：优先 GODOT.audio_player_music / GODOT.audio_player_sfx
--           （宿主 host.gd 可以提供的话），否则自己 new 一个 AudioStreamPlayer
--           挂到 host_node 下。两者都拿不到时**不崩**，只警告一次并静默不播 ——
--           音频缺失是能接受的功能降级，让它拖垮游戏不可接受。
--   · 音量：契约量程 0-128（SDL_mixer 的 Mix_Volume 量程），Godot 的 volume_db
--           是对数刻度。用 Godot 全局 linear_to_db / db_to_linear 换算，
--           读回时再还原成 0-128，保证 get 返回契约量程。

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
    -- 小工具：日志 / 属性读写 / 音量换算
    -- ---------------------------------------------------------------------------

    -- 日志不能反过来把游戏弄崩：EngineAPI.debug 优先（它自己会降级），否则 print。
    -- 注意这里只**读** _G 的 EngineAPI，不设置任何全局。
    local function log(msg)
        local api = rawget(_G, "EngineAPI")
        if type(api) == "table" and type(api.debug) == "table"
            and type(api.debug.log) == "function" then
            pcall(api.debug.log, msg)
            return
        end
        pcall(print, "[engine-godot/audio] " .. tostring(msg))
    end

    -- 某些警告（例如「当前环境没有 AudioStreamPlayer」）每次调用都打会刷屏，
    -- 用 key 去重；游戏内 miss 文件则按文件路径去重。
    local warned = {}
    local function logOnce(key, msg)
        if warned[key] then return end
        warned[key] = true
        log(msg)
    end

    -- 取 Godot 对象属性。lua-gdextension 通常支持 obj.name 直读；
    -- 某些版本/属性需要 obj:get(name)。两种都试，失败就返回默认值。
    local function getProp(obj, name, default)
        if obj == nil then return default end
        local ok, v = pcall(function() return obj[name] end)
        if ok and v ~= nil then return v end
        local ok2, v2 = pcall(function() return obj:get(name) end)
        if ok2 and v2 ~= nil then return v2 end
        return default
    end

    -- 写 Godot 对象属性：直赋优先，失败走 obj:set(name, value)。
    -- 所有属性写入都用 pcall 包住 —— 一个属性名在某个 Godot 版本里不存在，
    -- 不该让整次播放抛错。
    local function setProp(obj, name, value)
        if obj == nil then return false end
        local ok = pcall(function() obj[name] = value end)
        if ok then return true end
        return (pcall(function() obj:set(name, value) end))
    end

    -- 线性增益 → dB。Godot 的全局 linear_to_db 在 lua-gdextension 里可能
    -- 没有暴露成 Lua 全局函数，所以准备一个数学等价兜底（20*log10(x)）。
    local function toDb(gain)
        if type(gain) ~= "number" then gain = 0 end
        if gain <= 0.0001 then return -80 end   -- Godot 的 volume_db 下限是 -80
        local f = Bridge.global("linear_to_db")
        if type(f) == "function" then
            local ok, db = pcall(f, gain)
            if ok and type(db) == "number" then return db end
        end
        return 20 * math.log(gain) / math.log(10)
    end

    -- dB → 线性增益（get*Volume 读回时还原成 0-128）
    local function fromDb(db)
        if type(db) ~= "number" or db <= -80 then return 0 end
        local f = Bridge.global("db_to_linear")
        if type(f) == "function" then
            local ok, g = pcall(f, db)
            if ok and type(g) == "number" then return g end
        end
        return 10 ^ (db / 20)
    end

    -- 契约量程 0-128 的夹取
    local function clampVolume(v)
        v = tonumber(v) or 0
        if v < 0 then v = 0 end
        if v > 128 then v = 128 end
        return v
    end

    -- 音量状态（契约量程 0-128）。默认值与 framework/audio_settings.lua 一致：
    -- 音乐 64/128=50%、音效 90/128=70%。audio_settings 初始化时会通过
    -- setMusicVolume / setSFXVolume 把玩家设置推过来，这里只是「尚未接线」的兜底。
    --
    -- **必须在这个位置声明**：下面的节点工厂在创建播放器时要立刻应用当前音量
    -- （LÖVE 实现的「推 + 拉」语义），若声明放在后面就会变成全局变量。
    local musicVolume = 64
    local sfxVolume = 90

    -- ---------------------------------------------------------------------------
    -- 路径解析
    --
    -- 与 impl/file.lua 的 resolvePath **故意**重复一份最小副本：
    --   · IMPL_CONTRACT 规定 impl 之间不得 require（会成环）；
    --   · 音频只涉及两类路径：游戏自带 sound/（res://）与 MOD 的 mods/（user://）。
    -- 规则与 file.lua 完全一致，改动时两边要一起改。
    -- ---------------------------------------------------------------------------

    local function resolvePath(p)
        if type(p) ~= "string" or p == "" then return p end
        local s = p:gsub("\\", "/")
        s = s:gsub("^%./", "")
        if s:sub(1, 6) == "res://" or s:sub(1, 7) == "user://" then return s end
        if s:sub(1, 1) == "/" then return s end             -- POSIX 绝对路径
        if s:match("^%a:/") then return s end               -- Windows 盘符
        local lower = s:lower()
        -- 裸目录名（"save" / "mods"）也算可写：与 impl/file.lua 的 isWritableRoot
        -- 同一规则（mod_data 会去掉结尾斜杠再传目录名）。
        if lower == "save" or lower == "mods"
            or lower:sub(1, 5) == "mods/" or lower:sub(1, 5) == "save/" then
            return "user://" .. s
        end
        return "res://" .. s
    end

    -- 是否「已经带目录/盘符」的绝对形态（LÖVE 的裸名补 SoundPath 逻辑要用）
    local function isAbsolutePath(p)
        if type(p) ~= "string" or p == "" then return false end
        if p:sub(1, 1) == "/" then return true end
        if p:match("^%a:[/\\]") then return true end
        return false
    end

    -- ---------------------------------------------------------------------------
    -- 文件探测 / 读取（Godot 只有 FileAccess 能看见 res:// 与 user://）
    -- ---------------------------------------------------------------------------

    local function fileAccessClass()
        return Bridge.global("FileAccess")
    end

    --- 判断音频资源是否存在
    --
    -- **不能只看 FileAccess:file_exists**：导出后 .wav/.ogg 被导入成
    -- `assets/sound/x.wav.import` + 二进制，**原始文件不在包里** ——
    -- 于是 file_exists 返回 false，播放被这道门挡掉，表现是「真机上没声音，
    -- 桌面正常」。所以先问 ResourceLoader（它能看见导入后的资源），
    -- 再退回 FileAccess（覆盖 user:// 里用户自己放的裸文件）。
    local function fileExists(path)
        local rl = Bridge.global("ResourceLoader")
        if rl ~= nil then
            local okE, exists = pcall(function() return rl:exists(path, "") end)
            if okE and exists == true then return true end
        end

        local fa = fileAccessClass()
        if fa == nil then return false end
        local ok, r = pcall(function() return fa:file_exists(path) end)
        if ok then return r == true end
        local ok2, r2 = pcall(function() return fa.file_exists(path) end)
        return ok2 and r2 == true
    end

    -- 读整个文件的字节（WAV 的 load_from_buffer 兜底路径需要原始字节）
    local function readBytes(path)
        local fa = fileAccessClass()
        if fa == nil then return nil end
        local ok, f = pcall(function() return fa:open(path, fa.READ or 1) end)
        if not ok or f == nil then return nil end
        local data = nil
        local okLen, len = pcall(function() return f:get_length() end)
        if okLen and type(len) == "number" and len > 0 then
            local okBuf, buf = pcall(function() return f:get_buffer(len) end)
            if okBuf and buf ~= nil then
                local okStr, s = pcall(Bridge.fromPBA, buf)
                if okStr and type(s) == "string" then data = s end
            end
        end
        pcall(function() f:close() end)
        return data
    end

    -- ---------------------------------------------------------------------------
    -- 音频流加载
    -- ---------------------------------------------------------------------------

    -- 设置循环。OGG / MP3 是 bool 的 `loop` 属性；WAV 是 `loop_mode` 枚举
    -- （0=关闭、1=正向循环、2=乒乓、3=反向）。属性名不存在时 pcall 会静默失败，
    -- 不影响「至少能播一次」。
    local function setLooping(stream)
        setProp(stream, "loop", true)
        setProp(stream, "loop_mode", 1)
    end

    --- 按扩展名加载音频流
    -- @param path string 已解析成 res:// 或 user:// 的路径
    -- @param loop boolean 是否循环
    -- @return AudioStream|nil
    --- 先用 ResourceLoader 取「已导入」的音频资源
    --
    -- **导出后 .wav/.ogg 都被 Godot 导入成 .import 描述 + 二进制**，
    -- **原始文件不在 APK 里**（实测：assets/sound/ 下只有 *.wav.import）。
    -- 所以 `AudioStreamWAV:load_from_file(path)` 在导出后必然失败。
    --
    -- 实测（桌面，导入后）：
    --     ResourceLoader:load("res://sound/atk00.wav")   → AudioStreamWAV ✔
    --     ResourceLoader:load("res://sound/game01.ogg")  → AudioStreamOggVorbis ✔
    --
    -- @return AudioStream|nil
    local function loadImported(path)
        local rl = Bridge.global("ResourceLoader")
        if rl == nil then return nil end
        local ok, res = pcall(function() return rl:load(path, "", 1) end)
        if not ok or res == nil then return nil end
        local okC, cls = pcall(function() return res:get_class() end)
        if okC and (cls == "AudioStreamWAV" or cls == "AudioStreamOggVorbis"
            or cls == "AudioStreamMP3" or cls == "AudioStream") then
            return res
        end
        return nil
    end

    local function loadStream(path, loop)
        if type(path) ~= "string" or path == "" then return nil end
        local ext = path:match("%.(%w+)$")
        ext = ext and ext:lower() or ""

        local stream = loadImported(path)

        if stream == nil and ext == "ogg" then
            local ok, s = pcall(function() return AudioStreamOggVorbis:load_from_file(path) end)
            if ok then stream = s end
            if stream == nil then
                -- 少数 lua-gdextension 版本静态方法只认 `.` 形态，兜底一次
                local ok2, s2 = pcall(function() return AudioStreamOggVorbis.load_from_file(path) end)
                if ok2 then stream = s2 end
            end
        elseif stream == nil and ext == "wav" then
            local ok, s = pcall(function() return AudioStreamWAV:load_from_file(path) end)
            if ok then stream = s end
            if stream == nil then
                -- Godot 4.3 没有 AudioStreamWAV:load_from_file（4.4 才加）：
                -- 退回「读字节 + load_from_buffer」。
                local bytes = readBytes(path)
                if bytes ~= nil then
                    local okB, sB = pcall(function()
                        return AudioStreamWAV:load_from_buffer(Bridge.toPBA(bytes))
                    end)
                    if okB then stream = sB end
                end
            end
        elseif stream == nil and ext == "mp3" then
            -- AudioStreamMP3:load_from_file 是 4.3+ 的静态方法
            local ok, s = pcall(function() return AudioStreamMP3:load_from_file(path) end)
            if ok then stream = s end
        elseif stream == nil and (ext == "mid" or ext == "midi") then
            -- **已知限制**：Godot 没有内建 MIDI 合成器（不像 LÖVE 自带 libmodplug）。
            -- 项目已把 25 首 BGM 全部预渲染成 .ogg（game/sound/gameNN.ogg），
            -- 而 {ogg,mp3,mid} 的候选顺序让 .ogg 永远优先，所以本分支实际只在
            -- 「MOD 只带 .mid」时命中。此时明确失败，不静默假装播了。
            logOnce("midi",
                "audio: MIDI 不可用（Godot 无内建 MIDI 合成器）。请提供预渲染的 .ogg："
                .. path .. "；游戏自带 sound/*.ogg 已覆盖原版 25 首曲目")
            return nil
        elseif stream == nil then
            logOnce("unknown-ext:" .. ext,
                "audio: 不支持的音频扩展名 ." .. tostring(ext) .. "（" .. path .. "）")
            return nil
        end

        if stream == nil then return nil end
        if loop then setLooping(stream) end
        return stream
    end

    -- ---------------------------------------------------------------------------
    -- 播放节点
    -- ---------------------------------------------------------------------------

    local musicPlayer          -- AudioStreamPlayer（BGM 单实例）
    local sfxPool = {}         -- AudioStreamPlayer 池（音效可叠放）
    local sfxCursor = 1
    local SFX_POOL_SIZE = 8

    -- 新建一个 AudioStreamPlayer 并挂到宿主节点下。
    -- 用构造器 + add_child 而不是改宿主：宿主（host.gd）不该被音频模块反向依赖，
    -- 它只要提供 GODOT.host_node 就够。
    local function newPlayer()
        local ok, p = pcall(function() return AudioStreamPlayer:new() end)
        if not ok or p == nil then
            local ok2, p2 = pcall(function() return AudioStreamPlayer.new() end)
            if not ok2 or p2 == nil then return nil end
            p = p2
        end
        -- 统一走 Master 总线。**不**在这里读 GODOT.audio_bus_music / audio_bus_sfx：
        -- 契约没有总线概念，而 Godot 默认工程只有 Master；宿主若将来想分组，
        -- 应该显式提供 audio_player_music / audio_player_sfx 节点（下面的分支已支持），
        -- 而不是让引擎去猜一个不存在的总线名（设不存在的 bus 会让播放静默失败）。
        setProp(p, "bus", "Master")
        local host = Bridge.node()
        if host ~= nil then
            pcall(function() host:add_child(p) end)
        end
        return p
    end

    local function getMusicPlayer()
        if musicPlayer ~= nil then return musicPlayer end

        -- ① 宿主显式提供的节点（host.gd 可以放一个在场景里，便于调总线/效果）
        local G = rawget(_G, "GODOT")
        local hostPlayer = nil
        if type(G) == "table" or type(G) == "userdata" then
            local ok, p = pcall(function() return G.audio_player_music end)
            if ok and p ~= nil then hostPlayer = p end
        end

        if hostPlayer ~= nil then
            musicPlayer = hostPlayer
        else
            musicPlayer = newPlayer()
        end

        if musicPlayer == nil then
            logOnce("no-player",
                "audio: 当前环境既没有 GODOT.audio_player_music 也创建不出 "
                .. "AudioStreamPlayer，音频将静默不播（游戏逻辑继续）")
            return nil
        end

        -- 拉：新节点必须立刻应用当前音量（与 LÖVE 的 Push+Pull 语义一致）
        setProp(musicPlayer, "volume_db", toDb(musicVolume / 128))
        return musicPlayer
    end

    local function getSfxPlayer()
        -- 优先复用没在播的
        for i = 1, #sfxPool do
            local p = sfxPool[i]
            if p ~= nil and getProp(p, "playing", false) ~= true then
                return p
            end
        end
        if #sfxPool < SFX_POOL_SIZE then
            -- 池里第一个节点优先用宿主显式提供的（host.gd 可以放到专用总线）
            local p = nil
            if #sfxPool == 0 then
                local G = rawget(_G, "GODOT")
                if type(G) == "table" or type(G) == "userdata" then
                    local ok, hp = pcall(function() return G.audio_player_sfx end)
                    if ok and hp ~= nil then p = hp end
                end
            end
            if p == nil then p = newPlayer() end
            if p ~= nil then
                sfxPool[#sfxPool + 1] = p
                return p
            end
            logOnce("no-player",
                "audio: 当前环境既没有 GODOT.audio_player_sfx 也创建不出 "
                .. "AudioStreamPlayer，音效将静默不播（游戏逻辑继续）")
            return nil
        end
        -- 池满：轮转覆盖最老的音效（短音效被截断比排队更接近原版行为）
        local p = sfxPool[sfxCursor]
        sfxCursor = sfxCursor % SFX_POOL_SIZE + 1
        return p
    end

    -- 音量缓存在文件上半部声明（节点工厂创建时就要用）。

    --- 设置音乐音量（0-128）
    -- 推 + 拉：立即应用到正在播放的 BGM，也作为后续新建节点的初值。
    -- 注意这里**不**为了设置音量而创建播放器 —— 启动时 audio_settings 会先推一次，
    -- 那时还没有任何音频对象，凭空 new 一个 AudioStreamPlayer 只是浪费。
    function M.setMusicVolume(value)
        musicVolume = clampVolume(value)
        if musicPlayer ~= nil then
            setProp(musicPlayer, "volume_db", toDb(musicVolume / 128))
        end
    end

    --- 取当前音乐音量（0-128）
    --
    -- 从正在使用的节点读回 volume_db 再还原：这样宿主/音频总线外部改动也能反映出来。
    -- dB 往返有浮点误差（64 → -6.0206 dB → 63.9988），取整还原成契约量程。
    function M.getMusicVolume()
        if musicPlayer ~= nil then
            local db = getProp(musicPlayer, "volume_db", nil)
            if type(db) == "number" then
                local v = fromDb(db) * 128
                return math.floor(v + 0.5)
            end
        end
        return musicVolume
    end

    --- 设置音效音量（0-128）
    -- 只有「拉」：音效播放器是池化复用的，每次播放时应用当前值。
    -- 已在播的短音效不受事后调节影响（与 LÖVE 实现一致）。
    function M.setSFXVolume(value)
        sfxVolume = clampVolume(value)
    end

    --- 取当前音效音量（0-128）
    function M.getSFXVolume()
        -- 音效没有常驻 source，读一个空闲池节点的 volume_db 没有意义
        -- （它可能是上一次播放时的值）；直接返回缓存值即可保证契约量程。
        return sfxVolume
    end

    -- ---------------------------------------------------------------------------
    -- 播放
    -- ---------------------------------------------------------------------------

    --- 播放一个**已确定**的文件（内部用；不做扩展名推测、不回落）
    -- @param path string 原始路径（未解析）
    -- @param loop boolean
    -- @return boolean
    local function playResolved(path, loop)
        local rp = resolvePath(path)
        if not fileExists(rp) then
            logOnce("missing:" .. rp, "audio: 文件不存在，跳过播放：" .. rp)
            return false
        end
        local stream = loadStream(rp, loop)
        if stream == nil then return false end

        local player = getMusicPlayer()
        if player == nil then return false end

        -- 顺序很重要：先 stop 再换 stream，最后 play。
        -- 若先设 stream 再 stop，某些 Godot 版本会让「新流被立刻停掉」，
        -- 表现成「第一首能播，切歌后静音」。
        pcall(function() player:stop() end)
        setProp(player, "stream", stream)
        setProp(player, "volume_db", toDb(musicVolume / 128))
        local ok = pcall(function() player:play() end)
        if not ok then
            logOnce("play-fail", "audio: AudioStreamPlayer:play() 失败：" .. rp)
            return false
        end
        return true
    end

    --- 播放背景音乐（完整文件名，不推测扩展名、不回落）
    -- @param filename string
    -- @return boolean
    function M.playMusic(filename)
        if type(filename) ~= "string" or filename == "" then return false end
        return playResolved(filename, true)
    end

    --- 播放音效（静态、即用即弃）
    -- @param filename string
    -- @return boolean
    -- 音效流缓存：路径 → AudioStream（false = 已知加载失败，避免反复重试）
    local sfxStreamCache = {}

    function M.playSFX(filename)
        if type(filename) ~= "string" or filename == "" then return false end

        local p = filename
        -- 与 LÖVE 实现一致：裸文件名（不带目录）补 sound/；已带目录的路径原样使用
        -- （MOD 音效是 "mods/<slug>/sound/xxx.wav"，不能被改写成 sound/mods/...）。
        if not isAbsolutePath(p) then
            local bare = not p:find("/", 1, true)
            if bare and p:sub(1, 6) ~= "sound/" then
                p = "sound/" .. p
            end
        end

        local rp = resolvePath(p)
        if not fileExists(rp) then
            logOnce("missing:" .. rp, "audio: 音效文件不存在，跳过播放：" .. rp)
            return false
        end

        -- **音效流缓存**（2026-12-06 真机定位）
        --
        -- 原来每次播放都 `loadStream(rp, false)` —— 即每次重新
        -- `AudioStreamWAV.load_from_file`（读盘 + 解码 WAV）。战斗里
        -- `PlayWavE(eft)` 在**第一次出特效**那一刻才被调用，实测这一帧
        -- 直接吃了 190ms（帧时间 194ms），正好把 p90 从 16.7ms 顶到 22ms
        -- → fps 50（p50 本来就是 60fps）。
        --
        -- AudioStream 是**可复用的资源**：同一个实例可以被多个
        -- AudioStreamPlayer 同时播放（Godot 会为每次 play 建独立的播放器）。
        -- 所以按路径缓存一份即可，语义不变、像素/声音输出不变。
        local cached = sfxStreamCache[rp]
        if cached == nil then
            cached = loadStream(rp, false) or false
            sfxStreamCache[rp] = cached
        end
        local stream = cached or nil
        if stream == nil then return false end

        local player = getSfxPlayer()
        if player == nil then return false end

        setProp(player, "stream", stream)
        setProp(player, "volume_db", toDb(sfxVolume / 128))
        local ok = pcall(function() player:play() end)
        return ok
    end

    --- 停止音乐
    --
    -- 不调 getMusicPlayer()：如果还没播过任何东西，为「停止」去造一个
    -- AudioStreamPlayer 毫无意义（而且会在没有音频能力的环境里白记一条警告）。
    function M.stopMusic()
        if musicPlayer == nil then return end
        pcall(function() musicPlayer:stop() end)
        -- 释放流引用，让 Godot 能回收解码缓冲（BGM 是流式，长曲目占内存）
        setProp(musicPlayer, "stream", nil)
    end

    -- ---------------------------------------------------------------------------
    -- playSequence：模板 + 扩展名候选 + sound/ 回落（逐分支对齐 LÖVE）
    -- ---------------------------------------------------------------------------

    -- 扩展名候选顺序必须与 LÖVE 版一致：.ogg → .mp3 → .mid。
    -- 理由（原实现注释）：自带 25 首只有 .ogg；MOD 的预渲染 .ogg 必须赢过源 .mid
    -- （LÖVE 的 libmodplug 忽略 SoundFont，音色明显更差）；.mid 只是「还没预渲染」
    -- 时的最后兜底 —— 而 Godot 上这条兜底本身不可用（见 MIDI 限制）。
    local MUSIC_EXTS = { ".ogg", ".mp3", ".mid" }

    local function hasExtension(p)
        return p:match("%.%w+$") ~= nil
    end

    local function firstExisting(stem)
        for i = 1, #MUSIC_EXTS do
            local cand = stem .. MUSIC_EXTS[i]
            if fileExists(resolvePath(cand)) then
                return cand
            end
        end
        return nil
    end

    -- 回落：MOD 引用的编号可能多于它实际带的曲目（BookCalamity 引到 51 但只带
    -- 0..23），找不到时退回**打包内置 sound/** 的同名文件。已在 sound/ 下则不再回落。
    local function bundledFallback(filepath)
        local base = filepath:match("([^/]+)$")
        if base == nil then return nil end
        local rp = resolvePath(filepath)
        if rp:find("res://sound/", 1, true) == 1 or rp:find("user://sound/", 1, true) == 1 then
            return nil
        end
        return firstExisting("sound/" .. base)
    end

    -- 与 LÖVE 的 resolveMusicFile 同语义：带扩展名的原样（存在才用），
    -- 不带的按候选顺序找，找不到再回落 sound/。
    local function resolveMusicFile(filepath)
        if hasExtension(filepath) then
            if fileExists(resolvePath(filepath)) then return filepath end
            return bundledFallback(filepath) or filepath
        end
        local found = firstExisting(filepath)
        if found ~= nil then return found end
        return bundledFallback(filepath) or filepath
    end

    --- 按游戏音乐编号播放（模板 + 扩展名候选 + sound/ 回落 + 循环）
    --
    -- opts 是契约预留位（当前 LÖVE 实现同样忽略）。
    -- @param id number
    -- @return boolean 是否真的开始播放
    function M.playSequence(id, opts)
        -- ① 只收 number：收字符串说明调用方走错了契约（应改用 playMusic），
        --    不能静默当文件名用 —— 那正是两个契约语义长期重叠的原因。
        if type(id) ~= "number" then
            log("audio.playSequence: expected number id, got " .. type(id)
                .. " (use playMusic for filenames)")
            return false
        end
        -- ② 负数编号 = 无音乐
        if id < 0 then return false end

        -- ③ 模板未注册：启动序列没跑或 app 模块没接上，明确失败
        local template = shared.musicTemplate
        if type(template) ~= "string" or template == "" then
            log("audio.playSequence: music template not registered "
                .. "(app.setMusicTemplate)")
            return false
        end

        -- ④ stem = string.format(template, id + startOffset)
        local offset = tonumber(shared.musicStartOffset) or 0
        local ok, stem = pcall(string.format, template, id + offset)
        if not ok or type(stem) ~= "string" then
            log("audio.playSequence: bad template " .. tostring(template))
            return false
        end

        -- 与 LÖVE 的 PlayMIDI 一致：模板若只给裸名（不含目录）则补 sound/ 前缀。
        -- CC.MIDIFile 本身就是 "sound/game%02d"，MOD 模板是 "mods/.../music/game%02d"，
        -- 两者都已带目录 → 这里是零改动路径。
        if not isAbsolutePath(stem) and not stem:find("/", 1, true)
            and stem:sub(1, 6) ~= "sound/" then
            stem = "sound/" .. stem
        end

        -- ⑤ 扩展名候选 → ⑥ sound/ 回落
        local file = resolveMusicFile(stem)
        if not fileExists(resolvePath(file)) then
            log("audio.playSequence: no playable candidate for id " .. tostring(id)
                .. " (stem=" .. stem .. ")")
            return false
        end

        -- ⑦ 循环播放
        return playResolved(file, true)
    end

    --- 播放视频
    --
    -- Godot 没有内建视频播放（需要额外插件），而游戏里 3 处调用都是死代码
    -- （game/data/start.mpg 根本不存在）。按 IMPL_CONTRACT 的决策直接返回 false，
    -- 不做「把 .mpg 当音频载入」那套 LÖVE 时代的糊弄实现。
    -- @return boolean 恒 false
    function M.playVideo(filename, skipKey)
        if type(filename) == "string" and filename ~= "" then
            logOnce("video", "audio.playVideo: Godot 无视频能力，返回 false（" .. filename .. "）")
        end
        return false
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
