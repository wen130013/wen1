print("[EO] 开始")
local RNG = require("gen.cartographer.rng")
local CW = require("gen.cartographer.world")
local W = tonumber(os.getenv("EO_W") or "384") or 384
local H = tonumber(os.getenv("EO_H") or tostring(W)) or W
local pp = {}
for k,v in pairs(CW.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "20261031", W, H
local sn = RNG.hashString(pp.seed)
local t0 = os.clock()
local r = CW.generate(pp, RNG.new(sn):fork(), RNG.new(sn):fork(), nil, RNG.new(sn):fork())
print(string.format("[EO] 生成 %.0f ms", (os.clock()-t0)*1000))
local img = Image.new(); img:SetSize(W, H, 4)
local mx = 0.001
for i=0,W*H-1 do local e=r.elev[i] or 0; if e>mx then mx=e end end
for y=0,H-1 do for x=0,W-1 do
    local e = r.elev[y*W+x] or 0
    local v = e > 0 and math.min(1, e/mx) or 0
    img:SetPixel(x,y,Color(v,v,v,1))
end end
pcall(function() img:SavePNG("/workspace/_elev_" .. W .. ".png") end)
print("[EO] 存图完成 mx=" .. string.format("%.2f", mx))
