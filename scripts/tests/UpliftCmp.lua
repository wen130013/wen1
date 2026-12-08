local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local terrain = require("gen.cartographer.terrain")
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 96, 96
local rng = RNG.new(RNG.hashString(pp.seed))
local base = terrain.buildTerrain(pp, rng:fork(), 6000/96)
local uSum, uMax, uNZ, eSum, upSum = 0, -math.huge, 0, 0, 0
local TUNE = CartoWorld.TUNE
for i = 0, 96*96-1 do
    local u = base.uplift[i] or 0
    uSum = uSum + u
    if u > uMax then uMax = u end
    if u > 0 then uNZ = uNZ + 1 end
    if base.elev[i] > 0 then
        eSum = eSum + base.elev[i]
        upSum = upSum + u + TUNE.cBase * base.elev[i]
    end
end
print(string.format("[Up] uplift: 和=%.3f 最大=%.4f 非零=%d", uSum, uMax, uNZ))
print(string.format("[Up] elev和=%.2f, up和=%.2f", eSum, upSum))
