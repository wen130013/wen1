print("[SP1] 开始")
local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local terrain = require("gen.cartographer.terrain")
local hydrology = require("gen.cartographer.hydrology")
local erosion = require("gen.cartographer.erosion")
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 96, 96
local W, H, N = 96, 96, 96*96
local rng = RNG.new(RNG.hashString(pp.seed))
local base = terrain.buildTerrain(pp, rng:fork(), 6000/W)
local elev, uplift = {}, {}
for i=0,N-1 do elev[i]=base.elev[i]; uplift[i]=base.uplift[i] end
hydrology.fillSmallDepressions(elev, W, H, 60, 0.06)
local function sum(t) local s=0; for i=0,N-1 do if (t[i] or 0)>0 then s=s+t[i] end end; return s end
print(string.format("[SP1] 填洼后 和=%.3f", sum(elev)))
local TUNE = CartoWorld.TUNE
erosion.streamPowerErosion(elev, uplift, W, H, 1, { kf=TUNE.kf, m=0.5, upliftRate=TUNE.uplift, diffusion=TUNE.diffusion })
print(string.format("[SP1] 1次streamPower后 和=%.3f", sum(elev)))
