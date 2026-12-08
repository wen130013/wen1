-- Cartographer 地形 → RuntimeWorldPack 期望的格式。
-- 把 gen/cartographer 的输出（0-based 扁平表）转成 HeightmapSource 的返回约定，
-- 让编辑器「生成地图」能直接用上程序化世界。
local RNG = require("gen.cartographer.rng")
local CartoWorld = require("gen.cartographer.world")

local M = {}

-- 面板给出的是 0~100 的百分比档位，这里换算成 Cartographer 的参数
--   landRatio  0.15~0.6
--   plates     板块数（越多山脉越碎）
--   mountains  山脉强度 0~2
--   coastRoughness 海岸破碎度 0~1
M.PARAM_RANGE = {
    landMin = 0.15, landMax = 0.6,
    platesMin = 5, platesMax = 30,
}

-- Cartographer 的 18 种群系 → WorldGenLua 的 11 色（下游 renderTerrain 只认 0~10）
--   0 冰原 1 苔原 2 针叶林 3 温带林 4 草原 5 灌丛
--   6 稀树 7 沙漠 8 雨林 9 裸岩 10 雪峰
local BIOME_MAP = {
    [0] = 7,    -- Ocean（陆地分支不会走到，占位）
    [1] = 3,    -- Lake
    [2] = 0,    -- IceCap → 冰原
    [3] = 1,    -- Tundra → 苔原
    [4] = 2,    -- Taiga → 针叶林
    [5] = 3,    -- TemperateForest → 温带林
    [6] = 3,    -- TemperateRainforest → 温带林
    [7] = 4,    -- Grassland → 草原
    [8] = 5,    -- Shrubland → 灌丛
    [9] = 7,    -- ColdDesert → 沙漠
    [10] = 7,   -- HotDesert → 沙漠
    [11] = 6,   -- Savanna → 稀树
    [12] = 8,   -- TropicalSeasonalForest → 雨林
    [13] = 8,   -- TropicalRainforest → 雨林
    [14] = 9,   -- Alpine → 裸岩
    [15] = 5,   -- Beach → 灌丛（浅色海岸）
    [16] = 4,   -- Wetland → 草原（偏绿）
    [17] = 7,   -- SaltFlat → 沙漠
}

--- 生成地形，返回与 HeightmapSource.generate 相同形状的 6 个值。
---@param seed integer
---@param W integer
---@param H integer
---@param opts table { landRatio?, dispersion?, relief?, climate?, humidity?, plates?, tVariant?, progress? }
---@return table|nil elev, table|nil biome, table|nil land, table|nil acc, integer W, integer H
function M.generate(seed, W, H, opts)
    opts = opts or {}
    -- 🔴 硬上限（2026-10-30 实测下调）：面板的 clamp 只在输入框失焦时触发，
    --   玩家输入 2560 后直接点「开始生成」会绕过它 → 引擎 OOM 崩溃。
    --   这里做最后一道防线：单边 ≤640、总格数 ≤ 640×400。
    -- 2026-10-31：侵蚀简化后可以放宽（砍掉了粗侵蚀/雨滴/热力风化三道工序）
    local MAX_SIDE = 1536
    local MAX_PIXELS = 1536 * 1024
    W = math.max(32, math.floor(tonumber(W) or 256))
    H = math.max(32, math.floor(tonumber(H) or 160))
    if W > MAX_SIDE then W = MAX_SIDE end
    if H > MAX_SIDE then H = MAX_SIDE end
    if W * H > MAX_PIXELS then
        local k = math.sqrt(MAX_PIXELS / (W * H))
        W = math.max(32, math.floor(W * k))
        H = math.max(32, math.floor(H * k))
        print(string.format("[Carto] ⚠️ 尺寸超预算，已缩到 %d×%d", W, H))
    end

    local p = {}
    for k, v in pairs(CartoWorld.DEFAULTS) do p[k] = v end
    p.seed = tostring(opts.seedString or seed)
    p.width = W
    p.height = H

    -- 陆地占比：面板给 0~1
    p.landRatio = opts.landRatio or p.landRatio
    if p.landRatio < 0.15 then p.landRatio = 0.15 elseif p.landRatio > 0.6 then p.landRatio = 0.6 end

    -- 起伏强度（0~100）→ 山脉强度 0~2
    if opts.relief then
        p.mountains = (opts.relief / 100) * 2.0
    end
    -- 面板直接给的档位值优先
    if opts.mountains then p.mountains = opts.mountains end
    if opts.plates then p.plates = opts.plates end
    if opts.coastRough then p.coastRoughness = opts.coastRough end
    if opts.erosion then p.erosion = opts.erosion end

    -- 岛屿离散度（0~100）→ 海岸破碎度 + 板块数（未显式指定时才生效）
    if opts.dispersion and not opts.coastRough then
        local d = opts.dispersion / 100
        p.coastRoughness = 0.3 + d * 0.7
        if not opts.plates then p.plates = math.floor(6 + d * 24) end
    end

    -- 气候（-1~1）→ 气温偏移 ±15°C；湿润度 → 降水倍率 0.4~1.9
    if opts.climate then p.temperature = opts.climate * 15 end
    if opts.humidity then p.rainfall = 1.0 + opts.humidity * 0.9 end

    p.terrainVariant = opts.tVariant or 0

    -- 随机流：与上游 world.ts 一致
    local seedNum = RNG.hashString(p.seed)
    local rngT, rngE
    if p.terrainVariant ~= 0 then
        local tv = RNG.hashString(p.seed .. "#terrain" .. p.terrainVariant)
        rngT = RNG.new(tv):fork()
        rngE = RNG.new(tv):fork()
    else
        rngT = RNG.new(seedNum):fork()
        rngE = RNG.new(seedNum):fork()
    end
    local rngC = RNG.new(seedNum):fork()

    local result = CartoWorld.generate(p, rngT, rngE, opts.progress, rngC)

    -- 转成下游期望的形状：
    --   elev  陆地 0..1，海洋负值（Cartographer 本来就是 km，海洋为负）
    --   land  布尔表
    --   biome 群系编号
    --   acc   汇流量：下游 renderTerrain 用它画河（取最高 0.8% 画主河、0.2% 画支流），
    --         所以这里必须填**真实的河流流量**，不能再用降水近似。
    local n = W * H
    local elev, land, biome, acc = {}, {}, {}, {}
    local flow = result.hydro and result.hydro.flow
    local lakeId = result.hydro and result.hydro.lakeId
    for i = 0, n - 1 do
        local e = result.elev[i] or 0
        elev[i] = e
        land[i] = e > 0
        biome[i] = BIOME_MAP[result.biome and result.biome[i] or 7] or 4
        -- 🔴 2026-11-20 修（用户："为什么湖泊上也有 [河道]"）：
        --   原来湖泊格也照抄流量（注释说"避免湖面没水色"），
        --   但下游 renderTerrain **只按流量分位画河**、完全不认湖泊 →
        --   湖面整片被刷成河道蓝，看起来像"湖上长了河"。
        --   湖泊自己由群系/海拔上色，这里把流量清零，让河只画在真正的河道上。
        if flow and not (lakeId and lakeId[i] and lakeId[i] >= 0) then
            acc[i] = flow[i] or 0
        else
            acc[i] = 0
        end
    end

    return elev, biome, land, acc, W, H
end

return M
