local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local function log(...) print("[River]", ...) end
local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 128, 128
local sn = RNG.hashString(pp.seed)
local t0 = os.clock()
local ok, result = pcall(CartoWorld.generate, pp, RNG.new(sn):fork(), RNG.new(sn):fork(), nil, RNG.new(sn):fork())
if not ok then log("FAIL " .. tostring(result)); return end
local rivers, lakes = result.rivers or {}, result.hydro and #result.hydro.lakes or 0
local pts, longest = 0, 0
for _, r in ipairs(rivers) do
    local n = #r.points / 2
    pts = pts + n
    if n > longest then longest = n end
end
log(string.format("%.0f ms | 河流 %d 条 总点 %d 最长 %d | 湖泊 %d", (os.clock()-t0)*1000, #rivers, pts, longest, lakes))
log((#rivers > 0) and "PASS" or "FAIL")
