-- 统计不同板块数下，制图师陆地会产生几块（清碎岛后）
local M = {}

local function countComponents(land, W, H, minCells)
    local seen, comps = {}, {}
    for i = 0, W * H - 1 do
        if land[i] then
            local stack = { i }
            seen[i] = true
            local n = 0
            local head = 1
            while head <= #stack do
                local c = stack[head]; head = head + 1
                n = n + 1
                local y, x = c // W, c % W
                if x > 0 and land[c-1] and not seen[c-1] then seen[c-1]=true; stack[#stack+1]=c-1 end
                if x+1 < W and land[c+1] and not seen[c+1] then seen[c+1]=true; stack[#stack+1]=c+1 end
                if y > 0 and land[c-W] and not seen[c-W] then seen[c-W]=true; stack[#stack+1]=c-W end
                if y+1 < H and land[c+W] and not seen[c+W] then seen[c+W]=true; stack[#stack+1]=c+W end
            end
            if n >= minCells then comps[#comps+1] = n end
        end
    end
    table.sort(comps, function(a,b) return a > b end)
    return comps
end

function Start()
    print("================ PlateProbe ================")
    local Carto = require("systems.CartoPort")
    local S = 192
    local seeds = { 7118, 1234, 2024 }

    for _, seed in ipairs(seeds) do
        for _, plates in ipairs({ 6, 10, 14, 20, 28 }) do
            local elev = Carto.buildTerrain(S, S, seed, {
                plates = plates, landRatio = 0.36, coastRoughness = 0.55,
                mountains = 1, fast = true,
            })
            local land, cnt = {}, 0
            for i = 0, S * S - 1 do
                land[i] = (elev[i] or 0) > 0
                if land[i] then cnt = cnt + 1 end
            end
            local comps = countComponents(land, S, S, math.max(8, math.floor(cnt * 0.05)))
            local top = {}
            for k = 1, math.min(6, #comps) do
                top[#top+1] = string.format("%.0f%%", comps[k] / cnt * 100)
            end
            print(string.format("种子%d 板块%2d → 陆地%.1f%% 大块%d [%s]",
                seed, plates, cnt / (S*S) * 100, #comps, table.concat(top, "/")))
        end
        print("")
    end
    print("================ END ================")
    engine:Exit()
end

return M
