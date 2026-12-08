local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local function log(...) print("[Flow]", ...) end
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 128, 128
local sn = RNG.hashString(pp.seed)
local r = CartoWorld.generate(pp, RNG.new(sn):fork(), RNG.new(sn):fork(), nil, RNG.new(sn):fork())
local flow = r.hydro.flow
local mx, mn = -math.huge, math.huge
local landN, above = 0, {}
for _, v in ipairs({0.01, 0.1, 0.5, 1, 2, 5, 10, 30, 90}) do above[v] = 0 end
for i = 0, 128*128-1 do
    local f = flow[i] or 0
    if r.elev[i] > 0 then
        landN = landN + 1
        if f > mx then mx = f end
        if f < mn then mn = f end
        for v in pairs(above) do if f >= v then above[v] = above[v] + 1 end end
    end
end
log(string.format("陆地格 %d，flow 范围 %.4f ~ %.2f", landN, mn, mx))
log("超过各阈值的格数：")
local keys = {}
for v in pairs(above) do keys[#keys+1] = v end
table.sort(keys)
for _, v in ipairs(keys) do
    log(string.format("  >= %6.2f : %5d 格 (%.1f%%)", v, above[v], above[v]/landN*100))
end
log(string.format("上游公式在 128 宽的阈值 = %.2f", 90 * (128/1024)^2))
