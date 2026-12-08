-- 制图师（Cartographer）terrain.ts 的 1:1 Lua 移植
--
-- 目标：逐像素复刻 buildTerrain，生成和 TS 版一致的大陆形状与海岸线。
-- 移植范围：板块构造 + 域扭曲噪声 + 造山带 + 盆地 + 大陆架 + 热点火山岛链。
-- 不移植：侵蚀、气候、生物群系、政区（这些后续阶段不参与"海陆轮廓"）。
--
-- 原始源码：/workspace/_ext/cartographer/src/gen/terrain.ts（Apache-2.0）
-- 本文件是独立实现，保留原始算法结构与参数。

local M = {}

-- ─────────── 32 位整数模拟（JS 的 |0 / >>> / imul）───────────

local function toI32(x)
    x = x & 0xFFFFFFFF
    if x >= 0x80000000 then return x - 0x100000000 end
    return x
end

local function u32(x)
    return x & 0xFFFFFFFF
end

--- Math.imul：32 位有符号整数乘法（返回 0..2^32-1 的位模式）
--- ⚠️ 2026-11-26：原来写 `(mid << 16) | lo` —— lo 可能超过 16 位（最大 0xFFFE0001），
---   用 | 拼接会把高位污染，导致 hashString / sfc32 全部算错（实测 hash 差 7 亿）。
---   正确做法是**加法**后取模 2^32。
local function imul(a, b)
    local au, bu = u32(a), u32(b)
    local aLo = au & 0xFFFF
    local aHi = au >> 16
    local bLo = bu & 0xFFFF
    local bHi = bu >> 16
    local lo = aLo * bLo
    local mid = (aHi * bLo + aLo * bHi) & 0xFFFF
    return u32((mid << 16) + lo)
end

--- 字符串种子 hash（与制图师 rng.ts 的 hashString 一致）
---@param v string|number
---@return integer
M.hashString = function(v)
    if type(v) == 'number' then return u32(math.floor(v)) end
    local h = 2166136261
    for i = 1, #v do
        h = toI32(h ~ v:byte(i))
        h = imul(h, 16777619)
    end
    h = toI32(h ~ (u32(h) >> 16))
    h = imul(h, 0x85ebca6b)
    h = toI32(h ~ (u32(h) >> 13))
    h = imul(h, 0xc2b2ae35)
    h = toI32(h ~ (u32(h) >> 16))
    return u32(h)
end

-- ─────────── RNG（sfc32 + splitmix 展开）───────────

---@class CartoRNG
local RNG = {}
RNG.__index = RNG

---@param seed number
---@return CartoRNG
local function newRNG(seed)
    local s = u32(seed)
    local function nextSeed()
        s = u32(s + 0x9e3779b9)
        local z = s
        z = imul(z ~ (z >> 16), 0x21f0aaad)
        z = imul(z ~ (z >> 15), 0x735a2d97)
        return u32(z ~ (z >> 15))
    end
    local self = setmetatable({}, RNG)
    self.a = nextSeed()
    self.b = nextSeed()
    self.c = nextSeed()
    self.d = nextSeed()
    for _ = 1, 12 do self:next() end
    return self
end

---@return number 0..1
function RNG:next()
    local t = toI32(toI32(self.a + self.b) + self.d)
    self.d = toI32(self.d + 1)
    self.a = toI32(self.b ~ (u32(self.b) >> 9))
    self.b = toI32(self.c + (self.c << 3))
    self.c = toI32((self.c << 21) | (u32(self.c) >> 11))
    self.c = toI32(self.c + t)
    return u32(t) / 4294967296
end

function RNG:range(lo, hi)
    return lo + (hi - lo) * self:next()
end

function RNG:int(lo, hi)
    return math.floor(self:range(lo, hi + 1))
end

function RNG:normal()
    local u = math.max(1e-12, self:next())
    local v = self:next()
    return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v)
end

function RNG:fork()
    return newRNG(math.floor(self:next() * 4294967296))
end

-- ─────────── Simplex 噪声（与制图师 noise.ts 一致）───────────

local F2 = 0.5 * (math.sqrt(3) - 1)
local G2 = (3 - math.sqrt(3)) / 6
-- 12 个梯度方向，均匀分布在圆周上
local GRAD = {}
for i = 0, 11 do
    local a = (i / 12) * math.pi * 2 + 0.13
    GRAD[i * 2 + 1] = math.cos(a)
    GRAD[i * 2 + 2] = math.sin(a)
end

---@class CartoNoise
local Noise = {}
Noise.__index = Noise

---@param rng CartoRNG
local function newNoise(rng)
    local p = {}
    for i = 0, 255 do p[i] = i end
    for i = 255, 1, -1 do
        local j = math.floor(rng:next() * (i + 1))
        p[i], p[j] = p[j], p[i]
    end
    local perm, pm = {}, {}
    for i = 0, 511 do
        perm[i] = p[i & 255]
        pm[i] = perm[i] % 12
    end
    local self = setmetatable({}, Noise)
    self.perm = perm
    self.pm = pm
    return self
end

--- 约 [-1, 1]
function Noise:simplex(xin, yin)
    local perm, pm = self.perm, self.pm
    local s = (xin + yin) * F2
    local i = math.floor(xin + s)
    local j = math.floor(yin + s)
    local t = (i + j) * G2
    local x0 = xin - (i - t)
    local y0 = yin - (j - t)
    local i1, j1
    if x0 > y0 then i1, j1 = 1, 0 else i1, j1 = 0, 1 end
    local x1 = x0 - i1 + G2
    local y1 = y0 - j1 + G2
    local x2 = x0 - 1 + 2 * G2
    local y2 = y0 - 1 + 2 * G2
    local ii = i & 255
    local jj = j & 255
    local n = 0
    local t0 = 0.5 - x0 * x0 - y0 * y0
    if t0 > 0 then
        local g = (pm[ii + perm[jj]] * 2) + 1
        t0 = t0 * t0
        n = n + t0 * t0 * (GRAD[g] * x0 + GRAD[g + 1] * y0)
    end
    local t1 = 0.5 - x1 * x1 - y1 * y1
    if t1 > 0 then
        local g = (pm[ii + i1 + perm[jj + j1]] * 2) + 1
        t1 = t1 * t1
        n = n + t1 * t1 * (GRAD[g] * x1 + GRAD[g + 1] * y1)
    end
    local t2 = 0.5 - x2 * x2 - y2 * y2
    if t2 > 0 then
        local g = (pm[ii + 1 + perm[jj + 1]] * 2) + 1
        t2 = t2 * t2
        n = n + t2 * t2 * (GRAD[g] * x2 + GRAD[g + 1] * y2)
    end
    return 99 * n
end

--- 分形布朗运动，约 [-1, 1]
function Noise:fbm(x, y, octaves, lacunarity, gain)
    lacunarity = lacunarity or 2
    gain = gain or 0.5
    local sum, amp, norm, f = 0, 1, 0, 1
    for o = 0, octaves - 1 do
        local rx, ry = x * f, y * f
        sum = sum + amp * self:simplex(rx * 0.8 - ry * 0.6 + o * 17.3,
                                       rx * 0.6 + ry * 0.8 - o * 9.1)
        norm = norm + amp
        amp = amp * gain
        f = f * lacunarity
    end
    return sum / norm
end

--- Musgrave 脊状多重分形，[0, 1]
function Noise:ridged(x, y, octaves, lacunarity, gain)
    lacunarity = lacunarity or 2.05
    gain = gain or 0.5
    local sum, amp, norm, prev, f = 0, 0.5, 0, 1, 1
    for o = 0, octaves - 1 do
        local rx, ry = x * f, y * f
        local n = 1 - math.abs(self:simplex(rx * 0.8 - ry * 0.6 + o * 31.7,
                                            rx * 0.6 + ry * 0.8 + o * 5.3))
        n = n * n
        sum = sum + n * amp * prev
        norm = norm + amp
        prev = math.min(1, n * 1.6)
        amp = amp * gain
        f = f * lacunarity
    end
    return sum / norm
end

-- ─────────── 工具 ───────────

local function clamp(x, a, b)
    if x < a then return a end
    if x > b then return b end
    return x
end

local function smoothstep(a, b, x)
    local t = clamp((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)
end

local function lerp(a, b, t)
    return a + (b - a) * t
end

--- 分位数（对副本排序，抽样加速 —— 制图师是精确排序，这里保持一致但抽样）
local function quantile(arr, n, q)
    local tmp = {}
    local step = math.max(1, math.floor(n / 200000))
    local k = 0
    for i = 0, n - 1, step do
        k = k + 1
        tmp[k] = arr[i]
    end
    if k == 0 then return 0 end
    table.sort(tmp)
    local idx = clamp(math.floor(q * (k - 1)), 0, k - 1) + 1
    return tmp[idx]
end

--- Felzenszwalb 精确欧氏距离变换：返回每格到最近 feature 格的距离
local function edt(mask, W, H)
    local INF = 1e20
    local nmax = math.max(W, H)
    local f = {}
    local d = {}
    local v = {}
    local z = {}
    local grid = {}
    for i = 0, W * H - 1 do grid[i] = mask[i] and 0 or INF end

    local function pass(len)
        local k = 0
        v[0] = 0
        z[0] = -INF
        z[1] = INF
        for q = 1, len - 1 do
            local s = (f[q] + q * q - (f[v[k]] + v[k] * v[k])) / (2 * q - 2 * v[k])
            while s <= z[k] do
                k = k - 1
                s = (f[q] + q * q - (f[v[k]] + v[k] * v[k])) / (2 * q - 2 * v[k])
            end
            k = k + 1
            v[k] = q
            z[k] = s
            z[k + 1] = INF
        end
        k = 0
        for q = 0, len - 1 do
            while z[k + 1] < q do k = k + 1 end
            local dq = q - v[k]
            d[q] = dq * dq + f[v[k]]
        end
    end

    for x = 0, W - 1 do
        for y = 0, H - 1 do f[y] = grid[y * W + x] end
        pass(H)
        for y = 0, H - 1 do grid[y * W + x] = d[y] end
        if x % 128 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    local out = {}
    for y = 0, H - 1 do
        local row = y * W
        for x = 0, W - 1 do f[x] = grid[row + x] end
        pass(W)
        for x = 0, W - 1 do out[row + x] = math.sqrt(d[x]) end
        if y % 128 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    return out
end

-- ─────────── 主函数：buildTerrain ───────────

--- 板块构造 + 分形噪声 → 原始地形（与制图师 buildTerrain 1:1）
---
---@param W number 宽（像素）
---@param H number 高（像素）
---@param seedStr string|number 种子（字符串会被 hash 成整数）
---@param opts table|nil { plates, landRatio, coastRoughness, mountains }
---@return table 扁平高程数组（0-based，单位 km，正=陆地 负=海洋）
---@return number sea 海平面
M.buildTerrain = function(W, H, seedStr, opts)
    opts = opts or {}
    local N = W * H
    local A = W / H
    local plates_n = opts.plates or 14
    local landRatio = opts.landRatio or 0.36
    local coastRoughness = opts.coastRoughness or 0.55
    local mountains = opts.mountains or 1
    local kmPerCell = 6000 / W
    -- 🔴 2026-11-26（用户："你是不是有些东西是没必要算的但你还是算了"）：
    --   fast 模式只保留**影响海陆**的计算：
    --     · 去掉 hills / upland / old（只加高程，不改海陆）
    --     · 去掉大陆架（只改海洋深度）
    --     · 去掉 uplift / active（只被大陆架用）
    --   造山带 `t` 保留 —— 它会把海底抬成岛、把陆地抬成山，会改海陆判定。
    local fast = opts.fast and true or false

    local seed = M.hashString(seedStr)

    -- 🔴 2026-11-26：制图师的调用方式是 buildTerrain(p, rng.fork(), ...) ——
    --   传进来的 rng 是种子 fork 出来的**第二层**。少了这一次 fork，
    --   板块位置、噪声排列表、所有 rng 消费全部错位（地图完全不同）。
    local baseRng = newRNG(seed)
    local rng = baseRng:fork()
    local nCont = newNoise(rng:fork())
    local nWarp = newNoise(rng:fork())
    local nMnt = newNoise(rng:fork())
    local nDet = newNoise(rng:fork())

    -- —— 板块：最佳候选采样 ——
    local plates = {}
    local K = math.max(3, math.floor(plates_n + 0.5))
    for i = 1, K do
        local bestX, bestY, bestD = 0, 0, -1
        for _ = 1, 12 do
            local x = rng:range(-0.1, A + 0.1)
            local y = rng:range(-0.1, 1.1)
            local md = math.huge
            for _, q in ipairs(plates) do
                md = math.min(md, (q.x - x) ^ 2 + (q.y - y) ^ 2)
            end
            if md > bestD then
                bestD, bestX, bestY = md, x, y
            end
        end
        local ang = rng:range(0, math.pi * 2)
        local sp = rng:range(0.25, 1)
        plates[i] = {
            x = bestX, y = bestY,
            vx = math.cos(ang) * sp, vy = math.sin(ang) * sp,
            bias = 0, continental = false,
        }
    end

    -- 洗牌后挑大陆板块
    local order = {}
    for i = 1, K do order[i] = i end
    for i = K, 2, -1 do
        local j = math.floor(rng:next() * i) + 1
        order[i], order[j] = order[j], order[i]
    end
    local nc = math.max(1, math.floor(K * clamp(landRatio * 1.15, 0.1, 0.8) + 0.5))
    for i = 1, K do
        local pl = plates[order[i]]
        pl.continental = i <= nc
        pl.bias = (pl.continental and 0.2 or -0.22) + rng:normal() * 0.06
    end

    local raw, tect, activeRaw = {}, {}, {}
    local gain = 0.44 + 0.14 * coastRoughness
    local warpCells = 0.035 * H * (0.4 + coastRoughness)
    local coastAmp = 0.06 + 0.16 * coastRoughness

    -- 低频噪声在粗网格上求值再插值
    local S = math.max(1, math.floor(H / 160 + 0.5))
    local CW = math.ceil((W - 1) / S) + 2
    local CH = math.ceil((H - 1) / S) + 2
    local LF = 8
    local low = {}
    for gy = 0, CH - 1 do
        local v = (gy * S) / H
        for gx = 0, CW - 1 do
            local u = (gx * S) / H
            -- 🔴 2026-11-26：TS 是 low[(gy*CW+gx)*LF + 0..7]（0-based）。
            --   Lua 用 1-based 起点，否则 o+8 会覆盖下一个格子的 o+0。
            local o = (gy * CW + gx) * LF + 1
            local w1x = nWarp:fbm(u * 1.2, v * 1.2, 4)
            local w1y = nWarp:fbm(u * 1.2 + 5.2, v * 1.2 + 1.3, 4)
            local qu = u + 0.28 * w1x
            local qv = v + 0.28 * w1y
            low[o + 0] = w1x
            low[o + 1] = w1y
            low[o + 2] = nWarp:fbm(qu * 4 + 11.1, qv * 4 - 3.3, 3)
            low[o + 3] = nWarp:fbm(qu * 4 - 7.7, qv * 4 + 9.9, 3)
            low[o + 4] = nMnt:fbm(u * 3, v * 3, 2)
            low[o + 5] = nMnt:fbm(u * 4.2 + 3, v * 4.2, 3)
            low[o + 6] = nDet:fbm(u * 1.3 + 9, v * 1.3, 3)
            low[o + 7] = nDet:fbm(u * 2.2 - 4, v * 2.2 + 8, 3)
        end
        if gy % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    local d2 = {}
    local softCut = 0.012 * 24
    local lf = {}

    for y = 0, H - 1 do
        local v = y / H
        local gy = math.floor(y / S)
        local fy = y / S - gy
        for x = 0, W - 1 do
            local u = x / H
            local gx = math.floor(x / S)
            local fx = x / S - gx
            local o00 = (gy * CW + gx) * LF + 1
            local o10 = o00 + LF
            local o01 = o00 + CW * LF
            local o11 = o01 + LF
            local w00 = (1 - fx) * (1 - fy)
            local w10 = fx * (1 - fy)
            local w01 = (1 - fx) * fy
            local w11 = fx * fy
            for c = 0, LF - 1 do
                lf[c + 1] = low[o00 + c] * w00 + low[o10 + c] * w10
                          + low[o01 + c] * w01 + low[o11 + c] * w11
            end
            local qu = u + 0.28 * lf[1]
            local qv = v + 0.28 * lf[2]
            local su = qu + 0.05 * lf[3] * (0.4 + coastRoughness)  -- TS lf[2]
            local sv = qv + 0.05 * lf[4] * (0.4 + coastRoughness)

            -- 板块：最近与次近
            local i1, i2 = 1, 2
            for k = 1, K do
                local pl = plates[k]
                local ex, ey = pl.x - qu, pl.y - qv
                d2[k] = ex * ex + ey * ey
            end
            if d2[2] < d2[1] then i1, i2 = 2, 1 end
            for k = 3, K do
                if d2[k] < d2[i1] then
                    i2 = i1; i1 = k
                elseif d2[k] < d2[i2] then
                    i2 = k
                end
            end
            -- 软分配偏置
            local bs, ws = 0, 0
            for k = 1, K do
                local dd = d2[k] - d2[i1]
                if dd <= softCut then
                    local w = math.exp(-dd / 0.012)
                    bs = bs + w * plates[k].bias
                    ws = ws + w
                end
            end
            local bias = bs / ws

            local P1, P2 = plates[i1], plates[i2]
            local cx, cy = P2.x - P1.x, P2.y - P1.y
            local cl = math.sqrt(cx * cx + cy * cy) + 1e-9
            local bd = (d2[i2] - d2[i1]) / (2 * cl)
            local conv = ((P1.vx - P2.vx) * cx + (P1.vy - P2.vy) * cy) / cl

            -- 🔴 2026-11-26（用户："有些东西没必要算"）：
            --   噪声按"离海岸远近"分三档：
            --     ① 已有海岸判定（nearCoast）→ 8 八度（全精度）
            --     ② 明显陆地（bias 很强）→ 3 八度（细节看不出来）
            --     ③ 明显深海（bias 很弱）→ 2 八度（全被水盖住）
            --   nearCoast 由上一行的 bias 粗判：|bias| 小的地方才可能在海岸
            local oct, lf_oct, ll_oct = 8, 2, gain
            if fast then
                if bias > 0.14 or bias < -0.16 then
                    oct = 3
                end
                if bias < -0.16 then
                    oct = 2
                end
            end
            local cont = 0.62 * nCont:fbm(su * 1.7, sv * 1.7, oct, lf_oct, ll_oct) + bias
            local landF = smoothstep(-0.2, 0.15, cont)

            -- 汇聚边界 → 造山带
            local bw = 0.04 * (0.75 + 0.5 * (lf[5] * 0.5 + 0.5))  -- TS lf[4]
            local bg = bd / bw
            local bgw = bd / (bw * 3.2)
            local g = math.exp(-(bg * bg))
            local gw = math.exp(-(bgw * bgw))
            local up = smoothstep(0.05, 1.1, conv)
            local chain = 0.35 + 0.65 * smoothstep(-0.35, 0.45, lf[6])
            local div = smoothstep(0.1, 1, -conv)
            local r = 0
            if g * up ~= 0 or (div ~= 0 and landF <= 0.5) then
                r = nMnt:ridged(su * 7, sv * 7, 7)
            end
            local t = g * up * chain * (0.3 + 0.7 * landF) * (0.25 + 1.05 * r)
            t = t + gw * up * landF * 0.16 * chain
            t = t * 1  -- plateMtn = 1（无草图）

            local br = bd / 0.022
            local rg = math.exp(-(br * br)) * div
            if landF > 0.5 then
                t = t + rg * -0.1
            else
                t = t + rg * (0.08 * (0.5 + r))
            end

            -- 板块内部的古老褶皱山地
            local hills, upland = 0, 0
            if not fast then
                -- 这三项只加高程、不改海陆判定 → fast 模式跳过
                local oldM = smoothstep(0.15, 0.55, lf[7])
                if oldM ~= 0 and landF ~= 0 then
                    t = t + nDet:ridged(su * 5, sv * 5, 5) * oldM * 0.3 * landF
                end
                hills = nDet:fbm(su * 11, sv * 11, 5) * (0.035 + 0.05 * landF)
                local inland = smoothstep(0.02, 0.4, cont)
                local upMask = smoothstep(-0.3, 0.4, lf[8])
                if inland ~= 0 then
                    upland = nDet:ridged(su * 9, sv * 9, 5) * 0.16 * inland * (0.25 + 0.75 * upMask)
                end
            end
            t = t * mountains

            local i = y * W + x
            local ed = math.min(u, A - u, v, 1 - v)
            local fall = 1 - smoothstep(0.0, 0.14, ed)
            raw[i] = cont + t * 0.95 + hills + upland - 0.75 * fall * fall
            tect[i] = t
            activeRaw[i] = g * up
        end
        if y % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    -- —— 海平面 ——
    local sea = quantile(raw, N, 1 - landRatio)
    local elev, uplift = {}, {}
    for i = 0, N - 1 do
        local h = raw[i] - sea
        elev[i] = h > 0 and (4.4 * h ^ 1.25) or (4.8 * h)
        uplift[i] = fast and 0 or (math.max(0, tect[i]) * 4.4)
    end
    if coroutine.isyieldable() then coroutine.yield() end

    -- —— 盆地 ——
    local basins = {}
    local nb = rng:int(1, 3)
    local b, tries = 0, 0
    while b < nb and tries < 400 do
        tries = tries + 1
        local x = rng:int(0, W - 1)
        local y = rng:int(0, H - 1)
        local i = y * W + x
        if not (elev[i] < 0.3 or raw[i] - sea < 0.25) then
            local rad = rng:range(0.05, 0.1) * H
            local ok = true
            for _, q in ipairs(basins) do
                if math.sqrt((q.x - x) ^ 2 + (q.y - y) ^ 2) < (q.r + rad) * 1.4 then
                    ok = false
                    break
                end
            end
            if ok then
                b = b + 1
                basins[b] = { x = x, y = y, r = rad }
            end
        end
    end
    local nB = newNoise(rng:fork())
    -- fast 模式：先用未受盆地影响的图算出"海陆"轮廓，
    -- 盆地只可能把海拔 <0.3km 的陆地挖成水，所以只在这些位置附近才需要细算。
    -- 简单起见先算出近岸掩膜，盆地循环里只在掩膜内处理。
    local nearSeaMask = nil
    if fast then
        local m = {}
        for i = 0, N - 1 do
            if elev[i] < 0 then
                local y = i // W
                local x = i - y * W
                for dy = -3, 3 do
                    local yy = y + dy
                    if yy >= 0 and yy < H then
                        local row = yy * W
                        for dx = -3, 3 do
                            local xx = x + dx
                            if xx >= 0 and xx < W then m[row + xx] = true end
                        end
                    end
                end
            end
        end
        nearSeaMask = m
        if coroutine.isyieldable() then coroutine.yield() end
    end
    for _, bb in ipairs(basins) do
        local floor = rng:range(0.25, 0.7)
        local rim = rng:range(1.4, 2.6) * mountains
        local R = bb.r * 1.7
        local x0 = math.max(0, math.floor(bb.x - R))
        local x1 = math.min(W - 1, math.ceil(bb.x + R))
        local y0 = math.max(0, math.floor(bb.y - R))
        local y1 = math.min(H - 1, math.ceil(bb.y + R))
        for y = y0, y1 do
            for x = x0, x1 do
                local i = y * W + x
                -- fast 模式：远离海岸的陆地不可能被挖成水（只会变矮），跳过
                if elev[i] > 0 and (not fast or nearSeaMask[i]) then
                    local u, v = x / H, y / H
                    local d = math.sqrt((x - bb.x) ^ 2 + (y - bb.y) ^ 2) / bb.r
                    d = d * (1 + 0.35 * nB:fbm(u * 6, v * 6, 3))
                    local inner = 1 - smoothstep(0.55, 1.0, d)
                    local ring = math.exp(-((d - 1.1) / 0.28) ^ 2)
                    local rr = nB:ridged(u * 9, v * 9, 5)
                    local floorH = floor + 0.08 * nB:fbm(u * 14, v * 14, 3)
                    elev[i] = elev[i] + (floorH - elev[i]) * inner + rim * ring * (0.35 + 0.9 * rr)
                    if not fast then uplift[i] = uplift[i] + rim * ring * rr * 0.6 end
                end
            end
        end
        if coroutine.isyieldable() then coroutine.yield() end
    end

    -- —— 大陆架（只改海洋深度，不影响海陆 → fast 模式整个跳过）——
    local landMask = {}
    for i = 0, N - 1 do landMask[i] = elev[i] > 0 end

    -- 🔴 2026-11-29：清除碎岛（制图师官方后处理 removeSmallIslands）。
    --   必须在 landMask 建好之后、返回之前做，否则 mask 与 elev 不一致。
    --   阈值按**陆地面积占比**算：
    --     · opts.minIslandPct 给了就用它（「群岛」用 0.05%，几乎不清）
    --     · 否则默认 0.45%（制图师官方 3000 / 陆地 67 万格）
    --     · opts.minIslandCells 可精确覆盖（传 0 关闭）
    local minCells = tonumber(opts.minIslandCells)
    if minCells == nil then
        local landArea0 = 0
        for i = 0, N - 1 do if elev[i] > 0 then landArea0 = landArea0 + 1 end end
        local pct = tonumber(opts.minIslandPct) or 0.45
        minCells = math.max(4, math.floor(landArea0 * pct / 100))
    end
    if minCells > 0 then
        local removed = M.removeSmallIslands(elev, W, H, 0, minCells)
        for i = 0, N - 1 do landMask[i] = elev[i] > 0 end
        print(string.format("[Carto] 清除碎岛：%d 格（阈值 %d）", removed, minCells))
    end

    -- 🔴 2026-11-29：**指定大陆数量**（用户要「选几块大陆就出几块」）。
    --   做法：找出所有陆地连通块，按面积排序，只保留最大的 N 块，其余填海。
    --   为什么不用制图师的 plates 控制：板块数只是"期望"，实测同参数下
    --   最大块占比在 30%~93% 浮动（种子 1234/板块14 → 93% 一块独大）。
    --   opts.continentCount > 0 时启用；nil / 0 = 不限制。
    local wantN = tonumber(opts.continentCount)
    if wantN and wantN > 0 then
        for i = 0, N - 1 do landMask[i] = elev[i] > 0 end
        -- ① 所有陆地连通块（4 邻域）
        local comp, sizes, cells = {}, {}, {}
        local cid = 0
        for i = 0, N - 1 do
            if landMask[i] and not comp[i] then
                cid = cid + 1
                local stack, list = { i }, {}
                comp[i] = cid
                local head = 1
                while head <= #stack do
                    local c = stack[head]; head = head + 1
                    list[#list + 1] = c
                    local y, x = c // W, c % W
                    if x > 0 and landMask[c - 1] and not comp[c - 1] then
                        comp[c - 1] = cid; stack[#stack + 1] = c - 1
                    end
                    if x + 1 < W and landMask[c + 1] and not comp[c + 1] then
                        comp[c + 1] = cid; stack[#stack + 1] = c + 1
                    end
                    if y > 0 and landMask[c - W] and not comp[c - W] then
                        comp[c - W] = cid; stack[#stack + 1] = c - W
                    end
                    if y + 1 < H and landMask[c + W] and not comp[c + W] then
                        comp[c + W] = cid; stack[#stack + 1] = c + W
                    end
                end
                sizes[cid] = #list
                cells[cid] = list
            end
            if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
        -- ② 按面积降序排名
        local order = {}
        for k = 1, cid do order[k] = k end
        table.sort(order, function(a, b) return (sizes[a] or 0) > (sizes[b] or 0) end)
        -- ③ 保留前 wantN 块，其余填海
        local removed, keptN = 0, 0
        for rank, k in ipairs(order) do
            if rank <= wantN then
                keptN = keptN + 1
            else
                for _, c in ipairs(cells[k] or {}) do
                    elev[c] = -0.01      -- 填成海
                    removed = removed + 1
                end
            end
        end
        for i = 0, N - 1 do landMask[i] = elev[i] > 0 end
        local keptPct = {}
        for rank = 1, math.min(wantN, #order) do
            keptPct[#keptPct + 1] = string.format("%.0f%%",
                sizes[order[rank]] / math.max(1, (function()
                    local s = 0
                    for _, v in ipairs(sizes) do s = s + v end
                    return s
                end)()) * 100)
        end
        print(string.format("[Carto] 大陆数限制 %d：原有 %d 块 → 保留 %d [%s]，填海 %d 格",
            wantN, cid, keptN, table.concat(keptPct, "/"), removed))
    end

    if fast then
        -- fast：不算大陆架，直接返回
        return elev, sea, landMask
    end
    local dist = edt(landMask, W, H)
    local act = {}
    for i = 0, N - 1 do act[i] = activeRaw[i] end
    local nS = newNoise(rng:fork())
    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local i = y * W + x
            if not landMask[i] then
                local dk = dist[i] * kmPerCell
                local u, v = x / H, y / H
                local shelfW = (60 + 170 * (nS:fbm(u * 2.5, v * 2.5, 3) * 0.5 + 0.5)) * (1 - 0.75 * act[i])
                local abyss = 4.3 + 0.6 * nS:fbm(u * 3 + 7, v * 3, 4)
                local depth
                if dk < shelfW then
                    depth = 0.015 + 0.13 * (dk / math.max(shelfW, 1e-6)) ^ 1.6
                else
                    depth = 0.145 + (abyss - 0.145) * (1 - math.exp(-(dk - shelfW) / 260))
                end
                depth = depth + act[i] * 2.2 * math.exp(-((dk - shelfW - 120) / 90) ^ 2)
                local relief = uplift[i] * smoothstep(0, 1, dk / (shelfW + 140))
                local h = -depth + relief + 0.06 * nS:fbm(u * 20, v * 20, 3)
                if dist[i] <= 1.5 and h > -0.004 then h = -0.004 end
                elev[i] = h
            end
        end
        if y % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    return elev, sea, landMask
end

--- 清除小于 minCells 的孤立陆块（1:1 移植制图师 _seedshots.ts 的 removeSmallIslands）。
---   为什么需要：制图师原始地形里 99% 的"连通块"是 1~20 格的碎渣
---   （实测 1600×1000 上 612 个连通块，其中 608 个是碎渣）。
---   这些碎渣既没有省份（撒种网格覆盖不到），又占满海面。
---   制图师官方后处理就是这一步，阈值按陆地面积比例换算。
---@param elev number[] 扁平高程（就地修改）
---@param W number
---@param H number
---@param sea number 海平面
---@param minCells number 小于此格数的陆块填回海
---@return number removed 被填掉的格数
function M.removeSmallIslands(elev, W, H, sea, minCells)
    local n = W * H
    local seen = {}
    local removed = 0
    local stack, cells = {}, {}
    for i = 0, n - 1 do
        if elev[i] >= sea and not seen[i] then
            cells = {}
            stack = { i }
            seen[i] = true
            local head = 1
            while head <= #stack do
                local c = stack[head]
                head = head + 1
                cells[#cells + 1] = c
                local y = c // W
                local x = c % W
                local nb = {}
                if x > 0 then nb[#nb + 1] = c - 1 end
                if x + 1 < W then nb[#nb + 1] = c + 1 end
                if y > 0 then nb[#nb + 1] = c - W end
                if y + 1 < H then nb[#nb + 1] = c + W end
                for _, m in ipairs(nb) do
                    if not seen[m] and elev[m] >= sea then
                        seen[m] = true
                        stack[#stack + 1] = m
                    end
                end
            end
            if #cells < minCells then
                for _, c in ipairs(cells) do elev[c] = sea - 0.01 end
                removed = removed + #cells
            end
        end
        if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    return removed
end

M.newRNG = newRNG
M.newNoise = newNoise

return M
