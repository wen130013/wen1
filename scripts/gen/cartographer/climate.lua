-- 气候：纬度 + 海拔 → 温度；行星风带 → 降水；Whittaker 图 → 群系。
-- 移植自 cartographer/src/gen/climate.ts（只搬地形阶段需要的部分）。
local Noise = require("gen.cartographer.noise")
local util = require("gen.cartographer.util")

local M = {}

local clamp = util.clamp
local smoothstep = util.smoothstep

-- 群系编号与上游 Biome 枚举一致
M.Biome = {
    Ocean = 0, Lake = 1, IceCap = 2, Tundra = 3, Taiga = 4,
    TemperateForest = 5, TemperateRainforest = 6, Grassland = 7, Shrubland = 8,
    ColdDesert = 9, HotDesert = 10, Savanna = 11,
    TropicalSeasonalForest = 12, TropicalRainforest = 13,
    Alpine = 14, Beach = 15, Wetland = 16, SaltFlat = 17,
}

--- 某一行对应的纬度（上缘 latNorth → 下缘 latSouth 线性）
---@param p table
---@param y integer
---@param H integer
---@return number
function M.latitudeOf(p, y, H)
    return p.latNorth + (p.latSouth - p.latNorth) * (y / (H - 1))
end

--- 年均温（°C）：纬度 + 海拔递减 6.5°C/km + 海洋调节
---@return table 0-based Float32 等价表
function M.temperatureField(p, elev, coastDist, W, H, rng)
    local T = {}
    local n = Noise.new(rng)
    for y = 0, H - 1 do
        local lat = math.abs(M.latitudeOf(p, y, H))
        local base = 27 - 0.0066 * lat * lat + p.temperature
        local row = y * W
        for x = 0, W - 1 do
            local i = row + x
            local h = math.max(0, elev[i])
            -- 大陆度：远离海洋的内陆年均温略低（高纬冬季更冷）
            local cont = smoothstep(0, 120, coastDist[i]) * smoothstep(20, 60, lat) * 3
            T[i] = base - 6.5 * h - cont
                + 1.6 * n:fbm(x / H * 4, y / H * 4, 3)
                + 1.4 * n:fbm(x / H * 16 + 7, y / H * 16, 3)
        end
    end
    return T
end

--- 降水（mm/年）：沿行星风带逐行推进水汽，迎风坡多雨、背风坡雨影
---@return table
function M.precipitationField(p, elev, T, W, H, kmPerCell, rng)
    local P = {}
    local n = Noise.new(rng)
    local cellScale = kmPerCell / 5.86
    for y = 0, H - 1 do
        local lat = M.latitudeOf(p, y, H)
        local al = math.abs(lat)
        -- 风向：信风带(东风) / 西风带 / 极地东风
        local west = smoothstep(26, 34, al) * (1 - smoothstep(58, 66, al))
        local windDir = west > 0.5 and 1 or -1
        -- 大气环流纬向调制
        local band = 0.75
            + 0.8 * math.exp(-((lat / 11) ^ 2))
            - 0.42 * math.exp(-(((al - 25) / 7) ^ 2))
            + 0.3 * math.exp(-(((al - 50) / 11) ^ 2))
            - 0.35 * smoothstep(60, 85, al)
        local row = y * W
        local m = 1.0
        -- 走两圈，让水汽在边界处达到稳态
        for lap = 0, 1 do
            for s = 0, W - 1 do
                local x = windDir > 0 and s or (W - 1 - s)
                local i = row + x
                local h = elev[i]
                local t = T[i]
                local sat = clamp((t + 12) / 38, 0.08, 1)
                if h <= 0 then
                    m = m + (sat - m) * 0.08 * cellScale
                    if lap == 1 then P[i] = m * 900 * band end
                else
                    local xn = x + windDir
                    local hn = (xn >= 0 and xn < W) and math.max(0, elev[row + xn]) or h
                    local rise = math.max(0, hn - h)
                    -- 高空的饱和水汽量随海拔下降
                    local satAlt = sat * math.exp(-h / 3.2)
                    local rain = m * 0.0032 * cellScale + m * math.min(0.3, rise * 0.7)
                    if m > satAlt then rain = rain + (m - satAlt) * 0.08 end
                    rain = math.min(rain, m)
                    m = m - rain
                    -- 蒸散再循环：植被把一部分雨水还给大气
                    m = m + rain * 0.62 * clamp((t + 5) / 30, 0, 1)
                    if lap == 1 then
                        P[i] = rain * 210000 * band / cellScale + 90 * band
                    end
                end
            end
        end
    end
    util.blur(P, W, H, 4, 3)
    local nNil = 0
    for i = 0, W * H - 1 do
        if P[i] == nil then nNil = nNil + 1 end
    end
    if nNil > 0 then
        print(string.format("[Climate] ⚠️ blur 后 %d/%d 格降水为 nil", nNil, W * H))
    end
    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local i = y * W + x
            local v = 0.8 + 0.4 * (n:fbm(x / H * 3.5, y / H * 3.5, 4) * 0.5 + 0.5)
            P[i] = math.max(20, (P[i] or 0) * v * p.rainfall)
        end
    end
    return P
end

--- 潜在蒸散（mm/年）
---@param t number
---@return number
function M.pet(t)
    return math.max(60, 48 * t + 360)
end

--- Whittaker 图分类
---@param h number 海拔 km
---@param t number 温度 °C
---@param pr number 降水 mm
---@param slope number
---@param coast number 到海岸距离
---@return integer Biome 编号
function M.classifyBiome(h, t, pr, slope, coast)
    local B = M.Biome
    if t < -7 then return B.IceCap end
    if h > 2.6 and slope > 0.25 and t < 8 then return B.Alpine end
    if h > 3.4 and t < 12 then return B.Alpine end
    if t < 0 then return pr < 150 and B.ColdDesert or B.Tundra end
    if h < 0.012 and coast < 1.6 and slope < 0.04 and t > 4 then return B.Beach end
    if t < 7 then
        if pr < 170 then return B.ColdDesert end
        if pr < 300 then return t < 3 and B.Tundra or B.Grassland end
        return B.Taiga
    end
    if t < 18 then
        if pr < 210 then return t < 12 and B.ColdDesert or B.HotDesert end
        if pr < 500 then return B.Grassland end
        if pr < 760 then return B.Shrubland end
        if pr < 2100 then return B.TemperateForest end
        return B.TemperateRainforest
    end
    if pr < 320 then return B.HotDesert end
    if pr < 1000 then return B.Savanna end
    if pr < 1900 then return B.TropicalSeasonalForest end
    return B.TropicalRainforest
end

return M
