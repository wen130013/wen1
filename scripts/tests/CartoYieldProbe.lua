-- 验证：协程内 isyieldable 是否生效，以及回调能否穿透到 CartoWorld
--   SHOT_MODE=1 <runtime> tests/CartoYieldProbe.lua -tool_mode -graphicsheadless -nosound
local RWP = require("systems.RuntimeWorldPack")

local function log(...) print("[Yield]", ...) end

log("主线程 isyieldable = " .. tostring(coroutine.isyieldable and coroutine.isyieldable()))

local stages = {}
local world
local co = coroutine.create(function()
    log("协程内 isyieldable = " .. tostring(coroutine.isyieldable and coroutine.isyieldable()))
    world = RWP.generate(20261030, {
        w = 128, h = 80, provinceCount = 100, source = "cartographer",
        landRatio = 0.36, dispersion = 35,
        progress = function(stage, frac)
            stages[#stages + 1] = { stage = stage, frac = frac }
        end,
    })
end)

local n = 0
while coroutine.status(co) ~= "dead" do
    local ok, err = coroutine.resume(co)
    n = n + 1
    if not ok then log("FAIL " .. tostring(err)); return end
    if n > 5000 then log("FAIL 不收敛"); return end
end

log(string.format("resume %d 次，进度回调 %d 次", n, #stages))
if #stages > 0 then
    log("首个阶段: " .. stages[1].stage)
    log("末个阶段: " .. stages[#stages].stage .. string.format(" %.2f", stages[#stages].frac))
    local seen = {}
    for _, s in ipairs(stages) do seen[s.stage] = true end
    local uniq = {}
    for k in pairs(seen) do uniq[#uniq + 1] = k end
    log("不同阶段数 = " .. #uniq)
end
log("world 完整 = " .. tostring(world ~= nil and world.provinces ~= nil))
log((#stages > 3 and n > 3) and "ALL PASS" or "FAIL")
