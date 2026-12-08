local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")
local function log(...) print("[RDraw]", ...) end

local pp = {}
for k,v in pairs(CartoWorld.DEFAULTS) do pp[k]=v end
pp.seed, pp.width, pp.height = "river-test", 128, 128
local W, H = pp.width, pp.height
local sn = RNG.hashString(pp.seed)
local result = CartoWorld.generate(pp, RNG.new(sn):fork(), RNG.new(sn):fork(), nil, RNG.new(sn):fork())
local elev, rivers, lakes = result.elev, result.rivers or {}, result.hydro.lakes or {}

-- 画图：地形灰 + 河流蓝 + 湖泊浅蓝
local img = Image.new()
img:SetSize(W, H, 4)
local lakeSet = {}
for _, lk in ipairs(lakes) do
    for _, c in ipairs(lk.cells) do lakeSet[c] = true end
end
for y = 0, H - 1 do
    for x = 0, W - 1 do
        local i = y * W + x
        local h = elev[i]
        local r, g, b
        if lakeSet[i] then r, g, b = 90, 150, 220
        elseif h <= 0 then
            local t = math.min(1, -h / 4)
            r, g, b = 30 - 10*t, 60 - 20*t, 110 - 30*t
        else
            local t = math.min(1, h / 3)
            r, g, b = 110 + 100*t, 130 + 80*t, 100 + 90*t
        end
        img:SetPixel(x, y, Color(r/255, g/255, b/255, 1.0))
    end
end
-- 河流：加粗到 2px
for _, rv in ipairs(rivers) do
    local pts = rv.points
    for k = 1, #pts - 2, 2 do
        local x0, y0 = math.floor(pts[k]), math.floor(pts[k+1])
        for dy = 0, 1 do
            for dx = 0, 1 do
                local px, py = x0+dx, y0+dy
                if px >= 0 and py >= 0 and px < W and py < H then
                    img:SetPixel(px, py, Color(0.25, 0.55, 0.95, 1.0))
                end
            end
        end
    end
end
local ok = pcall(function() img:SavePNG("/workspace/_rivers.png") end)
log("存图 = " .. tostring(ok) .. "，河流 " .. #rivers .. " 条")
