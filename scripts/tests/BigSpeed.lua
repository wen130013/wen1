print("[BS] 开始")
local RWP = require("systems.RuntimeWorldPack")
local W = tonumber(os.getenv("BS_W") or "384") or 384
local H = tonumber(os.getenv("BS_H") or tostring(W)) or W
local t0 = os.clock()
local ok, w = pcall(RWP.generate, 20261031, { w = W, h = H, provinceCount = 300, source = "cartographer" })
local ms = (os.clock()-t0)*1000
if ok and w then
    print(string.format("[BS] %dx%d -> %.0f ms, %d 省", W, H, ms, w.provinceCount or -1))
    pcall(function() w.terrainImg:SavePNG("/workspace/_big.png") end)
    -- 另存一张纯灰度高程图，用来区分"地形本身有问题"还是"配色渲染有问题"
    local res = require("gen.cartographer.world")
    -- 直接从 terrainTex 拿不到，改从 idImg 尺寸推断；这里用 elevation 重画
    local RNG2 = require("gen.cartographer.rng")
    local CW = require("gen.cartographer.world")
    local pp = {}
    for k,v in pairs(CW.DEFAULTS) do pp[k]=v end
    pp.seed, pp.width, pp.height = "20261031", W, H
    local sn = RNG2.hashString(tostring(20261031))
    local r2 = CW.generate(pp, RNG2.new(sn):fork(), RNG2.new(sn):fork(), nil, RNG2.new(sn):fork())
    local img = Image.new(); img:SetSize(W, H, 4)
    local mx = 0.001
    for i=0,W*H-1 do local e=r2.elev[i] or 0; if e>mx then mx=e end end
    for y=0,H-1 do for x=0,W-1 do
        local e = r2.elev[y*W+x] or 0
        local v = e > 0 and math.min(1, e/mx) or 0
        img:SetPixel(x,y,Color(v,v,v,1))
    end end
    pcall(function() img:SavePNG("/workspace/_big_elev.png") end)
else
    print("[BS] FAIL " .. tostring(w))
end
