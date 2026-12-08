-- 验证 addTick 回调签名：只传一个 dt 参数
--   SHOT_MODE=1 <runtime> tests/TickSigProbe.lua -tool_mode -graphicsheadless -nosound
local SE = require("ui.ScenarioEditor")

local function log(...) print("[TickSig]", ...) end

-- 1) 正确签名 function(dt) 应该收到数字
local got1 = nil
local c1 = SE.addTick(function(dt) got1 = dt end)
SE.onUpdate(0.033)
c1()
log("function(dt) 收到 = " .. tostring(got1) .. "  类型=" .. type(got1))

-- 2) 两个参数：确认第二个是 nil
local gotA, gotB = nil, nil
local c2 = SE.addTick(function(a, b) gotA, gotB = a, b end)
SE.onUpdate(0.033)
c2()
log("function(a,b): a=" .. tostring(gotA) .. " b=" .. tostring(gotB))
log("若 b 是 nil，说明旧代码 function(_,dt) 的 dt 收不到值 → 这就是 bug")

-- 3) 复现旧写法的报错
local ok, err = pcall(function()
    local accT = 0
    local bad = function(_, dt)
        accT = accT + dt
    end
    bad(0.033)
end)
log("旧写法执行 = " .. tostring(ok) .. "  错误=" .. tostring(err))

log((got1 ~= nil and type(got1) == "number") and "PASS" or "FAIL")
