local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 160, 160
local sn = RNG.hashString(pp.seed)
local r = CartoWorld.generate(pp, RNG.new(sn):fork(), RNG.new(sn):fork(), nil, RNG.new(sn):fork())
local s = 0
local first = {}
for i = 0, 399 do
    s = s + r.elev[i]
    if i < 10 then first[#first+1] = string.format("%.4f", r.elev[i]) end
end
print(string.format("[Dump] 前400格高程和 = %.4f", s))
print("[Dump] 前10个: " .. table.concat(first, ", "))
