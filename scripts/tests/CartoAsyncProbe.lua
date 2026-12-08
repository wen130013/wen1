-- 验证协程分帧：生成放在 coroutine 里，每阶段 yield，主循环可刷新 UI
--   SHOT_MODE=1 <runtime> tests/CartoAsyncProbe.lua -tool_mode -graphicsheadless -nosound
local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")

local function log(...) print("[Async]", ...) end

local p = {}
for k, v in pairs(CartoWorld.DEFAULTS) do p[k] = v end
p.seed = "async-test"
p.width, p.height = 160, 100

local seedNum = RNG.hashString(p.seed)
local rngT = RNG.new(seedNum):fork()
local rngE = RNG.new(seedNum):fork()
local rngC = RNG.new(seedNum):fork()

-- 记录每次 yield 时的阶段
local stages = {}
local result

local co = coroutine.create(function()
    result = CartoWorld.generate(p, rngT, rngE, function(stage, frac)
        stages[#stages + 1] = { stage = stage, frac = frac }
    end, rngC)
end)

local resumes = 0
while coroutine.status(co) ~= "dead" do
    local ok, err = coroutine.resume(co)
    resumes = resumes + 1
    if not ok then
        log("FAIL 协程出错: " .. tostring(err))
        return
    end
    if resumes > 10000 then
        log("FAIL 协程没有收敛（>10000 次 resume）")
        return
    end
end

log(string.format("协程完成：resume %d 次（说明分成 %d 帧执行）", resumes, resumes))
log(string.format("收到进度回调 %d 次", #stages))

-- 检查：进度单调递增
local last = 0
local monotonic = true
for _, s in ipairs(stages) do
    if s.frac < last - 1e-9 then monotonic = false end
    last = s.frac
end
log("进度单调递增 = " .. tostring(monotonic))
log(string.format("最终进度 = %.2f", last))

-- 检查：结果完整
local okResult = result ~= nil and result.elev ~= nil and result.biome ~= nil
log("生成结果完整 = " .. tostring(okResult))

-- 抽样阶段名
local seen, order = {}, {}
for _, s in ipairs(stages) do
    if not seen[s.stage] then
        seen[s.stage] = true
        order[#order + 1] = s.stage
    end
end
log("阶段顺序：" .. table.concat(order, " → "))

local pass = okResult and monotonic and resumes > 1 and #stages > 1
log(pass and "ALL PASS" or "FAIL")
