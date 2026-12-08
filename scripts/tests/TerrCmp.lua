local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 160, 160
local sn = RNG.hashString(pp.seed)
local r = CartoWorld.generate(pp, RNG.new(sn):fork(), RNG.new(sn):fork(), nil, RNG.new(sn):fork())
local land, peak, mean, n = 0, -math.huge, 0, 0
for i = 0, 160*160-1 do
    local e = r.elev[i]
    if e > 0 then land = land + 1; mean = mean + e; n = n + 1 end
    if e > peak then peak = e end
end
print(string.format("[Terr] 我们: 陆地 %.1f%% 峰值 %.0fm 均高 %.0fm", land/(160*160)*100, peak*1000, mean/n*1000))
