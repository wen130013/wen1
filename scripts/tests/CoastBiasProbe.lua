-- 验证：各群系的平均离海距离（检查是不是沿海偏好）
local NW = require("gen.noiseworld")

function Start()
    local out = {}
    local W = tonumber(os.getenv("NW_W") or "384") or 384
    local H = W
    local w = NW.generate({ width = W, height = W, seed = 20261031, landRatio = 0.42 })
    local N = W * W

    -- 多源 BFS：每格到海的曼哈顿/欧氏近似距离
    local dist = {}
    local q, head = {}, 1
    for i = 0, N - 1 do
        if not w.land[i] then dist[i] = 0; q[#q + 1] = i end
    end
    while head <= #q do
        local i = q[head]; head = head + 1
        local x, y = i % W, i // W
        local d = dist[i]
        for kk = 1, 8 do
            local nx, ny = x + ({1,-1,0,0,1,1,-1,-1})[kk], y + ({0,0,1,-1,1,-1,1,-1})[kk]
            if nx >= 0 and ny >= 0 and nx < W and ny < H then
                local j = ny * W + nx
                if dist[j] == nil then dist[j] = d + 1; q[#q + 1] = j end
            end
        end
    end

    local NAMES = { [0]="冰原",[1]="苔原",[2]="针叶林",[3]="温带林",[4]="草原",
                    [5]="灌丛",[6]="稀树",[7]="沙漠",[8]="雨林",[9]="裸岩",[10]="雪峰" }
    local sumD, cnt, sumRel = {}, {}, {}
    local totalD, totalN = 0, 0
    for i = 0, N - 1 do
        if w.land[i] and not w.isLake[i] then
            local b = w.biome[i]
            local d = dist[i] or 0
            sumD[b] = (sumD[b] or 0) + d
            cnt[b] = (cnt[b] or 0) + 1
            local rel = (w.elev[i] - w.sea) / w.landRange
            sumRel[b] = (sumRel[b] or 0) + rel
            totalD = totalD + d
            totalN = totalN + 1
        end
    end
    out[#out + 1] = string.format("全体平均离海 %.1f 格", totalD / totalN)
    local keys = {}
    for k in pairs(cnt) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return cnt[a] > cnt[b] end)
    for _, k in ipairs(keys) do
        out[#out + 1] = string.format("%-6s %7d 格  平均离海 %5.1f  平均相对高度 %.2f",
            NAMES[k] or k, cnt[k], sumD[k] / cnt[k], sumRel[k] / cnt[k])
    end
    local f = File("/workspace/_coast.txt", FILE_WRITE)
    if f then f:WriteString(table.concat(out, "\n") .. "\n"); f:Close() end
    engine:Exit()
end
