print("[CI] 开始")
local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local terrain = require("gen.cartographer.terrain")
local hydrology = require("gen.cartographer.hydrology")
local erosion = require("gen.cartographer.erosion")
local W, H, N = 96, 96, 96*96
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", W, H
local rng = RNG.new(RNG.hashString(pp.seed))
local base = terrain.buildTerrain(pp, rng:fork(), 6000/W)
local TUNE = CartoWorld.TUNE
local function sum(t) local s=0; for i=0,N-1 do if (t[i] or 0)>0 then s=s+t[i] end end; return s end
for _, iters in ipairs({1,2,5}) do
    local elev, uplift = {}, {}
    for i=0,N-1 do elev[i]=base.elev[i]; uplift[i]=base.uplift[i] end
    hydrology.fillSmallDepressions(elev, W, H, 60, 0.06)
    local up = {}
    for i=0,N-1 do up[i] = elev[i]>0 and (uplift[i] + TUNE.cBase*elev[i]) or 0 end
    erosion.coarseErosion(elev, up, W, H, math.max(2, 1), iters,
        { kf=TUNE.ckf, m=0.5, upliftRate=TUNE.cUplift, diffusion=TUNE.cDiff })
    print(string.format("[CI] 粗侵蚀 %d 次: 和=%.2f", iters, sum(elev)))
end
