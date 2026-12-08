-- 实测进度条每个上报点的时间间隔，找出"跳变"发生在哪
--   SHOT_MODE=1 <runtime> tests/ProgressTrace.lua -tool_mode -graphicsheadless -nosound
local RWP = require("systems.RuntimeWorldPack")

local function log(...) print("[Prog]", ...) end

local t0 = os.clock()
local samples = {}
local lastPct = -1

local co = coroutine.create(function()
    RWP.generate(20261031, {
        w = 384, h = 384, provinceCount = 300, source = "cartographer",
        progress = function(stage, frac)
            local pct = math.floor(frac * 100)
            -- 只在百分比变化时记录，避免刷屏
            if pct ~= lastPct then
                lastPct = pct
                samples[#samples + 1] = {
                    t = (os.clock() - t0) * 1000,
                    pct = pct,
                    stage = stage,
                }
            end
        end,
    })
end)

while coroutine.status(co) ~= "dead" do
    local ok, err = coroutine.resume(co)
    if not ok then log("FAIL " .. tostring(err)); return end
end

log(string.format("共 %d 个进度点，总耗时 %.0f ms", #samples, (os.clock() - t0) * 1000))
log("--- 每段耗时（超过 300ms 的标出来）---")
local prev = 0
for i, s in ipairs(samples) do
    local gap = s.t - prev
    prev = s.t
    if gap > 300 or i <= 3 or i == #samples then
        log(string.format("%3d%%  %6.0f ms  (+%5.0f)  %s%s",
            s.pct, s.t, gap, s.stage, gap > 300 and "   ← 卡在这里" or ""))
    end
end
