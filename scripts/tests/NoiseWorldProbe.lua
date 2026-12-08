-- 世界生成视觉验收（两种来源对比）
--   NW_SRC=noiseworld | cartographer
--   NW_W=384 NW_SEED=20261031 NW_LAND=0.42
--   .cli/UrhoXRuntime tests/NoiseWorldProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
-- 两条路都走和 RuntimeWorldPack 相同的渲染：WorldGenLua.renderTerrain + (噪声版) renderOverlay
local NW = require("gen.noiseworld")
local WGL = require("systems.WorldGenLua")
local CartoSource = require("systems.CartographerSource")

local SRC = os.getenv("NW_SRC") or "noiseworld"
local W = tonumber(os.getenv("NW_W") or "384") or 384
local SEED = tonumber(os.getenv("NW_SEED") or "20261031") or 20261031
local LAND = tonumber(os.getenv("NW_LAND") or "0.42") or 0.42
local OUT = os.getenv("NW_OUT") or ("/workspace/assets/image/carto/cmp_" .. SRC .. "_384.png")

local t0 = os.clock()
local elev, biome, land, acc, w
if SRC == "cartographer" then
    local ce, cb, cl, ca, cw, ch = CartoSource.generate(SEED, W, W, {
        landRatio = LAND,
        progress = function(stage, frac)
            print(string.format("[CMP]   %-22s %3d%%", stage, math.floor(frac * 100)))
        end,
    })
    elev, biome, land, acc = ce, cb, cl, ca
    W = cw or W
    if not elev then error("cartographer failed") end
else
    w = NW.generate({
        width = W, height = W, seed = SEED,
        landRatio = LAND,
    }, function(stage, frac)
        print(string.format("[CMP]   %-10s %3d%%", stage, math.floor(frac * 100)))
    end)
    elev, biome, land, acc = w.elev, w.biome, w.land, w.flow
end
local ms = (os.clock() - t0) * 1000

local landN = 0
for i = 0, W * W - 1 do if land[i] then landN = landN + 1 end end

local tr0 = os.clock()
local okR, errR = pcall(function()
    local img = WGL.renderTerrain(elev, biome, land, acc, W, W)
    local tr1 = os.clock()
    if w then NW.renderOverlay(img, w) end
    local tr2 = os.clock()
    local ok2 = pcall(function() img:SavePNG(OUT) end)
    local tr3 = os.clock()
    print(string.format("[CMP] renderTerrain=%.0fms overlay=%.0fms savePNG=%.0fms ok=%s",
        (tr1 - tr0) * 1000, (tr2 - tr1) * 1000, (tr3 - tr2) * 1000, tostring(ok2)))
end)
if not okR then
    print("[CMP] 渲染失败: " .. tostring(errR))
    local f = File("/workspace/_nw_render_err.txt", FILE_WRITE)
    if f then f:WriteString(tostring(errR) .. "\n"); f:Close() end
end

local f = File("/workspace/_nw_result.txt", FILE_WRITE)
if f then
    f:WriteString(string.format(
        "src=%s W=%d ms=%.0f land=%.1f%% rivers=%d cities=%d roads=%d save=%s out=%s\n",
        SRC, W, ms, landN / (W * W) * 100,
        w and #w.rivers or -1, w and #w.cities or -1, w and #w.roads or -1,
        tostring(ok), OUT))
    f:Close()
end
