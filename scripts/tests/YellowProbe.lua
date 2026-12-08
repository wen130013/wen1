-- 检查黄块的精确范围 + 采样网格种子是否落在其中
local M = {}

function Start()
    print("================ YellowProbe ================")
    local WGL = require("systems.WorldGenLua")
    local Carto = require("systems.CartoPort")
    local WS = require("systems.WatershedProvince")

    local S = 192
    local seed = 7118
    local cElev = Carto.buildTerrain(S, S, seed, {
        plates = 10, landRatio = 0.36, coastRoughness = 0.55,
        mountains = 1, fast = true, minIslandCells = 176,
    })
    local land = {}
    for i = 0, S * S - 1 do land[i] = (cElev[i] or 0) > 0 end

    -- 陆地连通块
    local comp, comps = {}, {}
    for i = 0, S * S - 1 do
        if land[i] and not comp[i] then
            local id = #comps + 1
            local stack, cells = { i }, {}
            comp[i] = id
            local head = 1
            while head <= #stack do
                local c = stack[head]; head = head + 1
                cells[#cells + 1] = c
                local y, x = c // S, c % S
                for _, d in ipairs({ {1,0},{-1,0},{0,1},{0,-1} }) do
                    local nx, ny = x + d[1], y + d[2]
                    if nx >= 0 and ny >= 0 and nx < S and ny < S then
                        local ni = ny * S + nx
                        if land[ni] and not comp[ni] then
                            comp[ni] = id; stack[#stack + 1] = ni
                        end
                    end
                end
            end
            local minX, maxX, minY, maxY = S, -1, S, -1
            for _, c in ipairs(cells) do
                local y, x = c // S, c % S
                if x < minX then minX = x end
                if x > maxX then maxX = x end
                if y < minY then minY = y end
                if y > maxY then maxY = y end
            end
            comps[id] = { n = #cells, minX = minX, maxX = maxX, minY = minY, maxY = maxY }
        end
    end
    table.sort(comps, function(a, b) return a.n > b.n end)
    print(string.format("采样 %dx%d，连通块 %d 个", S, S, #comps))
    for k = 1, math.min(10, #comps) do
        local c = comps[k]
        print(string.format("  #%d 面积%6d 包围盒 x[%d..%d] y[%d..%d] (%dx%d)",
            k, c.n, c.minX, c.maxX, c.minY, c.maxY,
            c.maxX - c.minX + 1, c.maxY - c.minY + 1))
    end

    -- 分水岭撒种网格（与 WatershedProvince 一致）
    local landArea = 0
    for i = 0, S * S - 1 do if land[i] then landArea = landArea + 1 end end
    local NTARGET = math.max(8, math.min(400, math.floor(S * S * 0.36 / 900)))
    local step = math.max(3, math.floor(math.sqrt(landArea / NTARGET)))
    print(string.format("总陆地 %d，NTARGET=%d，撒种步长 step=%d", landArea, NTARGET, step))
    local half = step // 2
    local hits = 0
    for y = half, S - 1, step do
        for x = half, S - 1, step do
            if land[y * S + x] then hits = hits + 1 end
        end
    end
    print(string.format("实际种子数 %d", hits))

    -- 哪个连通块一个种子都没有？
    local seedInComp = {}
    for y = half, S - 1, step do
        for x = half, S - 1, step do
            local i = y * S + x
            if land[i] then
                local cid = comp[i]
                seedInComp[cid] = (seedInComp[cid] or 0) + 1
            end
        end
    end
    local noSeed = 0
    local noSeedArea = 0
    for cid, c in pairs(comps) do
        if not seedInComp[cid] then
            noSeed = noSeed + 1
            noSeedArea = noSeedArea + c.n
            if c.n >= 100 then
                print(string.format("  ★ 无种子块 #？ 面积%6d 包围盒 x[%d..%d] y[%d..%d] (%dx%d)",
                    c.n, c.minX, c.maxX, c.minY, c.maxY,
                    c.maxX - c.minX + 1, c.maxY - c.minY + 1))
            end
        end
    end
    print(string.format("无种子的连通块 %d 个，合计 %d 格", noSeed, noSeedArea))
    print("================ END ================")
    engine:Exit()
end

return M
