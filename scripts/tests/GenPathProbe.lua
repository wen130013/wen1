-- 复现编辑器的生成协程路径：确认 tickFn 真能被驱动、进度真能推进
--   SHOT_MODE=1 <runtime> tests/GenPathProbe.lua -tool_mode -graphicsheadless -nosound
require("main")

local function log(...) print("[GenPath]", ...) end

log("__getPhase = " .. tostring(_G.__getPhase and _G.__getPhase()))

local SE = require("ui.ScenarioEditor")
log("onUpdate = " .. tostring(SE.onUpdate ~= nil))

-- 模拟 tickFn 的核心：协程 drive
local RWP = require("systems.RuntimeWorldPack")
local stages = {}
local co = coroutine.create(function()
    RWP.generate(20261030, {
        w = 128, h = 80, provinceCount = 100, source = "cartographer",
        progress = function(stage, frac)
            stages[#stages + 1] = { s = stage, f = frac }
        end,
    })
end)

local resumes = 0
while coroutine.status(co) ~= "dead" do
    local ok, err = coroutine.resume(co)
    resumes = resumes + 1
    if not ok then log("FAIL " .. tostring(err)); return end
    if resumes > 5000 then log("FAIL 不收敛"); return end
end

log(string.format("resume=%d 回调=%d", resumes, #stages))
log(string.format("首=%s 末=%s@%.2f",
    stages[1] and stages[1].s or "nil",
    stages[#stages] and stages[#stages].s or "nil",
    stages[#stages] and stages[#stages].f or -1))
log((resumes > 5 and #stages > 5) and "ALL PASS" or "FAIL")
