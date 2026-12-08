-- A/B 对照：同一份真实引擎路径，只切换 CartoPort 的 removeSmallIslands
-- 输出 /workspace/_q1/ab_off.png / ab_on.png
local M = {}

local SEA_PX   = 0xFFD4B79C   -- 156,183,212
local UNOWNED  = 0xFFCECCCB   -- 206,204,199
local WASTE    = 0xFF9EC4D2   -- 210,196,158
local BORDER   = 0xFF24241E   -- 30,30,36

local function saveProvPNG(land, ids, BW, BH, scale, path)
    local img = Image.new()
    img:SetSize(BW * scale, BH * scale, 4)
    local base = {}
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local i = by * BW + bx
            if not land[i] then base[i] = SEA_PX
            elseif (ids[i] or 0) > 0 then base[i] = UNOWNED
            else base[i] = WASTE end
        end
    end
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local i = by * BW + bx
            local v = base[i]
            if land[i] then
                local id = ids[i] or 0
                local edge = false
                local nbs = { { bx - 1, by }, { bx + 1, by }, { bx, by - 1 }, { bx, by + 1 } }
                for _, n in ipairs(nbs) do
                    local nx, ny = n[1], n[2]
                    if nx >= 0 and ny >= 0 and nx < BW and ny < BH then
                        local j = ny * BW + nx
                        if land[j] and (ids[j] or 0) ~= id then edge = true end
                    end
                end
                if edge then v = BORDER end
            end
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

local function run(label, minIsland, seed, W, H, outPath)
    local WGL = require("systems.WorldGenLua")
    print(string.format("-------- %s（minIslandCells=%s）--------", label, tostring(minIsland)))
    local elev, biome, land, BW, BH, BLOCKr, ids =
        WGL.tileTerrain(W, H, seed, {
            useWatershed = true, landRatio = 0.36,
            blockSize = 8, targetProvinces = nil,
            template = "continent",
            mainNoise = 5, detailNoise = 2, extraNoise = 1,
            minIslandCells = minIsland,
        })
    if not land then print("  FAIL"); return end
    local landCount, n, noProv = 0, 0, 0
    for i = 0, BW * BH - 1 do
        if land[i] then
            landCount = landCount + 1
            if (ids[i] or 0) == 0 then noProv = noProv + 1 end
        end
        if (ids[i] or 0) > n then n = ids[i] end
    end
    print(string.format("  块网格 %dx%d 陆地 %.1f%% 省 %d 无省陆地 %d 格",
        BW, BH, landCount / (BW * BH) * 100, n, noProv))
    saveProvPNG(land, ids, BW, BH, 4, outPath)
    print("  写出 " .. outPath)
end

function Start()
    print("================ ABProbe ================")
    local W, H, seed = 1536, 1536, 7118
    run("现状", nil, seed, W, H, "/workspace/_q1/ab_off.png")
    -- 512×512 采样的陆地约 9.4 万格；制图师 3000/160万 → 同比约 176 格
    run("清碎岛", 176, seed, W, H, "/workspace/_q1/ab_on.png")
    print("================ END ================")
    engine:Exit()
end

return M
