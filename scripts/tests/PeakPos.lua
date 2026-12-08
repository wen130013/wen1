local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 160, 160
local sn = RNG.hashString(pp.seed)
local r = CartoWorld.generate(pp, RNG.new(sn):fork(), RNG.new(sn):fork(), nil, RNG.new(sn):fork())
local peak, pi = -math.huge, 0
for i = 0, 160*160-1 do if r.elev[i] > peak then peak = r.elev[i]; pi = i end end
print(string.format("[Peak] 我们峰 %.0fm @ i=%d (x=%d,y=%d)", peak*1000, pi, pi%160, (pi - pi%160)//160))
local arr = {}
for i = 0, 160*160-1 do if r.elev[i] > 0 then arr[#arr+1] = r.elev[i] end end
table.sort(arr, function(a,b) return a > b end)
local top = {}
for i = 1, math.min(10, #arr) do top[i] = string.format("%.0f", arr[i]*1000) end
print("[Peak] 最高10个(m): " .. table.concat(top, ", "))
