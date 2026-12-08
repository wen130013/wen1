-- 检查 flow 与 renderTerrain 河流阈值的相容性
local NW = require("gen.noiseworld")

function Start()
    local out = {}
    local W = tonumber(os.getenv("NW_W") or "384") or 384
    local w = NW.generate({ width = W, height = W, seed = 20261031, landRatio = 0.42 })
    local land, pos = 0, 0
    local av = {}
    for i = 0, W * W - 1 do
        if w.land[i] then
            land = land + 1
            av[land] = w.flow[i]
            if w.flow[i] > 0 then pos = pos + 1 end
        end
    end
    table.sort(av)
    local function q(p) return av[math.max(1, math.min(land, math.floor(p * land) + 1))] end
    out[#out + 1] = string.format("land=%d  flow>0=%d (%.2f%%)", land, pos, pos / land * 100)
    out[#out + 1] = string.format("q0.992=%.1f  q0.998=%.1f  max=%.1f",
        q(0.992), q(0.998), av[land])
    out[#out + 1] = string.format("河流格会被染色? %s",
        (q(0.992) <= 0) and "是（全图变河色，BUG）" or "否（正常）")
    local f = File("/workspace/_flow_check.txt", FILE_WRITE)
    if f then f:WriteString(table.concat(out, "\n") .. "\n"); f:Close() end
    engine:Exit()
end
