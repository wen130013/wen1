-- CartographerSource 接入验证：确认 RuntimeWorldPack 真的走程序化生成
--   SHOT_MODE=1 <runtime> tests/CartoChainProbe.lua -tool_mode -graphicsheadless -nosound
local RWP = require("systems.RuntimeWorldPack")

local function log(...) print("[Chain]", ...) end

local t0 = os.clock()
local world = RWP.generate(20261030, {
    w = 256, h = 160, provinceCount = 400, source = "cartographer",
    landRatio = 0.36, dispersion = 35,
    plates = 14, mountains = 1.0, coastRough = 0.55, erosion = 1.0,
    climate = 0, humidity = 0,
})
local ms = (os.clock() - t0) * 1000

if not world then
    log("FAIL 生成返回 nil")
    return
end

log(string.format("生成完成 %.0f ms  省份=%s  fellBack=%s",
    ms, tostring(world.provinceCount), tostring(world.fellBack)))

-- 关键检查：地形纹理与省 ID 纹理都拿到了
log("terrainTex = " .. tostring(world.terrainTex ~= nil))
log("idTex      = " .. tostring(world.idTex ~= nil))
log("provinces  = " .. tostring(#(world.provinces or {})))

-- 省份抽样
local ps = world.provinces or {}
for i = 1, math.min(3, #ps) do
    local p = ps[i]
    log(string.format("  省%d 中心=(%s,%s) 面积=%s 邻省=%d",
        p.id, tostring(p.center[1]), tostring(p.center[2]),
        tostring(p.area), #(p.neighbors or {})))
end

-- 陆地占比（从 id 图统计粗略：省 id > 0 的像素）
local landPct = 0
if world.idImg then
    -- 用 provinces 的 area 求和 / 总像素
    local total = 0
    for _, p in ipairs(ps) do total = total + (p.area or 0) end
    landPct = total / (256 * 160) * 100
end
log(string.format("陆地（按省面积估）%.1f%%", landPct))

local okImg = pcall(function() world.terrainImg:SavePNG("chain_terrain.png") end)
log("存地形图 = " .. tostring(okImg))

log("PROBE DONE")
