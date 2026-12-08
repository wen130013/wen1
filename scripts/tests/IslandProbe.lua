-- IslandProbe：统计制图师陆地里「没有分到省」的岛有多少、多大
local M = {}

function Start()
    print("================ IslandProbe ================")
    local WGL = require("systems.WorldGenLua")
    local Carto = require("systems.CartoPort")

    local S = 512
    local seed = 7118
    local cElev = Carto.buildTerrain(S, S, seed, {
        plates = 10, landRatio = 0.36, coastRoughness = 0.55,
        mountains = 1, fast = true,
    })
    -- 陆地连通块
    local land = {}
    for i = 0, S * S - 1 do land[i] = (cElev[i] or 0) > 0 end

    local comp = {}
    local comps = {}
    for i = 0, S * S - 1 do
        if land[i] and not comp[i] then
            local id = #comps + 1
            local stack = { i }
            comp[i] = id
            local cells = { i }
            local minX, maxX, minY, maxY = (i % S), (i % S), (i // S), (i // S)
            while #stack > 0 do
                local c = table.remove(stack)
                local y, x = c // S, c % S
                if x < minX then minX = x end
                if x > maxX then maxX = x end
                if y < minY then minY = y end
                if y > maxY then maxY = y end
                for _, d in ipairs({ {1,0},{-1,0},{0,1},{0,-1} }) do
                    local nx, ny = x + d[1], y + d[2]
                    if nx >= 0 and ny >= 0 and nx < S and ny < S then
                        local ni = ny * S + nx
                        if land[ni] and not comp[ni] then
                            comp[ni] = id
                            stack[#stack + 1] = ni
                            cells[#cells + 1] = ni
                        end
                    end
                end
            end
            comps[id] = { n = #cells, minX = minX, maxX = maxX, minY = minY, maxY = maxY }
        end
    end

    local landArea = 0
    for i = 0, S * S - 1 do if land[i] then landArea = landArea + 1 end end
    print(string.format("采样 %dx%d 陆地 %d 格 (%.1f%%)", S, S, landArea, landArea / (S*S) * 100))
    print(string.format("连通块 %d 个", #comps))

    table.sort(comps, function(a, b) return a.n > b.n end)
    local small = 0
    for k = 1, math.min(12, #comps) do
        local c = comps[k]
        print(string.format("  #%2d 面积%6d (%.2f%%) 包围盒 %dx%d",
            k, c.n, c.n / landArea * 100, c.maxX - c.minX + 1, c.maxY - c.minY + 1))
    end
    local tiny = 0
    for k = 1, #comps do
        if comps[k].n < 20 then tiny = tiny + 1 end
    end
    print(string.format("极小连通块(<20格) %d 个，合计 %d 格",
        tiny, (function() local s = 0
            for k = 1, #comps do if comps[k].n < 20 then s = s + comps[k].n end end
            return s end)()))

    -- 跑分水岭，看有多少陆地没分到省
    local WS = require("systems.WatershedProvince")
    local landMask = {}
    for i = 0, S * S - 1 do landMask[i] = land[i] end
    local labels = WS.generate(S, S, seed, {
        targetProvinces = 60, landRatio = 0.36,
        land = landMask, elev = cElev,
    })

    -- 统计：每个连通块里有多少格分到了省
    local perCompNoId = {}
    local totalNoId = 0
    for i = 0, S * S - 1 do
        if land[i] then
            local cid = comp[i]
            perCompNoId[cid] = perCompNoId[cid] or { land = 0, noId = 0 }
            perCompNoId[cid].land = perCompNoId[cid].land + 1
            if (labels[i] or 0) == 0 then
                perCompNoId[cid].noId = perCompNoId[cid].noId + 1
                totalNoId = totalNoId + 1
            end
        end
    end
    print(string.format("陆地未分到省：%d / %d = %.3f%%", totalNoId, landArea,
        totalNoId / landArea * 100))

    local listed = 0
    for k = 1, #comps do
        -- 找到 comp id
    end
    -- 按连通块报告
    local rows = {}
    for cid, v in pairs(perCompNoId) do
        if v.noId > 0 then
            rows[#rows + 1] = { cid = cid, land = v.land, noId = v.noId }
        end
    end
    table.sort(rows, function(a, b) return a.land > b.land end)
    print(string.format("有漏省的连通块 %d 个", #rows))
    for k = 1, math.min(10, #rows) do
        local r = rows[k]
        print(string.format("  块#%d 陆地%6d 漏%6d (%.0f%%)",
            r.cid, r.land, r.noId, r.noId / r.land * 100))
    end
    print("================ END ================")
    engine:Exit()
end

return M
