-- 板块构造 + 分形噪声 → 原始地形（移植自 cartographer/src/gen/terrain.ts）。
-- 只保留虚构世界路线（earth / sketch 分支不搬）。
local Noise = require("gen.cartographer.noise")
local util = require("gen.cartographer.util")
local dmath = require("gen.cartographer.dmath")

local M = {}

local smoothstep = util.smoothstep
local clamp = util.clamp

--- 板块造山 + 分形噪声 → 原始地形。
---@param p table WorldParams（用到 width,height,landRatio,plates,mountains,coastRoughness）
---@param rng table
---@param kmPerCell number
---@param onRow fun(row:integer, total:integer)|nil 逐行进度回调（0→1 之间）
---@return table { elev, uplift, active, basins }
function M.buildTerrain(p, rng, kmPerCell, onRow)
    local W, H = p.width, p.height
    local N = W * H
    local A = W / H
    local nCont = Noise.new(rng:fork())
    local nWarp = Noise.new(rng:fork())
    local nMnt = Noise.new(rng:fork())
    local nDet = Noise.new(rng:fork())

    -- —— 板块：最佳候选采样，让板块中心分布均匀 ——
    local plates = {}
    local K = math.max(3, util.round(p.plates))
    for i = 0, K - 1 do
        local bestX, bestY = 0, 0
        local bestD = -1
        for _ = 0, 11 do
            local x = rng:range(-0.1, A + 0.1)
            local y = rng:range(-0.1, 1.1)
            local md = math.huge
            for _, q in ipairs(plates) do
                local dx, dy = q.x - x, q.y - y
                md = math.min(md, dx * dx + dy * dy)
            end
            if md > bestD then
                bestD = md
                bestX, bestY = x, y
            end
        end
        local ang = rng:range(0, math.pi * 2)
        local sp = rng:range(0.25, 1)
        plates[#plates + 1] = {
            x = bestX, y = bestY,
            vx = math.cos(ang) * sp, vy = math.sin(ang) * sp,
            bias = 0, continental = false,
        }
    end

    -- 挑选大陆板块：Fisher–Yates 洗牌（只取决于随机数序列）
    local order = {}
    for i = 0, K - 1 do order[i] = i end
    for i = K - 1, 1, -1 do
        local j = math.floor(rng:next() * (i + 1))
        order[i], order[j] = order[j], order[i]
    end
    local nc = math.max(1, util.round(K * clamp(p.landRatio * 1.15, 0.1, 0.8)))
    for i = 0, K - 1 do
        local pl = plates[order[i] + 1]
        pl.continental = i < nc
        pl.bias = (pl.continental and 0.2 or -0.22) + rng:normal() * 0.06
    end

    local raw, tect, activeRaw = {}, {}, {}
    for i = 0, N - 1 do
        raw[i] = 0.0
        tect[i] = 0.0
        activeRaw[i] = 0.0
    end
    local d2 = {}
    local gain = 0.44 + 0.14 * p.coastRoughness
    local mStr = p.mountains

    -- 低频噪声在粗网格上求值再双线性插值
    local S = math.max(1, util.round(H / 160))
    local CW = math.ceil((W - 1) / S) + 2
    local CH = math.ceil((H - 1) / S) + 2
    local LF = 8
    local low = {}
    for gy = 0, CH - 1 do
        local v = (gy * S) / H
        for gx = 0, CW - 1 do
            local u = (gx * S) / H
            local o = (gy * CW + gx) * LF
            local w1x = nWarp:fbm(u * 1.2, v * 1.2, 4)
            local w1y = nWarp:fbm(u * 1.2 + 5.2, v * 1.2 + 1.3, 4)
            local qu = u + 0.28 * w1x
            local qv = v + 0.28 * w1y
            low[o] = w1x
            low[o + 1] = w1y
            low[o + 2] = nWarp:fbm(qu * 4 + 11.1, qv * 4 - 3.3, 3)
            low[o + 3] = nWarp:fbm(qu * 4 - 7.7, qv * 4 + 9.9, 3)
            low[o + 4] = nMnt:fbm(u * 3, v * 3, 2)
            low[o + 5] = nMnt:fbm(u * 4.2 + 3, v * 4.2, 3)
            low[o + 6] = nDet:fbm(u * 1.3 + 9, v * 1.3, 3)
            low[o + 7] = nDet:fbm(u * 2.2 - 4, v * 2.2 + 8, 3)
            -- hills/upland 是极低频（×11 / ×9），粗网格上算完全够——
            --   原来每格各算一遍（5+5 层），是逐格循环里最贵的两项。
        end
    end
    local lf = {}
    -- 板块软分配里权重小于 e^-24 的项忽略
    local softCut = 0.012 * 24
    local coastRough = p.coastRoughness

    for y = 0, H - 1 do
        -- 逐行上报：这一段是「板块运动与造山」里最耗时的部分（每格 8 层噪声），
        --   不报进度的话进度条会一直停在 2%，然后突然跳到 18%。
        if onRow and (y % 4 == 0 or y == H - 1) then onRow(y, H) end
        local v = y / H
        local gy = y // S
        local fy = y / S - gy
        for x = 0, W - 1 do
            local u = x / H
            local gx = x // S
            local fx = x / S - gx
            local o00 = (gy * CW + gx) * LF
            local o10 = o00 + LF
            local o01 = o00 + CW * LF
            local o11 = o01 + LF
            local w00 = (1 - fx) * (1 - fy)
            local w10 = fx * (1 - fy)
            local w01 = (1 - fx) * fy
            local w11 = fx * fy
            for c = 0, LF - 1 do
                lf[c] = low[o00 + c] * w00 + low[o10 + c] * w10
                      + low[o01 + c] * w01 + low[o11 + c] * w11
            end
            local qu = u + 0.28 * lf[0]
            local qv = v + 0.28 * lf[1]
            local su = qu + 0.05 * lf[2] * (0.4 + coastRough)
            local sv = qv + 0.05 * lf[3] * (0.4 + coastRough)

            -- 板块：最近与次近（0-based 下标）
            local i1, i2 = 0, 1
            for k = 0, K - 1 do
                local pl = plates[k + 1]
                local ex, ey = pl.x - qu, pl.y - qv
                d2[k] = ex * ex + ey * ey
            end
            if d2[1] < d2[0] then
                i1, i2 = 1, 0
            end
            for k = 2, K - 1 do
                if d2[k] < d2[i1] then
                    i2 = i1
                    i1 = k
                elseif d2[k] < d2[i2] then
                    i2 = k
                end
            end
            -- 软分配的板块偏置
            local bs, ws = 0.0, 0.0
            for k = 0, K - 1 do
                local dd = d2[k] - d2[i1]
                if dd <= softCut then
                    local w = math.exp(-dd / 0.012)
                    bs = bs + w * plates[k + 1].bias
                    ws = ws + w
                end
            end
            local bias = bs / ws

            local P1 = plates[i1 + 1]
            local P2 = plates[i2 + 1]
            local cx, cy = P2.x - P1.x, P2.y - P1.y
            local cl = math.sqrt(cx * cx + cy * cy) + 1e-9
            -- 到 Voronoi 平分线的精确距离
            local bd = (d2[i2] - d2[i1]) / (2 * cl)
            local conv = ((P1.vx - P2.vx) * cx + (P1.vy - P2.vy) * cy) / cl

            -- 汇聚边界 → 造山带（先算，下面判断是否需要高精度噪声时要用）
            local bw = 0.04 * (0.75 + 0.5 * (lf[4] * 0.5 + 0.5))
            local bg = bd / bw
            local bgw = bd / (bw * 3.2)
            local g = math.exp(-(bg * bg))
            local gw = math.exp(-(bgw * bgw))
            local up = smoothstep(0.05, 1.1, conv)

            -- 噪声分档试过但无收益，已回退为直接算满 8 层。
            local cont = 0.62 * nCont:fbm(su * 1.7, sv * 1.7, 8, 2, gain) + bias
            local landF = smoothstep(-0.2, 0.15, cont)

            local chain = 0.35 + 0.65 * smoothstep(-0.35, 0.45, lf[5])
            local div = smoothstep(0.1, 1, -conv)
            local r = 0.0
            if g * up ~= 0 or (div ~= 0 and landF <= 0.5) then
                r = nMnt:ridged(su * 7, sv * 7, 7)
            end
            local t = g * up * chain * (0.3 + 0.7 * landF) * (0.25 + 1.05 * r)
            t = t + gw * up * landF * 0.16 * chain
            local br = bd / 0.022
            local rg = math.exp(-(br * br)) * div
            t = t + rg * (landF > 0.5 and -0.1 or 0.08 * (0.5 + r))
            -- 板块内部的古老褶皱山地
            local oldM = smoothstep(0.15, 0.55, lf[6])
            local old = 0.0
            if oldM ~= 0 and landF ~= 0 then
                old = nDet:ridged(su * 5, sv * 5, 5) * oldM * 0.3 * landF
            end
            t = (t + old) * mStr

            local hills = nDet:fbm(su * 11, sv * 11, 5) * (0.035 + 0.05 * landF)
            local inland = smoothstep(0.02, 0.4, cont)
            local upMask = smoothstep(-0.3, 0.4, lf[7])
            local upland = 0.0
            if inland ~= 0 then
                upland = nDet:ridged(su * 9, sv * 9, 5) * 0.16 * inland * (0.25 + 0.75 * upMask)
            end

            local i = y * W + x
            -- 边缘渐沉入海
            local ed = math.min(u, A - u, v, 1 - v)
            local fall = 1 - smoothstep(0.0, 0.14, ed)
            raw[i] = cont + t * 0.95 + hills + upland - 0.75 * fall * fall
            tect[i] = t
            activeRaw[i] = math.max(g * up, 0.0)
        end
    end

    -- —— 海平面：按陆地比例取分位数 ——
    local sea = util.quantile(raw, N, 1 - p.landRatio)
    local elev, uplift = {}, {}
    for i = 0, N - 1 do
        local h = raw[i] - sea
        elev[i] = h > 0 and 4.4 * (h ^ 1.25) or 4.8 * h
        uplift[i] = math.max(0, tect[i]) * 4.4
    end

    -- —— 盆地：陆地腹地的凹陷 + 山地边缘 ——
    local basins = {}
    local nb = rng:int(1, 3)
    local b, tries = 0, 0
    while b < nb and tries < 400 do
        tries = tries + 1
        local x = rng:int(0, W - 1)
        local y = rng:int(0, H - 1)
        local i = y * W + x
        local okpos = elev[i] >= 0.3 and raw[i] - sea >= 0.25
        if okpos then
            local r = rng:range(0.05, 0.1) * H
            local clash = false
            for _, q in ipairs(basins) do
                local dx, dy = q.x - x, q.y - y
                if math.sqrt(dx * dx + dy * dy) < (q.r + r) * 1.4 then
                    clash = true
                    break
                end
            end
            if not clash then
                basins[#basins + 1] = { x = x, y = y, r = r }
                b = b + 1
            end
        end
    end

    local nB = Noise.new(rng:fork())
    for _, bs in ipairs(basins) do
        local floor = rng:range(0.25, 0.7)
        local rim = rng:range(1.4, 2.6) * mStr
        local R = bs.r * 1.7
        local x0 = math.max(0, math.floor(bs.x - R))
        local x1 = math.min(W - 1, math.ceil(bs.x + R))
        local y0 = math.max(0, math.floor(bs.y - R))
        local y1 = math.min(H - 1, math.ceil(bs.y + R))
        for y = y0, y1 do
            for x = x0, x1 do
                local i = y * W + x
                if elev[i] > 0 then
                    local u, v = x / H, y / H
                    local dx, dy = x - bs.x, y - bs.y
                    local d = math.sqrt(dx * dx + dy * dy) / bs.r
                    d = d * (1 + 0.35 * nB:fbm(u * 6, v * 6, 3))
                    local inner = 1 - smoothstep(0.55, 1.0, d)
                    local ring = math.exp(-(((d - 1.1) / 0.28) ^ 2))
                    local rr = nB:ridged(u * 9, v * 9, 5)
                    local floorH = floor + 0.08 * nB:fbm(u * 14, v * 14, 3)
                    elev[i] = elev[i] + (floorH - elev[i]) * inner + rim * ring * (0.35 + 0.9 * rr)
                    uplift[i] = uplift[i] + rim * ring * rr * 0.6
                end
            end
        end
    end

    -- —— 大陆架：按离岸距离塑造海底剖面 ——
    local land = {}
    for i = 0, N - 1 do land[i] = elev[i] > 0 and 1 or 0 end
    local dist = util.edt(land, W, H)
    local act = {}
    for i = 0, N - 1 do act[i] = activeRaw[i] end
    local nS = Noise.new(rng:fork())
    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local i = y * W + x
            if land[i] == 0 then
                local dk = dist[i] * kmPerCell
                local u, v = x / H, y / H
                local shelfW = (60 + 170 * (nS:fbm(u * 2.5, v * 2.5, 3) * 0.5 + 0.5)) * (1 - 0.75 * act[i])
                local abyss = 4.3 + 0.6 * nS:fbm(u * 3 + 7, v * 3, 4)
                local depth
                if dk < shelfW then
                    depth = 0.015 + 0.13 * ((dk / shelfW) ^ 1.6)
                else
                    depth = 0.145 + (abyss - 0.145) * (1 - math.exp(-(dk - shelfW) / 260))
                end
                -- 海沟：主动边缘外侧
                depth = depth + act[i] * 2.2 * math.exp(-(((dk - shelfW - 120) / 90) ^ 2))
                local relief = uplift[i] * smoothstep(0, 1, dk / (shelfW + 140))
                local h = -depth + relief + 0.06 * nS:fbm(u * 20, v * 20, 3)
                if dist[i] <= 1.5 and h > -0.004 then h = -0.004 end
                elev[i] = h
            end
        end
    end

    -- —— 热点火山岛链：沿板块运动方向逐渐老化下沉 ——
    local hotspots = rng:int(2, 5)
    local s, htries = 0, 0
    while s < hotspots and htries < 500 do
        htries = htries + 1
        local x = rng:int(0, W - 1)
        local y = rng:int(0, H - 1)
        if land[y * W + x] == 0 and dist[y * W + x] >= 35 then
            s = s + 1
            local ang = rng:range(0, math.pi * 2)
            local n = rng:int(4, 9)
            local step = rng:range(5, 11)
            local px, py = x, y
            for k = 0, n - 1 do
                local age = k / n
                local rad = rng:range(2.5, 5.5) * (1 + age * 0.6)
                local a0 = rng:range(0.4, 2.2)
                local a1 = -0.6 - age * 1.2
                local summit = a0 + (a1 - a0) * (age ^ 0.9)
                local x0 = math.max(0, math.floor(px - rad * 3))
                local x1 = math.min(W - 1, math.ceil(px + rad * 3))
                local y0 = math.max(0, math.floor(py - rad * 3))
                local y1 = math.min(H - 1, math.ceil(py + rad * 3))
                for yy = y0, y1 do
                    for xx = x0, x1 do
                        local i = yy * W + xx
                        local dx, dy = xx - px, yy - py
                        local r = math.sqrt(dx * dx + dy * dy) / rad
                        local base = elev[i]
                        local cone = base + (summit - base) * math.exp(-(r ^ 1.4))
                        local c = age > 0.5 and math.min(cone, summit - 0.05) or cone
                        if c > elev[i] then elev[i] = c end
                    end
                end
                px = px + math.cos(ang + rng:normal() * 0.25) * step
                py = py + math.sin(ang + rng:normal() * 0.25) * step
                if px < 0 or py < 0 or px >= W or py >= H then break end
            end
        end
    end

    return { elev = elev, uplift = uplift, active = act, basins = basins }
end

return M
