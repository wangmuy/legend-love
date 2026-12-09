

-- 配置文件
--为了简化处理，配置文件也用lua编写
--保存C程序读取的参数和lua程序中需要经常调整的参数。lua的其他参数仍然放在jyconst.lua中

CONFIG={};

CONFIG.Debug=0;         --输出调试和错误信息，=0不输出 =1 输出信息在debug.txt和error.txt到当前目录
CONFIG.DEBUG_FILE="debug.txt";
CONFIG.ERROR_FILE="error.txt";

--窗口设置类别。小于640*480(最小为320*240) 设为0，大于等于640*480 设为1
--目前只做了这两个类别，其他分辨率虽然可用，信息都能够显示，但是显示效果不一定好看。
--如果想在其他分辨率下美化显示效果，可以自行在jyconst.lua中修改相应的数据
CONFIG.Type= 1;

CONFIG.Rotate=0;         --屏幕是否旋转  0 不旋转 1 右转90度。CONFIG.Width/Height仍然为未旋转前的屏幕宽高
                         --目前旋转暂时不支持播放mpeg

CONFIG.Width  = 1024;       -- 游戏图形窗口宽
CONFIG.Height = 768;      -- 游戏图形窗口宽

CONFIG.bpp  =16          -- 全屏时像素色深，一般为16或者32。在窗口模式时直接采用当前屏幕色深，此设置无效
                         -- 不支持8位色深。为提高速度，建议使用16位色深。
						 -- 24位未经过测试，不保证正确显示

CONFIG.FullScreen=0      -- 启动时是否全屏  1 全屏 0 窗口
CONFIG.EnableSound=1     -- 是否打开声音    1 打开 0 关闭   关闭了在游戏中无法打开

CONFIG.KeyRepeat=0       -- 是否激活键盘重复 0 不激活，只在走路菜单时键盘重复，1激活，包括对话的所有时候键盘均重复
CONFIG.KeyRepeatDelay =300;   --第一次键盘重复等待ms数
CONFIG.KeyRepeatInterval=40;  --一秒钟重复次数

CONFIG.XScale = 18    -- 贴图宽度的一半
CONFIG.YScale = 9     -- 贴图高度的一半

-- **主地图飘云开关**（用户实测 2026-12-08）
--
-- 云层是纯装饰：60 朵云各自 mix 颜色、各自一张 GPU 纹理，
-- 真机 MI MAX 2 实测「小场景→大地图」里 `loadClouds` 单独吃 **1349ms**
-- （createFromRGBA 910 + bake 436）。关掉可省掉这一整段。
--
-- 默认 1（开，与原版一致）；Android 版由 `boot_godot.lua` 覆写为 0。
CONFIG.CloudEnabled = 1

-- **战斗绘制排障开关**（默认 0 = 关闭）
--
-- =1 时每次 `EngineAPI.map.drawBattle` 都会打印 flag/镜头/两级缓存状态到
-- logcat（见 engine-godot/impl/map.lua 的 [BD] 日志）。用于定位
-- 「回合结束后角色消失 + 地面黑块」这类只在真实游玩中出现、探针复现不了的问题。
-- **平时必须保持 0**：每帧多行 print 会显著拖慢帧率。
CONFIG.BattleDrawTrace = 0


--设置各个数据文件的路径，如果是其他目录标志和windows不同的OS, 如linux，则改为合适的路径
CONFIG.CurrentPath =""
CONFIG.DataPath=CONFIG.CurrentPath .. "data/";
CONFIG.PicturePath=CONFIG.CurrentPath .. "pic/";
CONFIG.SoundPath=CONFIG.CurrentPath .. "sound/";
CONFIG.ScriptPath=CONFIG.CurrentPath .. "script/";
CONFIG.OldEventPath=CONFIG.ScriptPath .. "oldevent/";
CONFIG.NewEventPath=CONFIG.ScriptPath .. "newevent/";

CONFIG.JYMain_Lua=CONFIG.ScriptPath .. "jymain.lua";   --lua主程序名

--显示字体文件。如果是windows，可直接给出系统目录下的字体名。
--其他系统可以找个合适的truetype字体复制到游戏data或其他目录下，在这里给出路径和文件名
CONFIG.FontName="simsun.ttf";

--显示主地图x和y方向增加的贴图数，以保证所有贴图能全部显示
CONFIG.MMapAddX=4;
CONFIG.MMapAddY=4;
CONFIG.SMapAddX=2;
CONFIG.SMapAddY=16;
CONFIG.WMapAddX=2;
CONFIG.WMapAddY=18;

-- 音量（已迁移到统一的设置系统，见 framework/audio_settings.lua）
--
-- 下面两行是**历史遗留**，自建立起就没有任何读取点，已不再生效。
-- 保留为注释是为了记录原版量程与默认值：
--
--   CONFIG.MusicVolume=16;   -- 原版：音乐音量，量程 0-128（= 12.5%）
--   CONFIG.SoundVolume=32;   -- 原版：音效音量，量程 0-128（= 25%）
--
-- 现在的音量：
--   * 定义   framework/audio_settings.lua（Settings.define）
--   * 默认   音乐 64/128（50%）、音效 90/128（70%）
--   * 可调   大地图「系统」与开始菜单「设置」，玩家修改后持久化到
--            settings.ini
--   * MOD    kysmod.ini 的 [music] VOLUME / VOLUMEWAV 原样注入 Settings
--            的 mod 层（量程同为 0-128，零换算）
--
-- 量程说明：0-128 是 SDL_mixer 的 MIX_MAX_VOLUME，原版引擎的 Mix_Volume
-- 就用这个范围。LÖVE 的 Source:setVolume 是 0-1 线性振幅，
-- 引擎侧按 value/128 线性映射（精确等值，不做平方变换）。

local LargeMemory=1;             --设置内存使用方式 1 多使用内存，0 少使用内存

if LargeMemory==1 then
     --贴图缓存数量，一般500-1000。如果在debug.txt中经常出现"pic cache is full"，可以适当增加
    CONFIG.MAXCacheNum=1000;
	CONFIG.CleanMemory=0;         --场景切换时是否清理lua内存。0 不清理 1 清理
	CONFIG.LoadFullS=1;           --1 整个S*文件载入内存 0 只载入当前场景，由于S*有4M多，这样可以节约很多内存
	CONFIG.LoadMMapType=0;        --加载主地图文件(5个002文件)的类型  0 全部载入 1 载入主角附近的行 2 载入主角附近的行和列
	                              --类型2占用内存最少，但是在手机等设备上载入时间较长，在主角走动时会卡一下
								  --类型1占用内存较多，载入时间比2要少，一般不会有卡的感觉

	CONFIG.PreLoadPicGrp=1;       --1 预加载贴图文件*.grp, 0 不预加载。预加载可以避免走路偶尔停顿和战斗出招停顿。但占用内存
else
    CONFIG.MAXCacheNum=500;
	CONFIG.CleanMemory=1;
	CONFIG.LoadFullS=0;
	CONFIG.LoadMMapType=1;
	CONFIG.PreLoadPicGrp=0;
end

CONFIG.LoadMMapScope=0;          --部分加载主地图文件时的加载范围。坐标变化超过此值时就重新加载。此值*4即为实际加载的数据大小。
                                 --一般可以取为0。由程序自动计算。
								 --如果比程序计算出的值小，则使用自动计算的值

--设置屏幕显示刷新方式 0 全部刷新显示， 1 只刷新屏幕变化部分。
--设为1 可以在主角坐标不变时加快显示主地图和场景地图的速度，以及战斗出招和效果速度，从而降低CPU占用率。
--此时为加快显示速度，场景中旗帜的飘动被禁止，战斗自动出招时也不会显示人物头像。
CONFIG.FastShowScreen=1;


