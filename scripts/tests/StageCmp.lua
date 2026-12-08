print("[Cmp] 脚本开始")
local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local terrain = require("gen.cartographer.terrain")
local hydrology = require("gen.cartographer.hydrology")
local erosion = require("gen.cartographer.erosion")
local util = require("gen.cartographer.util")
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 160, 160
local W, H, N = pp.width, pp.height, pp.width*pp.height
local sn = RNG.hashString(pp.seed)
local rng = RNG.new(sn)
local rT, rE = rng:fork(), rng:fork()
local function sum(t) local s=0; for i=0,N-1 do if (t[i] or 0) > 0 then s=s+t[i] end end; return s end
local function peak(t) local m=-math.huge; for i=0,N-1 do if (t[i] or 0)>m then m=t[i] end end; return m end
local kmPerCell = 6000/W
local base = terrain.buildTerrain(pp, rT, kmPerCell)
local elev = {}; local uplift = {}
for i=0,N-1 do elev[i]=base.elev[i]; uplift[i]=base.uplift[i] end
print(string.format("[Cmp] [1] 造山后 和=%.2f 峰=%.0fm", sum(elev), peak(elev)*1000))
hydrology.fillSmallDepressions(elev, W, H, 60, 0.06)
print(string.format("[Cmp] [2] 填洼后 和=%.2f 峰=%.0fm", sum(elev), peak(elev)*1000))
local TUNE = CartoWorld.TUNE
local cIters = util.round(TUNE.cIters * math.min(1.5, pp.erosion))
local up = {}
for i=0,N-1 do up[i] = elev[i]>0 and (uplift[i] + TUNE.cBase*elev[i]) or 0 end
erosion.coarseErosion(elev, up, W, H, math.max(2, util.round(W/256)), cIters,
    { kf=TUNE.ckf, m=0.5, upliftRate=TUNE.cUplift, diffusion=TUNE.cDiff })
print(string.format("[Cmp] [3] 粗侵蚀 和=%.2f 峰=%.0fm", sum(elev), peak(elev)*1000))
