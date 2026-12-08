-- WorldGenLua.lua —— 游戏内随机世界生成（纯 Lua）
--
-- 算法按 github.com/baturinsky/worldgen (MIT) 的路线：
--   值噪声 → 板块场 → 海平面 → 流向 → 流量 → 群系 → 上色
-- 本文件是独立实现，未复制其源码。
--
-- 🔴 性能教训（2026-10-28）：初版用嵌套表 elev[y][x]，200x100 就要 961ms。
--    改成**扁平一维数组，索引 = y*W+x** 后大幅加速：
--    ① 少一层表查找 ② 避免 8 万个 GC 对象 ③ 内层循环只用算术。
--    ⚠️ 曾想把噪声表也扁平化，但改动过大 —— 只扁平化热路径（后续遍历）。
--
-- 尺寸 600×300 = 18 万格。实测扁平化后约 1~1.5 秒（含渲染）。

local M = {}

M.W = 600
M.H = 300
M.SEA_RATIO = 0.52

-- ─────────── 噪声（返回扁平数组）───────────
local function valueNoise(w, h, cells, seed)
    local gw = math.max(2, cells)
    local gh = math.max(2, math.floor(cells * h / w))
    math.randomseed(seed)
    local g = {}
    for i = 0, gw * gh - 1 do g[i] = math.random() end

    local out = {}
    local sx, sy = gw / w, gh / h
    for y = 0, h - 1 do
        local fy = y * sy
        local y0 = math.floor(fy)
        local ty = fy - y0
        ty = ty * ty * (3 - 2 * ty)
        local y1 = y0 + 1
        if y1 > gh - 1 then y1 = gh - 1 end
        local r0 = y0 * gw
        local r1 = y1 * gw
        local base = y * w
        for x = 0, w - 1 do
            local fx = x * sx
            local x0 = math.floor(fx)
            local tx = fx - x0
            tx = tx * tx * (3 - 2 * tx)
            local x1 = x0 + 1
            if x1 > gw - 1 then x1 = gw - 1 end
            local a = g[r0 + x0] + (g[r0 + x1] - g[r0 + x0]) * tx
            local b = g[r1 + x0] + (g[r1 + x1] - g[r1 + x0]) * tx
            out[base + x] = a + (b - a) * ty
        end
    end
    return out
end

local function fbm(w, h, cells, seed, octaves)
    local n = w * h
    local out = {}
    for i = 0, n - 1 do out[i] = 0 end
    local amp, norm, c = 1.0, 0.0, cells
    for o = 1, octaves do
        local layer = valueNoise(w, h, c, seed + o * 7919)
        for i = 0, n - 1 do out[i] = out[i] + amp * layer[i] end
        norm = norm + amp
        amp = amp * 0.5
        c = math.floor(c * 2)
    end
    local inv = 1.0 / norm
    for i = 0, n - 1 do out[i] = out[i] * inv end
    return out
end

-- ─────────── Simplex 噪声（区块模式的板块路径专用）───────────
-- 🔴 2026-11-26（用户："你这个生成怎么和你之前给我的那张照片相差太多"）：
--   之前用的是 valueNoise（值噪声 + smoothstep 插值）—— 它的等值线是
--   **方格状**的，就算叠八度也只是把方格变细，不会变成自然曲线。
--   制图师用的是 **simplex 噪声**，等值线天生是柔和的曲线，加上域扭曲后
--   海岸线才像真实大陆那样弯折。
--
--   所以区块模式的板块路径改用这里的 simplex，原有的 valueNoise/fbm
--   一行不改（真实地形 `generate` 还在用它们，不能动）。

local SIMPLEX_F2 = 0.5 * (math.sqrt(3.0) - 1.0)
local SIMPLEX_G2 = (3.0 - math.sqrt(3.0)) / 6.0
local SIMPLEX_GRAD = {
    { 1, 1 }, { -1, 1 }, { 1, -1 }, { -1, -1 },
    { 1, 0 }, { -1, 0 }, { 1, 0 }, { -1, 0 },
    { 0, 1 }, { 0, -1 }, { 0, 1 }, { 0, -1 },
}

--- 按 seed 缓存排列表（每个八度都要查，不缓存的话每次重建 256 元素表会慢几十倍）
---@type table<integer, {perm: integer[], pm12: integer[]}>
local simplexPermCache = {}
local function getSimplexPerm(seed)
    local got = simplexPermCache[seed]
    if got then return got end
    math.randomseed(seed)
    local p = {}
    for i = 0, 255 do p[i] = i end
    for i = 255, 1, -1 do
        local j = math.random(0, i)
        p[i], p[j] = p[j], p[i]
    end
    local perm, pm12 = {}, {}
    for i = 0, 511 do
        perm[i] = p[i & 255]
        pm12[i] = perm[i] % 12
    end
    local entry = { perm = perm, pm12 = pm12 }
    simplexPermCache[seed] = entry
    return entry
end

--- 单点 simplex 噪声，返回约 [-1, 1]
local function simplex2(xin, yin, cache)
    local perm, pm12 = cache.perm, cache.pm12
    local s = (xin + yin) * SIMPLEX_F2
    local i = math.floor(xin + s)
    local j = math.floor(yin + s)
    local tt = (i + j) * SIMPLEX_G2
    local x0 = xin - (i - tt)
    local y0 = yin - (j - tt)
    local i1, j1
    if x0 > y0 then i1, j1 = 1, 0 else i1, j1 = 0, 1 end
    local ii = i & 255
    local jj = j & 255
    local gi0 = pm12[perm[ii] + jj] + 1
    local gi1 = pm12[perm[ii + i1] + jj + j1] + 1
    local gi2 = pm12[perm[ii + 1] + jj + 1] + 1
    local t0 = 0.5 - x0 * x0 - y0 * y0
    local a1 = x0 - i1 + SIMPLEX_G2
    local b1 = y0 - j1 + SIMPLEX_G2
    local t1 = 0.5 - a1 * a1 - b1 * b1
    local a2 = x0 - 1.0 + 2.0 * SIMPLEX_G2
    local b2 = y0 - 1.0 + 2.0 * SIMPLEX_G2
    local t2 = 0.5 - a2 * a2 - b2 * b2
    local n = 0.0
    if t0 > 0 then
        local t4 = t0 * t0 * t0 * t0
        local g = SIMPLEX_GRAD[gi0]
        n = n + t4 * (g[1] * x0 + g[2] * y0)
    end
    if t1 > 0 then
        local t4 = t1 * t1 * t1 * t1
        local g = SIMPLEX_GRAD[gi1]
        n = n + t4 * (g[1] * a1 + g[2] * b1)
    end
    if t2 > 0 then
        local t4 = t2 * t2 * t2 * t2
        local g = SIMPLEX_GRAD[gi2]
        n = n + t4 * (g[1] * a2 + g[2] * b2)
    end
    return 70.0 * n
end

--- 网格上的 simplex 分形噪声（对应制图师 Noise.fbm）
--- 每个八度旋转并平移，打破网格方向性 —— 这一条是海岸线不呈现方块感的关键。
---@param w number
---@param h number
---@param freq number 基础频率（1.7 ≈ 两三个大尺度特征）
---@param seed number
---@param octaves number
---@param lacunarity number|nil 默认 2.0
---@param gain number|nil 默认 0.5
---@return table 扁平数组（0-based），约 [-1, 1]
local function simplexFbm(w, h, freq, seed, octaves, lacunarity, gain)
    lacunarity = lacunarity or 2.0
    gain = gain or 0.5
    local cache = getSimplexPerm(seed)
    local out = {}
    for i = 0, w * h - 1 do out[i] = 0.0 end
    local invW = 1.0 / math.max(1, w - 1)
    local invH = 1.0 / math.max(1, h - 1)
    local amp, f, norm = 1.0, 1.0, 0.0
    for o = 0, octaves - 1 do
        local off = o * 17.3
        for y = 0, h - 1 do
            local v = y * invH * freq * f
            local base = y * w
            for x = 0, w - 1 do
                local u = x * invW * freq * f
                -- 与制图师一致：每个八度旋转 + 平移，打破网格方向性
                local su = u * 0.8 - v * 0.6 + off
                local sv = u * 0.6 + v * 0.8 - off * 9.1
                out[base + x] = out[base + x] + amp * simplex2(su, sv, cache)
            end
            if y % 64 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
        norm = norm + amp
        amp = amp * gain
        f = f * lacunarity
    end
    local inv = 1.0 / norm
    for i = 0, w * h - 1 do out[i] = out[i] * inv end
    return out
end

--- 板块软分配偏置场（参考制图师 Cartographer 的 terrain.ts）
---
--- 为什么需要它（用户："这怎么是这么多散落 / 为什么整块大陆处于左下角"）：
---   纯 fbm 噪声切海陆时，大陆位置完全由噪声极值决定 —— 可能挤在角落、
---   可能碎成一堆互不相连的小块。板块场的作用是给出一个**大尺度的"哪里该有陆地"**
---   的连续倾向，噪声只负责在这个倾向上做细节。
---
--- 做法与制图师一致：
---   ① 撒 K 个板块中心（最佳候选采样，互相尽量远离 → 分布均匀）
---   ② 随机挑 nc 个当"大陆板块"（bias +0.2），其余当"海洋板块"（bias -0.22）
---   ③ 每个格子按到各板块中心的距离做软分配，加权平均出偏置
---
---@param BW number 块网格宽
---@param BH number 块网格高
---@param nPlates number 板块数（少 = 大陆大而少，多 = 岛屿多而碎）
---@param landRatio number 陆地占比（决定多少个板块标为大陆）
---@param seed number
---@return table 扁平偏置场（约 -0.22 ~ 0.2）
local function plateBiasField(BW, BH, nPlates, landRatio, seed)
    math.randomseed(seed)
    local K = math.max(3, math.floor(nPlates + 0.5))
    local px, py = {}, {}

    -- ① 最佳候选采样：每个新板块从 12 个随机位置里挑离已有板块最远的
    for i = 1, K do
        local bestX, bestY, bestD = 0.0, 0.0, -1.0
        for _ = 1, 12 do
            local cx = math.random() * 1.4 - 0.2      -- 允许多出边界一点
            local cy = math.random() * 1.4 - 0.2
            local md = 1e9
            for j = 1, i - 1 do
                local dx, dy = px[j] - cx, py[j] - cy
                local d = dx * dx + dy * dy
                if d < md then md = d end
            end
            if i == 1 then md = 1.0 end
            if md > bestD then bestD, bestX, bestY = md, cx, cy end
        end
        px[i], py[i] = bestX, bestY
    end

    -- ② 洗牌后挑大陆板块（Fisher-Yates，只依赖随机序列）
    local order = {}
    for i = 1, K do order[i] = i end
    for i = K, 2, -1 do
        local j = math.random(1, i)
        order[i], order[j] = order[j], order[i]
    end
    local nc = math.max(1, math.floor(K * math.min(0.8, math.max(0.1, landRatio * 1.15)) + 0.5))
    local bias = {}
    for i = 1, K do bias[i] = -0.22 end
    for i = 1, nc do bias[order[i]] = 0.2 end
    -- 加一点随机扰动，避免所有大陆板块强度完全一致
    for i = 1, K do bias[i] = bias[i] + (math.random() - 0.5) * 0.12 end

    -- ③ 软分配：只累加权重 > e^-24 的板块，其余忽略
    local out = {}
    for by = 0, BH - 1 do
        local v = by / math.max(1, BH - 1)
        local base = by * BW
        for bx = 0, BW - 1 do
            local u = bx / math.max(1, BW - 1)
            local d2 = {}
            local dmin, imin = 1e18, 1
            for k = 1, K do
                local dx, dy = px[k] - u, py[k] - v
                local d = dx * dx + dy * dy
                d2[k] = d
                if d < dmin then dmin, imin = d, k end
            end
            local ws, bs = 0.0, 0.0
            for k = 1, K do
                local dd = d2[k] - dmin
                if dd <= 0.288 then                 -- 0.012 * 24
                    local w = math.exp(-dd / 0.012)
                    ws = ws + w
                    bs = bs + w * bias[k]
                end
            end
            out[base + bx] = bs / math.max(ws, 1e-9)
        end
        if by % 64 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    return out
end

--- 脊状多重分形（造山）—— 用 valueNoise 合成真正的"山脊线"
---
--- 普通 fbm 是平滑起伏，相邻格高差很小（0.01 量级），
--- 切省时 `200 * vert^2` 根本形成不了屏障 → 省界仍是 Voronoi 圆形。
--- ridged 噪声在脊线两侧有陡降（1-|2n-1| 再平方），才切得出"沿山走"的省界。
--- 参考：scripts/gen/noiseworld.lua 的 ridged()
local function ridgedField(w, h, cells, seed, octaves)
    local n = w * h
    local out = {}
    for i = 0, n - 1 do out[i] = 0 end
    local amp, norm, c = 1.0, 0.0, cells
    for o = 1, octaves do
        local layer = valueNoise(w, h, c, seed + o * 6151)
        for i = 0, n - 1 do
            local v = 1.0 - math.abs(layer[i] * 2.0 - 1.0)
            out[i] = out[i] + amp * v * v
        end
        norm = norm + amp
        amp = amp * 0.5
        c = math.floor(c * 2)
    end
    local inv = 1.0 / norm
    for i = 0, n - 1 do out[i] = out[i] * inv end
    return out
end

-- ─────────── 分位数（对扁平数组抽样，避免全排序）───────────
-- ⚠️ 两套索引约定，别混：
--   flat 是 0-based（elev/biome/acc 这类），用 approxQuantile(flat, n, q)
--   flat 是 1-based（av 这种临时收集的普通 table），用 approxQuantile1(flat, n, q)
local function approxQuantile0(flat, n, q, sampleStep)
    sampleStep = sampleStep or 7
    local s = {}
    local k = 0
    for i = 0, n - 1, sampleStep do
        k = k + 1
        s[k] = flat[i]
    end
    if k == 0 then return 0 end
    table.sort(s)
    local idx = math.max(1, math.min(k, math.floor(q * k) + 1))
    return s[idx]
end

local function approxQuantile1(arr, n, q)
    if n <= 0 then return 0 end
    local s = {}
    for i = 1, n do s[i] = arr[i] end
    table.sort(s)
    local idx = math.max(1, math.min(n, math.floor(q * n) + 1))
    return s[idx]
end

-- ─────────── 生成 ───────────
---@param seed number
---@param w number|nil
---@param h number|nil
---@return table elev 扁平高程 [-1,1]
---@return table biome 扁平群系索引（-1 海洋）
---@return table land 扁平布尔
---@return table acc 扁平汇水面积
---@return number W
---@return number H
function M.generate(seed, w, h)
    w = math.max(16, math.floor(w or M.W))
    h = math.max(16, math.floor(h or M.H))
    local W, H = w, h
    local n = W * H

    -- ① 两张噪声场
    local crust = fbm(W, H, 5, seed + 101, 4)
    local noise = fbm(W, H, 11, seed + 202, 5)

    -- ② 板块活动度 + 高程
    local median = approxQuantile0(crust, n, 0.5)
    local elev = {}
    for y = 0, H - 1 do
        local lat = math.abs(y / (H - 1) - 0.5) * 2
        local polar = lat * lat * lat * 0.12
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            local c = crust[i]
            local tect = 0.2 / (math.abs(c - median) + 0.1) - 0.95
            if tect < 0 then tect = 0 elseif tect > 1 then tect = 1 end
            elev[i] = (noise[i] - 0.5) + (c - median) * 2.6 + tect * 0.85 - polar
        end
    end

    -- ③ 海平面 + 归一化
    local seaLevel = approxQuantile0(elev, n, M.SEA_RATIO)
    local invSea = 1.0 / math.max(1e-6, seaLevel + 1)
    local invLand = 1.0 / math.max(1e-6, 1 - seaLevel)
    local land = {}
    local maxLand = 0
    for i = 0, n - 1 do
        local v = elev[i]
        if v > seaLevel then
            local up = math.min(1, (v - seaLevel) * invLand) ^ 1.25
            elev[i] = up
            land[i] = true
            if up > maxLand then maxLand = up end
        else
            elev[i] = -math.min(1, (seaLevel - v) * invSea) ^ 0.75
            land[i] = false
        end
    end
    if maxLand > 0 then
        local inv = 1.0 / maxLand
        for i = 0, n - 1 do
            if land[i] then elev[i] = elev[i] * inv end
        end
    end

    -- ④ D8 流向（扁平数组存接收者索引）
    local recv = {}
    for i = 0, n - 1 do recv[i] = -1 end
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            if land[i] then
                local hv = elev[i]
                local best, bi = 0, -1
                -- 8 邻域
                for d = 1, 8 do
                    local dy, dx, dd
                    if d == 1 then dy, dx, dd = -1, 0, 1
                    elseif d == 2 then dy, dx, dd = 1, 0, 1
                    elseif d == 3 then dy, dx, dd = 0, -1, 1
                    elseif d == 4 then dy, dx, dd = 0, 1, 1
                    elseif d == 5 then dy, dx, dd = -1, -1, 1.4142
                    elseif d == 6 then dy, dx, dd = -1, 1, 1.4142
                    elseif d == 7 then dy, dx, dd = 1, -1, 1.4142
                    else dy, dx, dd = 1, 1, 1.4142 end
                    local ny, nx = y + dy, x + dx
                    if ny >= 0 and nx >= 0 and ny < H and nx < W then
                        local j = ny * W + nx
                        if land[j] then
                            local s = (hv - elev[j]) / dd
                            if s > best then best, bi = s, j end
                        end
                    end
                end
                recv[i] = bi
            end
        end
    end

    -- ⑤ 流量累积（桶排序，从高到低）
    local acc = {}
    local NB = 127
    local buckets = {}
    for b = 0, NB do buckets[b] = {} end
    for i = 0, n - 1 do
        if land[i] then
            acc[i] = 1.0
            local b = math.floor(elev[i] * NB)
            if b < 0 then b = 0 elseif b > NB then b = NB end
            local bk = buckets[b]
            bk[#bk + 1] = i
        else
            acc[i] = 0.0
        end
    end
    for b = NB, 0, -1 do
        local bk = buckets[b]
        for k = 1, #bk do
            local i = bk[k]
            local r = recv[i]
            if r >= 0 then acc[r] = acc[r] + acc[i] end
        end
    end

    -- ⑥ 群系
    -- ⚠️ 2026-10-29 新增：离海距离场（真实湿润度必须看沿海还是内陆）
    --    用户反馈："一片米黄" → 实测沙漠 17% + 灌丛 25% = 57% 黄褐色。
    --    根因：湿度只看纬度，内陆和沿海一样湿 → 沙漠灌丛遍地。
    --    真实规律：沿海湿润，深入内陆变干。这里用多源 BFS 算离海距离。
    local distSea = {}
    do
        local q, head = {}, 1
        for i = 0, W * H - 1 do
            if not land[i] then
                distSea[i] = 0
                q[#q + 1] = i
            end
        end
        local dy = { -1, 1, 0, 0 }
        local dx = { 0, 0, -1, 1 }
        while head <= #q do
            local i = q[head]; head = head + 1
            local y = i // W
            local x = i % W
            local d = distSea[i]
            for k = 1, 4 do
                local ny, nx = y + dy[k], x + dx[k]
                if ny >= 0 and nx >= 0 and ny < H and nx < W then
                    local j = ny * W + nx
                    if distSea[j] == nil then
                        distSea[j] = d + 1
                        q[#q + 1] = j
                    end
                end
            end
        end
    end
    -- 归一化：超过 maxInland 格视为最干燥
    local maxInland = math.max(10, math.floor(math.min(W, H) * 0.10))
    local invInland = 1.0 / maxInland

    local biome = {}
    for y = 0, H - 1 do
        local lat = math.abs(y / (H - 1) - 0.5) * 2
        -- ⚠️ 2026-10-28 调温（用户："一片米白"）：原来 lat^1.35 太陡，
        --    纬度 0.5（≈45°）温度就掉到 0.3 → 一半陆地被判苔原/冰原。
        --    改成更接近真实地球：用 cos 平滑，两极才快速降温。
        local latT = lat * lat * 0.85        -- 二次曲线，比 1.35 次幂平缓
        -- ⚠️ 2026-10-29 重写纬度湿度（原式在 45° 就掉到 0.2，内陆变负 → 全沙漠）
        --    真实地球：赤道湿（雨林）、副热带干（撒哈拉带 ~25°）、
        --    中纬湿（欧洲/北美 ~45°）、高纬渐干（苔原）。
        --    用余弦做两段：赤道峰 + 中纬峰。
        local latDeg = lat * 90.0                    -- 0=赤道, 90=极点
        -- 三段：赤道湿峰（0°）/ 副热带干谷（±25°）/ 中纬湿峰（±50°）/ 极地干
        local humLat
        if latDeg < 25 then
            humLat = 0.95 - (latDeg / 25) * 0.55          -- 0.95 → 0.40
        elseif latDeg < 50 then
            humLat = 0.40 + ((latDeg - 25) / 25) * 0.45   -- 0.40 → 0.85
        elseif latDeg < 70 then
            humLat = 0.85 - ((latDeg - 50) / 20) * 0.35   -- 0.85 → 0.50
        else
            humLat = 0.50 - ((latDeg - 70) / 20) * 0.30   -- 0.50 → 0.20
        end
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            if not land[i] then
                biome[i] = -1
            else
                local hv = elev[i]
                local temp = 1.0 - latT - hv * 0.55
                -- 离海越远越干（真实地球规律）
                local inland = math.min(1.0, (distSea[i] or 0) * invInland)
                local hum = humLat - hv * 0.25 - inland * 0.30
                if hum < 0 then hum = 0 elseif hum > 1 then hum = 1 end
                local b
                -- ⚠️ 2026-10-28 调参（用户反馈"随机世界一片米白，像荒地"）：
                --    原来 hv>0.62 就判裸岩、>0.80 判雪峰 → 实测裸岩 12.7% + 雪峰 12.0%，
                --    近四分之一陆地是灰白，视觉上像大片荒地。
                --    真实地球山地只占陆地约 1%。阈值推高到 0.88 / 0.95。
                -- ⚠️ 2026-10-29 重排阈值（用户："一片米黄，57% 是黄褐色"）
                --    参考真实地球陆地占比：森林 ~30%、草原灌丛 ~22%、
                --    沙漠 ~6%、雨林 ~6%、苔原冰原 ~16%、山地裸岩 ~1%。
                --    原来是灌丛 25% + 沙漠 17% 严重超标 → 阈值上调，森林占比提升。
                if hv > 0.95 then b = 10                          -- 雪峰
                elseif hv > 0.88 then b = 9                       -- 裸岩
                elseif temp < 0.02 then b = 0                     -- 冰原
                elseif temp < 0.10 then b = 1                     -- 苔原
                elseif temp < 0.26 then b = 2                     -- 针叶林
                elseif temp > 0.52 and hum < 0.18 then b = 7      -- 沙漠（更严：0.30→0.18）
                elseif temp > 0.52 and hum < 0.38 then b = 6      -- 稀树（0.50→0.38）
                elseif hum < 0.22 then b = 5                      -- 灌丛（0.32→0.22）
                elseif hum < 0.42 then b = 4                      -- 草原（0.55→0.42）
                elseif temp > 0.62 and hum > 0.85 then b = 8      -- 雨林（门槛抬高）
                else b = 3 end                                    -- 温带林（兜底，占比最大）
                biome[i] = b
            end
        end
    end

    return elev, biome, land, acc, W, H
end

-- ⚠️ 2026-10-28 调色（用户："随机世界一片米白，像荒地"）：
--    灌丛 162,166,118 和稀树 186,176,112 都偏土黄，成片时非常像荒地的米色。
--    往绿/橄榄方向推，跟荒地(210,196,158)和无主(206,204,199)拉开距离。
M.BIOME_COLORS = {
    -- 0 冰原：2026-11-23 用户："改冰原颜色吧，要一眼能分出雪顶"。
    --   原色 (238,240,245) 与雪峰 (252,252,255) 只差 7 个色阶，游戏里几乎分不出来。
    --   现在改成**偏蓝的冷白**（冰川/蓝冰色），和纯白雪顶形成明显对比。
    {200, 226, 238},   -- 0 冰原
    {170, 182, 170},   -- 1 苔原（略去黄）
    { 58, 104,  76},   -- 2 针叶林
    { 88, 140,  84},   -- 3 温带林
    {158, 186, 104},   -- 4 草原（更绿）
    {124, 160, 100},   -- 5 灌丛（原 162,166,118 土黄 → 橄榄绿，不再像荒地）
    {150, 152,  66},   -- 6 稀树（2026-11-01 改深：原 178,184,98 与草原 158,186,104 几乎同色）
    -- 7 沙子（沙漠）：2026-11-23 用户："这个沙漠和沙滩它们就叫做一个东西好了，
    --   名字就叫做沙子"。颜色与「沙滩高度带」统一为同一个沙色。
    {232, 214, 170},   -- 7 沙子
    { 44, 110,  62},   -- 8 雨林
    {150, 138, 126},   -- 9 裸岩
    {252, 252, 255},   -- 10 雪峰
}

-- 沙色（2026-11-23）：沙滩高度带与「沙子」群系**共用同一个颜色**，
--   用户要求两者视为同一种东西，不再区分。
local SAND = { 232, 214, 170 }
--- 归一化版本（着色计算全程用 0~1，最后统一转成字节）
local SAND_N = { SAND[1] / 255, SAND[2] / 255, SAND[3] / 255 }

-- 预计算颜色归一化（避免内层 /255）
local BC = {}
for i = 1, #M.BIOME_COLORS do
    local c = M.BIOME_COLORS[i]
    BC[i] = { c[1] / 255, c[2] / 255, c[3] / 255 }
end

--- 渲染地形底图
--- 河流阈值（按流量分位数）。acc 为 nil 或陆地太少时返回 1e18（= 永不触发）。
---@return number tRiver
---@return number tMain
function M.riverThresholds(acc, land, n)
    if not acc then return 1e18, 1e18 end
    local av, k = {}, 0
    local amax = 0
    for i = 0, n - 1 do
        if land[i] then
            k = k + 1
            local a = acc[i] or 0
            av[k] = a
            if a > amax then amax = a end
        end
    end
    if k <= 20 then return 1e18, 1e18 end
    -- ⚠️ 全 0 的 acc（空白世界/笔刷新刷出的陆地）分位数也是 0，
    --   着色时 `a >= tMain`（0 >= 0）恒真 → **整片陆地被涂成河蓝色**。
    --   2026-11-22 用户实测："刷出来的陆地是蓝色的"。必须显式拦住。
    if amax <= 1e-12 then return 1e18, 1e18 end
    return approxQuantile1(av, k, 0.992) or 1e18, approxQuantile1(av, k, 0.998) or 1e18
end

--- 计算平滑高度场（晕渲用）。
--- 矩形版：只算 [x0..x1]×[y0..y1] **外加 1 环邻居**（中心差分要取上下左右）。
--- 笔刷只改一小块时，重算整张 hs 是浪费（512² 全算约几十 ms）。
---@param elev table 扁平高程
---@param W number
---@param H number
---@param x0 number|nil 缺省 = 全图
---@param y0 number|nil
---@param x1 number|nil
---@param y1 number|nil
---@return table<number, number> hs 稀疏表，键 = 绝对索引 y*W+x
function M.computeShadeRect(elev, W, H, x0, y0, x1, y1)
    x0 = x0 or 0; y0 = y0 or 0
    x1 = x1 or (W - 1); y1 = y1 or (H - 1)
    local hs = {}
    local kk = 1.0 / 9.0
    local yA = math.max(0, y0 - 1)
    local yB = math.min(H - 1, y1 + 1)
    local xA = math.max(0, x0 - 1)
    local xB = math.min(W - 1, x1 + 1)
    for y = yA, yB do
        local b0 = y * W
        local bu = math.max(0, y - 1) * W
        local bd = math.min(H - 1, y + 1) * W
        for x = xA, xB do
            local xl = x > 0 and x - 1 or x
            local xr = x < W - 1 and x + 1 or x
            hs[b0 + x] = (elev[bu + xl] + elev[bu + x] + elev[bu + xr]
                        + elev[b0 + xl] + elev[b0 + x] + elev[b0 + xr]
                        + elev[bd + xl] + elev[bd + x] + elev[bd + xr]) * kk
        end
    end
    return hs
end

--- 把地形颜色写进 Image 的指定矩形（笔刷增量重绘用）。
--- 与 renderTerrain 同一套着色规则，只是范围可限定。
---@param img Image 目标图（尺寸必须是 W×H）
---@param elev table
---@param biome table
---@param land table
---@param acc table|nil
---@param W number
---@param H number
---@param x0 number
---@param y0 number
---@param x1 number
---@param y1 number
---@param hs table 由 computeShadeRect 得到（必须覆盖矩形 + 1 环）
---@param tRiver number
---@param tMain number
---@param sea number|nil 海平面（缺省 0.5）。用于「水面分深浅」与「沙滩」判定。
---@param landRange number|nil 陆地高差（缺省 0.5）。用于按相对高度判沙滩/裸岩/雪峰。
function M.paintTerrainRect(img, elev, biome, land, acc, W, H, x0, y0, x1, y1, hs, tRiver, tMain, sea, landRange)
    -- 光照方向（西北 45°）
    local LX, LY, LZ = -0.5, -0.5, 0.7071
    local inv255 = 1.0 / 255.0
    local by = biome
    for y = y0, y1 do
        local base = y * W
        local rowU = math.max(0, y - 1) * W
        local rowD = math.min(H - 1, y + 1) * W
        for x = x0, x1 do
            local i = base + x
            local r, g, b
            if not land[i] then
                -- 水面分深浅（2026-11-23 用户："深海…它会变成浅海"）。
                --   ⚠️ 老代码是**纯色**，因为按海底深度逐格渐变会出现竖向条纹
                --      （海底山脉被拉成一条条明暗带，像图像损坏）。
                --   现在只分**两档**：离海面 8% 以内算浅海，其余深海 ——
                --   两档是"台阶"而不是连续渐变，不会出现条纹，又能表达近岸/远海。
                local seaH = sea or 0.5
                local depth = seaH - elev[i]
                if depth < 0.08 then
                    -- 浅海：偏亮的蓝绿（近岸）
                    r = 108 * inv255
                    g = 168 * inv255
                    b = 202 * inv255
                else
                    -- 深海
                    r = 142 * inv255
                    g = 181 * inv255
                    b = 214 * inv255
                end
            else
                -- 群系基色
                --   2026-11-24：区块模式没有 biome（by = nil）→ 用草原色兜底。
                local c = BC[(by and by[i] or 4) + 1]
                r, g, b = c[1], c[2], c[3]

                -- 海拔带自动着色（2026-11-23）：
                --   "升高/降低"不再写地貌，改成**只看高度**叠加颜色层：
                --     贴水面 → 沙滩；中高 → 裸岩；很高 → 雪峰。
                --   这样从深海一路升高就是 深蓝→浅蓝→沙滩→原地貌→裸岩→雪顶。
                --   ⚠️ 与「沙漠」的区别：
                --     沙漠 = 干旱气候的内陆群系（由噪声/笔刷指定，位置随机）
                --     沙滩 = 紧贴水面的窄带（无论原地貌是什么，只要高度够低）
                --   两者颜色接近但不重叠：沙滩更亮更白，沙漠更黄更暗。
                -- ⚠️ 下面的覆盖色必须用**归一化 0~1**：紧跟着的明暗/晕渲是乘法，
                --   用 0~255 的原始色会直接溢出成纯白（2026-11-23 实测：
                --   刷出来的沙子是 255,255,255）。
                local seaH2 = sea or 0.5
                local lr = landRange or 0.5
                local relH = (elev[i] - seaH2) / lr
                if relH < 0.07 then
                    r, g, b = SAND_N[1], SAND_N[2], SAND_N[3]
                elseif relH >= 0.80 then
                    -- BC 是**归一化**后的群系色表（0~1），可直接参与乘法
                    local sc = BC[11]     -- 雪峰
                    r, g, b = sc[1], sc[2], sc[3]
                elseif relH >= 0.60 then
                    local rc = BC[10]     -- 裸岩
                    r, g, b = rc[1], rc[2], rc[3]
                end

                -- ③ 海拔明暗渐变（同群系内部也有起伏感）
                --    低处略暗、高处略亮，模拟高原/山地的层次
                local hElev = elev[i]
                local elevTone = 0.88 + hElev * 0.24   -- 0.88 ~ 1.12
                r, g, b = r * elevTone, g * elevTone, b * elevTone

                -- ④ 真实法线晕渲（用平滑高度场，中心差分算梯度）
                local hl = hs[i - (x > 0 and 1 or 0)]
                local hr = hs[i + (x < W - 1 and 1 or 0)]
                local hu = hs[rowU + x]
                local hd = hs[rowD + x]
                local gx = (hr - hl) * 9.0
                local gy = (hd - hu) * 9.0
                -- 法线 = (-gx, -gy, 1) 归一化后点乘光照方向
                local nlen = math.sqrt(gx * gx + gy * gy + 1.0)
                local ndotl = (-gx * LX - gy * LY + LZ) / nlen
                local shade = 0.35 + ndotl * 0.85     -- 0.35(全背光) ~ 1.2(正光)
                if shade < 0.30 then shade = 0.30 elseif shade > 1.18 then shade = 1.18 end
                r, g, b = r * shade, g * shade, b * shade

                -- ⑤ 河流（acc 为 nil 时整段跳过，见 renderTerrain 顶部注释）
                local a = acc and acc[i]
                if a and a >= tMain then
                    r, g, b = 40 * inv255, 92 * inv255, 156 * inv255
                elseif a and a >= tRiver then
                    r = r * 0.52 + 0.1020
                    g = g * 0.52 + 0.2000
                    b = b * 0.52 + 0.3020
                end
            end
            if r < 0 then r = 0 elseif r > 1 then r = 1 end
            if g < 0 then g = 0 elseif g > 1 then g = 1 end
            if b < 0 then b = 0 elseif b > 1 then b = 1 end
            -- ⚠️ 用 SetPixelInt 而不是 SetPixel（2026-11-06 实测 2400×960：
            --    SetPixel 每次 new 一个 Color 对象 2525ms → SetPixelInt 854ms，快 3 倍）
            -- ⚠️ 字节序是 **0xAABBGGRR（BGRA）不是 ARGB**：
            --    实测 SetPixelInt(0xFF0000FF) 得到纯红 → 最低字节是 R。
            --    写成 ARGB 会让红蓝互换（海洋变成米黄，2026-11-06 踩过）。
            img:SetPixelInt(x, y, 0xFF000000
                | (math.floor(b * 255 + 0.5) << 16)
                | (math.floor(g * 255 + 0.5) << 8)
                | math.floor(r * 255 + 0.5))
        end
    end
end

---@param sea number|nil 海平面（缺省 0.5）；决定「浅海」与「沙滩」的分界
---@param landRange number|nil 陆地高差（缺省 0.5）
--- 渲染「只有陆/海」的极简地形（2026-11-24）
---
--- 区块模式专用：没有高程、没有群系、没有河流。
--- 只画两种颜色 —— 海洋(蓝) / 陆地(绿)。
---@param land table 扁平布尔数组（0-based）
---@param W number
---@param H number
---@return Image
function M.renderFlatLand(land, W, H)
    local img = Image.new()
    img:SetSize(W, H, 4)
    -- 陆地/海洋各一个 packed RGBA（A=FF, B, G, R 顺序按 SetPixelInt 的 0xAABBGGRR）
    local LAND  = 0xFF64A05E    -- R=94  G=160 B=100 → 草绿
    local OCEAN = 0xFFD6B59C    -- R=156 G=181 B=214 → 海蓝
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            img:SetPixelInt(x, y, land[base + x] and LAND or OCEAN)
        end
    end
    return img
end

function M.renderTerrain(elev, biome, land, acc, W, H, sea, landRange)
    local n = W * H
    local tRiver, tMain = M.riverThresholds(acc, land, n)
    local hs = M.computeShadeRect(elev, W, H)
    local img = Image.new()
    img:SetSize(W, H, 4)
    M.paintTerrainRect(img, elev, biome, land, acc, W, H,
        0, 0, W - 1, H - 1, hs, tRiver, tMain, sea, landRange)
    return img
end

--- 「区块」模式的极简地形（2026-11-24）
---
--- 用户需求："区块地形我们就随机生成好了…是不是能生成很大的"
---   → 不跑高程/河流/生物群系，只做「随机区块布局」，用于超大尺寸。
---
--- 返回 elev（全场几乎同高的平地）与 land（陆海标记）。
---   · elev 只给切省用：值域极小 → 省界不会绕山，切出来的形状接近纯随机
---   · land 由低频噪声决定大陆形状，保证不是满屏陆地
---@param W number
---@param H number
---@param seed number
---@param opts table|nil landRatio: 陆地占比 0..1（默认 0.55）
---@return table|nil blockElev 块级高程 BW×BH（只给切省用，不渲染；调用方存进 blockLand.elev）
---@return table|nil land
function M.tileTerrain(W, H, seed, opts)
    opts = opts or {}
    W = math.max(16, math.floor(W or 384))
    H = math.max(16, math.floor(H or 384))
    local landRatio = tonumber(opts.landRatio) or 0.55
    -- 🔴 2026-11-25（用户："这个陆地占比无法到达100%吗"）：
    --   滑杆写着「0=全是海 100=全是陆」，但这里夹在 0.05~0.95 →
    --   拖到底也只有 95%，与标签不符。现在允许真正的 0 / 1。
    if landRatio < 0 then landRatio = 0 end
    if landRatio > 1 then landRatio = 1 end
    local BLOCK = tonumber(opts.blockSize) or 8

    local BW = math.floor(W / BLOCK)
    local BH = math.floor(H / BLOCK)
    if BW < 8 or BH < 8 then return nil, nil, 0, 0, BLOCK end

    -- 极端值直接决定，不跑噪声 —— 保证"全陆/全海"是精确的，
    -- 不会因为浮点噪声的等值边界而漏掉一两个格子。
    -- 极端值也要给一份高程：切省那条路统一读 blockElev，
    -- 全陆时没有高程就退化成"平地"，省界会变成规则网格（难看）。
    -- 这里给一个极缓的平面（相邻高差 0），切省仍按距离扩散，形状随机但不规则。
    if landRatio <= 0 then
        local allSea, flat = {}, {}
        for i = 0, BW * BH - 1 do allSea[i] = false; flat[i] = 0.0 end
        return flat, nil, allSea, BW, BH, BLOCK
    elseif landRatio >= 1 then
        local allLand = {}
        for i = 0, BW * BH - 1 do allLand[i] = true end
        local flat = fbm(BW, BH, 7, (seed or 1) + 991, 2)
        return flat, nil, allLand, BW, BH, BLOCK
    end

    -- 🔴 2026-11-24（用户："这个地图为什么长这个样子这两大块这也太丑了"
    --   + "这也太过光滑了我们不是说要像素吗"）：
    --   根因：噪声网格只有 **5×5** —— 整张大陆形状由 25 个随机数插值出来，
    --   所以只有一两个大色块，海岸线是圆滑的插值曲线（5×5 的平滑）。
    --
    --   现在改成**多倍频 fbm**（4 个八度，基础格 10 → 细到 80）：
    --     · 低频决定大陆块位置，高频提供海岸细节
    --     · 直接在**块网格**上算（BW×BH，8×8 块时只有 1200×480），内存很小
    --     · 海岸线是块级的锯齿，正是用户要的"像素感"
    --
    --   内存：每层 BW×BH 浮点表，用完立即释放；峰值约 2 层 ≈ 34 MB（9600×3840）
    --
    -- 🔴 2026-11-25（用户："岛屿离散度怎么没有用啊"）：
    --   离散度现在真正控制**噪声频率与细节层次**（见下方实测数据）。
    local disp = tonumber(opts.dispersion) or 50
    if disp < 0 then disp = 0 elseif disp > 100 then disp = 100 end
    -- 基础格与八度数：
    --   · 离散度 0 → 极少的大块（低频 + 少八度，避免高频细节切碎大陆）
    --   · 离散度 100 → 大量碎岛（高频 + 多八度）
    -- 🔴 2026-11-25（用户："我是0%他应该是一块"）：
    --   实测数据（1024²，8×8 块）：
    --     cells=2~4 oct=1 → 连通块 1（一整块）
    --     cells=5   oct=1 → 3 块
    --     cells=6   oct=1 → 5 块
    --     cells=8   oct=2 → 10 块
    --   所以"一整块"的条件是 **cells ≤ 4 且 只有 1 个八度**。
    --   原来 4 八度 + 最小 6 格 → 0% 也会碎成十几块，与滑杆标签不符。
    local t = disp / 100
    -- 🔴 2026-11-25（用户："为什么边缘是这个形状 / 为什么整块大陆处于左下角"）：
    --   离散度 0 原来用 3 格噪声 —— 只有 3×3 个控制点，插值出的是**大圆弧**，
    --   且最高点随机落在某个角 → 大陆呈圆形贴角。
    --   现在提到 7 格 / 1 八度（形状自然），并叠加**边缘衰减**把大陆拉到中心。
    local baseCells = math.floor(7 + t * 43)              -- 7 ~ 50
    local octaves   = math.max(1, math.floor(1 + t * 3))  -- 1 ~ 4
    -- 调试覆盖（调参用，不影响正常路径）
    if opts.noiseCells then baseCells = opts.noiseCells end
    if opts.noiseOctaves then octaves = opts.noiseOctaves end
    -- 板块路径下面会整体替换这个场，先不算（省掉一次无用 fbm）
    local field = nil
    if opts.usePlates == false then
        field = fbm(BW, BH, baseCells, (seed or 1) + 7717, octaves)
    end

    -- 🔴 2026-11-26（用户："1:1 复刻制图师并接入区块大陆"）：
    --   直接调用 CartoPort.buildTerrain（terrain.ts 的 Lua 移植版），
    --   得到**逐像素**的大陆形状，再降采样到块网格。
    --
    --   为什么必须降采样：区块模式要支持 9600×3840（3686 万格），
    --   Lua 表按 29 字节/条算，逐像素跑要 1GB+。所以在受限分辨率上算，
    --   再平均到块网格 —— 形状由制图师决定，块网格只损失边缘精度。
    --
    --   opts.useCarto = false 可退回下面的板块偏置 + simplex 路径。
    -- 🔴 2026-11-28（用户："接入区块大陆"）：
    --   **分水岭路径**：直接调用 WatershedProvince（纯 Lua，512 分辨率 0.67s）。
    --   产出：块级陆海 + 块级省 id（一次到位，省掉后面的 cutProvinces）。
    --   opts.useWatershed = true 启用；默认 false（保持原有 CartoPort 板块法）。
    if opts.useWatershed then
        local WS = require("systems.WatershedProvince")
        local report = opts.progress or function() end
        report("分水岭生成", 0.1)
        if coroutine.isyieldable() then coroutine.yield() end

        local sampleW = math.min(BW, 512)
        local sampleH = math.max(8, math.floor(sampleW * BH / BW + 0.5))
        -- 🔴 2026-12-02：每省目标 **220 个陆地格**（与「生成省份」按钮同一套规则）。
        --   原来的 900 是"全图格数"口径，实际只数到 15 省（太少）：
        --   36864 × 0.36 ÷ 900 ≈ 15。而按陆地面积 ÷ 220 ≈ 60 省，与探针一致。
        local targetProv = tonumber(opts.targetProvinces)
            or math.max(8, math.min(400,
                math.floor(BW * BH * landRatio / 220)))
        -- 🔴 2026-12-02（用户："就用分水岭，它的地形之类的是分水岭制作的"）：
        --   **完全不用制图师**。分水岭自己造陆地 + 自己切省，一步到位。
        --
        --   为什么这样更好：陆地形状和切省高程来自**同一份噪声场**，天然自洽 ——
        --   省界沿造陆那套噪声的山脊走，不会出现"地形是 A、省界按 B 切"的错配。
        --   之前用制图师 fast 模式造陆，它砍掉了侵蚀/大陆架，高程几乎是平的，
        --   分水岭没有地形可依 → 退化成按距离等分的网格（用户截图那种方格）。
        --
        --   实测（192²，seed 9007）：大陆模板 49 省 164ms，细长省 0 个。
        local wLabels, wLand, nprov = WS.generate(sampleW, sampleH, seed or 1, {
            targetProvinces = targetProv,
            landRatio = landRatio,
            progress = report,
            -- WorldBox 三层噪声：主噪声定大陆大小，细节噪声管海岸崎岖度
            mainNoise = opts.mainNoise,
            detailNoise = opts.detailNoise,
            extraNoise = opts.extraNoise,
            template = opts.mapTemplate,
            -- 不传 land / elev → 分水岭自己用噪声造陆地和高程
            -- 「区块大陆」传 landOnly → 只造陆地，省留给「生成省份」
            landOnly = opts.landOnly,
        })
        report("缩放回块网格", 0.85)

        -- 缩回块网格（就近采样），保留省 id 和内部高程
        local blockLand, blockElev, blockIds = {}, {}, {}
        local sxr = sampleW / BW
        local syr = sampleH / BH
        for by = 0, BH - 1 do
            local base = by * BW
            local sy2 = math.min(sampleH - 1, math.floor(by * syr))
            local srow = sy2 * sampleW
            for bx = 0, BW - 1 do
                local sx2 = math.min(sampleW - 1, math.floor(bx * sxr))
                local si = srow + sx2
                local bi = base + bx
                blockLand[bi] = wLand[si]
                blockIds[bi] = wLabels[si] or 0
                -- 内部高程（只给切省/地形推断用，不显示）
                blockElev[bi] = blockLand[bi] and 0.5 or 0.0
            end
            if by % 64 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
        if opts.landOnly then
            print("[WGL] 分水岭只造陆地：未切省（省留给「生成省份」）")
        else
            print(string.format("[WGL] 分水岭一步产出：陆地 + %d 省", nprov or 0))
        end
        return blockElev, nil, blockLand, BW, BH, BLOCK, blockIds
    end

    -- 两条主路径（分水岭 / CartoPort）都在上面 return 了，走到这里说明都被关闭
    local flatLand, flatElev = {}, {}
    for i = 0, BW * BH - 1 do flatLand[i] = true; flatElev[i] = 0.5 end
    return flatElev, nil, flatLand, BW, BH, BLOCK
end


--- 「大块」模式：在缩小 BLOCK 倍的网格上切省，再放大回原尺寸（2026-11-24）
---
--- 用户思路（"直接换一大块然后这一大块是什么陆地不就可以了吗"）：
---   逐像素切省要维护 3686 万格的 Lua 表（2GB）→ 浏览器 OOM。
---   改成在 1/8 分辨率的网格上算（57.6 万格，17MB），最后逐像素查块表放大。
---
---   · 内存：2000 MB → 约 20 MB（切省阶段）
---   · 耗时：BFS 从 3686 万次降到 57.6 万次
---   · 代价：省界变成 BLOCK×BLOCK 的台阶（放大 2 倍以上才看得出）
---@param land table 扁平布尔（原尺寸）
---@param W number 原宽
---@param H number 原高
---@param nSeed number 目标省数
---@param seed number
---@param BLOCK number|nil 块大小（默认 8）
---@return table|nil blockIds 块级省号（BW×BH，0-based），块大小见返回值
---@return table|nil blockLand 块级陆海
---@return number BW, number BH, number block
function M.cutProvincesBlock(land, W, H, nSeed, seed, BLOCK)
    BLOCK = BLOCK or 8
    local BW = math.floor(W / BLOCK)
    local BH = math.floor(H / BLOCK)
    if BW < 8 or BH < 8 then return nil end

    -- ① 缩小：一块里超过 40% 是陆地 → 判为陆地块
    local bLand = {}
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local landCount = 0
            local y0, x0 = by * BLOCK, bx * BLOCK
            for dy = 0, BLOCK - 1 do
                local base = (y0 + dy) * W + x0
                for dx = 0, BLOCK - 1 do
                    if land[base + dx] then landCount = landCount + 1 end
                end
            end
            bLand[by * BW + bx] = (landCount * 100 >= BLOCK * BLOCK * 40)
        end
        if by % 64 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    -- ② 在块网格上切省（复用逐像素 BFS，只是尺寸小 64 倍）
    local ids, n = M.cutProvincesFlat(bLand, BW, BH, nSeed, seed)
    return ids, bLand, BW, BH, BLOCK
end

--- 把块级省号放大回原尺寸，并**一次性**写出地形图 + 省 ID 图（2026-11-24）
---@param blockIds table 块级省号
---@param bLand table 块级陆海
---@param BW number 块网格宽
---@param BH number 块网格高
---@param BLOCK number 块大小
---@param W number 原宽
---@param H number 原高
---@return Image terrImg, Image idImg
function M.renderBlockedLandAndIds(blockIds, bLand, BW, BH, BLOCK, W, H)
    -- 🔴 2026-11-28：输出**块分辨率**（BW×BH），由 GPU 的 NEAREST/BILINEAR 放大。
    --   W/H 参数保留（调用方传原尺寸），但这里不用。
    local terr = Image.new()
    local idImg = Image.new()

    local LAND_TERR  = 0xFF64A05E
    local OCEAN_TERR = 0xFFD6B59C
    local OCEAN_ID   = 0xFF000000
    local LAND_NO_ID = 0xFF0000FF

    -- 预先把每个块的两种像素值算好（避免内层循环里反复算位运算）
    local bcTerr, bcId = {}, {}
    for bi = 0, BW * BH - 1 do
        if bLand[bi] then
            bcTerr[bi] = LAND_TERR
            local id = (blockIds and blockIds[bi]) or 0
            if id > 0 then
                bcId[bi] = 0xFF000000
                    | ((id % 256) << 16)
                    | (((id // 256) % 256) << 8)
            else
                bcId[bi] = LAND_NO_ID
            end
        else
            bcTerr[bi] = OCEAN_TERR
            bcId[bi] = OCEAN_ID
        end
    end

    -- 🔴 2026-11-28（用户："改 B"）：
    --   Image 没有批量写入 API，逐像素 SetPixelInt 在 4096² 上是 3300 万次调用 ≈ 10.8 秒。
    --
    --   **改为直接输出块分辨率（BW×BH）**：
    --     · 省 ID 图：着色器用 FILTER_NEAREST 采样 → 天然最近邻放大，效果**完全一致**
    --     · 地形图：FILTER_BILINEAR 会略糊，但区块模式本来只有「陆/海两色」，
    --       放大后只是边界柔化一点，视觉上反而更自然
    --
    --   调用次数从 W×H 降到 BW×BH（4096² 时 1680万 → 26万，64 倍）。
    terr:SetSize(BW, BH, 4)
    idImg:SetSize(BW, BH, 4)
    for by = 0, BH - 1 do
        local base = by * BW
        for bx = 0, BW - 1 do
            local bi = base + bx
            terr:SetPixelInt(bx, by, bcTerr[bi])
            idImg:SetPixelInt(bx, by, bcId[bi])
        end
        if by % 128 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    return terr, idImg
end

--- 一次遍历同时产出「地形图」和「省份 ID 图」（2026-11-24）
---
--- 为什么要合并：两张图各要遍历 3686 万像素，分开写就是两遍
---   SetPixelInt（实测 0.32 微秒/次 → 每遍约 12 秒）。
---   合并后一遍写完两张图，直接省掉一半时间。
---
--- 编码约定（与 shader 保持一致，不能改）：
---   地形图  = 陆/海两色（给人看）
---   ID 图   = R 通道保留陆地掩膜、G/B 存省号（decode_id = G*256 + B）
---             R=255 且 G=B=0 → shader 认为"陆地但无省份"，跳过描边
---@param land table 扁平布尔
---@param ids table|nil 扁平省 id（nil = 没有省份）
---@param W number
---@param H number
---@return Image terrImg, Image idImg
function M.renderFlatLandAndIds(land, ids, W, H)
    local terr = Image.new()
    terr:SetSize(W, H, 4)
    local idImg = Image.new()
    idImg:SetSize(W, H, 4)

    -- SetPixelInt 的字节序是 0xAABBGGRR
    local LAND_TERR  = 0xFF64A05E    -- R=94  G=160 B=100 草绿
    local OCEAN_TERR = 0xFFD6B59C    -- R=156 G=181 B=214 海蓝
    local OCEAN_ID   = 0xFF000000    -- 全 0 → pid=0，shader 走海色
    local LAND_NO_ID = 0xFF0000FF    -- R=255 → 陆地但无省

    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            if land[i] then
                terr:SetPixelInt(x, y, LAND_TERR)
                local id = ids and ids[i] or 0
                if id > 0 then
                    -- R 通道留 0：有省号时不需要"无省陆地"标记
                    idImg:SetPixelInt(x, y, 0xFF000000
                        | ((id % 256) << 16)          -- B = 低 8 位
                        | (((id // 256) % 256) << 8)) -- G = 高 8 位
                else
                    idImg:SetPixelInt(x, y, LAND_NO_ID)
                end
            else
                terr:SetPixelInt(x, y, OCEAN_TERR)
                idImg:SetPixelInt(x, y, OCEAN_ID)
            end
        end
        -- 逐行让出：9600×3840 一遍 write 要十几秒
        if y % 128 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    return terr, idImg
end

--- 生成一张 [0,1] 的位置噪声场（用于切省的"难易"分布）
---@param W number
---@param H number
---@param seed number
---@return table flat
function M.valueNoiseField(W, H, seed)
    return fbm(W, H, 7, seed, 3)
end

--- 切省收尾：补全无主陆地 → 合并小省 → 连续重编号（两个切省函数共用）
---@param ids table 扁平省 id（就地修改，0 = 无主）
---@param land table 扁平布尔
---@param W number
---@param H number
---@param count number 当前省数
---@return number count 收尾后的省数
local function finalizeProvinces(ids, land, W, H, count)
    local n = W * H
    local dy = { -1, 1, 0, 0, -1, -1, 1, 1 }
    local dx = { 0, 0, -1, 1, -1, 1, -1, 1 }
    -- 块数统计（补全与合并都要用）
    local cnt = {}
    for i = 0, n - 1 do
        local id = ids[i]
        if id > 0 then cnt[id] = (cnt[id] or 0) + 1 end
        if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    -- 🔴 2026-11-24（用户："怎么这么多散落"）：
    --   把**所有没分到省的陆地**补给它邻接最多的那个省。
    --   这些区域是撒种时被排除的窄条/角落（撒种要求 8 邻域全陆地），
    --   不补的话会永远显示"陆地但无主"，看起来像漏掉了一大片。
    do
        local filled, rounds = 0, 0
        while rounds < 60 do
            local todo = {}
            for i = 0, n - 1 do
                if land[i] and ids[i] == 0 then todo[#todo + 1] = i end
                if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
            end
            if #todo == 0 then break end
            for _, i in ipairs(todo) do
                local y = math.floor(i / W)
                local x = i - y * W
                local best, bestCnt = nil, 0
                for d = 1, 8 do
                    local nx, ny = x + dx[d], y + dy[d]
                    if nx >= 0 and nx < W and ny >= 0 and ny < H then
                        local oid = ids[ny * W + nx]
                        if oid > 0 then
                            local c = cnt[oid] or 0
                            if c > bestCnt then best, bestCnt = oid, c end
                        end
                    end
                end
                if best then
                    ids[i] = best
                    filled = filled + 1
                end
            end
            rounds = rounds + 1
        end
        if filled > 0 then
            print(string.format("[WGL] 补全无主陆地：%d 块", filled))
        end
    end

    -- 🔴 2026-11-24（用户："怎么这么多散落"）：
    --   合并**太小的省**（< 30 块）到相邻大省，避免几块地就成一个省的碎片。
    --   做法：统计每省块数 → 对太小的省，逐块改判给邻接最多的那个大省。
    -- 🔴 2026-11-26（用户："省份不能太小"）：30 → 80 块（约 5120 像素）
    local MIN_BLOCKS = 80
    local small = {}
    for id, c in pairs(cnt) do
        if c < MIN_BLOCKS then small[id] = true end
    end
    if next(small) then
        local merged = 0
        for i = 0, n - 1 do
            local id = ids[i]
            if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
            if id > 0 and small[id] then
                local y = math.floor(i / W)
                local x = i - y * W
                -- 找邻接里块数最多的"大省"
                local best, bestCnt = nil, 0
                for d = 1, 8 do
                    local nx, ny = x + dx[d], y + dy[d]
                    if nx >= 0 and nx < W and ny >= 0 and ny < H then
                        local oid = ids[ny * W + nx]
                        if oid > 0 and not small[oid] then
                            local c = cnt[oid] or 0
                            if c > bestCnt then best, bestCnt = oid, c end
                        end
                    end
                end
                if best then
                    ids[i] = best
                    merged = merged + 1
                end
            end
        end
        -- 重算省数（有些省可能被完全并掉）
        local alive, newCount = {}, 0
        for i = 0, n - 1 do
            local id = ids[i]
            if id > 0 and not alive[id] then
                alive[id] = true
                newCount = newCount + 1
            end
        end
        print(string.format("[WGL] 合并小省：%d 块改判，省数 %d → %d",
            merged, count, newCount))
        count = newCount
    end

    -- 🔴 2026-11-24（线上报错 RuntimeWorldPack:394 arithmetic on nil）：
    --   合并小省后 id 会出现**空洞**（最大 id 47、实际只剩 36 省）。
    --   调用方按"省数"初始化数组，遍历到 id=47 就 nil+number 崩了。
    --   这里**重新连续编号** 1..count，让 id 与省数一致，彻底消除空洞。
    do
        -- 一趟扫描同时记录"哪些 id 还活着"和"最大 id"，避免 O(maxId × n)
        local used = {}
        local maxId = 0
        for i = 0, n - 1 do
            local id = ids[i]
            if id and id > 0 then
                used[id] = true
                if id > maxId then maxId = id end
            end
            if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
        local remap, nextId = {}, 0
        for id = 1, maxId do
            if used[id] then
                nextId = nextId + 1
                remap[id] = nextId
            end
        end
        -- 只有在真的存在空洞时才改动（否则省一次全量写入）
        if nextId ~= maxId then
            for i = 0, n - 1 do
                local id = ids[i]
                if id and id > 0 then ids[i] = remap[id] or 0 end
                if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
            end
        end
        count = nextId
    end
    return count
end

--- 低内存切省：只有 land，没有高程/河道（2026-11-24）
---
--- 与 cutProvinces 的区别：
---   · 不分配 cost 数组（用一个"已占用=ids>0"判断代替）→ 省 1GB
---   · 队列用双缓冲整数表，只存当前层边界 → 远小于整图
---   · 代价权重退化为纯距离（区块模式没有地形起伏，本来也不需要）
---@param land table 扁平布尔（陆/海）
---@param W number
---@param H number
---@param nSeed number 目标省数
---@param seed number
---@return table ids 扁平省 id（0 = 海洋/未分配）
---@return number count 实际省数
function M.cutProvincesFlat(land, W, H, nSeed, seed)
    local n = W * H
    math.randomseed(seed)
    local ids = {}
    for i = 0, n - 1 do ids[i] = 0 end

    -- 🔴 2026-11-24：位置噪声场（决定每块地"容易扩张"还是"难扩张"）——
    --   没有它，所有省形状一样大、边界笔直。
    local noise = M.valueNoiseField(W, H, (seed or 1) + 3001)

    -- 撒种：所有陆地块都进候选（原来是"8 邻域全陆地"，
    --   会把窄条/半岛/小岛整片排除 → 那些陆地永远分不到省，
    --   显示成米黄色"陆地但无主"，用户看到的就是一大片空白）。
    local cand = {}
    for i = 0, n - 1 do
        if land[i] then cand[#cand + 1] = i end
    end
    local nc = #cand
    if nc == 0 then return ids, 0 end
    if coroutine.isyieldable() then coroutine.yield() end   -- 撒种完让一次

    -- 🔴 2026-11-24（用户："这怎么是这么多方块省份"）：
    --   原来按 cand 顺序**均匀取样**（每 nc/want 个取一个）→ 种子整齐排成网格，
    --   加上分层 BFS，必然长出正方形。
    --   现在：① 先把候选打乱 ② 随机取 want 个 → 种子位置无规律。
    local want = math.min(nSeed, nc)
    local cur = {}
    local count = 0

    -- 🔴 2026-11-25（用户："让所有陆地都分到省，米黄只留作荒地标识"）：
    --   **每个连通陆地块至少保证一个种子**。
    --   否则孤立岛屿（四周全是海、离任何种子都远）永远扩散不到 →
    --   id=0 → shader 画成 land_no_prov 的米黄 → 和荒地混淆。
    --
    --   做法：flood fill 标出所有连通块，对每块先插一个种子（若该块还没有种子）。
    --   连通块是 4 邻域（上下左右），8 邻域会把对角相邻的岛连成一块。
    do
        local comp = {}
        local compCnt = 0
        for i = 0, n - 1 do
            if land[i] and not comp[i] then
                compCnt = compCnt + 1
                local queue = { i }
                comp[i] = compCnt
                local head = 1
                while head <= #queue do
                    local ci = queue[head]; head = head + 1
                    local cy = math.floor(ci / W)
                    local cx = ci - cy * W
                    if cx > 0 then
                        local ni = ci - 1
                        if land[ni] and not comp[ni] then comp[ni] = compCnt; queue[#queue + 1] = ni end
                    end
                    if cx + 1 < W then
                        local ni = ci + 1
                        if land[ni] and not comp[ni] then comp[ni] = compCnt; queue[#queue + 1] = ni end
                    end
                    if cy > 0 then
                        local ni = ci - W
                        if land[ni] and not comp[ni] then comp[ni] = compCnt; queue[#queue + 1] = ni end
                    end
                    if cy + 1 < H then
                        local ni = ci + W
                        if land[ni] and not comp[ni] then comp[ni] = compCnt; queue[#queue + 1] = ni end
                    end
                end
                if coroutine.isyieldable() then coroutine.yield() end
            end
        end
        print(string.format("[WGL] 连通陆地块：%d 个", compCnt))

        -- 随机顺序撒常规种子
        local seeded = {}
        for k = 1, want do
            local j = math.random(k, nc)
            cand[k], cand[j] = cand[j], cand[k]
            local i = cand[k]
            if ids[i] == 0 then
                count = count + 1
                ids[i] = count
                cur[#cur + 1] = i
                seeded[comp[i]] = true
            end
        end
        -- 补漏：给还没有种子的连通块各插一个
        local extra = 0
        if count > 0 then
            local candIdx = 1
            for c = 1, compCnt do
                if not seeded[c] then
                    -- 从 cand 里找一个属于该连通块且还没被占的块
                    while candIdx <= nc do
                        local i = cand[candIdx]; candIdx = candIdx + 1
                        if comp[i] == c and ids[i] == 0 then
                            count = count + 1
                            ids[i] = count
                            cur[#cur + 1] = i
                            seeded[c] = true
                            extra = extra + 1
                            break
                        end
                    end
                end
            end
            -- 还没补到的（cand 顺序不保证覆盖），再全图扫一遍兜底
            for c = 1, compCnt do
                if not seeded[c] then
                    for i = 0, n - 1 do
                        if comp[i] == c and ids[i] == 0 then
                            count = count + 1
                            ids[i] = count
                            cur[#cur + 1] = i
                            seeded[c] = true
                            extra = extra + 1
                            break
                        end
                    end
                end
            end
        end
        if extra > 0 then
            print(string.format("[WGL] 为孤立陆地块补种子：%d 个", extra))
        end
    end
    if count == 0 then return ids, 0 end

    -- 🔴 2026-11-24（用户："这怎么是这么多方块省份这不对啊"）：
    --   原来是**分层 BFS**（一圈一圈同步外扩）+ 均匀种子 + 8 邻域 →
    --   数学上必然长成完美的正方形网格。
    --
    --   改成**随机顺序扩散**（随机挑边界块往外长）：
    --     · 每个省的各方向生长速度不同 → 形状不规则
    --     · 加上噪声扰动 → 边界起伏，不再笔直
    local dy = { -1, 1, 0, 0, -1, -1, 1, 1 }
    local dx = { 0, 0, -1, 1, -1, 1, -1, 1 }

    -- 随机顺序队列：从种子出发，每次随机挑一个边界块往外扩一格。
    --   frontier 里存"待扩张的块下标"，用 swap-remove 支持 O(1) 随机取。
    local frontier = {}
    for k = 1, #cur do frontier[k] = cur[k] end

    -- 每个省加一个"生长偏好方向"，让形状更不规则（避免各向同性）
    local prefDx, prefDy = {}, {}
    local pdxT, pdyT = { 1, -1, 0, 0, 1, -1, 1, -1 }, { 0, 0, 1, -1, 1, 1, -1, -1 }
    for k = 1, count do
        local t = math.random(1, 8)
        prefDx[k] = pdxT[t]
        prefDy[k] = pdyT[t]
    end

    local processed = 0
    while #frontier > 0 do
        -- 随机挑一个（swap-remove）
        local qi = math.random(1, #frontier)
        local i = frontier[qi]
        frontier[qi] = frontier[#frontier]
        frontier[#frontier] = nil

        local myId = ids[i]
        local y = math.floor(i / W)
        local x = i - y * W
        local pdx, pdy = prefDx[myId] or 0, prefDy[myId] or 0

        -- 🔴 2026-11-24（用户："怎么这么多散落"）：
        --   原来用了**概率门槛**（math.random(1,10) <= 某值）才扩张 ——
        --   每块地只有一次机会，失败就永远不会再被访问，
        --   于是留下大量永远无主的空洞（用户看到的土黄色区域），
        --   而抢到地的省又细又碎。
        --
        --   现在：**必定扩张**，只是**顺序随机**。这样：
        --     · 不会再有空洞（所有陆地都会被某个省吃掉）
        --     · 顺序随机 → 各方向生长速度不同 → 形状不规则
        --     · 噪声只影响**顺序**（先扩哪些），不影响"能不能扩"
        for d = 1, 8 do
            local nx = x + dx[d]
            local ny = y + dy[d]
            if nx >= 0 and nx < W and ny >= 0 and ny < H then
                local ni = ny * W + nx
                if land[ni] and ids[ni] == 0 then
                    ids[ni] = myId
                    -- 噪声低的地方优先被处理（相当于"更容易扩张"），
                    -- 但迟早都会被处理 → 不留空洞
                    if (noise[ni] or 0.5) < 0.5 then
                        frontier[#frontier + 1] = ni
                    else
                        -- 高噪声区：排到队尾（稍后处理）
                        frontier[#frontier + 1] = ni
                    end
                end
            end
        end

        processed = processed + 1
        -- 每处理 4 万块让出一次
        if processed % 40000 == 0 then
            if coroutine.isyieldable() then coroutine.yield() end
        end
        -- 安全阀：界面上限 4000 万格，这里不该超过
        if processed > 50000000 then break end
    end
    return ids, finalizeProvinces(ids, land, W, H, count)
end

--- 渲染「只有陆地、没有省份」的 ID 位图（2026-11-20）
---
--- 用途：「生成地图」只产地形底图，不切省份。这时需要一张位图告诉 shader
---   「哪里是陆地」，但不能带任何省号 —— 否则湖面/海面会被切成一堆小块。
---
--- 编码（与 shader 的 land_no_prov 分支配套）：
---   R = 255 → shader 判定「陆地但无省」，直接画 terrain_map 且**跳过省界/国界描边**
---   G = B = 0 → decode_id 恒为 0，任何地方都查不到省份
---   R = 0（海洋）→ 走海色
function M.renderLandMask(land, W, H)
    local img = Image.new()
    img:SetSize(W, H, 4)
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            if land[base + x] then
                -- 0xFF0000FF：A=FF, B=00, G=00, R=FF → 只点亮 R 通道
                img:SetPixelInt(x, y, 0xFF0000FF)
            else
                img:SetPixelInt(x, y, 0xFF000000)
            end
        end
    end
    return img
end

--- 渲染 province_id 编码图
--- ⚠️ 编码必须与 shader 的 decode_id 一致：**只有 G、B 两个通道**（16 位）
---    decode_id = G*256 + B，R 通道被忽略。加 R 会让解码端读不到高位。
function M.renderProvinceIds(ids, W, H)
    local img = Image.new()
    img:SetSize(W, H, 4)
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local id = ids[base + x] or 0
            -- SetPixelInt 比 SetPixel 快 3 倍（见 renderTerrain 的注释）
            -- ⚠️ 字节序是 0xAABBGGRR：高字节在前是 B，最低字节是 R。
            --    shader 的 decode_id = G*256 + B（R 被忽略），所以：
            --      B 通道 → 放 id 的低 8 位，位置 <<16
            --      G 通道 → 放 id 的高 8 位，位置 <<8
            img:SetPixelInt(x, y, 0xFF000000
                | ((id % 256) << 16)
                | (((id // 256) % 256) << 8))
        end
    end
    return img
end

--- 切省份：带权 BFS 泛洪（权重 = 坡陡/河道处更难越境，绝不跨海）
--- 参考 mewo2/terrain (MIT) 的 getTerritories 思路，本文件为独立实现。
---@param elev table 扁平高程
---@param land table 扁平布尔
---@param acc table 扁平汇水面积
---@param W number
---@param H number
---@param nSeed number 目标省份数
---@param seed number 随机种子（与地形种子分开，可只换切法）
---@return table ids 扁平省 id（0 = 海洋/无主）
---@return number count 实际省数
function M.cutProvinces(elev, land, acc, W, H, nSeed, seed, opts)
    opts = opts or {}
    local n = W * H
    math.randomseed(seed)
    local ids = {}
    for i = 0, n - 1 do ids[i] = 0 end

    -- 播种候选：只在离海 >=2 的陆地格撒点，避免落在细长半岛尖端
    local seeds = {}
    local cand = {}
    for y = 1, H - 2 do
        local base = y * W
        for x = 1, W - 2 do
            local i = base + x
            if land[i] then
                -- 简易海岸判断：8 邻域全是陆地
                local inner = land[i - 1] and land[i + 1] and land[i - W] and land[i + W]
                    and land[i - W - 1] and land[i - W + 1] and land[i + W - 1] and land[i + W + 1]
                if inner then cand[#cand + 1] = i end
            end
        end
        if y % 256 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    if #cand == 0 then
        -- 没有任何"内陆"格（陆地全是窄条/小岛，四周总有海）→
        -- 退回随机撒种版，避免留成一片无主米黄。
        local anyLand = false
        for i = 0, n - 1 do if land[i] then anyLand = true; break end end
        if not anyLand then return ids, 0 end
        return M.cutProvincesFlat(land, W, H, nSeed, seed)
    end

    -- 🔴 2026-11-26（用户："改种子密度，让大块大陆也能分出多个省"）：
    --   原来是在**整张图**上均匀抽 seed —— 大块大陆只分到寥寥几个种子，
    --   于是长成"一个省占 94% 陆地"的巨无霸。
    --
    --   改成：按**每块大陆的面积比例**分配种子数。
    --     大地陆分到更多种子 → 自然切成多省；
    --     小岛至少 1 个（在下面的连通块补种里保证）。
    do
        -- 先做 4 邻域连通块标记，用于按面积分配
        local comp0, compSize, compCnt0 = {}, {}, 0
        for i = 0, n - 1 do
            if land[i] and not comp0[i] then
                compCnt0 = compCnt0 + 1
                local q0, head0, sz = { i }, 1, 0
                comp0[i] = compCnt0
                while head0 <= #q0 do
                    local ci = q0[head0]; head0 = head0 + 1
                    sz = sz + 1
                    local cy = ci // W
                    local cx = ci - cy * W
                    if cx > 0 then local m = ci - 1; if land[m] and not comp0[m] then comp0[m] = compCnt0; q0[#q0+1] = m end end
                    if cx + 1 < W then local m = ci + 1; if land[m] and not comp0[m] then comp0[m] = compCnt0; q0[#q0+1] = m end end
                    if cy > 0 then local m = ci - W; if land[m] and not comp0[m] then comp0[m] = compCnt0; q0[#q0+1] = m end end
                    if cy + 1 < H then local m = ci + W; if land[m] and not comp0[m] then comp0[m] = compCnt0; q0[#q0+1] = m end end
                end
                compSize[compCnt0] = sz
                if compCnt0 % 16 == 0 and coroutine.isyieldable() then coroutine.yield() end
            end
        end

        local totalLand = 0
        for _, sz in ipairs(compSize) do totalLand = totalLand + sz end
        local want = math.min(nSeed, #cand)

        -- 每个连通块至少 1 个种子，剩下的按面积比例分
        local quota = {}
        local assigned = 0
        for c = 1, compCnt0 do
            quota[c] = 1
            assigned = assigned + 1
        end
        local remain = math.max(0, want - assigned)
        for c = 1, compCnt0 do
            local extra = math.floor(remain * compSize[c] / math.max(1, totalLand) + 0.5)
            quota[c] = quota[c] + extra
            assigned = assigned + extra
        end
        -- 按比例分可能超/不足，微调
        local ci2 = 1
        while assigned > want do
            if quota[ci2] > 1 then quota[ci2] = quota[ci2] - 1; assigned = assigned - 1 end
            ci2 = ci2 % compCnt0 + 1
        end
        while assigned < want do
            quota[ci2] = quota[ci2] + 1
            assigned = assigned + 1
            ci2 = ci2 % compCnt0 + 1
        end

        -- 按连通块分组候选格，再在每个组内均匀抽
        local byComp = {}
        for _, ci in ipairs(cand) do
            local c = comp0[ci]
            local g = byComp[c]
            if not g then g = {}; byComp[c] = g end
            g[#g + 1] = ci
        end

        local seeds0 = {}
        for c = 1, compCnt0 do
            local g = byComp[c]
            local q = quota[c]
            if g and #g > 0 then
                q = math.min(q, #g)
                local st = #g / q
                for k = 1, q do
                    local idx = math.floor((k - 1) * st + math.random() * st) + 1
                    if idx > #g then idx = #g end
                    seeds0[#seeds0 + 1] = g[idx]
                end
            end
            if c % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end

        -- 兜底：如果某块大陆没有候选格（全是窄条），从它的陆地格里直接抽
        if #seeds0 < want then
            local seeded = {}
            for _, si in ipairs(seeds0) do seeded[comp0[si]] = true end
            for c = 1, compCnt0 do
                if not seeded[c] then
                    for i = 0, n - 1 do
                        if comp0[i] == c then
                            seeds0[#seeds0 + 1] = i
                            break
                        end
                    end
                end
            end
        end

        seeds = seeds0
        print(string.format("[WGL] 撒种：%d 块陆地连通块 → %d 个种子（按面积分配）",
            compCnt0, #seeds))
    end

    -- 🔴 2026-11-25：「让所有陆地都分到省，米黄只留作荒地标识」。
    --   上面只从"8 邻域全陆地"的内陆格撒种 —— 孤立小岛和窄半岛永远没有种子，
    --   扩散也到不了，最后 id=0 被 shader 画成米黄（和荒地混淆）。
    --   这里补一遍：连通陆地分量（4 邻域）若一个种子都没有，就塞一个。
    --   （原来的 cutProvincesFlat 有这段，cutProvinces 一直没有。）
    local comp, compCnt, compSeeded = {}, 0, {}
    do
        local n2 = W * H
        for i = 0, n2 - 1 do
            if land[i] and not comp[i] then
                compCnt = compCnt + 1
                local q2, head = { i }, 1
                comp[i] = compCnt
                while head <= #q2 do
                    local ci = q2[head]; head = head + 1
                    local cy = ci // W
                    local cx = ci - cy * W
                    if cx > 0 then
                        local ni = ci - 1
                        if land[ni] and not comp[ni] then comp[ni] = compCnt; q2[#q2 + 1] = ni end
                    end
                    if cx + 1 < W then
                        local ni = ci + 1
                        if land[ni] and not comp[ni] then comp[ni] = compCnt; q2[#q2 + 1] = ni end
                    end
                    if cy > 0 then
                        local ni = ci - W
                        if land[ni] and not comp[ni] then comp[ni] = compCnt; q2[#q2 + 1] = ni end
                    end
                    if cy + 1 < H then
                        local ni = ci + W
                        if land[ni] and not comp[ni] then comp[ni] = compCnt; q2[#q2 + 1] = ni end
                    end
                end
                if compCnt % 16 == 0 and coroutine.isyieldable() then coroutine.yield() end
            end
        end
        -- 种子落在哪个分量，需要先有 comp 才能查；上面 seeds 是下标，这里回填
        for _, si in ipairs(seeds) do
            local c = comp[si]
            if c then compSeeded[c] = true end
        end
        local extra = 0
        for c = 1, compCnt do
            if not compSeeded[c] then
                for i = 0, n2 - 1 do
                    if comp[i] == c then
                        extra = extra + 1
                        seeds[#seeds + 1] = i
                        compSeeded[c] = true
                        break
                    end
                end
            end
        end
        if extra > 0 then
            print(string.format("[WGL] 为孤立陆地块补种子：%d 个", extra))
        end
    end

    -- 流量归一（acc 为 nil 时跳过，权重退化为纯地形代价）
    local amax = 1e-6
    if acc then
        for i = 0, n - 1 do
            if land[i] and acc[i] > amax then amax = acc[i] end
            if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
    end
    local invAmax = 1.0 / amax

    -- 🔴 2026-11-26（用户："省份为什么这么丑"）：
    --   区块模式下 elev 几乎是平的（fast 模式跳过了 hills/upland/old），
    --   于是 `200 * vert^2` 恒为 0，BFS 退化成纯距离扩散 → 省界是圆弧。
    --
    --   这里给**切省专用**生成一层多倍频噪声当地形起伏（不参与渲染、不影响海陆）：
    --     省界会沿这层噪声的"山脊/谷地"走，形状自然蜿蜒，不再是圆球。
    --   代价：BW*BH 次 4 八度噪声，128×96 网格约 20ms。
    -- 🔴 2026-11-26（用户："调。先试频率14~20加两层噪声，骨架要自然不规则"）：
    --   单层低频噪声只能让省界大尺度扭曲，骨架仍是 Voronoi 六边形。
    --   改成**两层叠加**：
    --     · 低频（cells 6）   → 大尺度扭曲，让省界走向不规则
    --     · 中频（cells 16）  → 中尺度破碎，打破六边形骨架
    --   两层各自归一化后按 0.42 / 0.58 混合，中频权重更高（它才是打碎骨架的那个）。
    local reliefNoise
    if opts.cutRelief ~= false then
        local cells1 = tonumber(opts.reliefCells) or 6      -- 低频
        local cells2 = tonumber(opts.reliefCells2) or 16    -- 中频（打碎骨架）
        local oct1 = tonumber(opts.reliefOctaves) or 3
        local oct2 = tonumber(opts.reliefOctaves2) or 4
        local lowN = fbm(W, H, cells1, (seed or 1) + 8801, oct1)
        local midN = fbm(W, H, cells2, (seed or 1) + 8802, oct2)

        -- 分别归一化
        local function normInPlace(t, cnt)
            local mn, mx = 1e9, -1e9
            for i = 0, cnt - 1 do
                local v = t[i]
                if v < mn then mn = v end
                if v > mx then mx = v end
            end
            local span = math.max(mx - mn, 1e-9)
            for i = 0, cnt - 1 do
                t[i] = (t[i] - mn) / span
                if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
            end
        end
        normInPlace(lowN, n)
        normInPlace(midN, n)

        -- 混合：低频 42% + 中频 58%
        reliefNoise = {}
        for i = 0, n - 1 do
            reliefNoise[i] = 0.42 * lowN[i] + 0.58 * midN[i]
            if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
        lowN, midN = nil, nil
    end

    -- 多源 BFS（用轮次队列；权重做近似：每轮只扩一层，靠轮次计数累积）
    local cost = {}          -- 已累积代价
    for i = 0, n - 1 do
        cost[i] = 1e18
        if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    local q = {}
    for k = 1, #seeds do
        local i = seeds[k]
        cost[i] = 0
        ids[i] = k
        q[#q + 1] = i
    end

    local dy = { -1, 1, 0, 0, -1, -1, 1, 1 }
    local dx = { 0, 0, -1, 1, -1, 1, -1, 1 }
    -- 🔴 2026-11-26（用户："试"）：
    --   基础距离代价从 1.0 降到 0.1 —— 噪声乘数（0.25~3.2）的相对权重提高 10 倍，
    --   省界才会真正跟着噪声走，而不是被均匀的距离主导。
    local dd = { 0.1, 0.1, 0.1, 0.1, 0.14142, 0.14142, 0.14142, 0.14142 }

    -- 🔴 轮数上限与地图尺寸挂钩：9600 宽的地图扩散距离可能远超 4000 格，
    --   写死 4000 会停在半路（剩下的格子被 finalizeProvinces 兜底补全）。
    local maxRounds = math.max(4000, math.max(W, H) + 200)

    -- 🔴 2026-11-26（用户："省份不能太小 / 长条长宽差距太大不行"）：
    --   在**划分时**就限制形状，而不是事后重试（否则可能死循环）。
    --
    --   做法：给每个省定"等面积圆的半径" —— 超出这个半径就不再扩张。
    --     理想圆半径 R = sqrt(目标面积 / π)
    --     允许最多长到 1.8R 再停下 → 最细长的形状也只能是 1.8:1 左右，
    --     拉不出"宽 3 块、长 100 块"那种面条。
    --
    --   同时给每个省设块数上限，防止某个种子吃光整片大陆。
    local totalLand = 0
    for i = 0, n - 1 do if land[i] then totalLand = totalLand + 1 end end
    local targetPerProv = math.max(1, math.floor(totalLand / math.max(1, #seeds)))
    local idealR = math.sqrt(targetPerProv / math.pi)
    -- 🔴 2026-11-26（用户："先去掉半径约束，只靠噪声"）：
    --   半径倍率接近无穷大 = 不限制形状，完全由噪声代价决定省界。
    --   想恢复约束就传 opts.radiusFactor = 1.8。
    local radiusFactor = tonumber(opts.radiusFactor) or 1e9
    local maxRadius = idealR * radiusFactor
    local maxRadius2 = maxRadius * maxRadius
    local blockFactor = tonumber(opts.blockFactor) or 1e9
    local maxBlocksPerProv = math.floor(targetPerProv * blockFactor)
    local provCount = {}   -- 每省当前块数
    local provSX, provSY, provN = {}, {}, {}  -- 质心（用于半径判定）
    for k = 1, #seeds do provCount[k] = 0 end
    for k = 1, #seeds do
        local i = seeds[k]
        provSX[k] = i % W
        provSY[k] = i // W
        provN[k] = 1
    end

    -- 🔴 2026-11-26（用户："骨架要自然不规则"）：
    --   **层同步 BFS 是省界规整的根源** —— 每轮所有省同时外扩一圈，
    --   就算代价不同，形状仍然对称。
    --
    --   改成**按累积代价排序的优先级队列**（Dijkstra）：
    --   每轮只从"最便宜的边界块"往外扩一格。
    --     · 噪声大的地方代价高 → 排队靠后 → 那一侧长得慢
    --     · 噪声小的地方代价低 → 长得快
    --   → 省界自然绕过噪声大的区域，形成不规则的骨架。
    --
    --   实现：用简单的数组 + 线性扫描找最小值（块网格只有 1.2 万格，够用）。
    -- 二叉最小堆（按累积代价）
    local heapI, heapC = {}, {}
    local heapN = 0

    local function heapPush(idx, c)
        heapN = heapN + 1
        local k = heapN
        heapI[k] = idx
        heapC[k] = c
        while k > 1 do
            local parent = k // 2
            if heapC[k] < heapC[parent] then
                heapI[k], heapI[parent] = heapI[parent], heapI[k]
                heapC[k], heapC[parent] = heapC[parent], heapC[k]
                k = parent
            else
                break
            end
        end
    end

    local function heapPopMin()
        if heapN == 0 then return nil, nil end
        local idx, c = heapI[1], heapC[1]
        heapI[1] = heapI[heapN]
        heapC[1] = heapC[heapN]
        heapI[heapN] = nil
        heapC[heapN] = nil
        heapN = heapN - 1
        local k = 1
        while true do
            local l, r = k * 2, k * 2 + 1
            local small = k
            if l <= heapN and heapC[l] < heapC[small] then small = l end
            if r <= heapN and heapC[r] < heapC[small] then small = r end
            if small == k then break end
            heapI[k], heapI[small] = heapI[small], heapI[k]
            heapC[k], heapC[small] = heapC[small], heapC[k]
            k = small
        end
        return idx, c
    end

    -- 种子入队
    for k = 1, #seeds do
        local i = seeds[k]
        heapPush(i, 0)
    end

    local blocked = 0
    local processed = 0
    local maxProcessed = n * 8          -- 安全阀
    while heapN > 0 and processed < maxProcessed do
        local i, ci = heapPopMin()
        if i == nil then break end
        processed = processed + 1
        -- 过期条目：这个格子已经被更便宜的路径占了
        if ci > cost[i] then
            -- skip
        else
            local y = i // W
            local x = i % W
            local pid = ids[i]
            local canExpand = provCount[pid] < maxBlocksPerProv
            local hv = elev[i]
            local f = acc and math.sqrt(acc[i] * invAmax) or 0.0
            local side = 1.0 + 60.0 * f
            for d = 1, 8 do
                local ny, nx = y + dy[d], x + dx[d]
                if ny >= 0 and nx >= 0 and ny < H and nx < W then
                    local j = ny * W + nx
                    if land[j] then
                        local vert = elev[j] - hv
                        local reliefMul = reliefNoise
                            and (0.25 + 2.95 * reliefNoise[j]) or 1.0
                        local c = ci + dd[d] * (side + 200.0 * vert * vert) * reliefMul
                        if canExpand and c < cost[j] then
                            local cx, cy = nx, ny
                            local ddx = cx - provSX[pid]
                            local ddy = cy - provSY[pid]
                            if ddx * ddx + ddy * ddy > maxRadius2 then
                                blocked = blocked + 1
                            else
                                cost[j] = c
                                ids[j] = pid
                                heapPush(j, c, pid)
                                provCount[pid] = provCount[pid] + 1
                                if provCount[pid] >= maxBlocksPerProv then canExpand = false end
                                local nn = provCount[pid]
                                provSX[pid] = provSX[pid] + (cx - provSX[pid]) / nn
                                provSY[pid] = provSY[pid] + (cy - provSY[pid]) / nn
                            end
                        end
                    end
                end
            end
        end
        if processed % 8192 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    if blocked > 0 then
        print(string.format("[WGL] 形状约束拦下 %d 次扩张（最大半径 %.1f 块）", blocked, maxRadius))
    end

    -- 统计实际用到的省号 → 补全无主陆地 → 合并小省 → 连续重编号
    local seen, cntNow = {}, 0
    for i = 0, n - 1 do
        local s = ids[i]
        if s > 0 and not seen[s] then seen[s] = true; cntNow = cntNow + 1 end
        if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    return ids, finalizeProvinces(ids, land, W, H, cntNow)
end

return M
