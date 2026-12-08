-- Cartographer 地形移植验证：跑地形阶段，统计耗时，存高程图供目视。
--   SHOT_MODE=1 <runtime> tests/CartoGenProbe.lua -tool_mode -graphicsheadless -nosound
-- 可选环境变量：
--   CARTO_W           宽度（默认 512），高度自动 = W*0.625
--   CARTO_SEED        种子
--   CARTO_OUT         输出 PNG 路径
--   CARTO_LAND        陆地占比 0.15~0.6
--   CARTO_PLATES      板块数
--   CARTO_MTN         山脉强度 0~2
--   CARTO_EROSION     侵蚀强度 0~2
--   CARTO_COAST       海岸破碎度 0~1
--   CARTO_TVARIANT    地形方案（同种子换细节）
local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")

local function envNum(name, def)
    local v = os.getenv(name)
    return v and tonumber(v) or def
end

local W = math.floor(envNum("CARTO_W", 512))
local H = math.floor(W * 0.625)
local OUT = os.getenv("CARTO_OUT") or "carto_terrain.png"

local function log(...) print("[Carto]", ...) end

local p = {}
for k, v in pairs(CartoWorld.DEFAULTS) do p[k] = v end
p.seed = os.getenv("CARTO_SEED") or p.seed
p.width = W
p.height = H
p.landRatio = envNum("CARTO_LAND", p.landRatio)
p.plates = math.floor(envNum("CARTO_PLATES", p.plates))
p.mountains = envNum("CARTO_MTN", p.mountains)
p.erosion = envNum("CARTO_EROSION", p.erosion)
p.coastRoughness = envNum("CARTO_COAST", p.coastRoughness)
p.terrainVariant = math.floor(envNum("CARTO_TVARIANT", 0))

log(string.format("参数 %dx%d seed=%s 陆地=%.2f 板块=%d 山=%.1f 侵蚀=%.2f 海岸=%.2f 地形方案=%d",
    W, H, p.seed, p.landRatio, p.plates, p.mountains, p.erosion, p.coastRoughness, p.terrainVariant))

-- 随机流：与上游 world.ts:73-85 一致。
-- terrainVariant 非 0 时另起一条流，只换地形细节，不动种子本身。
local seedNum = RNG.hashString(p.seed)
local rngT = RNG.new(seedNum):fork()
local rngE = RNG.new(seedNum):fork()
if p.terrainVariant ~= 0 then
    local tv = RNG.hashString(p.seed .. "#terrain" .. p.terrainVariant)
    rngT = RNG.new(tv):fork()
    rngE = RNG.new(tv):fork()
end

local t0 = os.clock()
local lastStage, lastPct = nil, 0
local rngC = RNG.new(seedNum):fork()
local result = CartoWorld.generate(p, rngT, rngE, function(stage, frac)
    local pct10 = math.floor(frac * 10)
    if stage ~= lastStage or pct10 ~= lastPct then
        lastStage, lastPct = stage, pct10
        log(string.format("  %-24s %3d%%", stage, math.floor(frac * 100)))
    end
end, rngC)
local ms = (os.clock() - t0) * 1000
log(string.format("地形生成完成：%.0f ms", ms))

-- 统计
local elev = result.elev
local N = W * H
local land, peak, trench = 0, -math.huge, math.huge
for i = 0, N - 1 do
    local e = elev[i]
    if e > 0 then land = land + 1 end
    if e > peak then peak = e end
    if e < trench then trench = e end
end
log(string.format("陆地 %.1f%%  最高 %.0f m  最深 %.0f m",
    land / N * 100, peak * 1000, trench * 1000))

-- 渲染成图（简单晕渲，只为自己看效果）
local function renderPng()
    local img = Image.new()
    img:SetSize(W, H, 4)

    local kmPerCell = result.kmPerCell
    local gxs, gys = {}, {}
    -- 先算梯度，避免重复计算
    for y = 0, H - 1 do
        local base = y * W
        local ym = y > 0 and (y - 1) * W or base
        local yp = y < H - 1 and (y + 1) * W or base
        for x = 0, W - 1 do
            local i = base + x
            local xm = x > 0 and x - 1 or x
            local xp = x < W - 1 and x + 1 or x
            local gx = (math.max(0, elev[base + xp]) - math.max(0, elev[base + xm])) / (2 * kmPerCell) * 12
            local gy = (math.max(0, elev[yp + x]) - math.max(0, elev[ym + x])) / (2 * kmPerCell) * 12
            gxs[i] = gx
            gys[i] = gy
        end
    end

    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            local gx, gy = gxs[i], gys[i]
            local l = math.sqrt(gx * gx + gy * gy + 1)
            local s = math.max(0, (-gx * -0.6 + -gy * -0.6 + 0.53) / l / 0.53)
            local h = elev[i]
            local r, g, b
            if h <= 0 then
                r = 30
                g = 50 + 40 * math.exp(h)
                b = 90 + 80 * math.exp(h * 2)
            else
                local t = math.min(1, h / 4)
                r = (120 + 120 * t) * s
                g = (140 + 90 * t) * s
                b = (100 + 110 * t) * s
            end
            if r < 0 then r = 0 elseif r > 255 then r = 255 end
            if g < 0 then g = 0 elseif g > 255 then g = 255 end
            if b < 0 then b = 0 elseif b > 255 then b = 255 end
            img:SetPixel(x, y, Color(r / 255, g / 255, b / 255, 1.0))
        end
    end
    return img
end

local okR, img = pcall(renderPng)
if okR and img then
    local okS, err = pcall(function() img:SavePNG(OUT) end)
    log(string.format("保存 %s -> %s", OUT, tostring(okS and "OK" or err)))
else
    log("渲染失败：" .. tostring(img))
end

-- 群系图（颜色照上游 render 的 BIOME_COL）
local BIOME_COL = {
    [0] = { 38, 68, 116 }, [1] = { 58, 108, 166 }, [2] = { 242, 246, 250 },
    [3] = { 158, 163, 138 }, [4] = { 58, 93, 68 }, [5] = { 78, 128, 78 },
    [6] = { 48, 108, 68 }, [7] = { 148, 173, 103 }, [8] = { 168, 163, 113 },
    [9] = { 188, 178, 148 }, [10] = { 218, 193, 138 }, [11] = { 188, 183, 108 },
    [12] = { 108, 158, 78 }, [13] = { 38, 108, 58 }, [14] = { 148, 143, 133 },
    [15] = { 223, 213, 173 }, [16] = { 61, 107, 82 }, [17] = { 216, 212, 200 },
}

local function renderBiome()
    if not result.biome then return nil end
    local bimg = Image.new()
    bimg:SetSize(W, H, 4)
    local cnt = {}
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local b = result.biome[base + x] or 0
            cnt[b] = (cnt[b] or 0) + 1
            local c = BIOME_COL[b] or { 255, 0, 255 }
            bimg:SetPixel(x, y, Color(c[1] / 255, c[2] / 255, c[3] / 255, 1.0))
        end
    end
    return bimg, cnt
end

local BM = { "海洋", "湖泊", "冰盖", "苔原", "泰加林", "温带森林", "温带雨林",
    "草原", "灌丛", "冷沙漠", "热沙漠", "稀树草原", "热带季风林", "热带雨林",
    "高山", "海滩", "湿地", "盐沼" }

local bok, bimg, cnt = pcall(renderBiome)
if bok and bimg then
    local bpath = OUT:gsub("%.png$", "") .. "_biome.png"
    local okS, err = pcall(function() bimg:SavePNG(bpath) end)
    log(string.format("群系图 %s -> %s", bpath, tostring(okS and "OK" or err)))
    -- 群系占比
    local parts = {}
    for b, n in pairs(cnt) do
        if b ~= 0 then parts[#parts + 1] = string.format("%s %.1f%%", BM[b + 1] or b, n / N * 100) end
    end
    table.sort(parts, function(a, b) return tonumber(a:match("([%d%.]+)%%$")) > tonumber(b:match("([%d%.]+)%%$")) end)
    log("陆上群系：" .. table.concat(parts, " · "))
else
    log("群系图失败：" .. tostring(bimg))
end

log("PROBE DONE")
