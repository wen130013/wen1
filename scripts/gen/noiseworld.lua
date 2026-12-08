-- 纯噪声世界生成（Node 版 tools/noiseworld.js 的 Lua 移植）
-- 不模拟侵蚀，只做：噪声塑形 → 填洼 → 汇流 → 河流/城镇/道路。
-- 目标：手机上 384×384 约 10 秒、512×512 约 20 秒。
local util = require("gen.cartographer.util")

local M = {}

-- ─────────── 参数默认值 ───────────
M.DEFAULTS = {
    width = 384,
    height = 384,
    seed = 20261031,
    landRatio = 0.42,     -- 陆地占比 0.15~0.65
    riverDensity = 1.0,   -- 河流密度 0.3~3
    mountainLevel = 1.0,  -- 山脉强度 0.3~2
    detail = 1.0,         -- 细节强度 0.5~1.5
}

-- ─────────── 噪声 ───────────
local function hash2(x, y, seed)
    local n = (x * 374761393) ~ (y * 668265263) ~ (seed * 1274126177)
    n = n & 0xFFFFFFFF
    n = ((n ~ (n >> 13)) * 1274126177) & 0xFFFFFFFF
    return ((n ~ (n >> 16)) & 0xFFFF) / 65535.0
end

local function smooth(t) return t * t * (3 - 2 * t) end

local function vnoise(x, y, seed)
    local xi, yi = math.floor(x), math.floor(y)
    local xf, yf = x - xi, y - yi
    local u, v = smooth(xf), smooth(yf)
    local a = hash2(xi, yi, seed)
    local b = hash2(xi + 1, yi, seed)
    local c = hash2(xi, yi + 1, seed)
    local d = hash2(xi + 1, yi + 1, seed)
    return (a + (b - a) * u) * (1 - v) + (c + (d - c) * u) * v
end

--- 分形布朗运动
---@return number
local function fbm(x, y, octaves, seed)
    local sum, amp, norm, f = 0.0, 1.0, 0.0, 1.0
    local gain = 0.68
    for o = 0, octaves - 1 do
        local rx, ry = x * f, y * f
        sum = sum + amp * vnoise(rx * 0.8 - ry * 0.6 + o * 17.3,
                                 rx * 0.6 + ry * 0.8 - o * 9.1, seed + o * 131)
        norm = norm + amp
        amp = amp * gain
        f = f * 2.0
    end
    return sum / norm
end

--- 脊状多重分形（造山）
---@return number
local function ridged(x, y, octaves, seed)
    local sum, amp, norm, prev, f = 0.0, 0.5, 0.0, 1.0, 1.0
    for o = 0, octaves - 1 do
        local rx, ry = x * f, y * f
        local n = 1 - math.abs(vnoise(rx * 0.8 - ry * 0.6 + o * 31.7,
                                      rx * 0.6 + ry * 0.8 + o * 5.3, seed + o * 257) * 2 - 1)
        n = n * n
        sum = sum + n * amp * prev
        norm = norm + amp
        prev = math.min(1, n * 1.6)
        amp = amp * 0.68
        f = f * 2.05
    end
    return sum / norm
end

-- ─────────── D8 邻域 ───────────
local DX8 = { 1, -1, 0, 0, 1, 1, -1, -1 }
local DY8 = { 0, 0, 1, -1, 1, -1, 1, -1 }
local DIST8 = { 1, 1, 1, 1, 1.41421356, 1.41421356, 1.41421356, 1.41421356 }

-- ─────────── 粗网格 + 双线性插值（2026-11-01）───────────
-- 低频噪声（大陆基底 / 山脉）本身平滑，逐像素算 105 万次是纯浪费。
-- 采样步长随高度增长：384 → 4，1024 → 10，用 1/2 ≈ 1/10 的采样点插值回全图。
---@param H number
---@return integer
local function coarseStep(H)
    return math.max(2, math.floor(H / 100))
end

--- 在粗网格上算 f(u, v)，再双线性插值到全图
--- @param W integer
--- @param H integer
--- @param step integer 粗网格步长
--- @param fn fun(u: number, v: number): number
--- @return table<integer, number> 扁平数组（0-based）
local function coarseField(W, H, step, fn)
    local CW = math.floor((W - 1) / step) + 2
    local CH = math.floor((H - 1) / step) + 2
    local g = {}
    for cy = 0, CH - 1 do
        local v = math.min(cy * step, H) / H
        local row = cy * CW
        for cx = 0, CW - 1 do
            local u = math.min(cx * step, W) / H
            g[row + cx] = fn(u, v)
        end
    end
    local out = {}
    local inv = 1.0 / step
    for y = 0, H - 1 do
        local fy = y * inv
        local cy = math.floor(fy)
        local ty = fy - cy
        local r0, r1 = cy * CW, (cy + 1) * CW
        local base = y * W
        for x = 0, W - 1 do
            local fx = x * inv
            local cx = math.floor(fx)
            local tx = fx - cx
            local g00 = g[r0 + cx]
            local g10 = g[r0 + cx + 1]
            local g01 = g[r1 + cx]
            local g11 = g[r1 + cx + 1]
            local a = g00 + (g10 - g00) * tx
            local b = g01 + (g11 - g01) * tx
            out[base + x] = a + (b - a) * ty
        end
    end
    return out
end

-- ─────────── 二叉最小堆（A* 用，2026-11-01）───────────
-- 原来 A* 的开放集是数组 + 每次线性扫描找最小 f，复杂度 O(n²)：
--   1024² 实测 37~80 秒，占整个生成流程的 70%。换成二叉堆后 O(log n)。
local Heap = {}
Heap.__index = Heap
function Heap.new()
    return setmetatable({ n = 0, id = {}, key = {} }, Heap)
end
function Heap:clear()
    self.n = 0
end
function Heap:push(id, key)
    local n = self.n + 1
    local ids, keys = self.id, self.key
    local i = n
    while i > 1 do
        local p = i >> 1
        if keys[p] <= key then break end
        ids[i] = ids[p]
        keys[i] = keys[p]
        i = p
    end
    ids[i] = id
    keys[i] = key
    self.n = n
end
---@return number id
---@return number key
function Heap:pop()
    local ids, keys = self.id, self.key
    local topId, topKey = ids[1], keys[1]
    local n = self.n
    local lastId, lastKey = ids[n], keys[n]
    ids[n], keys[n] = nil, nil
    n = n - 1
    self.n = n
    if n > 0 then
        local i = 1
        while true do
            local l = i << 1
            if l > n then break end
            local r = l + 1
            local m = (r <= n and keys[r] < keys[l]) and r or l
            if keys[m] >= lastKey then break end
            ids[i] = ids[m]
            keys[i] = keys[m]
            i = m
        end
        ids[i] = lastId
        keys[i] = lastKey
    end
    return topId, topKey
end


--- 生成世界
---@param opts table { width?, height?, seed?, landRatio?, riverDensity?, mountainLevel?, detail?, climate?, humidity?, tVariant?, progress?, landMask? }
---@param progress fun(stage: string, frac: number)|nil
---@return table { elev, land, flow, biome, isLake, rivers, cities, roads, W, H, sea }
function M.generate(opts, progress)
    opts = opts or {}
    local D = M.DEFAULTS
    local W = math.floor(opts.width or D.width)
    local H = math.floor(opts.height or D.height)
    local SEED = math.floor(opts.seed or D.seed)
    local LAND_RATIO = math.max(0.15, math.min(0.65, opts.landRatio or D.landRatio))
    local RIVER_DENSITY = math.max(0.2, math.min(3.0, opts.riverDensity or D.riverDensity))
    local MTN = math.max(0.2, math.min(2.0, opts.mountainLevel or D.mountainLevel))
    local DETAIL = math.max(0.2, math.min(2.0, opts.detail or D.detail))
    -- 注：opts.climate / opts.humidity 在第四版（大块随机）里已不再使用，
    --     保留参数名是为了面板不必改动；真实版 Cartographer 仍会在用它自己那份。
    local N = W * H

    -- 阶段回调 + 分帧让出。
    --   Cartographer 那条路每阶段 yield 一次让主循环刷进度条；这里同样处理，
    --   否则纯计算会把 UI 冻住几秒。无头测试不在协程里，isyieldable 为 false。
    local report = opts.progress or progress or function() end
    local canYield = coroutine.isyieldable and coroutine.isyieldable()
    local function step(stage, frac)
        report(stage, frac)
        if canYield then coroutine.yield() end
    end

    -- 细节层数随分辨率增长
    local DETAIL_OCT = math.max(3, math.min(5, math.floor(math.log(H / 384) / math.log(2) + 3)))
    local MTN_OCT = math.max(4, math.min(5, math.floor(math.log(H / 384) / math.log(2) + 4)))
    local DETAIL_PERIOD_PX = 6

    -- 粗网格步长（低频噪声用；高频细节仍然逐像素）
    local CS = coarseStep(H)
    print(string.format("[NW] 粗网格步长 %d（%d×%d → 约 %d×%d 采样）",
        CS, W, H, math.floor((W - 1) / CS) + 2, math.floor((H - 1) / CS) + 2))

    -- ── ① 大陆基底 ──
    --  前两项是低频（周期几十到上百像素），走粗网格插值；
    --  第三项是周期 24px 的高频，粗网格会失真，保持逐像素。
    step("大陆基底", 0.05)
    local BASE = 2.2
    local elev = coarseField(W, H, CS, function(u, v)
        local b = fbm(u * BASE, v * BASE, 4, SEED) - 0.5
        b = b + (fbm(u * BASE * 2.7 + 7.7, v * BASE * 2.7 + 3.1, 3, SEED + 999) - 0.5) * 0.55
        return b
    end)
    -- 高频细节（24px 周期），粗网格会失真，保持逐像素
    for y = 0, H - 1 do
        local base = y * W
        local py = y / 24 - 5.9
        for x = 0, W - 1 do
            local i = base + x
            elev[i] = elev[i] + (fbm((x / 24) + 13.2, py, DETAIL_OCT, SEED + 555) - 0.5) * 0.06
        end
    end

    -- ── ② 山脉 ──
    --  掩膜和脊状分形都是归一化低频坐标，整段可粗网格。
    step("山脉", 0.20)
    local mtnField = coarseField(W, H, CS, function(u, v)
        local mask = fbm(u * BASE * 1.8 + 21.3, v * BASE * 1.8 - 8.4, 3, SEED + 4242)
        local m = math.max(0, (mask - 0.5) * 4.0) * MTN
        if m <= 0.001 then return 0 end
        local r = ridged(u * BASE * 5.5, v * BASE * 5.5, MTN_OCT, SEED + 7777)
        return m * r * 0.5
    end)
    for i = 0, N - 1 do
        local add = mtnField[i]
        if add ~= 0 then elev[i] = elev[i] + add end
    end

    -- ── ③ 海平面（分位数）──
    step("海平面", 0.32)
    local samples = {}
    local STEP = 7
    local k = 0
    for i = 0, N - 1, STEP do
        k = k + 1
        samples[k] = elev[i]
    end
    table.sort(samples)
    local sea = samples[math.floor(k * (1 - LAND_RATIO)) + 1] or 0

    -- 陆地高度范围
    local landMax = sea + 0.001
    for i = 0, N - 1, STEP do
        if elev[i] > sea and elev[i] > landMax then landMax = elev[i] end
    end
    local landRange = math.max(0.001, landMax - sea)

    -- ── ④ 细节（按高度分级）──
    step("细节", 0.38)
    local FLAT_MAX = 0.10
    local HILL_MAX = 0.30
    local DETAIL_AMP = 0.055 * DETAIL
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            local e = elev[i]
            if e <= sea then goto continue end
            local rel = (e - sea) / landRange
            if rel < FLAT_MAX then goto continue end
            local w
            if rel < HILL_MAX then
                w = (rel - FLAT_MAX) / (HILL_MAX - FLAT_MAX) * 0.45
            else
                w = 0.45 + math.min(1, (rel - HILL_MAX) / (1 - HILL_MAX)) * 0.55
            end
            local d = fbm(x / DETAIL_PERIOD_PX, y / DETAIL_PERIOD_PX, DETAIL_OCT, SEED + 3131) - 0.5
            elev[i] = e + d * DETAIL_AMP * w
            ::continue::
        end
    end

    -- 陆地布尔表（渲染 / 切省 / 群系都用它，必须是 true/false）
    -- ⚠️ 不能存 0/1：Lua 里 0 是真值，renderTerrain 的 `if not land[i]` 会把海洋当陆地。
    local land = {}
    -- 🔴 2026-12-07（用户："先接瓣方案到快速模式"）：
    --   允许外部传入陆地遮罩（瓣方案按大陆数量精确生成）。
    --   高程 elev 仍然来自噪声，只是"哪块是陆地"改由瓣决定 ——
    --   于是既有瓣的精确大陆数量，又保留真实高程起伏。
    local extLand = opts.landMask
    if extLand then
        for i = 0, N - 1 do land[i] = extLand[i] and true or false end
    else
        for i = 0, N - 1 do land[i] = elev[i] > sea end
    end

    -- ─────────── ⑤ 填小坑 + 撒湖（2026-11-01 大简化）───────────
    -- 用户要求「不用真实」「水停在坑里就变成湖也行」「阈值随便设个中间值」。
    --   第一版照排水盆地泛洪算湖 → 一个低地盆地能连成半张图，整片陆地变蓝（已弃用）。
    --   现在：
    --     ① 只填「单格小坑」：8 邻域全高的孤立点，抬到最低邻格高程。
    --        这一步保证假河往下走时不会卡在坑里。
    --     ② 湖泊完全独立：随机撒椭圆湖（WorldBox 式），数量按面积定。
    --        不参与水系、不影响河流走向，纯装饰。
    step("填洼", 0.35)
    local filled = {}
    for i = 0, N - 1 do filled[i] = elev[i] end
    do
        local pits = 0
        for y = 1, H - 2 do
            local base = y * W
            for x = 1, W - 2 do
                local i = base + x
                local e = elev[i]
                if e <= sea then goto nextPit end
                local mn = math.huge
                local isPit = true
                for kk = 1, 8 do
                    local v = elev[(y + DY8[kk]) * W + (x + DX8[kk])]
                    if v <= e then isPit = false; break end
                    if v < mn then mn = v end
                end
                if isPit then
                    filled[i] = mn
                    pits = pits + 1
                end
                ::nextPit::
            end
        end
        print(string.format("[NW] 填平单格坑 %d 个", pits))
    end

    -- 湖泊：随机撒「噪声形状」的湖，只落在低地（相对高度 < 0.32）
    --   2026-11-01 第二版：原来用纯椭圆，用户指出「形状太标准」。
    --   现在每个湖用一圈带随机起伏的半径（极坐标分 24 个方向各自抖动），
    --   再用低频噪声在内部啃掉一些边角，形状接近真实湖泊的蜿蜒轮廓。
    local isLake = {}
    local lakeCount = 0
    do
        math.randomseed(SEED + 4242)
        local want = math.max(3, math.floor(W * H / 130000))   -- 1024² → 8 个
        local tries = 0
        while lakeCount < want and tries < want * 200 do
            tries = tries + 1
            local cx = math.random(50, W - 51)
            local cy = math.random(50, H - 51)
            local ci = cy * W + cx
            if elev[ci] > sea and not isLake[ci] then
                local rel = (elev[ci] - sea) / landRange
                if rel < 0.32 then
                    local rx = math.random(14, 34)
                    local ry = math.random(11, 26)
                    -- 每个湖一套独立的半径扰动（24 方向）+ 相位，避免所有湖长一个样
                    local NU = 24
                    local shocks = {}
                    local p1, p2, p3 = math.random() * 6.28, math.random() * 6.28, math.random() * 6.28
                    for k = 1, NU do
                        local a = (k - 1) / NU * 6.2831853
                        shocks[k] = 1
                            + 0.30 * math.sin(a * 2 + p1)     -- 拉长/压扁
                            + 0.20 * math.sin(a * 3 + p2)     -- 三瓣起伏
                            + 0.12 * math.sin(a * 5 + p3)     -- 细节锯齿
                    end
                    --- 某方向上的湖半径倍率（极坐标）→ 转成椭圆坐标下的判据
                    local function inside(dx, dy)
                        local ex = dx / rx
                        local ey = dy / ry
                        local r = math.sqrt(ex * ex + ey * ey)
                        if r > 1.45 then return false end
                        local ang = math.atan(ey / (ex ~= 0 and ex or 1e-9))
                        if ex < 0 then ang = ang + (ey >= 0 and math.pi or -math.pi) end
                        if ang < 0 then ang = ang + 6.2831853 end
                        local f = ang / 6.2831853 * NU + 1
                        local i0 = math.floor(f)
                        local t = f - i0
                        local k0 = ((i0 - 1) % NU) + 1
                        local k1 = (i0 % NU) + 1
                        local mult = shocks[k0] * (1 - t) + shocks[k1] * t
                        -- 内部再用低频噪声啃边角
                        local bite = vnoise((cx + dx) / 9.5 + 7.1, (cy + dy) / 9.5 - 3.4, SEED + 991) - 0.5
                        return r <= mult + bite * 0.18
                    end
                    local okLake = true
                    local BX, BY = math.ceil(rx * 1.5), math.ceil(ry * 1.5)
                    for dy = -BY, BY, 4 do
                        for dx = -BX, BX, 4 do
                            local nx, ny = cx + dx, cy + dy
                            if nx < 0 or ny < 0 or nx >= W or ny >= H then
                                goto contLake
                            end
                            if inside(dx, dy) and elev[ny * W + nx] <= sea then
                                okLake = false; break
                            end
                            ::contLake::
                        end
                        if not okLake then break end
                    end
                    if okLake then
                        lakeCount = lakeCount + 1
                        for dy = -BY, BY do
                            for dx = -BX, BX do
                                if inside(dx, dy) then
                                    local nx, ny = cx + dx, cy + dy
                                    if nx >= 0 and ny >= 0 and nx < W and ny < H then
                                        local j = ny * W + nx
                                        if elev[j] > sea then
                                            isLake[j] = true
                                            filled[j] = math.min(filled[j], filled[ci])
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
        print(string.format("[NW] 湖泊 %d 个（目标 %d）", lakeCount, want))
    end


    -- ─────────── ⑥ 假河（噪声画，不模拟水流）───────────
    -- 2026-11-01：用户要求「河流用假河」。原来那条链
    --   流向 → 汇流 → 河道阈值 → 追踪 全部删掉，省约 1 秒。
    --   现在：用脊状噪声当河床，取阈值以上的格连成线，不做拓扑汇流。
    step("河流", 0.55)
    local rivers = {}
    local flow = {}          -- 下游别再读它，给渲染提供「粗/细」判据
    for i = 0, N - 1 do flow[i] = 0 end
    do
        -- 归一到 [0,1] 的河网噪声（周期短、线条细）
        local RIVER_PERIOD = H / 14
        local isRiver, riverW = {}, {}
        local riverThr = 0.70 - (RIVER_DENSITY - 1.0) * 0.02
        if riverThr < 0.62 then riverThr = 0.62 end
        if riverThr > 0.80 then riverThr = 0.80 end
        for y = 1, H - 2 do
            local base = y * W
            for x = 1, W - 2 do
                local i = base + x
                flow[i] = 0
                local e = elev[i]
                if e <= sea or isLake[i] then goto nextRiv end
                -- 脊状噪声：接近 1 的地方是「谷线」
                local n = 1 - math.abs(vnoise(x / RIVER_PERIOD + 3.7,
                                              y / RIVER_PERIOD - 1.9, SEED + 5150) * 2 - 1)
                n = n * n
                -- 高处无河：用相对高度衰减
                local rel = (e - sea) / landRange
                n = n * (1 - math.min(1, rel * 1.25))
                -- 🔴 2026-11-20（用户："河流的数量这也太多了…怎么可能所有的都连在一起"）：
                --   阈值原为 0.68 —— 实测把**整张图 26.7% 的像素**都标成了河，
                --   看着像一坨蜘蛛网。
                --
                --   ⚠️ 但阈值不能单独用来控制密度：实测抬到 0.86 时只有 1.9% 的陆地格过线，
                --      8 邻域里有相邻河格的概率仅约 14% → 103 个起点全部在 12 格内断掉，
                --      一条河都成不了形（0 条）。
                --   结论：**河格必须连成网**（阈值压到 0.70 左右保证连通），
                --      密度改由「最小长度 + 数量上限」控制（见下面的追踪段）。
                if n > riverThr then
                    isRiver[i] = true
                    flow[i] = n * 1000
                    riverW[i] = n > (riverThr + 0.16) and 2 or 1
                end
                ::nextRiv::
            end
        end
        -- 追踪成折线：从每段河的「起点」（上游邻格无河）向下走
        local upmark = {}
        for y = 1, H - 2 do
            for x = 1, W - 2 do
                local i = y * W + x
                if isRiver[i] then
                    for kk = 1, 8 do
                        local nx, ny = x + DX8[kk], y + DY8[kk]
                        if nx >= 0 and ny >= 0 and nx < W and ny < H then
                            local j = ny * W + nx
                            if isRiver[j] and filled[j] > filled[i] then upmark[i] = true end
                        end
                    end
                end
            end
        end
        local used = {}
        for y = 1, H - 2 do
            local base = y * W
            for x = 1, W - 2 do
                local s = base + x
                if not isRiver[s] or upmark[s] or used[s] then goto nextSrc end
                local pts = {}
                local cx, cy, ci = x, y, s
                for _ = 1, 6000 do
                    pts[#pts + 1] = cx
                    pts[#pts + 1] = cy
                    used[ci] = true
                    -- 下一步：邻居里「沿坡向下且是河」的最低格
                    --
                    -- 🔴 2026-11-20（用户："怎么可能所有的都连在一起呢"）：
                    --   原来只要求 `filled[j] < be`（比当前格低就行），**没有落差下限**。
                    --   噪声地形坡度极缓，差一丁点就算下坡 → 河道在平地上到处乱窜、
                    --   上百条小河串成一整片蜘蛛网。
                    --   现在要求 8 邻域里**至少比当前格低一个最小落差**才算下一步；
                    --   走不下去就自然终止（河会停在地势平坦处，而不是硬连到别处）。
                    --   ⚠️ 2026-11-20 实测：加"最小落差"后 103 个起点全部在 12 格内断掉
                    --      （噪声地形坡度过缓，落差阈值一大就整片平地都算"无下坡"）。
                    --      密度已由 riverThr 控制，这里只保留"必须严格往下"，
                    --      防止在水平格对上来回打转即可。
                    local best, be = nil, filled[ci]
                    for kk = 1, 8 do
                        local nx, ny = cx + DX8[kk], cy + DY8[kk]
                        if nx >= 0 and ny >= 0 and nx < W and ny < H then
                            local j = ny * W + nx
                            if isRiver[j] and not used[j] and filled[j] < be then
                                be = filled[j]; best = j
                            end
                        end
                    end
                    if not best then break end
                    cx = best % W
                    cy = best // W
                    ci = best
                    if isLake[ci] then
                        pts[#pts + 1] = cx; pts[#pts + 1] = cy
                        break
                    end
                end
                -- 🔴 2026-11-20：太短的河段不保留。
                --   ⚠️ 测过 24 点：170 个起点里只有 2 条活下来 ——
                --      实测平均链长才 8.5 格（≈17 点），门槛比平均还高，全被砍。
                --   改成 8 点（≈4 格）：短河也保留，**密度由下面的 RIVER_MAX 上限控制**。
                if #pts >= 8 then
                    local n = #pts // 2
                    local midx = pts[(n // 2) * 2 + 1]
                    local midy = pts[(n // 2) * 2 + 2]
                    local mf = flow[midy * W + midx] or 0
                    rivers[#rivers + 1] = { pts = pts, isMain = (mf >= 700), mouthFlow = mf }
                end
                ::nextSrc::
            end
        end
        -- 🔴 2026-11-20：**最终密度控制**（阈值只负责连通，这里才是"画多少条"）。
        --   按长度降序只留前 RIVER_MAX 条 —— 相当于"只画主干和主要支流"。
        --   原来没有这一步，所有碎片全画出来，所以满屏蜘蛛网。
        -- 数量按网格面积定：256² → 约 24 条，384² → 约 54 条，512² → 约 97 条。
        local RIVER_MAX = math.max(8, math.floor(N / 2700 * RIVER_DENSITY))
        if #rivers > RIVER_MAX then
            table.sort(rivers, function(a, b) return #a.pts > #b.pts end)
            for i = #rivers, RIVER_MAX + 1, -1 do rivers[i] = nil end
        end
    end
    print(string.format("[NW] 假河 %d 条", #rivers))

    -- ─────────── ⑩ 城镇 ───────────
    step("城镇", 0.88)
    local CITY_MIN_DIST = math.max(6, math.floor(H / 28))
    -- 城市上限：384×384（14.7 万格）→ 约 73 座，落在用户要求的 60~80
    local CITY_MAX = math.max(30, math.min(120, math.floor(N / 2000)))
    local cities = {}
    local cityGrid = {}
    local cand = {}
    for y = 2, H - 3, 3 do
        for x = 2, W - 3, 3 do
            local i = y * W + x
            local e = elev[i]
            if e <= sea then goto skipC end
            local rel = (e - sea) / landRange
            if rel > 0.42 then goto skipC end
            -- 🔴 选址规则（2026-11-01 用户定：只要不在水里 + 平坦 + 随机即可）
            --   「城不需要非得在河流和海洋附近，也可以在陆地，平原周围没有水也没关系，
            --     完全随机，但是不能在水里。」
            --   → 硬条件只有：① 陆地（上面已判） ② 彼此不重叠（下面做）
            --     河流/海岸只是加分项，平地优先，带随机扰动避免规则排列。
            local riverN = 0
            for kk = 1, 8 do
                local nx2 = x + DX8[kk]
                local ny2 = y + DY8[kk]
                if nx2 >= 0 and ny2 >= 0 and nx2 < W and ny2 < H then
                    local j = ny2 * W + nx2
                    if elev[j] > sea and (flow[j] or 0) > 0 then riverN = riverN + 1 end
                end
            end
            -- 坡度：平地优先（陡坡上不会建城），只是加权不是禁止
            local eL = elev[i - 1] or e
            local eR = elev[i + 1] or e
            local eU = (i - W >= 0) and elev[i - W] or e
            local eD = (i + W < N) and elev[i + W] or e
            local slope = math.sqrt((eR - eL) ^ 2 + (eD - eU) ^ 2) / (2 * landRange)

            local latBonus = math.abs(0.5 - y / H) < 0.40 and 1 or 0
            local score = 2.0
                          - slope * 3.0                 -- 越平越好
                          - rel * 1.0                   -- 低地略优
                          + riverN * 0.8                -- 靠河加分，不是条件
                          + latBonus * 0.6
                          + (math.random() - 0.5) * 0.8 -- 随机扰动
            if score > 1.2 then cand[#cand + 1] = { x = x, y = y, score = score } end
            ::skipC::
        end
    end
    table.sort(cand, function(a, b) return a.score > b.score end)
    for _, c in ipairs(cand) do
        if #cities >= CITY_MAX then break end
        local gx = math.floor(c.x / CITY_MIN_DIST)
        local gy = math.floor(c.y / CITY_MIN_DIST)
        local ok = true
        for dy = -1, 1 do
            for dx = -1, 1 do
                local arr = cityGrid[(gx + dx) .. "," .. (gy + dy)]
                if arr then
                    for _, q in ipairs(arr) do
                        local ddx, ddy = q.x - c.x, q.y - c.y
                        if math.sqrt(ddx * ddx + ddy * ddy) < CITY_MIN_DIST then
                            ok = false
                            break
                        end
                    end
                end
                if not ok then break end
            end
            if not ok then break end
        end
        if ok then
            cities[#cities + 1] = { x = c.x, y = c.y, score = c.score }
            local key = gx .. "," .. gy
            cityGrid[key] = cityGrid[key] or {}
            table.insert(cityGrid[key], c)
        end
    end

    -- ─────────── ⑪ 道路（2026-11-01 按用户要求整体删除）───────────
    -- 不生成 MST 也不做 A* 寻路。字段保留为空表，下游 renderOverlay
    -- 与切省逻辑会自然跳过，无需改动。
    local roads = {}

    -- ─────────── ⑬ 群系（噪声场竞争，2026-11-01 第七版）───────────
    -- 用户否掉象限方案（"太生硬"），要求自然过渡。
    --   做法：给每个抽中的群系一套独立低频噪声场，每格归得分最高的那个。
    --   噪声场连续 → 同种地形自然连成大片，边界是曲线，没有直线。
    --   再叠一层大尺度偏置，让每种地形有"主场"区域（避免整图均匀混色）。
    --   ⚠️ 仅影响粗糙版（noiseworld）；真实版 Cartographer 不受影响。
    -- 索引必须与 WorldGenLua.BIOME_COLORS 对齐：
    --   0冰原 1苔原 2针叶 3温带林 4草原 5灌丛 6稀树 7沙漠 8雨林 9裸岩 10雪峰
    step("群系", 0.90)

    -- 本次抽中的群系（SEED 决定，同种子可复现）
    local BIOMES_ALL = { 0, 1, 2, 3, 4, 5, 6, 7, 8 }
    local chosen
    do
        math.randomseed(SEED + 90210)
        for i = #BIOMES_ALL, 2, -1 do
            local j = math.random(i)
            BIOMES_ALL[i], BIOMES_ALL[j] = BIOMES_ALL[j], BIOMES_ALL[i]
        end
        local n = math.random(3, 5)
        chosen = {}
        for i = 1, n do chosen[i] = BIOMES_ALL[i] end
        print(string.format("[NW] 本次群系 %d 种: %s", #chosen, table.concat(chosen, ",")))
    end

    local biome = {}
    do
        -- 采样步长：噪声本身低频，用粗网格算再插值就够了
        local STEP = math.max(4, math.floor(math.min(W, H) / 110))

        -- ① 每种地形一套主噪声场（决定它在哪些地方长得出来）
        --    频率各不相同，避免所有色块形状雷同
        local fields = {}
        for k, cb in ipairs(chosen) do
            local f1 = 1.6 + k * 0.37          -- 每种的频率略有差异
            local off = 137.0 + k * 91.7
            fields[k] = coarseField(W, H, STEP, function(u, v)
                return fbm(u * f1 + off, v * f1 - off * 0.7, 3, SEED + 5000 + cb * 17)
            end)
        end

        -- ② 全局偏置场：一个超低频噪声决定"这半张图偏向哪种地形"
        --    让每种地形有自己的主场，同时边界仍靠主噪声场竞争
        local biasField = coarseField(W, H, STEP * 3, function(u, v)
            return fbm(u * 1.1 + 7.7, v * 1.1 - 3.3, 2, SEED + 8800)
        end)

        -- ③ 逐像素竞争：得分 = 主噪声 + 偏置 * 主场权重
        --    主场权重按地形序号错开，保证不同地形在不同区域占优
        local nCh = #chosen
        local wt = {}
        for k = 1, nCh do
            -- 把偏置场按序号切段：k=1 在前 1/n 区域占优，以此类推
            wt[k] = (k - 1) / nCh
        end

        for y = 0, H - 1 do
            local base = y * W
            for x = 0, W - 1 do
                local i = base + x
                if elev[i] <= sea or isLake[i] then
                    biome[i] = 0
                    goto nextBiome
                end
                -- 海拔覆写：高处固定裸岩 / 雪峰
                local rel = (elev[i] - sea) / landRange
                if rel >= 0.80 then
                    biome[i] = 10
                    goto nextBiome
                elseif rel >= 0.60 then
                    biome[i] = 9
                    goto nextBiome
                end
                -- 竞争：找得分最高的群系
                local bf = biasField[i]
                local bestK, bestScore = 1, -1e9
                for k = 1, nCh do
                    -- 主场偏置：偏置值落在自己那一段时加分
                    local seg = wt[k]
                    local d = math.abs(bf - seg)
                    if d > 0.5 then d = 1 - d end          -- 环形距离
                    local score = fields[k][i] + (0.45 - d) * 0.9
                    if score > bestScore then
                        bestScore = score
                        bestK = k
                    end
                end
                biome[i] = chosen[bestK]
                ::nextBiome::
            end
        end
        print(string.format("[NW] 噪声场竞争：%d 种，步长 %d", nCh, STEP))
    end


    step("完成", 1.0)
    return {
        elev = elev, land = land, flow = flow, biome = biome,
        isLake = isLake, lakeCount = lakeCount,
        rivers = rivers, cities = cities, roads = roads,
        W = W, H = H, sea = sea, landRange = landRange,
    }
end

--- 在已渲染的地形底图上叠加河道 / 道路 / 城镇
--- 河道用 Catmull-Rom 曲线加密：D8 追踪只有 8 个方向，直接逐格画是锯齿折线。
---@param img Image
---@param w table M.generate 的返回值
function M.renderOverlay(img, w)
    local W, H = w.W, w.H
    local function px(x, y, r, g, b)
        if x < 0 or y < 0 or x >= W or y >= H then return end
        img:SetPixel(x, y, Color(r, g, b, 1.0))
    end

    -- 湖泊：2026-11-01 新增。填洼只填小坑，大盆地保留成湖，这里涂成水色
    if w.isLake then
        for i, yes in pairs(w.isLake) do
            if yes then
                local x, y = i % W, i // W
                px(x, y, 58 / 255, 118 / 255, 186 / 255)
            end
        end
    end

    local CAT_STEPS = 6
    for _, entry in ipairs(w.rivers) do
        local pts = entry.pts
        local n = #pts // 2
        local w0 = entry.isMain and 2 or 1
        for seg = 0, n - 2 do
            local p0x = seg > 0 and pts[seg * 2 - 1] or pts[1]
            local p0y = seg > 0 and pts[seg * 2] or pts[2]
            local p1x, p1y = pts[seg * 2 + 1], pts[seg * 2 + 2]
            local p2x, p2y = pts[(seg + 1) * 2 + 1], pts[(seg + 1) * 2 + 2]
            local p3x = (seg + 2 < n) and pts[(seg + 2) * 2 + 1] or p2x
            local p3y = (seg + 2 < n) and pts[(seg + 2) * 2 + 2] or p2y
            for st = 0, CAT_STEPS - 1 do
                local t = st / CAT_STEPS
                local t2, t3 = t * t, t * t * t
                local x = 0.5 * ((2 * p1x) + (-p0x + p2x) * t
                    + (2 * p0x - 5 * p1x + 4 * p2x - p3x) * t2
                    + (-p0x + 3 * p1x - 3 * p2x + p3x) * t3)
                local y = 0.5 * ((2 * p1y) + (-p0y + p2y) * t
                    + (2 * p0y - 5 * p1y + 4 * p2y - p3y) * t2
                    + (-p0y + 3 * p1y - 3 * p2y + p3y) * t3)
                local ix, iy = math.floor(x + 0.5), math.floor(y + 0.5)
                for dd = 0, w0 - 1 do
                    local half = dd // 2
                    px(ix + half, iy, 44 / 255, 108 / 255, 178 / 255)
                    px(ix, iy + half, 44 / 255, 108 / 255, 178 / 255)
                end
            end
        end
    end

    -- 城镇红点：2026-11-20 按用户要求**移除**
    --   （"这个红点儿是什么是城市吗…去掉红点"）。
    --   城镇数据本身仍保留在 w.cities 里，只是不再画进地形底图 ——
    --   将来要做「城镇标记」时应该走独立的矢量图层，而不是烤进底图像素里。
end

return M
