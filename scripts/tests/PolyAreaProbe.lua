-- PolyAreaProbe：复现用户参数（制图师陆地 + 分水岭），检查陆地占比与省数
-- 用法：UrhoXRuntime tests/PolyAreaProbe.lua -tool_mode -graphicsheadless -validate ...

local M = {}

function Start()
    print("================ PolyAreaProbe ================")
    local WGL = require("systems.WorldGenLua")
    local RWP = require("systems.RuntimeWorldPack")

    local cases = {
        { seed = 7118, W = 1536, H = 1536 },
        { seed = 1234, W = 1536, H = 1536 },
        { seed = 7118, W = 9600, H = 3840 },
    }

    for _, c in ipairs(cases) do
        print(string.format("---- seed=%d  %dx%d ----", c.seed, c.W, c.H))
        local elev, biome, land, BW, BH, BLOCKr, ids =
            WGL.tileTerrain(c.W, c.H, c.seed, {
                useWatershed = true, landRatio = 0.36,
                blockSize = 8, targetProvinces = nil,
                -- 用户实际走的是默认（制图师造陆地）
                template = "continent",
                mainNoise = 5, detailNoise = 2, extraNoise = 1,
            })
        if not land then print("  FAIL 没有产出地块") else
            local landCount = 0
            local n = 0
            for i = 0, BW * BH - 1 do
                if land[i] then landCount = landCount + 1 end
                local id = ids[i] or 0
                if id > n then n = id end
            end
            print(string.format("  块网格 %dx%d  陆地 %d/%d = %.1f%%  省 %d",
                BW, BH, landCount, BW * BH, landCount / (BW * BH) * 100, n))

            -- 多边形检查
            local shared = RWP.buildProvincePolygons(ids, BW, BH, n, { simplify = 0.15 })
            local bad = 0
            for id = 1, n do
                local px = 0
                for i = 0, BW * BH - 1 do if ids[i] == id then px = px + 1 end end
                if px > 0 then
                    local area, rings = 0.0, shared[id] or {}
                    for _, r in ipairs(rings) do
                        local s = 0.0
                        for k = 1, #r - 1 do
                            s = s + (r[k][1] * r[k + 1][2] - r[k + 1][1] * r[k][2])
                        end
                        area = area + math.abs(s * 0.5)
                    end
                    if area / px > 1.35 or area / px < 0.55 then
                        bad = bad + 1
                        if bad <= 6 then
                            print(string.format("    ⚠ 省%d 像素%d 环面积%.0f 比值%.2f 环数%d",
                                id, px, area, area / px, #rings))
                        end
                    end
                end
            end
            print(string.format("  多边形异常省 %d / %d", bad, n))
        end
    end
    print("================ END ================")
    engine:Exit()
end

return M
