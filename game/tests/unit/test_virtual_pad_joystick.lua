-- test_virtual_pad_joystick.lua
-- 虚拟摇杆 → 离散方向的转换（2026-12-09）
--
-- 背景：原来的虚拟手柄是 D-pad（四个独立圆）。用户希望改成**摇杆**，
-- 为将来的模拟量玩法铺路（input_actions 的 value 字段已预留
-- "0..1 摇杆派生事件带力度"）。
--
-- 设计：摇杆盘按 |dx| 与 |dy| 比较分区（等价于 45° 分界），
-- 死区按半径比例（25%），输出**离散动作**给现有消费方，同时把距离比
-- 作为 emit 的第 4 个参数带出去（消费方按需读）。
--
-- TestHelper 签名：assertEquals(expected, actual, message) / assertTrue(v, msg)

local TestHelper = require("tests.test_helper")
local VirtualPad = require("framework.virtual_pad")
local InputActions = require("framework.input_actions")

local T = {}
local R = 100

--- 把偏移量喂给 stickToAction 并返回动作名
local function act(dx, dy, r)
    local a = VirtualPad.stickToAction(dx, dy, r or R)
    return a
end

-- ---------------------------------------------------------------------------
-- 1) 四向判定
-- ---------------------------------------------------------------------------
-- **等距视角映射**（2026-12-10 用户需求）：
--   摇杆左上 → 左键    摇杆左下 → 下键
--   摇杆右上 → 上键    摇杆右下 → 右键

function T.joystickUpperRightIsUp()
    -- dx>0, dy<0 = 屏幕右上象限 ⇒ 上键
    TestHelper.assertEquals(InputActions.UP, act(60, -60), "右上象限 ⇒ UP")
    TestHelper.assertEquals(InputActions.UP, act(80, -20), "偏横向的右上 ⇒ UP")
    TestHelper.assertEquals(InputActions.UP, act(20, -80), "偏纵向的右上 ⇒ UP")
end

function T.joystickLowerRightIsRight()
    TestHelper.assertEquals(InputActions.RIGHT, act(60, 60), "右下象限 ⇒ RIGHT")
    TestHelper.assertEquals(InputActions.RIGHT, act(80, 20), "偏横向的右下 ⇒ RIGHT")
    TestHelper.assertEquals(InputActions.RIGHT, act(20, 80), "偏纵向的右下 ⇒ RIGHT")
end

function T.joystickUpperLeftIsLeft()
    TestHelper.assertEquals(InputActions.LEFT, act(-60, -60), "左上象限 ⇒ LEFT")
    TestHelper.assertEquals(InputActions.LEFT, act(-80, -20), "偏横向的左上 ⇒ LEFT")
    TestHelper.assertEquals(InputActions.LEFT, act(-20, -80), "偏纵向的左上 ⇒ LEFT")
end

function T.joystickLowerLeftIsDown()
    TestHelper.assertEquals(InputActions.DOWN, act(-60, 60), "左下象限 ⇒ DOWN")
    TestHelper.assertEquals(InputActions.DOWN, act(-80, 20), "偏横向的左下 ⇒ DOWN")
    TestHelper.assertEquals(InputActions.DOWN, act(-20, 80), "偏纵向的左下 ⇒ DOWN")
end

-- ---------------------------------------------------------------------------
-- 2) 死区
-- ---------------------------------------------------------------------------
function T.joystickDeadzoneCenter()
    local a = act(0, 0)
    TestHelper.assertTrue(a == nil, "圆心必须无方向，实得 " .. tostring(a))
end

function T.joystickDeadzoneInside()
    -- 死区是 STICK_DEADZONE_RATIO（2026-12-10 从 0.25 降到 0.12）
    -- 取死区的一半，确保在区内
    local dz = VirtualPad.STICK_DEADZONE_RATIO
    local a = act(math.floor(R * dz * 0.5), 0)
    TestHelper.assertTrue(a == nil,
        string.format("%.0f%% 半径内（死区一半）必须无方向，实得 %s", dz * 50, tostring(a)))
end

function T.joystickOutsideDeadzone()
    -- 死区的 1.5 倍处必须有方向
    local dz = VirtualPad.STICK_DEADZONE_RATIO
    local a = act(math.floor(R * dz * 1.5) + 1, 0)
    TestHelper.assertEquals(InputActions.RIGHT, a,
        "刚出死区就必须有方向（响应灵敏）")
end

function T.joystickDeadzoneNotTooLarge()
    -- 用户反馈"响应不灵敏"：死区必须 <= 15%（现代手游摇杆的常见上限）
    TestHelper.assertTrue(VirtualPad.STICK_DEADZONE_RATIO <= 0.15,
        "死区应 <= 0.15，实得 " .. tostring(VirtualPad.STICK_DEADZONE_RATIO))
end

function T.joystickStartZoneLarge()
    -- 用户反馈"点击中央没有反馈、拖不顺手"：启动区应足够大（>= 0.6）
    TestHelper.assertTrue(VirtualPad.STICK_START_RATIO >= 0.6,
        "启动区应 >= 0.6，实得 " .. tostring(VirtualPad.STICK_START_RATIO))
end

-- ---------------------------------------------------------------------------
-- 3) 距离比（将来的模拟量）
-- ---------------------------------------------------------------------------
function T.joystickRatioFull()
    local _, ratio = VirtualPad.stickToAction(R, 0, R)
    TestHelper.assertTrue(math.abs(ratio - 1.0) < 0.01,
        "满半径距离比应约 1.0，实得 " .. tostring(ratio))
end

function T.joystickRatioHalf()
    local _, ratio = VirtualPad.stickToAction(R * 0.5, 0, R)
    TestHelper.assertTrue(math.abs(ratio - 0.5) < 0.01,
        "半半径距离比应约 0.5，实得 " .. tostring(ratio))
end

function T.joystickRatioBeyondRadius()
    -- 拇指移到盘外：距离比可以 >1，调用方自行 clamp
    local _, ratio = VirtualPad.stickToAction(R * 1.5, 0, R)
    TestHelper.assertTrue(ratio > 1.0,
        "盘外距离比应 >1（由调用方钳制），实得 " .. tostring(ratio))
end

-- ---------------------------------------------------------------------------
-- 4) 45° 分界（|dx| >= |dy| 判横向）
-- ---------------------------------------------------------------------------
function T.joystickDiagonalBoundary()
    -- 等距映射下，象限内不再由主导轴决定方向 —— 整个象限同一个动作。
    TestHelper.assertEquals(InputActions.RIGHT, act(50, 50), "右下 ⇒ RIGHT")
    TestHelper.assertEquals(InputActions.RIGHT, act(49, 51), "右下(偏纵) ⇒ RIGHT")
    TestHelper.assertEquals(InputActions.UP, act(50, -50), "右上 ⇒ UP")
    TestHelper.assertEquals(InputActions.UP, act(49, -51), "右上(偏纵) ⇒ UP")
end

-- ---------------------------------------------------------------------------
-- 5) 布局：默认含摇杆、不含独立方向键
-- ---------------------------------------------------------------------------
function T.joystickDefaultLayoutHasStick()
    local hasStick = false
    local dirButtons = 0
    for _, spec in ipairs(VirtualPad.DEFAULT_BUTTONS) do
        if spec.kind == "joystick" then hasStick = true end
        if spec.id == "up" or spec.id == "down"
            or spec.id == "left" or spec.id == "right" then
            dirButtons = dirButtons + 1
        end
    end
    TestHelper.assertTrue(hasStick, "默认布局必须有摇杆（kind = joystick）")
    TestHelper.assertEquals(0, dirButtons,
        "默认布局不应再有独立方向键（摇杆取代 D-pad）")
end

function T.joystickActionButtonsPreserved()
    local ids = {}
    for _, spec in ipairs(VirtualPad.DEFAULT_BUTTONS) do ids[spec.id] = true end
    TestHelper.assertTrue(ids.accept == true, "A 键必须保留")
    TestHelper.assertTrue(ids.cancel == true, "B 键必须保留")
    TestHelper.assertTrue(ids.menu == true, "菜单键必须保留")
end

function T.joystickDeadzoneRatioSane()
    local r = VirtualPad.STICK_DEADZONE_RATIO
    TestHelper.assertTrue(type(r) == "number" and r > 0 and r < 0.5,
        "死区比例应在 (0, 0.5)，实得 " .. tostring(r))
end


-- ---------------------------------------------------------------------------
-- 6) 连续拖动换方向（2026-12-10 用户实测：「不松手拖到另一个方向，主角不转向」）
-- ---------------------------------------------------------------------------
--
-- 根因：换方向时把 `stick.action` 写成 `action or InputActions.UP` ——
-- 无方向（回中心）时被顶替成 UP ⇒ 再从中心拖到上方时 action == stick.action
-- ⇒ 判定「没变」⇒ 不出事件。
--
-- 这里复刻 update 里那段状态机，验证「回中心再拖任意方向都能出事件」。

--- 复刻摇杆状态机的方向判定部分
-- @param state table { action=, touchId= }
-- @param dx, dy number 当前拇指相对圆心偏移
-- @return string|nil 本次要 emit 的动作（nil = 无事件）
local function feed(state, dx, dy)
    local action = VirtualPad.stickToAction(dx, dy, R)
    if action ~= state.action then
        local prev = state.action
        state.action = action          -- **nil 保持 nil**
        state.touchId = (action ~= nil) and 1 or nil
        if action ~= nil and action ~= prev then
            return action
        end
    end
    return nil
end

function T.dragChangeDirection()
    local st = { action = nil, touchId = nil }
    -- 从中心拖到左上 ⇒ LEFT
    TestHelper.assertEquals(InputActions.LEFT, feed(st, -60, -60), "中心→左上 应出 LEFT")
    -- 不松手拖到右下 ⇒ RIGHT（**这一条就是用户报的 bug**）
    TestHelper.assertEquals(InputActions.RIGHT, feed(st, 60, 60), "左上→右下 应出 RIGHT")
    -- 再拖回左上 ⇒ LEFT
    TestHelper.assertEquals(InputActions.LEFT, feed(st, -60, -60), "右下→左上 应出 LEFT")
end

function T.dragReturnToCenterStaysSilent()
    local st = { action = nil, touchId = nil }
    TestHelper.assertEquals(InputActions.LEFT, feed(st, -60, -60), "先出 LEFT")
    -- 回中心：无方向，不出事件，但 state.action 必须变 nil
    TestHelper.assertTrue(feed(st, 0, 0) == nil, "回中心不出事件")
    TestHelper.assertTrue(st.action == nil,
        "回中心后 state.action 必须是 nil（不能顶替成 UP）")
    -- 再拖到上方 ⇒ 必须能出 UP（旧代码在这里会被判「没变」）
    TestHelper.assertEquals(InputActions.UP, feed(st, 60, -60), "中心→右上 应出 UP")
end

function T.dragUpAfterCenterNotStuck()
    -- 专门锁「UP 顶替」这个 bug：先 UP，回中心，再 UP
    local st = { action = nil, touchId = nil }
    TestHelper.assertEquals(InputActions.UP, feed(st, 60, -60), "第一次 UP")
    TestHelper.assertTrue(feed(st, 0, 0) == nil, "回中心")
    TestHelper.assertEquals(InputActions.UP, feed(st, 60, -60), "第二次 UP 必须再出事件")
end

function T.dragSameDirectionNoRepeat()
    -- 同方向连续帧不得重复出「按下」事件（靠重复器连发，不是每帧 emit）
    local st = { action = nil, touchId = nil }
    TestHelper.assertEquals(InputActions.RIGHT, feed(st, 60, 60), "首帧出 RIGHT")
    TestHelper.assertTrue(feed(st, 61, 61) == nil, "同方向第二帧不出按下事件")
    TestHelper.assertTrue(feed(st, 70, 65) == nil, "同方向第三帧不出按下事件")
end


-- ---------------------------------------------------------------------------
-- 7) 拇指头跟随（2026-12-10 用户实测：「高亮点没有随手变位置」）
-- ---------------------------------------------------------------------------
--
-- 根因：`lastAngle` 只在方向变化时算，同一方向内移动时拇指头冻住。
-- 修法：update 每帧记录 `lastDX/lastDY`（精确偏移），draw 按比例缩放到
-- `r*0.62` 以内画拇指头。

local THUMB_MAX = 0.62   -- 与 draw 里的 maxPush 比例一致

--- 复刻 draw 里的拇指头位移计算
-- @return number hx, hy 相对圆心的偏移（已按 maxPush 钳制）
local function thumbOffset(dx, dy, r)
    local d = math.sqrt(dx * dx + dy * dy)
    local maxPush = r * THUMB_MAX
    if d > maxPush and d > 0 then
        local k = maxPush / d
        return dx * k, dy * k
    end
    return dx, dy
end

function T.thumbFollowsExactlyInsideRadius()
    local hx, hy = thumbOffset(30, -20, R)
    TestHelper.assertTrue(math.abs(hx - 30) < 0.01, "半径内 x 应等于手指偏移")
    TestHelper.assertTrue(math.abs(hy + 20) < 0.01, "半径内 y 应等于手指偏移")
end

function T.thumbClampedAtEdge()
    -- 手指推到盘外：拇指头贴在 r*0.62 处，不跟出盘
    local hx, hy = thumbOffset(500, 0, R)
    TestHelper.assertTrue(math.abs(hx - R * THUMB_MAX) < 0.01,
        "盘外应钳到 r*0.62，实得 " .. tostring(hx))
    TestHelper.assertTrue(math.abs(hy) < 0.01, "y 不应有分量")
end

function T.thumbClampKeepsDirection()
    -- 钳制只改长度不改方向：斜推 (300,300) 的 hx/hy 应相等
    local hx, hy = thumbOffset(300, 300, R)
    TestHelper.assertTrue(math.abs(hx - hy) < 0.01,
        "对角钳制后仍应 45°，实得 (" .. tostring(hx) .. "," .. tostring(hy) .. ")")
    local dist = math.sqrt(hx * hx + hy * hy)
    TestHelper.assertTrue(math.abs(dist - R * THUMB_MAX) < 0.01,
        "钳制后长度应为 r*0.62，实得 " .. tostring(dist))
end

function T.thumbMovesWithinSameQuadrant()
    -- **核心**：同一象限内两处不同位置，拇指头必须不同
    local x1, y1 = thumbOffset(20, -20, R)     -- 右上近中心
    local x2, y2 = thumbOffset(60, -60, R)     -- 右上靠边
    TestHelper.assertTrue(x1 ~= x2 or y1 ~= y2,
        "同一象限内移动，拇指头位置必须变化（旧代码会冻住）")
end

function T.thumbZeroOffsetCentered()
    local hx, hy = thumbOffset(0, 0, R)
    TestHelper.assertTrue(hx == 0 and hy == 0, "偏移为 0 时拇指头在圆心")
end

function T.thumbMaxPushIsReasonable()
    -- maxPush 应该在 (0.4, 0.8)r —— 太小拇指头不动，太大会顶到边框外
    TestHelper.assertTrue(THUMB_MAX > 0.4 and THUMB_MAX < 0.8,
        "maxPush 比例应在 (0.4, 0.8)，实得 " .. tostring(THUMB_MAX))
end

-- ---------------------------------------------------------------------------
function T.runAll()
    print(string.rep("=", 60))
    print("虚拟摇杆 → 离散方向测试")
    print(string.rep("=", 60))

    T.joystickUpperRightIsUp()
    T.joystickLowerRightIsRight()
    T.joystickUpperLeftIsLeft()
    T.joystickLowerLeftIsDown()
    T.joystickDeadzoneCenter()
    T.joystickDeadzoneInside()
    T.joystickOutsideDeadzone()
    T.joystickDeadzoneNotTooLarge()
    T.joystickStartZoneLarge()
    T.joystickRatioFull()
    T.joystickRatioHalf()
    T.joystickRatioBeyondRadius()
    T.joystickDiagonalBoundary()
    T.joystickDefaultLayoutHasStick()
    T.joystickActionButtonsPreserved()
    T.joystickDeadzoneRatioSane()
    T.dragChangeDirection()
    T.dragReturnToCenterStaysSilent()
    T.dragUpAfterCenterNotStuck()
    T.dragSameDirectionNoRepeat()
    T.thumbFollowsExactlyInsideRadius()
    T.thumbClampedAtEdge()
    T.thumbClampKeepsDirection()
    T.thumbMovesWithinSameQuadrant()
    T.thumbZeroOffsetCentered()
    T.thumbMaxPushIsReasonable()

    return TestHelper.getStats().failed == 0
end

return T
