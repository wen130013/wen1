-- 验证修复后的区块链路：
--   1) tileTerrain 只出陆地（ids 应为 nil / 全 0）
--   2) generateProvinces 用 cutProvinces 切省
local M = {}

local SEA_PX  = 0xFFD4B79C
local UNOWNED = 0xFFCECCCB
local WASTE   = 0xFF9EC4D2
local BORDER  = 0xFF24241E

local function saveProvPNG(land, ids, BW, BH, scale, path)
    local img = Image.new()
    img:SetSize(BW * scale, BH * scale, 4)
    local base = {}
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local i = by * BW + bx
            if not land[i] then base[i] = SEA_PX
            elseif ids and (ids[i] or 0) > 0 then base[i] = UNOWNED
            else base[i] = WASTE end
        end
    end
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local i = by * BW + bx
            local v = base[i]
            if land[i] then
                local id = ids and (ids[i] or 0) or 0
                local edge = false
                for _, n in ipairs({ { bx - 1, by }, { bx + 1, by }, { bx, by - 1 }, { bx, by + 1 } }) do
                    local nx, ny = n[1], n[2]
                    if nx >= 0 and ny >= 0 and nx < BW and ny < BH then
                        local j = ny * BW + nx
                        local jid = ids and (ids[j] or 0) or 0
                        if land[j] and jid ~= id then edge = true end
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

function Start()
    print("================ FixProbe ================")
    local WGL = require("systems.WorldGenLua")
    local RWP = require("systems.RuntimeWorldPack")

    local W, H, seed = 1536, 1536, 7118
    local elev, biome, land, BW, BH, BLOCKr, ids =
        WGL.tileTerrain(W, H, seed, {
            useWatershed = true, landRatio = 0.36,
            blockSize = 8, targetProvinces = nil,
            template = "continent",
            mainNoise = 5, detailNoise = 2, extraNoise = 1,
        })

    if not land then print("FAIL: 没有陆地"); engine:Exit(); return end
    print(string.format("块网格 %dx%d block=%d", BW, BH, BLOCKr))
    print("tileTerrain 返回 ids = " .. tostring(ids) .. "（应为 nil）")

    local landCount = 0
    for i = 0, BW * BH - 1 do if land[i] then landCount = landCount + 1 end end
    print(string.format("陆地 %d / %d = %.1f%%", landCount, BW * BH,
        landCount / (BW * BH) * 100))

    -- 未切省的原图
    saveProvPNG(land, nil, BW, BH, 4, "/workspace/_q1/fix_landonly.png")
    print("写出 /workspace/_q1/fix_landonly.png")

    -- 模拟「生成省份」：直接调 cutProvinces
    local PER = 220
    local target = math.max(8, math.min(400, math.floor(landCount / PER)))
    print(string.format("生成省份：目标 %d 省（陆地 %d 块 / 每省 %d 块）",
        target, landCount, PER))
    local t0 = os.clock()
    local bIds, nn = WGL.cutProvinces(elev, land, nil, BW, BH, target, seed)
    print(string.format("cutProvinces 用时 %.0f ms → %d 省",
        (os.clock() - t0) * 1000, nn or 0))
    saveProvPNG(land, bIds, BW, BH, 4, "/workspace/_q1/fix_prov.png")
    print("写出 /workspace/_q1/fix_prov.png")

    print("================ END ================")
    engine:Exit()
end

return M
