-- 从真实引擎路径导出陆海图 + 省界图（与游戏内画面一一对应）
-- 输出：/workspace/_q1/real_*.png
local M = {}

local function saveLandPNG(land, BW, BH, scale, path)
    local img = Image.new()
    local W, H = BW * scale, BH * scale
    img:SetSize(W, H, 4)
    local SEA = 0xFFD4B79C      -- R=156 G=183 B=212（MapColors.SEA）
    local LAND = 0xFFCECCCB     -- R=206 G=204 B=199（MapColors.UNOWNED）
    local WASTE = 0xFF9EC4D2    -- R=210 G=196 B=158（MapColors.WASTELAND）
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local v = land[by * BW + bx] and LAND or SEA
            for sy = 0, scale - 1 do
                for sx = 0, scale - 1 do
                    img:SetPixelInt(bx * scale + sx, by * scale + sy, v)
                end
            end
        end
    end
    img:SavePNG(path)
    print("[REAL] 写出 " .. path)
end

local function saveProvPNG(land, ids, BW, BH, scale, path)
    local img = Image.new()
    local W, H = BW * scale, BH * scale
    img:SetSize(W, H, 4)
    local SEA = 0xFFD4B79C       -- 156,183,212
    local UNOWNED = 0xFFCECCCB   -- 206,204,199
    local WASTE = 0xFF9EC4D2     -- 210,196,158
    -- 省界用深墨（与 VectorBorderOverlay.COLOR = 30,30,36）
    local BORDER = 0xFF24241E    -- 30,30,36 → 0xFF 24 24 1E
    -- 先铺底：有省 → 无主灰白，无省陆地 → 荒地米黄，海 → 海蓝
    local base = {}
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local i = by * BW + bx
            local v
            if not land[i] then v = SEA
            elseif (ids[i] or 0) > 0 then v = UNOWNED
            else v = WASTE end
            base[i] = v
        end
    end
    -- 再叠省界：4 邻域里省 id 不同（含 0）就画线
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
    print("[REAL] 写出 " .. path)
end

function Start()
    print("================ RealShot ================")
    local WGL = require("systems.WorldGenLua")

    local W, H, seed = 1536, 1536, 7118
    local elev, biome, land, BW, BH, BLOCKr, ids =
        WGL.tileTerrain(W, H, seed, {
            useWatershed = true, landRatio = 0.36,
            blockSize = 8, targetProvinces = nil,
            template = "continent",
            mainNoise = 5, detailNoise = 2, extraNoise = 1,
        })
    if not land then print("FAIL"); return end
    print(string.format("[REAL] 块网格 %dx%d block=%d", BW, BH, BLOCKr))

    local scale = 4
    saveLandPNG(land, BW, BH, scale, "/workspace/_q1/real_land.png")
    saveProvPNG(land, ids, BW, BH, scale, "/workspace/_q1/real_prov.png")

    print("================ END ================")
    engine:Exit()
end

return M
