-- 地形侵蚀（移植自 cartographer/src/gen/erosion.ts）。
-- 流水功率定律 + 粒子水力侵蚀 + 热力风化 + 多分辨率粗网格侵蚀。
local util = require("gen.cartographer.util")
local hydrology = require("gen.cartographer.hydrology")

local M = {}

--- 流水功率定律侵蚀 dh/dt = U - K·A^m·S（Braun & Willett 2013 隐式解）。
--- elev/uplift 会被原地修改。
---@param elev table 0-based
---@param uplift table 0-based
---@param W integer
---@param H integer
---@param iterations integer
---@param opts table { kf, m, upliftRate, diffusion }
---@param onIter fun(i:integer)|nil
---@param refW integer|nil
function M.streamPowerErosion(elev, uplift, W, H, iterations, opts, onIter, refW)
    refW = refW or W
    local N = W * H
    local nb = util.neighbors8(W)
    local off, dist = nb.off, nb.dist
    local rec, recD = {}, {}
    local start, donors, fillPos, stack = {}, {}, {}, {}
    local area, tmp = {}, {}
    -- 分辨率无关：以 1024 宽为基准换算面积和步长
    local s = (1024 / refW) * (refW / W)
    local areaScale = s * s

    local kf, m, upliftRate = opts.kf, opts.m, opts.upliftRate
    local sqrtM = (m == 0.5)

    -- 🔴 2026-11-21 修 OOM：priorityFlood 每次都会新建 filled/dir/order
    --   三个全图数组（768 尺寸约 42MB/次）。这里在循环外建一次、反复复用，
    --   把每次迭代的瞬时分配降到接近 0。
    local floodReuse = { filled = {}, dir = {}, order = {},
                         heap = util.newHeap(1 << 16) }

    for it = 0, iterations - 1 do
        -- 1. 受水点：填洼后表面上取最陡下降
        --
        -- 🔴 2026-11-21（用户："1024 真实生成卡死，几十分钟停在 27.6 秒"）：
        --   原来每个 iteration **只在整个循环末尾**调一次 onIter →
        --   1024×1024 时单次迭代桌面要 3 秒、浏览器 15~60 秒，
        --   中间零让出 → 浏览器判定页面无响应，直接冻结。
        --
        -- ⚠️ 但细粒度让出**只适用于迭代次数少的场景**（流水下切 6 次）。
        --   粗侵蚀是 80 次迭代、每次本来就短，再拆 6 份 → 480 次让出，
        --   实测把总耗时从 56 秒拖到 4 分钟以上。所以由调用方决定。
        local fine = opts.fineYield
        local flood = hydrology.priorityFlood(elev, W, H, 1e-5,
            (fine and onIter) and function(f) onIter(it, 0.03 + 0.12 * f) end or nil,
            floodReuse)
        if fine and onIter then onIter(it, 0.15) end
        local F, pfDir = flood.filled, flood.dir
        for y = 0, H - 1 do
            for x = 0, W - 1 do
                local i = y * W + x
                rec[i] = i
                recD[i] = s
                local h = F[i]
                if not (elev[i] <= 0 or x == 0 or y == 0 or x == W - 1 or y == H - 1) then
                    local best = 0
                    for k = 0, 7 do
                        local j = i + off[k]
                        local sl = (h - F[j]) / dist[k]
                        if sl > best then
                            best = sl
                            rec[i] = j
                            recD[i] = dist[k] * s
                        end
                    end
                    if rec[i] == i and pfDir[i] >= 0 then rec[i] = pfDir[i] end
                end
            end
        end

        -- 2. 供水者 CSR
        for i = 0, N do start[i] = 0 end
        for i = 0, N - 1 do
            if rec[i] ~= i then start[rec[i] + 1] = start[rec[i] + 1] + 1 end
        end
        for i = 0, N - 1 do start[i + 1] = start[i + 1] + start[i] end
        for i = 0, N - 1 do fillPos[i] = start[i] end
        for i = 0, N - 1 do
            if rec[i] ~= i then
                local p = fillPos[rec[i]]
                donors[p] = i
                fillPos[rec[i]] = p + 1
            end
        end

        if fine and onIter then onIter(it, 0.30) end
        -- 3. 拓扑序：从基准面向上游广度优先
        local n = 0
        for i = 0, N - 1 do
            if rec[i] == i then
                stack[n] = i
                n = n + 1
            end
        end
        for q = 0, n - 1 do
            local c = stack[q]
            for k = start[c], start[c + 1] - 1 do
                stack[n] = donors[k]
                n = n + 1
            end
        end

        if fine and onIter then onIter(it, 0.45) end
        -- 4. 汇水面积
        for i = 0, N - 1 do area[i] = areaScale end
        for q = N - 1, 0, -1 do
            local i = stack[q]
            local r = rec[i]
            if r ~= i then area[r] = area[r] + area[i] end
        end

        if fine and onIter then onIter(it, 0.60) end
        -- 5. 隐式更新：下游先解
        for q = 0, N - 1 do
            local i = stack[q]
            local r = rec[i]
            if r ~= i then
                local f = (kf * (sqrtM and math.sqrt(area[i]) or (area[i] ^ m))) / recD[i]
                local hi = elev[i] + upliftRate * uplift[i]
                local hr = elev[r]
                elev[i] = (hi + f * hr) / (1 + f)
            end
        end

        if fine and onIter then onIter(it, 0.75) end
        -- 6. 坡面扩散（风化、蠕移）
        if opts.diffusion > 0 then
            local kd = opts.diffusion
            for y = 1, H - 2 do
                for x = 1, W - 2 do
                    local i = y * W + x
                    local h = elev[i]
                    if h <= 0 then
                        tmp[i] = h
                    else
                        local lap = 0
                        for k = 0, 3 do lap = lap + elev[i + off[k]] end
                        lap = lap * 0.25 - h
                        tmp[i] = h + kd * lap
                    end
                end
            end
            for y = 1, H - 2 do
                for x = 1, W - 2 do
                    local i = y * W + x
                    if elev[i] > 0 then elev[i] = math.max(0.001, tmp[i]) end
                end
            end
        end

        if onIter then onIter(it, 1.0) end
    end
end

--- 粒子水力侵蚀：雨滴沿坡面流动、冲刷与沉积，叠加冲沟、冲积扇与三角洲。
function M.dropletErosion(elev, W, H, count, rng, hScale, onProgress)
    local inertia = 0.06
    local capacityF = 5
    local minCap = 0.005
    local erodeSpeed = 0.35
    local depositSpeed = 0.25
    local evaporate = 0.018
    local gravity = 4
    local maxSteps = 56
    local radius = 2

    -- 侵蚀刷子
    local bOff, bW = {}, {}
    local wsum = 0
    local bn = 0
    for y = -radius, radius do
        for x = -radius, radius do
            local d = math.sqrt(x * x + y * y)
            if d <= radius then
                local w = radius - d + 0.2
                bOff[bn] = y * W + x
                bW[bn] = w
                wsum = wsum + w
                bn = bn + 1
            end
        end
    end
    for k = 0, bn - 1 do bW[k] = bW[k] / wsum end

    local h = elev
    local inv = 1 / hScale
    local sc = hScale

    -- 只在陆地上撒雨滴
    local landIdx = {}
    for i = 0, W * H - 1 do
        if h[i] > 0 then landIdx[#landIdx + 1] = i end
    end
    if #landIdx == 0 then return end
    count = math.min(count, #landIdx * 8)

    --- 沉积：海底可以被抬高，但不会堆出海面
    local function addSed(t, a)
        local v = h[t] + a
        if h[t] <= 0 then
            h[t] = math.min(v, -0.0015)
        else
            h[t] = v
        end
    end

    local function depositBilinear(i, fx, fy, amt)
        addSed(i, amt * (1 - fx) * (1 - fy))
        addSed(i + 1, amt * fx * (1 - fy))
        addSed(i + W, amt * (1 - fx) * fy)
        addSed(i + W + 1, amt * fx * fy)
    end

    for d = 0, count - 1 do
        -- 🔴 2026-11-21：原间隔 16384 滴 —— 1024×1024 时每次要跑约 90 万步
        --   （每滴最多 56 步），浏览器里接近 1 秒，仍可能被判无响应。
        --   收紧到 2048 滴（约 11 万步），让出更密、单段更短。
        if onProgress and (d % 2048) == 0 then onProgress(d / count) end
        local c = landIdx[math.floor(rng:next() * #landIdx) + 1]
        local px = (c % W) + rng:next()
        local py = (c // W) + rng:next()
        local dirX, dirY = 0.0, 0.0
        local speed = 1.0
        local water = 1.0
        local sed = 0.0

        for _ = 0, maxSteps - 1 do
            local nx = math.floor(px)
            local ny = math.floor(py)
            if nx < radius or ny < radius or nx >= W - radius - 1 or ny >= H - radius - 1 then break end
            local fx = px - nx
            local fy = py - ny
            local i = ny * W + nx
            local h00, h10 = h[i] * sc, h[i + 1] * sc
            local h01, h11 = h[i + W] * sc, h[i + W + 1] * sc
            local gx = (h10 - h00) * (1 - fy) + (h11 - h01) * fy
            local gy = (h01 - h00) * (1 - fx) + (h11 - h10) * fx
            local hOld = h00 * (1 - fx) * (1 - fy) + h10 * fx * (1 - fy)
                       + h01 * (1 - fx) * fy + h11 * fx * fy

            -- 入海：泥沙堆积在近岸浅海，但不越出海面
            if hOld <= 0 then
                if sed > 0 then
                    local amt = sed * inv * 0.5
                    addSed(i, amt * 0.25)
                    addSed(i + 1, amt * 0.25)
                    addSed(i + W, amt * 0.25)
                    addSed(i + W + 1, amt * 0.25)
                end
                break
            end

            dirX = dirX * inertia - gx * (1 - inertia)
            dirY = dirY * inertia - gy * (1 - inertia)
            local len = math.sqrt(dirX * dirX + dirY * dirY)
            if len < 1e-9 then
                local a = rng:next() * math.pi * 2
                dirX = math.cos(a)
                dirY = math.sin(a)
            else
                dirX = dirX / len
                dirY = dirY / len
            end
            px = px + dirX
            py = py + dirY
            local mx = math.floor(px)
            local my = math.floor(py)
            if mx < 0 or my < 0 or mx >= W - 1 or my >= H - 1 then break end
            local gx2 = px - mx
            local gy2 = py - my
            local j = my * W + mx
            local hNew = (h[j] * (1 - gx2) * (1 - gy2) + h[j + 1] * gx2 * (1 - gy2)
                       + h[j + W] * (1 - gx2) * gy2 + h[j + W + 1] * gx2 * gy2) * sc
            local dh = hNew - hOld

            local cap = math.max(-dh * speed * water * capacityF, minCap)
            if sed > cap or dh > 0 then
                local amt = dh > 0 and math.min(dh, sed) or (sed - cap) * depositSpeed
                sed = sed - amt
                depositBilinear(i, fx, fy, amt * inv)
            else
                local amt = math.min((cap - sed) * erodeSpeed, -dh)
                for k = 0, bn - 1 do
                    local t = i + bOff[k]
                    local e = amt * bW[k] * inv
                    local nh = h[t] - e
                    if h[t] > 0 and nh < 0.002 then
                        h[t] = math.min(h[t], 0.002)
                    else
                        h[t] = nh
                    end
                end
                sed = sed + amt
            end
            speed = math.sqrt(math.max(0, speed * speed - dh * gravity))
            water = water * (1 - evaporate)
        end
    end
end

--- 热力风化：超过休止角的坡面物质向下坡滑落，形成碎石坡。
function M.thermalErosion(elev, W, H, iterations, talus, rate)
    rate = rate or 0.25
    local N = W * H
    local delta = {}
    local nb = util.neighbors8(W)
    local off, dist = nb.off, nb.dist
    for _ = 0, iterations - 1 do
        for i = 0, N - 1 do delta[i] = 0 end
        for y = 1, H - 2 do
            for x = 1, W - 2 do
                local i = y * W + x
                local h = elev[i]
                if h > 0 then
                    local maxD, total = 0, 0
                    for k = 0, 7 do
                        local d = (h - elev[i + off[k]]) / dist[k]
                        if d > talus then
                            total = total + d - talus
                            if d > maxD then maxD = d end
                        end
                    end
                    if total > 0 then
                        local move = rate * (maxD - talus) * 0.5
                        for k = 0, 7 do
                            local d = (h - elev[i + off[k]]) / dist[k]
                            if d > talus then
                                local m = (move * (d - talus)) / total
                                delta[i] = delta[i] - m
                                local t = i + off[k]
                                delta[t] = delta[t] + m
                            end
                        end
                    end
                end
            end
        end
        for i = 0, N - 1 do elev[i] = elev[i] + delta[i] end
    end
end

--- 多分辨率流水侵蚀：粗网格上迭代到准稳态，再把变化量双线性叠加回原分辨率。
function M.coarseErosion(elev, uplift, W, H, factor, iterations, opts, onIter)
    local CW = math.ceil(W / factor)
    local CH = math.ceil(H / factor)
    local ce, cu, cnt = {}, {}, {}
    for i = 0, CW * CH - 1 do
        ce[i] = 0.0
        cu[i] = 0.0
        cnt[i] = 0.0
    end
    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local c = (y // factor) * CW + (x // factor)
            ce[c] = ce[c] + elev[y * W + x]
            cu[c] = cu[c] + uplift[y * W + x]
            cnt[c] = cnt[c] + 1
        end
    end
    for c = 0, CW * CH - 1 do
        ce[c] = ce[c] / cnt[c]
        cu[c] = cu[c] / cnt[c]
    end
    local c0 = {}
    for c = 0, CW * CH - 1 do c0[c] = ce[c] end

    M.streamPowerErosion(ce, cu, CW, CH, iterations, opts, onIter, W)

    for c = 0, CW * CH - 1 do ce[c] = ce[c] - c0[c] end

    for y = 0, H - 1 do
        local gy = math.min(CH - 1.001, math.max(0, (y + 0.5) / factor - 0.5))
        local y0 = math.floor(gy)
        local fy = gy - y0
        local y1 = math.min(CH - 1, y0 + 1)
        for x = 0, W - 1 do
            local i = y * W + x
            if elev[i] > 0 then
                local gx = math.min(CW - 1.001, math.max(0, (x + 0.5) / factor - 0.5))
                local x0 = math.floor(gx)
                local fx = gx - x0
                local x1 = math.min(CW - 1, x0 + 1)
                local d = (ce[y0 * CW + x0] * (1 - fx) + ce[y0 * CW + x1] * fx) * (1 - fy)
                        + (ce[y1 * CW + x0] * (1 - fx) + ce[y1 * CW + x1] * fx) * fy
                elev[i] = math.max(0.002, elev[i] + d)
            end
        end
    end
end

return M
