-- run_tests.lua
-- 在 Godot headless 里跑 game/tests/test_runner.lua（A 方案）
--
-- 目的：**在 Godot 上重跑 LÖVE 版的 4380 条断言**，作为移植正确性的机器判据。
-- 比"实机截图看起来对"强得多 —— 截图只能证明"画出了东西"，
-- 测试能证明"97 个契约的语义与 LÖVE 版一致"。
--
-- 调用方式（host.gd 检测到 --test 参数时）：
--   godot --headless --path game/ -- --test
--
-- **三处与 LÖVE 环境的差异，都在这里抹平**：
--   ① `package.path` 不含 res:// → 必须补（实测：补了之后 require 才工作）
--   ② 测试框架用 `io.open` 读源码，而 io.open 不认 res:// 前缀。
--      但 Godot 启动时 CWD = 项目目录，所以**相对路径可以**（实测 len=2149）
--   ③ `arg` 表存在但内容不同（Godot 的参数在 OS.get_cmdline_user_args）

local M = {}

-- ① package.path：必须先补 res://，否则 framework/script/tests 全都 require 不到
local function patchPackagePath()
    local p = package.path or ""
    if p:find("res://", 1, true) then return end
    -- res://?.lua 覆盖 `require("framework.config")` → res://framework/config.lua
    -- res://?/init.lua 覆盖 `require("tests")` → res://tests/init.lua
    package.path = "res://?.lua;res://?/init.lua;" .. p
end

-- ③ 把 Godot 的用户参数伪装成 LÖVE 的 arg 表
--    测试框架读 `arg[0]` 判断"是否直接运行"、读 `arg[1]` 选模块
local function patchArg(moduleName)
    local g = rawget(_G, "arg")
    if type(g) ~= "table" then
        g = {}
        rawset(_G, "arg", g)
    end
    g[0] = g[0] or "test_runner.lua"
    if moduleName and moduleName ~= "" then
        g[1] = moduleName
    end
end

--- 跑测试
-- @param moduleName string|nil 只跑指定模块；nil = 全跑
-- @return table { pass=, fail=, total= }
function M.run(moduleName)
    patchPackagePath()
    patchArg(moduleName)

    print("")
    print("===========================================================")
    print("  EngineAPI on Godot — reusing the LÖVE test suite")
    print("  package.path = " .. tostring(package.path):sub(1, 80))
    print("===========================================================")

    local ok, err = pcall(function()
        local TestRunner = require("tests.test_runner")
        if moduleName and moduleName ~= "" then
            TestRunner.runModule(moduleName)
        else
            TestRunner.runAll()
        end
    end)

    if not ok then
        print("[TEST HARNESS ERROR] " .. tostring(err))
        return { pass = 0, fail = 1, total = 1, error = tostring(err) }
    end

    -- 从 TestHelper 读计数（它是全局单例）
    local okH, TestHelper = pcall(require, "tests.test_helper")
    if okH and TestHelper then
        local r = {
            pass = TestHelper.passCount or 0,
            fail = TestHelper.failCount or 0,
            total = TestHelper.testCount or 0,
        }
        print("")
        print(string.format("=== RESULT: %d passed, %d failed, %d total ===",
            r.pass, r.fail, r.total))
        return r
    end
    return { pass = 0, fail = 0, total = 0 }
end

--- 供 host.gd 调用的入口（读 GODOT 表里的 wantTest 标志）
function M.maybeRun()
    local G = rawget(_G, "GODOT")
    if not G or not G.run_tests then return false end
    M.run(G.test_module)
    return true
end

return M
