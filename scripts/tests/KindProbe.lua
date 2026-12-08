-- 验证 6 种地图类型
local M = {}

local MAP_KINDS = {
    { label = "大陆",     landPct = 36, continents = 0, minIslandPct = 0.45, plates = 10 },
    { label = "群岛",     landPct = 40, continents = 0, minIslandPct = 0.05, plates = 28, landSource = "noise", template = "archipelago", mainNoise = 5 },
    { label = "单一大陆", landPct = 35, continents = 1, minIslandPct = 0.45, plates = 10 },
    { label = "双大陆",   landPct = 36, continents = 2, minIslandPct = 0.45, plates = 10 },
    { label = "三大陆",   landPct = 36, continents = 3, minIslandPct = 0.45, plates = 10 },
    { label = "多大陆",   landPct = 40, continents = 6, minIslandPct = 0.45, plates = 20 },
}

local SEA_PX  = 0xFFD4B79C
local LAND_PX = 0xFFCECCCB

local function savePNG(land, BW, BH, scale, path)
    local img = Image.new()
    img:SetSize(BW * scale, BH * scale, 4)
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local v = land[by * BW + bx] and LAND_PX or SEA_PX
            for sy = 0, scale - 1 do
                for sx = 0, scale - 1 do
                    img:SetPixelInt(bx * scale + sx, by * scale + sy, v)
                end
            end
        end
        if by % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    img:SavePNG(path)
end

local function countBlocks(land, BW, BH, minPct)
    local seen, sizes, total = {}, {}, 0
    for i = 0, BW * BH - 1 do if land[i] then total = total + 1 end end
    for i = 0, BW * BH - 1 do
        if land[i] and not seen[i] then
            local stack, n = { i }, 0
            seen[i] = true
            local head = 1
            while head <= #stack do
                local c = stack[head]; head = head + 1
                n = n + 1
                local y, x = c // BW, c % BW
                if x > 0 and land[c-1] and not seen[c-1] then seen[c-1]=true; stack[#stack+1]=c-1 end
                if x+1 < BW and land[c+1] and not seen[c+1] then seen[c+1]=true; stack[#stack+1]=c+1 end
                if y > 0 and land[c-BW] and not seen[c-BW] then seen[c-BW]=true; stack[#stack+1]=c-BW end
                if y+1 < BH and land[c+BW] and not seen[c+BW] then seen[c+BW]=true; stack[#stack+1]=c+BW end
            end
            if n >= total * minPct then sizes[#sizes+1] = n end
        end
    end
    table.sort(sizes, function(a,b) return a > b end)
    return sizes, total
end

function Start()
    print("================ KindProbe ================")
    local WGL = require("systems.WorldGenLua")
    local seed = 1068

    for idx, k in ipairs(MAP_KINDS) do
        local elev, biome, land, BW, BH =
            WGL.tileTerrain(1536, 1536, seed, {
                useWatershed = true, landRatio = k.landPct / 100.0,
                blockSize = 8, template = "continent",
                continentCount = k.continents,
                minIslandPct = k.minIslandPct,
                plates = k.plates,
                landSource = k.landSource,
                mainNoise = k.mainNoise,
                mapTemplate = k.template or "continent",
            })
        if not land then print(k.label .. " FAIL"); break end
        local sizes, total = countBlocks(land, BW, BH, 0.02)
        local pct = {}
        for i = 1, math.min(5, #sizes) do
            pct[#pct+1] = string.format("%.0f%%", sizes[i]/total*100)
        end
        print(string.format("%-8s → 陆地%.1f%% 大块%d [%s]",
            k.label, total/(BW*BH)*100, #sizes, table.concat(pct, "/")))
        savePNG(land, BW, BH, 4, string.format("/workspace/_q1/kind_%d.png", idx))
    end
    print("================ END ================")
    engine:Exit()
end

return M
