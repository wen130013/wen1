local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local function log(...) print("[Runoff]", ...) end
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 128, 128
local sn = RNG.hashString(pp.seed)
local r = CartoWorld.generate(pp, RNG.new(sn):fork(), RNG.new(sn):fork(), nil, RNG.new(sn):fork())
local ro = r.runoff
local pr = r.precipitation
local mx, mxn, pmx = -math.huge, -math.huge, -math.huge
for i = 0, 128*128-1 do
    local v = ro[i] or 0
    if v > mx then mx = v end
    if pr and (pr[i] or 0) > pmx then pmx = pr[i] end
end
log(string.format("runoff 最大 %.4f，降水最大 %.1f", mx, pmx))
-- 手工累加验证：取一条下游路径看看
local flow = r.hydro.flow
local fmax, fmin = -math.huge, math.huge
local cnt = 0
for i = 0, 128*128-1 do
    local f = flow[i] or 0
    if f > fmax then fmax = f end
    if f < fmin then fmin = f end
    if f > 0.9 then cnt = cnt + 1 end
end
log(string.format("flow 最大 %.4f 最小 %.4f，>0.9 的格 %d", fmax, fmin, cnt))
