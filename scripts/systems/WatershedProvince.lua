-- 分水岭切省 · 纯 Lua 版（512 分辨率实时可用）
--
-- 移植自 Python 原型 _ext/gen_ring_v2.py：
--   ① fbm 噪声 + 径向衰减 → 陆地掩膜（闭合岛）
--   ② 网格撒种子
--   ③ 距离变换（每种子有独立领地）
--   ④ fbm 噪声（让边界弯曲）
--   ⑤ elev = 0.55×距离 + 0.45×噪声
--   ⑥ 分水岭（桶队列，按 elev 从低到高泛洪）
--   ⑦ 碎块合并 + 连续重编号
--
-- 性能要点：
--   · valueNoise 预计算列映射，内层循环只剩乘加
--   · 分水岭用**桶队列**（O(n)），不用二叉堆（O(n log n)）
--   · 每 16384 次操作让出一次，界面不卡

local M = {}

--- 模板预设（WorldBox 风格：模板定形态，滑杆微调，种子换世界）
---@type table<string, {name:string, main:number, detail:number, extra:number, mainCells:number|nil, falloff:number, mask:string|nil, continents:number|nil, keepOne:boolean|nil, minCompPct:number|nil}>
local TEMPLATES = {
    continent = {
        name = "大陆", main = 5, detail = 2, extra = 1,
        mainCells = 7, continents = 3,            -- 低中频 → 2~4 块明显大陆
        falloff = 0.35,           -- 弱衰减：多块大陆 + 小岛
        minCompPct = 2.0,         -- 小于陆地 2% 的块算碎渣（确保只剩大块）
    },
    archipelago = {
        name = "群岛", main = 26, detail = 7, extra = 5,
        mainCells = 26,           -- 高频 → 碎岛
        falloff = 0.12,           -- 几乎不衰减 → 岛铺满全图
        minCompPct = 0.05,        -- 小岛也算数
    },
    single = {
        name = "单一大陆", main = 3, detail = 2, extra = 1,
        mainCells = 2, continents = 1,            -- 极低频 → 一整块
        falloff = 0.95,
        keepOne = true,           -- 只留最大一块
    },
    ring = {
        name = "环状", main = 6, detail = 3, extra = 2,
        mainCells = 6,
        falloff = 0.95,
        mask = "ring",
        keepOne = true,
    },
    strip = {
        name = "长条", main = 6, detail = 3, extra = 2,
        mainCells = 6,
        falloff = 0.0,
        mask = "strip",
        keepOne = true,
    },
    -- 🔴 2026-12-07：双/三/多大陆 —— 原来 WorldGenPanel 只给"群岛"传 template，
    --   其余全落到默认 continent，选了也长得一样（用户："地图类型好像根本没有用"）。
    --   mainCells 越大 → 特征越碎 → 块数越多。
    dual = {
        name = "双大陆", main = 4, detail = 2, extra = 1,
        mainCells = 4, continents = 2,
        falloff = 0.45,
        minCompPct = 3.0,
    },
    triple = {
        name = "三大陆", main = 5, detail = 2, extra = 1,
        mainCells = 5, continents = 3,
        falloff = 0.30,
        minCompPct = 2.5,
    },
    many = {
        name = "多大陆", main = 9, detail = 3, extra = 2,
        mainCells = 10, continents = 6,
        falloff = 0.15,
        minCompPct = 1.0,
    },
}

M.TEMPLATES = TEMPLATES
-- 模板顺序（面板按这个顺序列）
M.TEMPLATE_ORDER = { "continent", "archipelago", "single", "dual", "triple", "many", "ring", "strip" }



local function smoothstep(a, b, x)
    if x <= a then return 0.0 end
    if x >= b then return 1.0 end
    local t = (x - a) / (b - a)
    return t * t * (3 - 2 * t)
end

--- 分位数（抽样排序，避免全量排序）
local function approxQuantile(arr, n, q)
    local step = math.max(1, math.floor(n / 60000))
    local tmp = {}
    local k = 0
    for i = 0, n - 1, step do
        k = k + 1
        tmp[k] = arr[i]
    end
    if k == 0 then return 0 end
    table.sort(tmp)
    local idx = math.floor(q * (k - 1)) + 1
    if idx < 1 then idx = 1 end
    if idx > k then idx = k end
    return tmp[idx]
end

--- 确定性 RNG（不污染全局 math.random 状态）
---   ⚠️ 原来这里用 math.randomseed(seed) + math.random()，会**重置全局随机数**，
---   导致后续所有 math.random 都返回同一个序列 —— 用户反馈"连点两次生成省份
---   种子总是同一个 7667248"就是这个原因。
---@param seed number
---@return fun(): number
local function makeRng(seed)
    local s = math.floor(math.abs(tonumber(seed) or 1)) % 2147483647
    if s <= 0 then s = 1 end
    return function()
        -- 线性同余（Park–Miller）：确定性、无全局副作用
        s = (s * 16807) % 2147483647
        return s / 2147483647
    end
end

--- 值噪声（smoothstep 双线性插值）
--- 预计算每个 x 的 x0/x1/tx，内层只做乘加
local function valueNoise(w, h, cells, seed)
    local gw = math.max(2, cells)
    local gh = math.max(2, math.floor(cells * h / w))

    -- 格点随机值（用独立 RNG，不动全局状态）
    local rnd = makeRng(seed)
    local g = {}
    for i = 0, gw * gh - 1 do g[i] = rnd() end

    -- 列映射预计算
    local x0t, x1t, txt = {}, {}, {}
    local sx = gw / w
    for x = 0, w - 1 do
        local fx = x * sx
        local x0 = math.floor(fx)
        local tx = fx - x0
        tx = tx * tx * (3 - 2 * tx)
        x0t[x] = x0
        x1t[x] = math.min(x0 + 1, gw - 1)
        txt[x] = tx
    end

    local out = {}
    local sy = gh / h
    for y = 0, h - 1 do
        local fy = y * sy
        local y0 = math.floor(fy)
        local ty = fy - y0
        ty = ty * ty * (3 - 2 * ty)
        local y1 = math.min(y0 + 1, gh - 1)
        local r0 = y0 * gw
        local r1 = y1 * gw
        local base = y * w
        for x = 0, w - 1 do
            local a0, a1 = x0t[x], x1t[x]
            local tx = txt[x]
            local g00, g01 = g[r0 + a0], g[r0 + a1]
            local g10, g11 = g[r1 + a0], g[r1 + a1]
            local a = g00 + (g01 - g00) * tx
            local b = g10 + (g11 - g10) * tx
            out[base + x] = a + (b - a) * ty
        end
        if y % 256 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    return out
end

--- 多倍频分形噪声
local function fbm(w, h, cells, seed, oct)
    oct = oct or 4
    local n = w * h
    local out = {}
    for i = 0, n - 1 do out[i] = 0 end

    local amp, norm, c = 1.0, 0.0, cells
    for o = 1, oct do
        local layer = valueNoise(w, h, c, seed + (o - 1) * 7919)
        for i = 0, n - 1 do out[i] = out[i] + amp * layer[i] end
        norm = norm + amp
        amp = amp * 0.5
        c = c * 2
        if coroutine.isyieldable() then coroutine.yield() end
    end

    local inv = 1.0 / norm
    for i = 0, n - 1 do out[i] = out[i] * inv end
    return out
end

--- 距离变换（chamfer 3-4 两趟，近似欧氏，误差 < 6%）
local function chamfer(marker, W, H)
    local INF = 1e9
    local D1, D2 = 1.0, 1.41421356
    local n = W * H
    local d = {}
    for i = 0, n - 1 do
        d[i] = marker[i] > 0 and 0.0 or INF
    end

    -- 前向（左上 → 右下）
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            local v = d[i]
            if v > 0 then
                if x > 0 then
                    local c = d[i - 1] + D1
                    if c < v then v = c end
                end
                if y > 0 then
                    local c = d[i - W] + D1
                    if c < v then v = c end
                    if x > 0 then
                        c = d[i - W - 1] + D2
                        if c < v then v = c end
                    end
                    if x + 1 < W then
                        c = d[i - W + 1] + D2
                        if c < v then v = c end
                    end
                end
                d[i] = v
            end
        end
        if y % 256 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    -- 后向（右下 → 左上）
    for y = H - 1, 0, -1 do
        local base = y * W
        for x = W - 1, 0, -1 do
            local i = base + x
            local v = d[i]
            if v > 0 then
                if x + 1 < W then
                    local c = d[i + 1] + D1
                    if c < v then v = c end
                end
                if y + 1 < H then
                    local c = d[i + W] + D1
                    if c < v then v = c end
                    if x + 1 < W then
                        c = d[i + W + 1] + D2
                        if c < v then v = c end
                    end
                    if x > 0 then
                        c = d[i + W - 1] + D2
                        if c < v then v = c end
                    end
                end
                d[i] = v
            end
        end
        if y % 256 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    return d
end

--- 分水岭（桶队列：先淹低处，再淹高处）
--- elev 已归一化到 0..1，用 NB 个桶代替优先队列
local function watershedBuckets(elev, marker, mask, W, H, NB)
    local n = W * H
    local labels = {}
    for i = 0, n - 1 do labels[i] = 0 end

    local buckets = {}
    for b = 1, NB do buckets[b] = {} end

    local function bidx(v)
        local b = math.floor(v * (NB - 1)) + 1
        if b < 1 then b = 1 elseif b > NB then b = NB end
        return b
    end

    -- 种子入桶
    local seedCount = 0
    for i = 0, n - 1 do
        local m = marker[i]
        if m > 0 then
            labels[i] = m
            local t = buckets[bidx(elev[i])]
            t[#t + 1] = i
            seedCount = seedCount + 1
        end
    end

    local dy = { -1, 1, 0, 0, -1, -1, 1, 1 }
    local dx = { 0, 0, -1, 1, -1, 1, -1, 1 }

    local processed = 0
    for b = 1, NB do
        local cur = buckets[b]
        local head = 1
        while head <= #cur do
            local i = cur[head]
            head = head + 1
            local lab = labels[i]
            local y = i // W
            local x = i % W
            for k = 1, 8 do
                local ny, nx = y + dy[k], x + dx[k]
                if ny >= 0 and nx >= 0 and ny < H and nx < W then
                    local j = ny * W + nx
                    if mask[j] and labels[j] == 0 then
                        labels[j] = lab
                        local nb = bidx(elev[j])
                        if nb < b then nb = b end
                        local t = buckets[nb]
                        t[#t + 1] = j
                    end
                end
            end
            processed = processed + 1
            if processed % 16384 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
    end

    return labels, seedCount
end

--- 只保留最大连通块（4 邻域）
local function keepLargestComponent(land, W, H)
    local n = W * H
    local comp, best, bestSize, cc = {}, 0, 0, 0
    for i = 0, n - 1 do
        if land[i] and not comp[i] then
            cc = cc + 1
            local q, head, size = { i }, 1, 0
            comp[i] = cc
            while head <= #q do
                local ci = q[head]
                head = head + 1
                size = size + 1
                local cy = ci // W
                local cx = ci - cy * W
                if cx > 0 then
                    local m = ci - 1
                    if land[m] and not comp[m] then comp[m] = cc; q[#q + 1] = m end
                end
                if cx + 1 < W then
                    local m = ci + 1
                    if land[m] and not comp[m] then comp[m] = cc; q[#q + 1] = m end
                end
                if cy > 0 then
                    local m = ci - W
                    if land[m] and not comp[m] then comp[m] = cc; q[#q + 1] = m end
                end
                if cy + 1 < H then
                    local m = ci + W
                    if land[m] and not comp[m] then comp[m] = cc; q[#q + 1] = m end
                end
            end
            if size > bestSize then
                bestSize, best = size, cc
            end
            if cc % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
    end
    if cc > 1 then
        for i = 0, n - 1 do
            if land[i] and comp[i] ~= best then land[i] = false end
        end
    end
    return bestSize
end

--- 填洞（内部不与边界连通的水）
--- 去掉小于 minArea 的连通块（保留所有够大的，不像 keepLargest 只留一块）
---@param land table 扁平布尔（就地修改）
---@param W number
---@param H number
---@param minArea number 小于这个像素数的陆地块会被删掉
---@return number removed 删掉的格数
---@return number kept 保留的块数
local function removeTinyComponents(land, W, H, minArea, protect)
    local n = W * H
    local comp, cc = {}, 0
    local sizes = {}
    local members = {}

    for i = 0, n - 1 do
        if land[i] and not comp[i] then
            cc = cc + 1
            local q, head, size = { i }, 1, 0
            local mem = {}
            comp[i] = cc
            while head <= #q do
                local ci = q[head]
                head = head + 1
                size = size + 1
                mem[#mem + 1] = ci
                local cy = ci // W
                local cx = ci - cy * W
                if cx > 0 then
                    local m = ci - 1
                    if land[m] and not comp[m] then comp[m] = cc; q[#q + 1] = m end
                end
                if cx + 1 < W then
                    local m = ci + 1
                    if land[m] and not comp[m] then comp[m] = cc; q[#q + 1] = m end
                end
                if cy > 0 then
                    local m = ci - W
                    if land[m] and not comp[m] then comp[m] = cc; q[#q + 1] = m end
                end
                if cy + 1 < H then
                    local m = ci + W
                    if land[m] and not comp[m] then comp[m] = cc; q[#q + 1] = m end
                end
            end
            sizes[cc] = size
            members[cc] = mem
            if cc % 16 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
    end

    local removed, kept = 0, 0
    for c = 1, cc do
        -- protect：每块大陆的主体块即使小于 minArea 也保留
        local isProtected = false
        if protect then
            local mem = members[c]
            if mem then
                for _, gi in ipairs(mem) do
                    if protect[gi] then isProtected = true; break end
                end
            end
        end
        if sizes[c] >= minArea or isProtected then
            kept = kept + 1
        else
            for _, i in ipairs(members[c]) do
                land[i] = false
                removed = removed + 1
            end
        end
    end
    return removed, kept
end

local function fillHoles(land, W, H)
    local n = W * H
    local outside = {}
    local q, head = {}, 1
    for x = 0, W - 1 do
        if not land[x] then outside[x] = true; q[#q + 1] = x end
        local j = (H - 1) * W + x
        if not land[j] then outside[j] = true; q[#q + 1] = j end
    end
    for y = 0, H - 1 do
        local i = y * W
        if not land[i] then outside[i] = true; q[#q + 1] = i end
        local j = i + W - 1
        if not land[j] then outside[j] = true; q[#q + 1] = j end
    end
    while head <= #q do
        local ci = q[head]
        head = head + 1
        local cy = ci // W
        local cx = ci - cy * W
        if cx > 0 then
            local m = ci - 1
            if not land[m] and not outside[m] then outside[m] = true; q[#q + 1] = m end
        end
        if cx + 1 < W then
            local m = ci + 1
            if not land[m] and not outside[m] then outside[m] = true; q[#q + 1] = m end
        end
        if cy > 0 then
            local m = ci - W
            if not land[m] and not outside[m] then outside[m] = true; q[#q + 1] = m end
        end
        if cy + 1 < H then
            local m = ci + W
            if not land[m] and not outside[m] then outside[m] = true; q[#q + 1] = m end
        end
    end
    local filled = 0
    for i = 0, n - 1 do
        if not land[i] and not outside[i] then
            land[i] = true
            filled = filled + 1
        end
    end
    return filled
end


--- 只做切省（陆地和可选高程已由外部提供）
---@param W number
---@param H number
---@param seed number
---@param opts table
---@param landIn table 扁平布尔（会被就地修改：填洞）
---@param elevIn table|nil 扁平高程（nil → 用距离变换 + 噪声的组合）
---@param report fun(stage:string, frac:number)
---@param tAll number 起始时钟
---@return table labels, table land, number nxt
function M._cutOnly(W, H, seed, opts, landIn, elevIn, report, tAll)
    local n = W * H
    local NTARGET = math.max(8, math.min(400, tonumber(opts.targetProvinces) or 60))
    local NB = tonumber(opts.buckets) or 1024

    local land = landIn
    local t0 = os.clock()
    -- 填洞 + 保连通块（外部陆地可能带小洞）
    fillHoles(land, W, H)
    local dtLand = os.clock() - t0
    -- ② 网格撒种子
    -- 🔴 2026-11-28：步长必须按**陆地面积**算，不是全图面积 ——
    --   陆地只占 38% 时按全图算会让种子数只有目标的 1/3。
    local t1 = os.clock()
    local landArea = 0
    for i = 0, n - 1 do if land[i] then landArea = landArea + 1 end end
    local step = math.max(3, math.floor(math.sqrt(landArea / NTARGET)))
    print(string.format("[WSP] 陆地 %d 格，步长 %d", landArea, step))
    local marker = {}
    for i = 0, n - 1 do marker[i] = 0 end
    local mid = 0
    -- 🔴 2026-12-02（用户："换种子用随机数，重新生成省份"）：
    --   撒种位置加**种子扰动**。原来每格固定取 (half + k*step)，
    --   换种子只改高程噪声、不改种子位置 → 距离场主导下省界几乎不变
    --   （实测两次不同种子截图差异 0 像素）。
    --   现在每个格点在自己的 step×step 单元内随机偏移，换种子 = 换一套种子布局。
    local rnd = makeRng(seed)
    for y0 = 0, H - 1, step do
        for x0 = 0, W - 1, step do
            local y = y0 + math.floor(rnd() * step)
            local x = x0 + math.floor(rnd() * step)
            if y >= H then y = H - 1 end
            if x >= W then x = W - 1 end
            if land[y * W + x] then
                mid = mid + 1
                marker[y * W + x] = mid
            end
        end
    end
    local dtSeed = os.clock() - t1

    -- ②b 补齐漏种连通块
    --   撒种是网格取样：格点间距 step，包围盒比 step 还小的岛可能一个格点都不落上，
    --   整座岛就没有省（渲染时 LUT 查不到 → 退回荒地米黄）。
    --   制图师 political.ts 也做这件事（order 循环里给每个连通块至少一个种子）。
    --   做法：扫出所有陆地连通块，对一点种子都没有的块，取「离水最远」的点补种。
    do
        local landComp, compCells = {}, nil
        local fixed, fixedArea = 0, 0
        for i = 0, n - 1 do
            if land[i] and marker[i] == 0 and not landComp[i] then
                -- 从这点泛洪，收集整个连通块
                compCells = { i }
                landComp[i] = true
                local head = 1
                local hasSeed = false
                while head <= #compCells do
                    local c = compCells[head]
                    head = head + 1
                    if marker[c] > 0 then hasSeed = true end
                    local y, x = c // W, c % W
                    if x > 0 and land[c - 1] and not landComp[c - 1] then
                        landComp[c - 1] = true; compCells[#compCells + 1] = c - 1
                    end
                    if x + 1 < W and land[c + 1] and not landComp[c + 1] then
                        landComp[c + 1] = true; compCells[#compCells + 1] = c + 1
                    end
                    if y > 0 and land[c - W] and not landComp[c - W] then
                        landComp[c - W] = true; compCells[#compCells + 1] = c - W
                    end
                    if y + 1 < H and land[c + W] and not landComp[c + W] then
                        landComp[c + W] = true; compCells[#compCells + 1] = c + W
                    end
                end
                if not hasSeed and #compCells > 0 then
                    -- 连通块内做一次局部 chamfer，取最深处补种
                    local cw, ch = W, H
                    local cd = {}
                    for _, c in ipairs(compCells) do cd[c] = 1e9 end
                    -- 边界格（4 邻域有海的）距离 = 1
                    for _, c in ipairs(compCells) do
                        local y, x = c // W, c % W
                        if not (x > 0 and land[c - 1]) or not (x + 1 < W and land[c + 1])
                            or not (y > 0 and land[c - W]) or not (y + 1 < H and land[c + W]) then
                            cd[c] = 1.0
                        end
                    end
                    -- 两趟 chamfer（3-4 距离）
                    for k = 1, #compCells do
                        local c = compCells[k]
                        local y, x = c // W, c % W
                        local v = cd[c]
                        if x > 0 and cd[c - 1] and cd[c - 1] + 1 < v then v = cd[c - 1] + 1 end
                        if y > 0 and cd[c - W] and cd[c - W] + 1 < v then v = cd[c - W] + 1 end
                        if x > 0 and y > 0 and cd[c - W - 1] and cd[c - W - 1] + 1.414 < v then
                            v = cd[c - W - 1] + 1.414
                        end
                        if x + 1 < W and y > 0 and cd[c - W + 1] and cd[c - W + 1] + 1.414 < v then
                            v = cd[c - W + 1] + 1.414
                        end
                        cd[c] = v
                    end
                    for k = #compCells, 1, -1 do
                        local c = compCells[k]
                        local y, x = c // W, c % W
                        local v = cd[c]
                        if x + 1 < W and cd[c + 1] and cd[c + 1] + 1 < v then v = cd[c + 1] + 1 end
                        if y + 1 < H and cd[c + W] and cd[c + W] + 1 < v then v = cd[c + W] + 1 end
                        if x + 1 < W and y + 1 < H and cd[c + W + 1] and cd[c + W + 1] + 1.414 < v then
                            v = cd[c + W + 1] + 1.414
                        end
                        if x > 0 and y + 1 < H and cd[c + W - 1] and cd[c + W - 1] + 1.414 < v then
                            v = cd[c + W - 1] + 1.414
                        end
                        cd[c] = v
                    end
                    local best, bv = compCells[1], -1
                    for k = 1, #compCells do
                        local c = compCells[k]
                        if cd[c] > bv then bv, best = cd[c], c end
                    end
                    mid = mid + 1
                    marker[best] = mid
                    fixed = fixed + 1
                    fixedArea = fixedArea + #compCells
                end
            end
            if i % 262144 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
        _ = compCells
        if fixed > 0 then
            print(string.format("[WSP] 补齐漏种连通块 %d 块 / %d 格", fixed, fixedArea))
        end
    end

    -- ③ 距离变换
    local t2 = os.clock()
    report("距离场", 0.45)
    local dist = chamfer(marker, W, H)
    local dmax = 1e-6
    for i = 0, n - 1 do
        local v = dist[i]
        if v > dmax then dmax = v end
    end
    local invD = 1.0 / dmax
    local dtDist = os.clock() - t2

    -- ④ 高程：外部高程优先（制图师），否则用噪声
    local t3 = os.clock()
    local elev = {}
    if elevIn then
        -- 🔴 2026-11-28：用制图师的高程 → 省界会沿真实山脊/河谷
        local emn, emx = 1e9, -1e9
        for i = 0, n - 1 do
            local v = elevIn[i] or 0
            if v < emn then emn = v end
            if v > emx then emx = v end
        end
        local invE = 1.0 / math.max(emx - emn, 1e-9)
        -- 混合：制图师高程（主导，让省界沿山脊）+ 距离变换（保证每个种子有地盘）
        for i = 0, n - 1 do
            local h = ((elevIn[i] or 0) - emn) * invE
            elev[i] = 0.45 * dist[i] * invD + 0.55 * h
        end
        print("[WSP] 使用制图师高程切省（省界沿山脊/河谷）")
    else
        local elevCells = tonumber(opts.elevCells) or math.max(10, math.floor(W / step * 3.0))
        report("高程噪声", 0.6)
        local noiseT = fbm(W, H, elevCells, seed + 501, 4)
        local nmn, nmx = 1e9, -1e9
        for i = 0, n - 1 do
            local v = noiseT[i]
            if v < nmn then nmn = v end
            if v > nmx then nmx = v end
        end
        local invN = 1.0 / math.max(nmx - nmn, 1e-9)
        for i = 0, n - 1 do
            elev[i] = 0.55 * dist[i] * invD + 0.45 * ((noiseT[i] - nmn) * invN)
        end
        noiseT = nil
    end
    dist = nil
    local dtElev = os.clock() - t3

    -- ⑥ 分水岭
    local t4 = os.clock()
    report("分水岭", 0.75)
    local labels, seedCount = watershedBuckets(elev, marker, land, W, H, NB)
    elev, marker = nil, nil
    local dtWs = os.clock() - t4

    -- ⑦ 碎块合并
    local t5 = os.clock()
    local cellList, cnt = {}, {}
    for i = 0, n - 1 do
        local id = labels[i]
        if id > 0 then
            local t = cellList[id]
            if not t then
                t = {}
                cellList[id] = t
            end
            t[#t + 1] = i
            cnt[id] = (cnt[id] or 0) + 1
        end
    end

    report("碎块合并", 0.9)
    local areas = {}
    for _, c in pairs(cnt) do areas[#areas + 1] = c end
    table.sort(areas)
    local median = areas[math.floor(#areas / 2) + 1] or 100
    local minArea = math.max(30, math.floor(median * 0.12))

    local dy4 = { -1, 1, 0, 0 }
    local dx4 = { 0, 0, -1, 1 }
    for _round = 1, 6 do
        local changed = false
        for id, c in pairs(cnt) do
            if c > 0 and c < minArea and cellList[id] then
                -- 找一个接触面最大的邻居
                local nbCnt = {}
                for _, i in ipairs(cellList[id]) do
                    local y = i // W
                    local x = i % W
                    for k = 1, 4 do
                        local ny, nx = y + dy4[k], x + dx4[k]
                        if ny >= 0 and nx >= 0 and ny < H and nx < W then
                            local oid = labels[ny * W + nx]
                            if oid > 0 and oid ~= id then
                                nbCnt[oid] = (nbCnt[oid] or 0) + 1
                            end
                        end
                    end
                end
                local best, bestC = 0, 0
                for oid, oc in pairs(nbCnt) do
                    if oc > bestC and (cnt[oid] or 0) >= minArea then
                        best, bestC = oid, oc
                    end
                end
                if best == 0 then
                    -- 没有大邻居，选接触最多的
                    for oid, oc in pairs(nbCnt) do
                        if oc > bestC then best, bestC = oid, oc end
                    end
                end
                if best > 0 then
                    for _, i in ipairs(cellList[id]) do
                        labels[i] = best
                    end
                    cnt[best] = (cnt[best] or 0) + c
                    cnt[id] = 0
                    cellList[best] = cellList[best] or {}
                    for _, i in ipairs(cellList[id]) do
                        cellList[best][#cellList[best] + 1] = i
                    end
                    cellList[id] = nil
                    changed = true
                end
            end
            if coroutine.isyieldable() then coroutine.yield() end
        end
        if not changed then break end
    end
    local dtMerge = os.clock() - t5

    -- ⑧ 连续重编号
    local used, maxId = {}, 0
    for i = 0, n - 1 do
        local id = labels[i]
        if id > 0 then
            used[id] = true
            if id > maxId then maxId = id end
        end
    end
    local remap, nxt = {}, 0
    for id = 1, maxId do
        if used[id] then
            nxt = nxt + 1
            remap[id] = nxt
        end
    end
    if nxt ~= maxId then
        for i = 0, n - 1 do
            local id = labels[i]
            if id > 0 then labels[i] = remap[id] or 0 end
        end
    end

    print(string.format(
        "[WSP] %dx%d 目标%d → 种子%d 省%d | 总 %.0fms (陆%.0f 种%.0f 距%.0f 噪%.0f 水%.0f 并%.0f)",
        W, H, NTARGET, seedCount, nxt, (os.clock() - tAll) * 1000,
        dtLand * 1000, dtSeed * 1000, dtDist * 1000, dtElev * 1000, dtWs * 1000, dtMerge * 1000))

    return labels, land, nxt
end

-- ============================================================================
-- 瓣方案（2026-12-07）
--
-- 移植自《山河沙盘》的大陆形状生成（读它的混淆代码逐行还原）：
--   · 按 K 块大陆分配面积份额（第一块占 44~52%，其余按随机权重分）
--   · 每块大陆由 1~3 个椭圆「瓣」组成（让大陆不是圆的）
--   · 大陆之间做碰撞检测，保证**互不重叠**
--   · 最后叠加分形噪声让海岸线有细节
--
-- 为什么需要：原来的分水岭用"噪声频率"间接控制大陆数量 ——
--   选「三大陆」可能出 2 块也可能出 5 块。瓣方案能**精确控制 K 块**。
-- ============================================================================

--- 简单确定性随机数（不污染全局 math.random）
local function lobeRng(seed)
    local s = math.floor(math.abs(tonumber(seed) or 1)) % 2147483647
    if s <= 0 then s = 1 end
    return function(a, b)
        s = (s * 16807) % 2147483647
        local r = s / 2147483647
        if a and b then return a + r * (b - a) end
        return r
    end
end

--- 生成大陆瓣场（值越高越像陆地中心）
---@param W number
---@param H number
---@param seed number
---@param K number 大陆块数（0 或 1 = 一整块）
---@param landRatio number 陆地占比
---@return table field 扁平高度场 0~1
local function buildLobeField(W, H, seed, K, landRatio)
    K = math.max(1, math.floor(K or 1))
    local rnd = lobeRng(seed)
    local n = W * H

    -- ① 面积份额：第一块最大，其余按随机权重
    local shares
    if K == 1 then
        shares = { 1.0 }
    else
        local mainShare
        if K == 2 then
            mainShare = rnd(0.55, 0.62)
        elseif K == 3 then
            -- 🔴 2026-12-07：K=3 时主块限制在 40%~46%。
            --   原来 44%~52% 加上 1.18×AREA_FIX 放大后，主块半径覆盖大半个图，
            --   另外两块放不下 → 全被并进去（实测 K=3 只有 1 块）。
            mainShare = rnd(0.40, 0.46)
        else
            mainShare = math.max(0.22, rnd(0.34, 0.42) - (K - 3) * 0.02)
        end
        local rest = {}
        local restSum = 0
        for _ = 1, K - 1 do
            -- K 大时收窄权重差：否则最小的一块只有主块的 1/5 半径，
            -- 分位截断后直接消失（实测 K=6 只出 5 块）
            local w = (K >= 5) and rnd(0.7, 1.3) or rnd(0.45, 1.4)
            rest[#rest + 1] = w
            restSum = restSum + w
        end
        table.sort(rest, function(a, b) return a > b end)
        shares = { mainShare }
        for _, w in ipairs(rest) do
            shares[#shares + 1] = (1.0 - mainShare) * w / restSum
        end
    end

    -- ② 每块大陆：半径 + 中心位置（互不重叠）
    --   🔴 2026-12-07：半径改为**按瓣的实际形状反推**，不再假设"瓣 = 半径 r 的圆"。
    --   旧公式 (sqrt(份额×陆地面积/π)×1.18/0.54) 完全不可控：K=1 时瓣区
    --   只有 21.8%、K=2 时 81.3%，K=3 主块 r=85、extR=135 而地图才 192 宽
    --   → 主块盖满全图，另外两块无处可放，三块并成一块。
    --   新做法：
    --     1. 先随机出瓣的相对形状系数 fa/fb（不含 r）
    --     2. 按 Σ(fa×fb) 算这块大陆的真实椭圆面积 → 反推 r
    --     3. r 超过地图上限时**放大瓣**而不是压 r —— 压 r 会让瓣场盖不住目标陆地
    local landArea = math.max(1, landRatio * n)
    -- 瓣场（h>0 的椭圆区）总面积 = 陆地目标 × 覆盖余量。
    --
    -- 🔴 2026-12-07：**覆盖余量必须随 K 减小**，否则椭圆总面积超过地图面积
    --   必然放不下。实测：倍率 2.5 时 K=6 六块椭圆面积和 72493，而
    --   192×192 图只有 36864 —— 放置循环永远失败，每轮缩 3~7%，
    --   最后所有大陆都缩到小于配额（陆地率 24~30%，块数 4~6 抖动）。
    --
    --   覆盖余量的物理意义：分位/配额只取瓣场中"偏高"的一部分，
    --   余量越大，取到的陆地越集中在瓣心、海岸越平缓。
    --   地图只剩这么大，K 越大单块越小，余量自然要降。
    --   经验值：K=1 给 1.35（瓣场略大于陆地，留海岸缓冲）；
    --   多块时从 2.2 开始，按 1/K 递减到 1.35（K=6）。
    local coverFactor
    if K == 1 then
        coverFactor = 1.35
    else
        -- K=2:2.20, K=3:2.07, K=4:1.94, K=5:1.81, K=6:1.68
        coverFactor = math.max(1.68, 2.2 - (K - 2) * 0.13)
    end
    local fieldArea = landArea * coverFactor
    local maxR = math.min(W, H) * 0.5
    local rLimit = maxR * 0.85
    local sumSqrt = 0
    for k = 1, K do sumSqrt = sumSqrt + math.sqrt(shares[k]) end
    local continents = {}
    for k = 1, K do
        local shareR = math.sqrt(shares[k]) / sumSqrt
        local targetArea = fieldArea * shareR
        -- 每个大陆 1~3 个瓣
        local nLobe = math.min(3, 1 + math.floor(rnd() * 3))
        local lobes = {}
        local shapeArea = 0
        for j = 1, nLobe do
            local ang = (j - 1) * math.pi * 2 / nLobe + rnd(-0.5, 0.5)
            -- 偏移决定不规则度：太大瓣会脱节成碎片（实测 0.35~0.85 时
            -- K=2 多出两块 400/300 格的孤岛），0.18~0.55 既连片又不圆
            --   单瓣时不给偏移，否则整块大陆会偏到地图外
            local off = (nLobe > 1) and rnd(0.18, 0.55) or 0
            -- 单块大陆用更胖的瓣（否则瘦长椭圆盖不满陆地面积）
            local fa, fb
            if K == 1 then
                fa = rnd(0.75, 1.05)
                fb = rnd(0.55, 0.85)
            else
                -- a/b 差异拉大 → 长条/不规则，而不是圆
                fa = rnd(0.40, 0.95)
                fb = rnd(0.25, 0.75)
            end
            lobes[#lobes + 1] = {
                ang = ang, off = off, fa = fa, fb = fb,
                rot = rnd(0, math.pi),
                amp = 0,
            }
            shapeArea = shapeArea + fa * fb
        end
        -- 多瓣会互相重叠，按经验系数折算有效面积
        local overlapK = (nLobe > 1) and 0.80 or 1.0
        local r = math.sqrt(targetArea / (math.pi * shapeArea * overlapK))
        local inflate = 1.0
        if r > rLimit then
            inflate = r / rLimit
            r = rLimit
        end
        for _, lb in ipairs(lobes) do
            lb.ox = math.cos(lb.ang) * lb.off * r
            lb.oy = math.sin(lb.ang) * lb.off * r
            lb.a = r * lb.fa * inflate
            lb.b = r * lb.fb * inflate
            lb.amp = r * rnd(0.7, 1.1)
            lb.ang, lb.off, lb.fa, lb.fb = nil, nil, nil, nil
        end
        -- 实际延伸半径：瓣向外偏 + 椭圆半径的最大值（碰撞检测要用它）
        local extR = r
        for _, lb in ipairs(lobes) do
            local reach = math.sqrt(lb.ox * lb.ox + lb.oy * lb.oy)
                + math.max(lb.a, lb.b)
            if reach > extR then extR = reach end
        end
        continents[#continents + 1] = {
            r = r, r0 = r, extR = extR, lobes = lobes, share = shares[k],
            cx = nil, cy = nil, placed = false,
        }
    end

    -- ③ 摆放：尝试 12 轮，每轮 300 次随机位置，半径逐步缩小
    local placed = {}
    for ci, cont in ipairs(continents) do
        local shrink = 0.92
        local ok = false
        for _ = 1, 12 do
            if ok then break end
            for _ = 1, 300 do
                local r = cont.r
                local margin = r + W * 0.04
                local cx = rnd(margin, W - margin)
                local cy = (ci == 1)
                    and rnd(H * 0.26, H * 0.46)          -- 第一块偏上
                    or rnd(margin, H - margin)
                local fit = true
                for _, p in ipairs(placed) do
                    -- 🔴 2026-12-07：碰撞按「核心」0.85 × r0 判。
                    --   0.70 太松（K=6 粘成 3 块），1.02 太紧（放不下、缩成配额
                    --   填不满），0.85 是实测的平衡点：椭圆外延可以少量重叠，
                    --   交叠带被 MERGE_GAP 挖成谷，陆地仍各自独立。
                    local pr = (p.r0 or p.r or 1) * 0.85
                    local cr = (cont.r0 or cont.r or 1) * 0.85
                    local warpPad = W * 0.03 * 2.0
                    if math.sqrt((p.cx - cx) ^ 2 + (p.cy - cy) ^ 2)
                        < (pr + cr) * shrink + warpPad + W * 0.02 then
                        fit = false
                        break
                    end
                end
                if fit then
                    cont.cx, cont.cy = cx, cy
                    ok = true
                    break
                end
            end
            if not ok then
                -- 缩小半径重试（extR 与瓣同步缩）
                cont.r = cont.r * 0.93
                if cont.extR then cont.extR = cont.extR * 0.93 end
                for _, lb in ipairs(cont.lobes) do
                    lb.a = lb.a * 0.93
                    lb.b = lb.b * 0.93
                    lb.amp = lb.amp * 0.93
                end
                shrink = shrink * 0.96
            end
        end
        if not ok then
            -- 🔴 2026-12-07：兜底也要避开已放置的大陆 ——
            --   原来随便放，实测 K=3 时三块全挤在 (100,60) 附近并成一块。
            --   这里做 200 次「尽量远离已有中心」的尝试。
            local bestCx, bestCy, bestD = W * 0.5, H * 0.5, -1
            for _ = 1, 200 do
                local tx = rnd(W * 0.15, W * 0.85)
                local ty = rnd(H * 0.15, H * 0.85)
                local minD = 1e9
                for _, p2 in ipairs(placed) do
                    local d = math.sqrt((p2.cx - tx) ^ 2 + (p2.cy - ty) ^ 2)
                    if d < minD then minD = d end
                end
                if minD > bestD then
                    bestD = minD
                    bestCx, bestCy = tx, ty
                end
            end
            cont.cx, cont.cy = bestCx, bestCy
        end
        placed[#placed + 1] = cont
    end

    -- ④ 铺场：每个瓣按椭圆衰减叠加
    --
    -- 🔴 2026-12-07：**加了域扭曲（domain warp）** —— 这是山河沙盘的关键一步。
    --   它的做法（读混淆代码还原）：
    --     warpX[p] = x + 0.07*S * fbm(x/S*0.07, y/S*0.07, 4)
    --     warpY[p] = y + 0.07*S * fbm(x/S*0.07 + 7.3, y/S*0.07 + 1.9, 4)
    --   然后**在扭曲后的坐标上**算椭圆距离。
    --   少了这一步，多个椭圆瓣叠出来就是圆的（用户："怎么长这样"）。
    local field = {}
    for i = 0, n - 1 do field[i] = -0.8 end

    -- 扭曲参数：0.07 倍地图尺寸的偏移量
    local warpAmp = W * 0.024
    local warpScale = W * 0.07
    local wr = lobeRng(seed + 4242)

    -- 预计算扭曲场（粗网格 + **平滑插值**）
    --   ⚠️ 不能用白噪声：那会让扭曲变成高频碎块，形状反而更难看。
    --   用「粗网格随机值 + 余弦插值」近似 value noise（平滑）。
    local WCS = math.max(12, math.floor(W / 16))
    local gw = math.floor(W / WCS) + 2
    local gh = math.floor(H / WCS) + 2
    local warpX = {}
    local warpY = {}
    for gy = 0, gh - 1 do
        for gx = 0, gw - 1 do
            warpX[gy * gw + gx] = (wr() - 0.5) * 2.0
            warpY[gy * gw + gx] = (wr() - 0.5) * 2.0
        end
    end
    -- 余弦平滑（比线性插值更自然）
    local function smoothstep01(t)
        return t * t * (3 - 2 * t)
    end
    -- 双线性插值取值
    local function warpAt(px, py)
        local fx = px / WCS
        local fy = py / WCS
        local x0 = math.floor(fx)
        local y0 = math.floor(fy)
        local tx = smoothstep01(fx - x0)
        local ty = smoothstep01(fy - y0)
        if x0 < 0 then x0 = 0 end
        if x0 >= gw - 1 then x0 = gw - 2 end
        if y0 < 0 then y0 = 0 end
        if y0 >= gh - 1 then y0 = gh - 2 end
        local i00 = y0 * gw + x0
        local i10 = i00 + 1
        local i01 = i00 + gw
        local i11 = i01 + 1
        local ax = warpX[i00] * (1 - tx) + warpX[i10] * tx
        local bx = warpX[i01] * (1 - tx) + warpX[i11] * tx
        local ay = warpY[i00] * (1 - tx) + warpY[i10] * tx
        local by = warpY[i01] * (1 - tx) + warpY[i11] * tx
        return ax * (1 - ty) + bx * ty,
               ay * (1 - ty) + by * ty
    end

    -- 🔴 2026-12-07：另记一张「归属图」——每个像素属于哪块大陆。
    --   只用全局高度场取分位会让小大陆整块落选（大块的瓣心 1.0，
    --   小块的瓣心被 overlap 压到 0.3，全局阈值一卡就整块消失；
    --   实测 K=6 在部分种子只剩 3~4 块）。归属图让每块大陆独立按份额配额。
    local owner = {}
    -- 🔴 2026-12-07：**两遍写入**，让交叠的大陆之间形成谷地。
    --   一遍取最大值 max(h) 时，两块大陆的椭圆交叠处场值同样很高 →
    --   阈值截断后形成"桥"，多块粘成一块（实测 K=6 部分种子只剩 5 块）。
    --   现在先存每块大陆**各自的瓣场**（sum[ci][i] 取该大陆的瓣最大值），
    --   再取 top1=最大、top2=次大两块大陆的瓣场；最终
    --     field = top1 - top2 * MERGE_GAP   （MERGE_GAP = 0.55）
    --   深陆（只有一块大陆覆盖）top2≈0，场值不受影响；
    --   交叠带 top1≈top2 → 场值落到 0.45·top1 的谷底，成为海峡。
    local contField = {}
    for ci = 1, #continents do
        contField[ci] = {}
    end
    for i = 0, n - 1 do owner[i] = 0 end
    for ci, cont in ipairs(continents) do
        local cf = contField[ci]
        for _, lb in ipairs(cont.lobes) do
            local lx, ly = cont.cx + lb.ox, cont.cy + lb.oy
            local ext = math.max(lb.a, lb.b) * 1.85 + warpAmp + W * 0.02
            local x0 = math.max(0, math.floor(lx - ext))
            local x1 = math.min(W - 1, math.ceil(lx + ext))
            local y0 = math.max(0, math.floor(ly - ext))
            local y1 = math.min(H - 1, math.ceil(ly + ext))
            local ca, sa = math.cos(lb.rot), math.sin(lb.rot)
            for y = y0, y1 do
                local base = y * W
                for x = x0, x1 do
                    -- 先扭曲坐标，再算椭圆距离
                    local wx, wy = warpAt(x, y)
                    local dx = x - lx + wx * warpAmp
                    local dy = y - ly + wy * warpAmp
                    local u = (dx * ca + dy * sa) / math.max(lb.a, 1e-6)
                    local v = (-dx * sa + dy * ca) / math.max(lb.b, 1e-6)
                    local d = math.sqrt(u * u + v * v)
                    local h = lb.amp * (1.0 - d)
                    local i = base + x
                    if h > (cf[i] or 0) then cf[i] = h end
                end
            end
        end
    end
    -- 合并：取每像素 top1 / top2 两块大陆的覆盖，挖出交叠谷
    local MERGE_GAP = 1.1
    for i = 0, n - 1 do
        local best, second, bestCi = 0, 0, 0
        for ci = 1, #continents do
            local v = contField[ci][i] or 0
            if v > best then
                second = best
                best = v
                bestCi = ci
            elseif v > second then
                second = v
            end
        end
        field[i] = best - second * MERGE_GAP
        owner[i] = bestCi
    end
    contField = nil

    -- ⑤ 归一化：**逐大陆独立归一化**，每块大陆的峰值都拉到 1.0
    --   🔴 2026-12-07（关键修正）：原来是**全局**归一化（除以全场最大值）。
    --   主块瓣心 1.0，其他块的瓣心被交叠压到 0.40~0.57 —— 之后无论
    --   全场阈值还是逐块配额，其他块都会被整块截掉或多块粘成一块。
    --   （实测：K=3 只剩 1 块、K=6 只剩 3~4 块、K=2 陆地只有 18.8%）
    --
    --   现在：每块大陆除以**它自己的峰值**，让所有大陆的"核心"等价。
    --   这样一旦阈值截断，每块都从自己的瓣心向外长出一片，
    --   每块的大小由它的椭圆面积决定，份额自然体现在面积上。
    --   负值（背景）仍然压到 0。
    local peaks = {}
    for ci = 1, #continents do peaks[ci] = 0 end
    for i = 0, n - 1 do
        local ci = owner[i]
        if ci >= 1 and ci <= #continents and field[i] > peaks[ci] then
            peaks[ci] = field[i]
        end
    end
    for ci = 1, #continents do
        if peaks[ci] < 1e-9 then peaks[ci] = 1e-9 end
    end
    for i = 0, n - 1 do
        local ci = owner[i]
        if ci >= 1 and ci <= #continents then
            local v = field[i]
            field[i] = (v > 0) and (v / peaks[ci]) or 0.0
        else
            field[i] = 0.0
        end
    end
    return field, continents, owner
end

M.buildLobeField = buildLobeField

--- 把瓣场按「每块大陆独立配额」转成布尔陆地遮罩。
---@param field table 扁平瓣场（buildLobeField 第 1 个返回值）
---@param owner table 扁平归属图（第 3 个返回值）
---@param continents table 大陆表（第 2 个返回值）
---@param W number
---@param H number
---@param landRatio number 目标陆地占比（0~1）
---@return table land 扁平布尔
function M.lobeMask(field, owner, continents, W, H, landRatio)
    local n = W * H
    local total = math.max(1, math.floor(landRatio * n + 0.5))
    local K = math.max(1, #continents)
    -- 🔴 2026-12-07：**逐大陆独立截断**（山河沙盘的做法）。
    --   瓣场已逐大陆归一化（每块大陆的瓣心都是 1.0）→ 每块大陆按份额
    --   在自己的区域内取场值最高的 want 个像素，天然从瓣心向外生长成
    --   连通区域，且各大陆互不干扰。
    --
    --   比"全局阈值"好在：全局阈值由主大陆主导，小块大陆会整块落选
    --   （实测 K=6 只有 3~5 块）；比"BFS 逐块扩张"好在：速度快，且不会
    --   沿交叠带串到别的大陆。
    --
    --   份额归一化：want 的总和应该等于 total，各块 share 之和是 1，
    --   want = total × share；若某块区域的像素不够（被 warpPad 裁掉），
    --   缺口按其他大陆的富余比例补上，保证总陆地率不塌。
    local buckets = {}
    for ci = 1, K do buckets[ci] = {} end
    for i = 0, n - 1 do
        local ci = owner[i]
        if ci >= 1 and ci <= K and field[i] > 1e-6 then
            local b = buckets[ci]
            b[#b + 1] = i
        end
    end
    local wants = {}
    local deficit = 0
    for ci = 1, K do
        local b = buckets[ci]
        local share = continents[ci].share or 1
        local want = math.floor(total * share + 0.5)
        if want > #b then
            deficit = deficit + (want - #b)
            want = #b
        end
        wants[ci] = want
    end
    if deficit > 0 then
        -- 把缺口按剩余空间分给有富余的大陆
        local spareTotal = 0
        for ci = 1, K do
            spareTotal = spareTotal + (#buckets[ci] - wants[ci])
        end
        if spareTotal > 0 then
            for ci = 1, K do
                local spare = #buckets[ci] - wants[ci]
                if spare > 0 then
                    wants[ci] = wants[ci] + math.floor(deficit * spare / spareTotal + 0.5)
                end
            end
        end
    end
    local land = {}
    for i = 0, n - 1 do land[i] = false end
    for ci = 1, K do
        local b = buckets[ci]
        local want = math.min(wants[ci], #b)
        if want > 0 then
            -- 按场值降序排，取前 want 个 —— 从瓣心向外生长
            table.sort(b, function(a, c) return field[a] > field[c] end)
            for k = 1, want do land[b[k]] = true end
        end
    end
    -- 每块大陆只保留自己的主体连通块（多瓣大陆可能裂成 2~3 块）。
    -- ⚠️ 碎块不参与「陆地总量」，所以碎块多的时候要么位置偏远、要么被
    --   removeTinyComponents 清掉 —— 这里只留主体块，宁可小一点，也不要碎渣。
    local byOwner = {}
    for ci = 1, K do byOwner[ci] = {} end
    for i = 0, n - 1 do
        local ci = owner[i]
        if land[i] and ci >= 1 and ci <= K then
            byOwner[ci][#byOwner[ci] + 1] = i
        end
    end
    local keep = {}
    for ci = 1, K do
        local cells = byOwner[ci]
        if #cells > 0 then
            local set = {}
            for k = 1, #cells do set[cells[k]] = true end
            local seen2 = {}
            local best, bestSize = nil, 0
            for k = 1, #cells do
                local i0 = cells[k]
                if set[i0] and not seen2[i0] then
                    local st = { i0 }; local sp = 1; seen2[i0] = true
                    local comp = { i0 }
                    while sp > 0 do
                        local cur = st[sp]; sp = sp - 1
                        local cx, cy = cur % W, math.floor(cur / W)
                        for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                            local nx, ny = cx + d[1], cy + d[2]
                            if nx >= 0 and ny >= 0 and nx < W and ny < H then
                                local ni = ny * W + nx
                                if set[ni] and not seen2[ni] then
                                    seen2[ni] = true; sp = sp + 1; st[sp] = ni
                                    comp[#comp + 1] = ni
                                end
                            end
                        end
                    end
                    if #comp > bestSize then best, bestSize = comp, #comp end
                end
            end
            if best then
                for k = 1, #best do keep[best[k]] = true end
            end
        end
    end
    -- 对「最大块不够配额」的大陆，从主体块**边缘 BFS 外扩**到配额。
    --   只在 owner 为它的像素里扩，保证只长自己的地盘；BFS 保证连通。
    --   （按场值挑远处格子会把大陆补裂，实测 K=6 变 8~9 块。）
    for ci = 1, K do
        local cells = byOwner[ci]
        if #cells >= 1 then
            local got = 0
            for k = 1, #cells do if keep[cells[k]] then got = got + 1 end end
            local quota = math.min(wants[ci] or 0, #cells)
            if got < quota then
                -- 用 frontier 从已选格子的边界向外扩
                local frontier, head = {}, 1
                local function pushNeighbors(idx)
                    local cx, cy = idx % W, math.floor(idx / W)
                    for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                        local nx, ny = cx + d[1], cy + d[2]
                        if nx >= 0 and ny >= 0 and nx < W and ny < H then
                            local ni = ny * W + nx
                            if owner[ni] == ci and not keep[ni]
                                and field[ni] > 1e-6 then
                                frontier[#frontier + 1] = ni
                            end
                        end
                    end
                end
                -- 先把主体块的边缘加进 frontier
                for k = 1, #cells do
                    if keep[cells[k]] then pushNeighbors(cells[k]) end
                end
                -- BFS 扩到配额
                while head <= #frontier and got < quota do
                    local idx = frontier[head]; head = head + 1
                    if not keep[idx] then
                        keep[idx] = true
                        got = got + 1
                        pushNeighbors(idx)
                    end
                end
            end
        end
    end
    for i = 0, n - 1 do land[i] = keep[i] or false end
    local protectedSeed = {}
    -- 🔴 2026-12-07：**块数保障**。前面所有步骤都可能把某块大陆弄丢
    --   （可占像素不足 / 阈值截断 / 摆放重叠后 MERGE 吞并）。
    --   ① 粘连拆分：某连通块里混入大量其他 owner 的地盘（≥200 格）→ 切掉，
    --      让被吞的一方重新露出自己的形状
    --   ② 统计 ≥50 格的连通块，找出缺块的大陆
    --   ③ 缺块的大陆从瓣心向外补一个 ≥200 格的小块
    do
        -- ① 粘连拆分
        local seen2 = {}
        for i = 0, n - 1 do
            if land[i] and not seen2[i] then
                local st = { i }; local sp = 1; seen2[i] = true
                local cells = { i }
                local oc = {}
                while sp > 0 do
                    local cur = st[sp]; sp = sp - 1
                    local ci = owner[cur]
                    if ci >= 1 and ci <= K then oc[ci] = (oc[ci] or 0) + 1 end
                    local cx, cy = cur % W, math.floor(cur / W)
                    for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                        local nx, ny = cx + d[1], cy + d[2]
                        if nx >= 0 and ny >= 0 and nx < W and ny < H then
                            local ni = ny * W + nx
                            if land[ni] and not seen2[ni] then
                                seen2[ni] = true; sp = sp + 1; st[sp] = ni
                                cells[#cells + 1] = ni
                            end
                        end
                    end
                end
                if #cells >= 800 then
                    local dom, dc = 0, 0
                    for ci, cnt in pairs(oc) do
                        if cnt > dc then dom = ci; dc = cnt end
                    end
                    local cut = {}
                    for ci, cnt in pairs(oc) do
                        if ci ~= dom and cnt >= 200 then cut[ci] = true end
                    end
                    if next(cut) then
                        for k = 1, #cells do
                            local g = cells[k]
                            local ci = owner[g]
                            if ci and cut[ci] then land[g] = false end
                        end
                    end
                end
            end
        end
        -- ② 统计 ≥50 格连通块，找出缺块的大陆
        local seen = {}
        local compOwner = {}
        for i = 0, n - 1 do
            if land[i] and not seen[i] then
                local st = { i }; local sp = 1; seen[i] = true
                local sz = 0
                local oc = {}
                while sp > 0 do
                    local cur = st[sp]; sp = sp - 1
                    sz = sz + 1
                    local ci = owner[cur]
                    if ci >= 1 and ci <= K then oc[ci] = (oc[ci] or 0) + 1 end
                    local cx, cy = cur % W, math.floor(cur / W)
                    for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                        local nx, ny = cx + d[1], cy + d[2]
                        if nx >= 0 and ny >= 0 and nx < W and ny < H then
                            local ni = ny * W + nx
                            if land[ni] and not seen[ni] then
                                seen[ni] = true; sp = sp + 1; st[sp] = ni
                            end
                        end
                    end
                end
                if sz >= 50 then
                    local dom, dc = 0, 0
                    for ci, cnt in pairs(oc) do
                        if cnt > dc then dom = ci; dc = cnt end
                    end
                    if dom >= 1 then compOwner[dom] = true end
                end
            end
        end
        -- ③ 缺块的大陆：从瓣心向外补一个 200 格的小块
        for ci = 1, K do
            if not compOwner[ci] then
                local seed, seedVal = nil, -1
                for i = 0, n - 1 do
                    if owner[i] == ci and not land[i] and field[i] > seedVal then
                        seedVal = field[i]; seed = i
                    end
                end
                if seed then
                    local filled = 0
                    local q, head = { seed }, 1
                    if not land[seed] then
                        land[seed] = true
                        protectedSeed[seed] = true
                        filled = 1
                    end
                    while head <= #q and filled < 200 do
                        local cur = q[head]; head = head + 1
                        local cx, cy = cur % W, math.floor(cur / W)
                        for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                            local nx, ny = cx + d[1], cy + d[2]
                            if nx >= 0 and ny >= 0 and nx < W and ny < H then
                                local ni = ny * W + nx
                                if owner[ni] == ci and not land[ni] then
                                    land[ni] = true
                                    protectedSeed[ni] = true
                                    filled = filled + 1
                                    q[#q + 1] = ni
                                    if filled >= 200 then break end
                                end
                            end
                        end
                    end
                    print(string.format("[WSP] 块数保障：大陆%d 补 %d 格", ci, filled))
                end
            end
        end
    end
    return land, protectedSeed
end

--- 检查每块大陆是否都还在陆地上；缺失的从瓣心向外补回。
--- 噪声被压小后，弱的小块可能整块落在分位阈值下面 —— 这一步保证
--- 「选几块就出几块」，不再依赖种子的运气。
---@param land table 扁平布尔（就地修改）
---@param owner table 扁平归属图
---@param continents table 大陆表
---@param W number
---@param H number
---@param landRatio number
---@param field table 瓣场（用于找瓣心与 BFS 方向）
---@return number added 补回的格数
function M.ensureLobeComponents(land, owner, continents, W, H, landRatio, field)
    local n = W * H
    local target = math.max(1, math.floor(landRatio * n + 0.5))
    local added = 0
    for ci, cont in ipairs(continents) do
        -- 这块大陆还剩下多少格？
        local have = 0
        for i = 0, n - 1 do
            if owner[i] == ci and land[i] then have = have + 1 end
        end
        local quota = math.floor(target * (cont.share or 1) + 0.5)
        if have == 0 and quota > 0 and field then
            -- 整块消失：从这块大陆场值最高的像素（瓣心）向外 BFS，
            -- 只走归属为它的像素，补到配额为止。
            local seed, seedVal = nil, -1
            for i = 0, n - 1 do
                if owner[i] == ci and field[i] > seedVal then
                    seedVal = field[i]; seed = i
                end
            end
            if seed then
                land[seed] = true
                added = added + 1
                local queue, head = { seed }, 1
                local filled = 1
                while head <= #queue and filled < quota do
                    local cur = queue[head]; head = head + 1
                    local cx, cy = cur % W, math.floor(cur / W)
                    for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                        local nx, ny = cx + d[1], cy + d[2]
                        if nx >= 0 and ny >= 0 and nx < W and ny < H then
                            local ni = ny * W + nx
                            if owner[ni] == ci and not land[ni] then
                                land[ni] = true
                                added = added + 1
                                filled = filled + 1
                                queue[#queue + 1] = ni
                                if filled >= quota then break end
                            end
                        end
                    end
                end
            end
        end
    end
    if added > 0 then
        print(string.format("[WSP] 瓣方案补齐大陆：+%d 格", added))
    end
    return added
end

--- 生成分水岭省份
---@param W number 宽（像素）
---@param H number 高（像素）
---@param seed number
---@param opts table|nil { targetProvinces, landRatio, elevCells, buckets }
---@return table labels 扁平省 id（0 = 海/无主）
---@return table land 扁平布尔
---@return number nprov
function M.generate(W, H, seed, opts)
    opts = opts or {}
    W = math.max(16, math.floor(W))
    H = math.max(16, math.floor(H))
    local n = W * H
    seed = seed or 1

    local NTARGET = math.max(8, math.min(400, tonumber(opts.targetProvinces) or 60))
    local landRatio = math.max(0.05, math.min(0.95, tonumber(opts.landRatio) or 0.45))
    local NB = tonumber(opts.buckets) or 1024
    local report = opts.progress or function() end

    local tAll = os.clock()

    -- 🔴 2026-11-28（用户："为什么不使用制图师，分水岭不是生成省份用的吗"）：
    --   **支持外部传入陆地和高度场**（来自制图师）。
    --   分水岭只负责"把陆地切成省"，不再自己造陆地。
    --   opts.land / opts.elev 存在时跳过内置的噪声生成。
    local extLand = opts.land
    local extElev = opts.elev

    local t0 = os.clock()
    report("陆地形状", 0.15)

    if extLand then
        -- 外部陆地（制图师产出）：直接拷贝，不做噪声/掩膜/阈值
        local land = {}
        local landCnt = 0
        for i = 0, n - 1 do
            local v = extLand[i] and true or false
            land[i] = v
            if v then landCnt = landCnt + 1 end
        end
        print(string.format("[WSP] 使用外部陆地（制图师）%.1f%%", landCnt / n * 100))
        -- 🔴 2026-11-29：只要陆地轮廓时到此为止，不跑距离场/分水岭。
        --   省由「生成省份」按钮的 cutProvinces 切。
        if opts.landOnly then
            local empty = {}
            for i = 0, n - 1 do empty[i] = 0 end
            return empty, land, 0
        end
        -- 高程：外部给了就用，否则用等距场（切省仍能正常分块）
        local elev = {}
        if extElev then
            for i = 0, n - 1 do elev[i] = tonumber(extElev[i]) or 0 end
        else
            for i = 0, n - 1 do elev[i] = 0.5 end
        end
        -- 跳到撒种子阶段
        return M._cutOnly(W, H, seed, opts, land, extElev, report, tAll)
    end

    -- ① 陆地：**WorldBox 三层噪声模型**（2026-11-28 用户要求）
    --   最终高度 = 主噪声×w1 + 细节噪声×w2 + 额外噪声×w3
    --     主噪声  0~30 → 岛多且小 ←→ 大陆大且少
    --     细节噪声 0~10 → 海岸平滑 ←→ 崎岖
    --     额外噪声 0~10 → 微变化
    report("陆地形状", 0.15)

    -- 🔴 2026-11-28（用户："以后可以选什么大陆啊岛屿呀"）：
    --   **模板模式**：template 指定"大陆 / 群岛 / 单一大陆 / 环状 / 长条"，
    --   它只设定**参数预设**（噪声频率 + 径向衰减 + 掩膜），
    --   再叠加用户的滑杆微调 —— 不是抽卡，同一个模板换种子就换世界。
    local template = opts.template or "continent"
    local tpl = TEMPLATES[template] or TEMPLATES.continent
    print(string.format("[WSP] 模板=%s mainCells=%s falloff=%s",
        template, tostring(tpl.mainCells), tostring(tpl.falloff)))

    -- 🔴 2026-11-29：模板指定了 mainCells 时，**忽略用户的 mainNoise 滑杆**。
    --   否则「群岛」预设（mainCells=26）会被面板默认的 mainNoise=5 覆盖成低频，
    --   实测报 87% 连成一块（正确的群岛应是 40 个以上碎块）。
    --   只有没指定 mainCells 的模板（用户自定义）才用滑杆。
    local mainN
    if tpl.mainCells then
        mainN = tpl.main
    else
        mainN = tonumber(opts.mainNoise)
        if not mainN then mainN = tpl.main end
    end
    local detailN = tonumber(opts.detailNoise)
    if not detailN then detailN = tpl.detail end
    local extraN  = tonumber(opts.extraNoise)
    if not extraN then extraN = tpl.extra end

    -- 主噪声频率：值越大 → 特征越小 → 岛越多越小
    --   模板可以覆盖（群岛用高频，单一大陆用极低频）
    local mainCells = tpl.mainCells
        or math.max(2, math.floor(2 + mainN * 0.9))
    local detailCells = math.max(4, math.floor(8 + detailN * 12))
    local extraCells = math.max(8, math.floor(20 + extraN * 30))
    -- 径向衰减强度（模板决定）：0 = 完全不衰减（长条/环状自己管形状）
    local falloff = tpl.falloff or 0.88

    local nMain = fbm(W, H, mainCells, seed + 1234, 3)
    local nDetail = (detailN > 0.01) and fbm(W, H, detailCells, seed + 5678, 3) or nil
    local nExtra = (extraN > 0.01) and fbm(W, H, extraCells, seed + 9012, 2) or nil

    -- 归一化各自的 0~1 范围
    local function normalize(t)
        if not t then return nil end
        local mn, mx = 1e9, -1e9
        for i = 0, n - 1 do
            local v = t[i]
            if v < mn then mn = v end
            if v > mx then mx = v end
        end
        local inv = 1.0 / math.max(mx - mn, 1e-9)
        for i = 0, n - 1 do t[i] = (t[i] - mn) * inv end
        return t
    end
    normalize(nMain)
    normalize(nDetail)
    normalize(nExtra)

    -- 权重：主噪声主导，细节次之，额外很少
    local wMain = 1.0
    local wDetail = (detailN / 10.0) * 0.35
    local wExtra = (extraN / 10.0) * 0.10
    local wSum = wMain + wDetail + wExtra

    local landField = {}
    local cxc, cyc = W * 0.5, H * 0.5
    local maxR = math.min(W, H) * 0.5
    local invMaxR = 1.0 / maxR
    local maskMode = tpl.mask
    for y = 0, H - 1 do
        local base = y * W
        local ny = (y - cyc) * invMaxR
        local ny2 = ny * ny
        for x = 0, W - 1 do
            local nx = (x - cxc) * invMaxR
            local r2 = nx * nx + ny2
            local i = base + x
            local h = wMain * nMain[i]
            if nDetail then h = h + wDetail * nDetail[i] end
            if nExtra then h = h + wExtra * nExtra[i] end
            h = h / wSum

            if maskMode == "ring" then
                -- 环状：r 在 0.40~0.78 之间才有陆地（中心挖空 + 外圈留白）
                local r = math.sqrt(r2)
                local ring = smoothstep(0.40, 0.55, r)
                    * (1.0 - smoothstep(0.72, 0.82, r))
                landField[i] = h * ring
            elseif maskMode == "strip" then
                -- 长条：横向 |nx| < 0.35 才有陆地（窄带），纵向 |ny| < 0.85
                local sx = 1.0 - smoothstep(0.28, 0.42, math.abs(nx))
                local sy = 1.0 - smoothstep(0.80, 0.92, math.abs(ny))
                landField[i] = h * sx * sy
            else
                -- 默认：径向衰减（falloff 由模板定）
                landField[i] = h * math.max(0.0, 1.0 - falloff * r2)
            end
        end
        if y % 256 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    -- 🔴 2026-12-07：瓣方案要用噪声做海岸细节，释放前先留一份引用
    --   （continent 模板固定走瓣方案；continentCount 覆盖也只能在瓣模型内）
    local nMainForLobe = tpl.continents and nMain or nil
    nMain, nDetail, nExtra = nil, nil, nil

    -- 🔴 2026-11-28 修（ring/strip 变成 100% 全陆）：
    --   这两个模板的掩膜把可放陆地区域压到只剩全图 20%，
    --   而 landRatio=45% 的分位数会落到 0 上 → 所有位置都 >= 0 → 全陆。
    --
    --   改成：**只在"掩膜允许的区域"里取分位数**，并按"填满比例"换算。
    --     有效面积 eligible 占比 e；用户想要 landRatio r
    --     填充比例 fill = min(1, r / e)   → 环状/长条会自动填满自己的形状
    local eligible, positives = 0, {}
    for i = 0, n - 1 do
        local v = landField[i]
        if v > 1e-6 then
            eligible = eligible + 1
            positives[#positives + 1] = v
        end
    end

    -- 🔴 2026-12-07：**瓣方案**（移植自山河沙盘）——
    --   当模板给了 continents（大陆块数）时，用瓣场替换噪声场：
    --   瓣保证「选 3 块就是 3 块，且互不重叠」，噪声只负责海岸细节。
    --   没有 continents 的模板（环状/长条/群岛）保持原噪声路径。
    local land = {}
    local lobeOwner, lobeConts = nil, nil
    local lobeRaw = nil
    local lobeProtected = nil
    -- 大陆块数：面板传的 continentCount 优先，其次才是模板预设
    local lobeK = tonumber(opts.continentCount)
    if not lobeK or lobeK < 1 then lobeK = tpl.continents end
    if lobeK and lobeK >= 1 then
        local lobeF, conts, owner = buildLobeField(W, H, seed, lobeK, landRatio)
        lobeOwner, lobeConts, lobeRaw = owner, conts, lobeF
        -- 🔴 2026-12-07：噪声改成**直接叠加**（山河沙盘的做法），不是权重混合。
        --   原来 noiseW=0.28 的插值只让海岸线微微起伏，形状还是一条椭圆。
        --   现在把噪声按「瓣场动态范围」缩放后直接加：
        --     瓣场最大约 1.0（归一化后），噪声幅度 ~0.25~0.45
        --     → 海岸线出现明显凹凸、内部分叉
        local nz = nMainForLobe
        if nz then
            -- 🔴 2026-12-07：噪声只用于**判定后**的海岸线微调（见下方 addCoastNoise），
            --   这里先原样保留纯瓣场，避免噪声在截断时制造细颈/断块。
            for i = 0, n - 1 do landField[i] = lobeF[i] end
        else
            for i = 0, n - 1 do landField[i] = lobeF[i] end
        end
        print(string.format("[WSP] 瓣方案：%d 块大陆，%.1f%% 陆地",
            #conts, landRatio * 100))
    end

    if eligible == 0 then
        for i = 0, n - 1 do land[i] = false end
    else
        -- 🔴 2026-12-07：瓣方案**整体替换**陆地判定逻辑。
        --   原逻辑按 "v > 1e-6 才算候选" 再取分位——但瓣场归一化后
        --   几乎所有像素都 > 0（背景是渐变），于是 fill 被高估、
        --   实际陆地只有 17.5%（目标 36%）。
        --   现在每块大陆按自己的份额独立配额（M.lobeMask）：
        --   全局分位会让小大陆整块落选（实测 K=6 在部分种子只剩 3~4 块）。
        if lobeK and lobeK >= 1 then
            -- 🔴 2026-12-07：用**纯瓣场**（lobeRaw）而不是加噪后的 landField。
            --   加噪后透镜处的场值改变，lobeMask 内部按"边缘值高低"扩张
            --   会在噪声洼地形成细颈，被连通性检查误判成串块；
            --   另外 landField 的峰值也被噪声抬高，配额比例被扰。
            --   噪声只用于后续海岸线微调（见下方 addCoastNoise）。
            local ps
            land, ps = M.lobeMask(lobeRaw, lobeOwner, lobeConts, W, H, landRatio)
            lobeProtected = ps or {}
        else
            local e = eligible / n
            local fill = math.min(1.0, landRatio / math.max(e, 1e-6))
            table.sort(positives)
            local pick = math.max(1, math.floor(#positives * fill + 0.5))
            if pick > #positives then pick = #positives end
            local thr = positives[#positives - pick + 1]
            for i = 0, n - 1 do
                local v = landField[i]
                land[i] = (v > 1e-6) and (v >= thr)
            end
        end
    end
    landField, landNoise = nil, nil
    -- 🔴 2026-12-07（瓣方案）：海岸线微调。
    --   在 lobeMask 已经保证「K 块大陆各自独立」之后，只在海岸外缘按噪声
    --   加减 1 格，制造不规则海岸。整个过程不重新分位、不动大陆连通性：
    --     · 记录翻转前每块大陆的格子数
    --     · 只翻转「外缘格」且不会让大陆断成两截（翻转后做一次连通性检查，
    --       若某块大陆的连通块数从 1 变多，回滚该大陆附近的翻转）
    --   之前放在「加噪场上重新分位」的做法会把大陆切碎（用户："怎么长这样"）。
    -- 🔴 2026-12-07：K≥3 时跳过海岸噪声。
    --   逐格做连通检查太慢（K=6 时生成从 2s 涨到 20s），且小大陆容易被
    --   噪声啃掉一块（实测 K=3 种子 7/999 从 3 块掉到 2 块、K=6 部分种子
    --   只剩 5 块）。K≤2 时大陆大、海岸线长，噪声收益最高、风险最低。
    if lobeK and lobeK >= 1 and lobeK <= 2 and nMainForLobe then
        local nz = nMainForLobe
        local flips = {}
        for y = 1, H - 2 do
            local base = y * W
            for x = 1, W - 2 do
                local i = base + x
                local v = land[i]
                local isCoast = (land[i - 1] ~= v) or (land[i + 1] ~= v)
                    or (land[i - W] ~= v) or (land[i + W] ~= v)
                if isCoast then
                    local nv = nz[i]
                    local flip
                    if v and nv > 0.62 then flip = true
                    elseif (not v) and nv < 0.38 then flip = true
                    else flip = false end
                    if flip then flips[#flips + 1] = i end
                end
            end
        end
        -- 记录翻转前每块大陆的格子数
        local beforeCnt = {}
        for ci = 1, lobeK do beforeCnt[ci] = 0 end
        for i = 0, n - 1 do
            local ci = lobeOwner[i]
            if land[i] and ci and ci >= 1 and ci <= lobeK then
                beforeCnt[ci] = beforeCnt[ci] + 1
            end
        end
        -- 逐块大陆应用翻转，每轮检查连通性，坏了就回滚这一块
        for k = 1, #flips do
            local fi = flips[k]
            local ci = lobeOwner[fi]
            land[fi] = not land[fi]
            -- 只剩少量格子的不做检查（太小，连通意义不大）
            local cnt = 0
            for i = 0, n - 1 do
                if land[i] and lobeOwner[i] == ci then cnt = cnt + 1 end
            end
            if cnt >= 200 then
                -- 数这一块大陆的连通块数量
                local seen2, comps = {}, 0
                for i = 0, n - 1 do
                    if land[i] and lobeOwner[i] == ci and not seen2[i] then
                        local st = { i }; local sp = 1; seen2[i] = true
                        while sp > 0 do
                            local cur = st[sp]; sp = sp - 1
                            local cx, cy = cur % W, math.floor(cur / W)
                            for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                                local nx, ny = cx + d[1], cy + d[2]
                                if nx >= 0 and ny >= 0 and nx < W and ny < H then
                                    local ni = ny * W + nx
                                    if land[ni] and lobeOwner[ni] == ci and not seen2[ni] then
                                        seen2[ni] = true; sp = sp + 1; st[sp] = ni
                                    end
                                end
                            end
                        end
                        comps = comps + 1
                        if comps > 1 then break end
                    end
                end
                if comps > 1 then
                    land[fi] = not land[fi]   -- 断开了，回滚
                end
            end
        end
        -- 整体回滚：某块大陆缩水到翻转前的 60% 以下（被噪声啃掉一半），
        -- 就把它所有的翻转全部撤回——小大陆容易被啃没（实测 K=6 只剩 5 块）。
        do
            local afterCnt = {}
            for ci = 1, lobeK do afterCnt[ci] = 0 end
            for i = 0, n - 1 do
                local ci = lobeOwner[i]
                if land[i] and ci and ci >= 1 and ci <= lobeK then
                    afterCnt[ci] = afterCnt[ci] + 1
                end
            end
            for ci = 1, lobeK do
                if beforeCnt[ci] > 0 and afterCnt[ci] < beforeCnt[ci] * 0.60 then
                    for k = 1, #flips do
                        local fi = flips[k]
                        if lobeOwner[fi] == ci then
                            land[fi] = not land[fi]
                        end
                    end
                end
            end
        end
        -- 最后一遍：按 owner 只保留各块大陆最大的连通块，删掉翻转产生的碎渣
        do
            local byOwner = {}
            for ci = 1, lobeK do byOwner[ci] = {} end
            for i = 0, n - 1 do
                local ci = lobeOwner[i]
                if land[i] and ci and ci >= 1 and ci <= lobeK then
                    byOwner[ci][#byOwner[ci] + 1] = i
                end
            end
            local keep = {}
            for ci = 1, lobeK do
                local cells = byOwner[ci]
                if #cells > 0 then
                    local set = {}
                    for k = 1, #cells do set[cells[k]] = true end
                    local seen2 = {}
                    local best, bestSize = nil, 0
                    for k = 1, #cells do
                        local i0 = cells[k]
                        if set[i0] and not seen2[i0] then
                            local st = { i0 }; local sp = 1; seen2[i0] = true
                            local comp = { i0 }
                            while sp > 0 do
                                local cur = st[sp]; sp = sp - 1
                                local cx, cy = cur % W, math.floor(cur / W)
                                for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                                    local nx, ny = cx + d[1], cy + d[2]
                                    if nx >= 0 and ny >= 0 and nx < W and ny < H then
                                        local ni = ny * W + nx
                                        if set[ni] and not seen2[ni] then
                                            seen2[ni] = true; sp = sp + 1; st[sp] = ni
                                            comp[#comp + 1] = ni
                                        end
                                    end
                                end
                            end
                            if #comp > bestSize then best, bestSize = comp, #comp end
                        end
                    end
                    if best then
                        for k = 1, #best do keep[best[k]] = true end
                    end
                end
            end
            for i = 0, n - 1 do
                if land[i] and not keep[i] then land[i] = false end
            end
        end
    end
    if tpl.keepOne then
        keepLargestComponent(land, W, H)
    else
        local landTotal = 0
        for i = 0, n - 1 do if land[i] then landTotal = landTotal + 1 end end
        local minPct = tpl.minCompPct or 0.5      -- 默认 0.5% 陆地面积
        local minArea = math.max(8, math.floor(landTotal * minPct / 100))
        -- 🔴 2026-12-07：瓣方案下，每块大陆都**至少保留自己的最大块**，
        --   即使它小于 minArea。删除碎渣会让小大陆整块消失
        --   （实测 K=6 种子 2026 大陆 5 只剩 40 格，被 132 的阈值删掉 → 5 块）。
        local protect = {}
        if lobeProtected then
            for gi in pairs(lobeProtected) do protect[gi] = true end
        end
        if lobeOwner and lobeConts then
            local byOwner = {}
            for ci = 1, #lobeConts do byOwner[ci] = {} end
            for i = 0, n - 1 do
                local ci = lobeOwner[i]
                if land[i] and ci and ci >= 1 and ci <= #lobeConts then
                    byOwner[ci][#byOwner[ci] + 1] = i
                end
            end
            for ci = 1, #lobeConts do
                local cells = byOwner[ci]
                if #cells > 0 then
                    local set = {}
                    for k = 1, #cells do set[cells[k]] = true end
                    local seen2 = {}
                    local best, bestSize = nil, 0
                    for k = 1, #cells do
                        local i0 = cells[k]
                        if set[i0] and not seen2[i0] then
                            local st = { i0 }; local sp = 1; seen2[i0] = true
                            local comp = { i0 }
                            while sp > 0 do
                                local cur = st[sp]; sp = sp - 1
                                local cx, cy = cur % W, math.floor(cur / W)
                                for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
                                    local nx, ny = cx + d[1], cy + d[2]
                                    if nx >= 0 and ny >= 0 and nx < W and ny < H then
                                        local ni = ny * W + nx
                                        if set[ni] and not seen2[ni] then
                                            seen2[ni] = true; sp = sp + 1; st[sp] = ni
                                            comp[#comp + 1] = ni
                                        end
                                    end
                                end
                            end
                            if #comp > bestSize then best, bestSize = comp, #comp end
                        end
                    end
                    if best then
                        for k = 1, #best do protect[best[k]] = true end
                    end
                end
            end
        end
        local removed, kept = removeTinyComponents(land, W, H, minArea, protect)
        if removed > 0 then
            print(string.format("[WSP] %s: 删碎渣 %d 格（阈值 %d），保留 %d 块",
                template, removed, minArea, kept))
        end
    end
    fillHoles(land, W, H)

    -- 🔴 2026-11-29：只要陆地轮廓时到此为止（「群岛」走这条路）。
    --   省由「生成省份」按钮的 cutProvinces 切。
    if opts.landOnly then
        local empty = {}
        for i = 0, n - 1 do empty[i] = 0 end
        return empty, land, 0
    end

    return M._cutOnly(W, H, seed, opts, land, nil, report, tAll)
end

return M
