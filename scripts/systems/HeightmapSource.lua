-- HeightmapSource.lua —— 从预烘焙高度图读取地形（2026-10-29）
--
-- 数据来源：Azgaar Fantasy-Map-Generator 的 public/heightmaps/*.png（MIT）
--   → 开发阶段用 Python 转成 .bin（8 字节头 + 原始灰度字节），见 docs/随机世界方案清单.md
--
-- 为什么要 .bin 而不是直接读 PNG：
--   构建会把 PNG 压缩成 DXT/ETC，压缩图 GetPixel 读出来全是 0（实测）。
--   .bin 是普通文件，走 File 读取，不受纹理压缩影响。
--
-- 算法（实测 88% 原始地形细节，比纯噪声的 14% 高 6 倍）：
--   ① 每张图各自按分位数取最高的 N% 当"陆地" → 二值掩码
--   ② 多张掩码用低频噪声权重软投票 → 陆地概率
--   ③ 概率 ≥0.5 定陆地，清掉碎岛、填掉小湖
--   ④ 陆地高度 = 各源只在"该源也是陆地"处加权平均（不跨海岸插值）
--   ⑤ 海洋完全程序生成（离陆距离 + 噪声）→ 没有接缝
--
-- ⚠️ 关键教训：直接对坐标做域扭曲会让等高线卷成同心环漩涡（实测），
--    简单线性混合会在接缝处出现色带。必须"掩码投票 + 丢弃海洋"。

local M = {}

M.BASE = "image/heightmaps/"
M.MAPS = { "eurasia", "north-america", "africa-centric" }

M.LAND_FRAC = 0.38      -- 每张图取作陆地的像素比例（会被 opts.landRatio 覆盖）
M.MIN_LAND = 220        -- 小于此像素数的岛归海（600×300 下的经验值）
M.MIN_SEA = 90          -- 小于此像素数的内湖归陆

-- ─────────── 可调参数（2026-10-29）───────────
-- 参考：文明6（海平面/世界年龄/温度/降雨）、矮人要塞（Elevation Variance/Rainfall）
--
--   landRatio   0.05~0.95  陆地占比（0~100 的百分比 /100）。低=汪洋少岛，高=几乎全陆
--   dispersion   0~100      岛屿离散度。0=一整块大陆，100=碎成一堆小岛
--   relief       0~100      起伏强度。0=平原为主，100=高山深谷
--   climate      -1~1      气候。-1=寒冷多冰，0=适中，1=炎热多沙漠
--   humidity    -1~1      湿润度。-1=干旱荒漠，0=适中，1=遍地森林
--
-- ⚠️ 离散度实现（2026-10-29 重做）：Worley 细胞噪声做"门控"乘进 prob，
--    再按目标陆地占比统一取分位阈值 → 岛屿数量可控，且陆地总量守恒。
--    同时清碎岛阈值随离散度放宽，否则小岛会被自己清掉（实测丢 8% 陆地）。
--- 调试日志开关（默认关闭，用户反馈「点按钮刷一堆调试信息」）
M.DEBUG = false

M.DEFAULTS = {
    landRatio  = 0.35,
    dispersion = 0,
    relief     = 60,
    climate    = 0,
    humidity   = 0,
}

-- ─────────── 小工具：值噪声（只为投票权重服务，不需要高精度）───────────
local function hash2(x, y, seed)
    local n = (x * 374761393 + y * 668265263 + seed * 1274126177) & 0xFFFFFFFF
    n = ((n ~ (n >> 13)) * 1274126177) & 0xFFFFFFFF
    return ((n ~ (n >> 16)) & 0xFFFF) / 65535.0
end

local function vnoise(x, y, seed)
    local xi, yi = math.floor(x), math.floor(y)
    local xf, yf = x - xi, y - yi
    local u = xf * xf * (3 - 2 * xf)
    local v = yf * yf * (3 - 2 * yf)
    local a = hash2(xi, yi, seed)
    local b = hash2(xi + 1, yi, seed)
    local c = hash2(xi, yi + 1, seed)
    local d = hash2(xi + 1, yi + 1, seed)
    local t1 = a + (b - a) * u
    local t2 = c + (d - c) * u
    return t1 + (t2 - t1) * v
end

local function fbm(x, y, octaves, seed)
    local s, amp, f, tot = 0.0, 1.0, 1.0, 0.0
    for o = 1, octaves do
        s = s + vnoise(x * f, y * f, seed + o * 7919) * amp
        tot = tot + amp
        amp = amp * 0.5
        f = f * 2.0
    end
    return s / tot
end

--- 生成共享权重场（所有图共用，避免每张重算 fbm）
---
--- ⚠️ 性能教训：初版每层用 3 阶 fbm，3 层 × 18 万格 = 1300ms，占全流程 80%。
---    权重只决定"哪张图在哪块占优"，不需要高频细节 → 砍到 2 阶 + 半分辨率算完后
---    线性放大，实测降到约 120ms。
---
--- ⚠️ 经验教训（横向色带）：权重场若偏向"上下分层"（y 主导），不同图在赤道附近
---    的海岸线会叠成一条贯穿全图的色带。所以 scale 保持等向，且相位按层错开。
--- @return table 扁平数组，值为 0..1
local function weightField(W, H, seed, nLayers)
    local gw = math.max(8, W // 4)
    local gh = math.max(8, H // 4)
    local out = {}
    for li = 1, nLayers do
        local scale = 0.0045 + 0.0007 * (li - 1)
        local ph = li * 37.0
        -- 先在 1/4 分辨率上算
        local coarse = {}
        for y = 0, gh - 1 do
            local base = y * gw
            local wy = y * scale * 4
            for x = 0, gw - 1 do
                local w = fbm(x * scale * 4 + ph, wy + ph, 2, seed + li * 101)
                w = (w - 0.18) / 0.64
                if w < 0 then w = 0 elseif w > 1 then w = 1 end
                coarse[base + x] = w
            end
        end
        -- 双线性放大到全分辨率
        local gx = (gw - 1) / math.max(1, W - 1)
        local gy = (gh - 1) / math.max(1, H - 1)
        local mx, my = gw - 1, gh - 1
        local wbase = (li - 1) * W * H
        for y = 0, H - 1 do
            local fy = y * gy
            if fy > my then fy = my end
            local y0 = math.floor(fy)
            local ty = fy - y0
            local y1 = math.min(y0 + 1, my)
            local r0, r1 = y0 * gw, y1 * gw
            local base = y * W
            for x = 0, W - 1 do
                local fx = x * gx
                if fx > mx then fx = mx end
                local x0 = math.floor(fx)
                local tx = fx - x0
                local x1 = math.min(x0 + 1, mx)
                local a, b = coarse[r0 + x0], coarse[r0 + x1]
                local c, d = coarse[r1 + x0], coarse[r1 + x1]
                local t1 = a + (b - a) * tx
                local t2 = c + (d - c) * tx
                out[wbase + base + x] = t1 + (t2 - t1) * ty
            end
        end
    end
    return out
end

-- ─────────── 读 .bin ───────────
--- 读一张高度图，返回 (bytes 扁平数组, w, h)；失败返回 nil
local function loadBin(name)
    local path = M.BASE .. name .. ".bin"
    -- ⚠️ 必须先 Exists：.bin 不属 render-blocking / DWP 类型，未被预下载时
    --    GetFile 会直接抛引擎 ERROR（"Could not find resource"）。
    --    预下载组见 .project/resources.json 的 preload_groups=["heightmaps"]。
    if not cache:Exists(path) then
        return nil
    end
    local f = cache:GetFile(path)
    if not f then
        return nil
    end
    f:Seek(0)
    local magic = { f:ReadByte(), f:ReadByte(), f:ReadByte(), f:ReadByte() }
    if magic[1] ~= 72 or magic[2] ~= 84 or magic[3] ~= 77 or magic[4] ~= 49 then -- 'HTM1'
        print("[Heightmap] 魔数不对: " .. path)
        f:Close()
        return nil
    end
    local w = f:ReadUByte() + f:ReadUByte() * 256
    local h = f:ReadUByte() + f:ReadUByte() * 256
    local n = w * h
    local bytes = {}
    for i = 0, n - 1 do
        bytes[i] = f:ReadUByte()
    end
    f:Close()
    return bytes, w, h
end


--- 分位数（抽样，避免全排序）
local function quantile(bytes, n, q)
    local step = 11
    local s = {}
    local k = 0
    for i = 0, n - 1, step do
        k = k + 1
        s[k] = bytes[i]
    end
    table.sort(s)
    local idx = math.floor(#s * q) + 1
    if idx < 1 then idx = 1 elseif idx > #s then idx = #s end
    return s[idx]
end

-- ─────────── 连通域（BFS，第 4 邻域）───────────
--- 返回 label 数组与每个 label 的大小
local function components(mask, W, H)
    local n = W * H
    local lab = {}
    local sizes = {}
    local cur = 0
    local q = {}
    for i = 0, n - 1 do
        if mask[i] and not lab[i] then
            cur = cur + 1
            local head, tail = 1, 1
            q[1] = i
            lab[i] = cur
            local cnt = 0
            while head <= tail do
                local j = q[head]
                head = head + 1
                cnt = cnt + 1
                local y = j // W
                local x = j % W
                if y > 0 then
                    local t = j - W
                    if mask[t] and not lab[t] then tail = tail + 1; q[tail] = t; lab[t] = cur end
                end
                if y < H - 1 then
                    local t = j + W
                    if mask[t] and not lab[t] then tail = tail + 1; q[tail] = t; lab[t] = cur end
                end
                if x > 0 then
                    local t = j - 1
                    if mask[t] and not lab[t] then tail = tail + 1; q[tail] = t; lab[t] = cur end
                end
                if x < W - 1 then
                    local t = j + 1
                    if mask[t] and not lab[t] then tail = tail + 1; q[tail] = t; lab[t] = cur end
                end
            end
            sizes[cur] = cnt
        end
    end
    return lab, sizes
end

-- ─────────── 主入口 ───────────
--- 生成高度图来源的 elev/land
--- @param seed integer
--- @param W integer 输出宽
--- @param H integer 输出高
--- @param opts table|nil
--- @return table|nil elev, table|nil land  （elev: 陆地 0..1，海洋 -1..0）
function M.generate(seed, W, H, opts)
    opts = opts or {}
    local n = W * H
    local maps = opts.maps or M.MAPS
    local t0 = os.clock()

    -- 取参数（缺省用 M.DEFAULTS）
    local D = M.DEFAULTS
    local landRatio  = opts.landRatio  or D.landRatio
    local dispersion = opts.dispersion or D.dispersion
    local relief     = opts.relief     or D.relief
    local climate    = opts.climate    or D.climate
    local humidity   = opts.humidity   or D.humidity
    if landRatio < 0.05 then landRatio = 0.05 elseif landRatio > 0.95 then landRatio = 0.95 end
    if dispersion < 0 then dispersion = 0 elseif dispersion > 100 then dispersion = 100 end
    if relief < 0 then relief = 0 elseif relief > 100 then relief = 100 end
    -- 单图取陆比例：略高一点，留出后面离散度门控的扣减余量。
    -- ⚠️ 切勿把上限调高（试过 0.95，实测崩）：perMapFrac 太大时每张图的
    --    阈值都落在最低处，几乎所有像素都"算作陆地"，prob 被饱和成 1.0，
    --    后面按分位数取阈值就彻底失效 —— 设 60% 实际生成 98.6% 陆地。
    --    0.62 是安全上限；landRatio 高于约 0.43 会受此夹逼，属已知边界。
    local perMapFrac = math.min(0.62, landRatio * 1.45)
    -- ① 逐张读入并累加加权票数 / 高度
    local voteNum, voteDen = {}, {}
    local hNum, hDen = {}, {}
    for i = 0, n - 1 do
        voteNum[i] = 0.0
        voteDen[i] = 0.0
        hNum[i] = 0.0
        hDen[i] = 0.0
    end

    local used = 0
    local weights = weightField(W, H, seed, #maps)
    for mi, name in ipairs(maps) do
        local bytes, sw, sh = loadBin(name)
        if bytes then
            used = used + 1
            local thr = quantile(bytes, sw * sh, 1.0 - perMapFrac)
            local sx = (sw - 1) / math.max(1, W - 1)
            local sy = (sh - 1) / math.max(1, H - 1)
            local wbase = (mi - 1) * n
            local maxX = sw - 1
            local maxY = sh - 1
            -- ⚠️ 翻转打散纬度（关键）：三张图都是真实地球区域，各自都有"北温带"
            --    且都在相近的相对高度。直接叠投票 → 各图纬度对齐 → 出现贯穿全图
            --    的同色横带（实测 y≈35 和 y≈283 各一条）。
            --    让部分图上下翻转，纬度带就被打散，同时地形细节完全保留。
            local flipY = (mi % 2 == 0)
            local edgeY = math.floor(sh * 0.18)
            -- ⚠️ 垂直错位：海岸线位置对齐也会形成横向色带。
            --    按列平滑错位（只沿 x 缓变，不会撕裂地形梯度）打散它。
            local dy = {}
            for x = 0, W - 1 do
                local o = fbm(x * 0.0035 + mi * 91.7, mi * 13.3, 2, seed + mi * 313)
                dy[x] = (o - 0.5) * sh * 0.22
            end
            for y = 0, H - 1 do
                local base = y * W
                local wb = wbase + base
                for x = 0, W - 1 do
                    local fy = y * sy + dy[x]
                    if flipY then fy = maxY - fy end
                    if fy < 0 then fy = 0 elseif fy > maxY then fy = maxY end
                    -- 落在边界带里 → 不投票
                    local syi = math.floor(fy)
                    local edgeW
                    if syi < edgeY then
                        edgeW = syi / math.max(1, edgeY) * (syi / math.max(1, edgeY))
                    elseif syi > maxY - edgeY then
                        local d = (maxY - syi) / math.max(1, edgeY)
                        edgeW = d * d
                    else
                        edgeW = 1.0
                    end
                    local y0 = syi
                    local ty = fy - y0
                    local y1 = y0 + 1
                    if y1 > maxY then y1 = maxY end
                    local r0 = y0 * sw
                    local r1 = y1 * sw
                    local fx = x * sx
                    if fx > maxX then fx = maxX end
                    local x0 = math.floor(fx)
                    local tx = fx - x0
                    local x1 = x0 + 1
                    if x1 > maxX then x1 = maxX end
                    local a = bytes[r0 + x0]
                    local b = bytes[r0 + x1]
                    local c = bytes[r1 + x0]
                    local d = bytes[r1 + x1]
                    local t1 = a + (b - a) * tx
                    local t2 = c + (d - c) * tx
                    local v = (t1 + (t2 - t1) * ty) / 255.0
                    local i = base + x
                    local wgt = weights[wb + x] * edgeW
                    voteDen[i] = voteDen[i] + wgt
                    if v * 255 >= thr then
                        voteNum[i] = voteNum[i] + wgt
                        hNum[i] = hNum[i] + v * wgt
                        hDen[i] = hDen[i] + wgt
                    end
                end
            end
            bytes = nil
        end
    end

    if used == 0 then
        print("[Heightmap] 高度图不可用（未随包下载？）→ 由调用方回退到噪声")
        return nil, nil
    end

    -- ② 概率 → 陆地掩码（先按目标陆地占比二值化）
    --
    -- ⚠️ 聚散度不能在这一步做（2026-10-29 实测教训）：
    --    初版把遮罩乘进 prob，再按分位数取阈值 —— 分位数会把任何整体缩放
    --    都拉回目标陆地占比，导致聚散度 5 和 95 出来一模一样（实测
    --    34.7% / 34.6% / 34.4%，图完全一样）。遮罩必须作用在「二值结果」上。
    local prob = {}
    for i = 0, n - 1 do
        prob[i] = voteDen[i] > 1e-6 and (voteNum[i] / voteDen[i]) or 0.0
    end
    -- 轻度平滑去掉毛刺
    local sm = {}
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            local s = prob[i] * 4
            s = s + (prob[i - 1] or prob[i]) + (prob[i + 1] or prob[i])
            s = s + (prob[i - W] or prob[i]) + (prob[i + W] or prob[i])
            sm[i] = s / 8.0
        end
    end
    prob = sm

    -- 阈值按「目标陆地占比」定，不用固定 0.5
    local landThr = 0.5
    do
        local s = {}
        local k = 0
        for i = 0, n - 1, 7 do k = k + 1; s[k] = prob[i] end
        table.sort(s)
        local idx = math.floor(#s * (1.0 - landRatio))
        if idx < 1 then idx = 1 elseif idx > #s then idx = #s end
        landThr = s[idx]
    end

    local land = {}
    for i = 0, n - 1 do land[i] = prob[i] >= landThr end

    -- ②b 岛屿离散度（2026-10-29 重做）
    --
    -- 旧实现（cohesion）有两个硬伤，实测证实后废弃：
    --   ① 「填三面是陆」对已经连成片的大陆毫无作用 → 0 和 25 档逐像素相同；
    --   ② 高挡位用噪声挖洞，同时把陆地总量从 34% 掉到 10%，等于悄悄改掉了
    --      「陆地占比」参数。
    --
    -- 新实现：Worley 细胞噪声（Voronoi）做门控。
    --   每个细胞中心门控=1、边缘趋近 0，乘进 prob 后，低分位区域自然消失，
    --   陆地被切成「一个细胞一块」，岛屿数量 ≈ 细胞数量，直接可控。
    --   最后仍按目标陆地占比取分位阈值 → **陆地总量守恒**，与陆地占比参数解耦。
    if dispersion > 0 then
        local t = dispersion / 100.0
        -- 细胞数：3 → 53（离散度越高，岛越多越小）
        local nCells = math.max(3, math.floor(3 + t * 50 + 0.5))
        -- 门控场在低分辨率上算（细胞是低频的），再最近邻放大
        local gw = math.min(W, math.max(24, math.floor(t * 52 + 10.5)))
        local gh = math.max(8, math.floor(gw * H / W + 0.5))
        local gate = {}
        for gy = 0, gh - 1 do
            local cellY = (gh > 1 and gy / (gh - 1) or 0) * nCells
            local rowBase = gy * gw
            for gx = 0, gw - 1 do
                local cellX = (gw > 1 and gx / (gw - 1) or 0) * nCells
                -- F1 距离：到最近细胞中心的距离
                local xi, yi = math.floor(cellX), math.floor(cellY)
                local best = 1e9
                for dy = -1, 1 do
                    for dx = -1, 1 do
                        local cx, cy = xi + dx, yi + dy
                        local px = cx + 0.5 + (hash2(cx, cy, seed + 555) - 0.5) * 0.85
                        local py = cy + 0.5 + (hash2(cx, cy, seed + 7717) - 0.5) * 0.85
                        local ddx, ddy = cellX - px, cellY - py
                        local d = ddx * ddx + ddy * ddy
                        if d < best then best = d end
                    end
                end
                -- 归一化到 0..1：细胞中心 0，边缘 → 约 1
                local f = math.sqrt(best) * 1.55
                if f > 1 then f = 1 end
                local g0 = 1.0 - f * 1.15
                if g0 < 0.02 then g0 = 0.02 end
                gate[rowBase + gx] = g0
            end
        end
        -- 幂次温和增长：太高会把细胞边缘压死，陆地总量又会掉
        local expo = 1.0 + t * 2.2
        for y = 0, H - 1 do
            local gy = (H > 1 and math.floor(y / (H - 1) * (gh - 1) + 0.5) or 0)
            local rowBase = y * W
            local gRow = gy * gw
            local gxScale = (W > 1 and (gw - 1) / (W - 1) or 0)
            for x = 0, W - 1 do
                local gx = (W > 1 and math.floor(x * gxScale + 0.5) or 0)
                local i = rowBase + x
                local g = gate[gRow + gx] ^ expo
                prob[i] = prob[i] * g
            end
        end
        -- 门控后重新按目标占比定阈值（这一步保证陆地总量不变）
        local s = {}
        local k = 0
        for i = 0, n - 1, 7 do k = k + 1; s[k] = prob[i] end
        table.sort(s)
        local idx = math.floor(#s * (1.0 - landRatio))
        if idx < 1 then idx = 1 elseif idx > #s then idx = #s end
        landThr = s[idx]
        for i = 0, n - 1 do land[i] = prob[i] >= landThr end
    end

    -- 碎岛/小湖阈值随陆地占比缩放（大图碎块多，小图碎块少）
    -- ⚠️ 清碎岛下限必须随离散度放宽：离散度高时「小岛」本来就是目标产物，
    --    固定 720px 的阈值会把它们全清掉（实测 d=1.0 时陆地从 34.7% 掉到 23.8%）。
    local minLand = math.max(60, math.floor(n * 0.0012))
    local minSea = math.max(30, math.floor(n * 0.0005))
    if dispersion > 0 then
        minLand = math.max(8, math.floor(minLand * (1.0 - dispersion / 100.0 * 0.82)))
    end

    -- ③ 清碎岛
    do
        local lab, sizes = components(land, W, H)
        for i = 0, n - 1 do
            if land[i] then
                local L = lab[i]
                if L and sizes[L] < minLand then land[i] = false end
            end
        end
    end
    -- ④ 填小湖
    do
        local sea = {}
        for i = 0, n - 1 do sea[i] = not land[i] end
        local lab, sizes = components(sea, W, H)
        for i = 0, n - 1 do
            if sea[i] then
                local L = lab[i]
                if L and sizes[L] < minSea then land[i] = true end
            end
        end
    end

    -- ⑤ 陆地高度：只在"该源也是陆地"处加权平均
    local elev = {}
    for i = 0, n - 1 do
        if land[i] then
            local d = hDen[i]
            elev[i] = d > 1e-6 and (hNum[i] / d) or 0.3
        else
            elev[i] = 0.0
        end
    end

    -- 陆地高程整形：gamma（压顶部防高原糊成一片）+ 起伏强度对比拉伸
    --
    -- relief 0   → 高度被压到 0.35~0.65（平原为主，几乎没有山）
    -- relief 60  → 接近原始（默认）
    -- relief 100 → 强对比，低谷更低、高峰更高（高山深谷）
    local gamma = 1.25
    local contrast = 0.55 + (relief / 100.0) * 0.90   -- 0.55 → 1.45
    local reliefMid = 0.5
    for i = 0, n - 1 do
        if land[i] then
            local e = elev[i]
            if e < 0 then e = 0 elseif e > 1 then e = 1 end
            e = e ^ gamma
            -- 以中值为轴做对比拉伸
            e = reliefMid + (e - reliefMid) * contrast
            if e < 0 then e = 0 elseif e > 1 then e = 1 end
            elev[i] = e
        end
    end
    -- 归一化到 1
    local maxE = 0
    for i = 0, n - 1 do if elev[i] > maxE then maxE = elev[i] end end
    if maxE > 1e-6 then
        local inv = 1.0 / maxE
        for i = 0, n - 1 do if land[i] then elev[i] = elev[i] * inv end end
    end

    -- ⚠️ 雪峰判定改用分位数（关键）：源图的冰川是一片片纯白，混合后必然有一批
    --    像素接近 1。若按固定阈值（>0.95）判雪，这些像素会连成贯穿全图的白色条带
    --    （实测顶部/底部各一条）。改成分位数 → 雪只占陆地固定 1.5%，
    --    位置由地形决定，不会再成带。
    local M_SNOW = 0.015
    local M_ROCK = 0.05
    do
        local lv = {}
        local k = 0
        for i = 0, n - 1 do
            if land[i] then k = k + 1; lv[k] = elev[i] end
        end
        if k > 0 then
            table.sort(lv)
            local snowThr = lv[math.max(1, math.floor(k * (1 - M_SNOW)))]
            local rockThr = lv[math.max(1, math.floor(k * (1 - M_SNOW - M_ROCK)))]
            M.SNOW_THR = snowThr
            M.ROCK_THR = rockThr
        end
    end

    -- ⑥ 海洋：多源 BFS 求离陆距离，再叠噪声
    local dist = {}
    do
        local q, head, tail = {}, 1, 0
        for i = 0, n - 1 do
            if land[i] then
                dist[i] = 0
                tail = tail + 1
                q[tail] = i
            end
        end
        while head <= tail do
            local j = q[head]
            head = head + 1
            local y = j // W
            local x = j % W
            local d = dist[j] + 1
            if y > 0 then
                local t = j - W
                if dist[t] == nil then dist[t] = d; tail = tail + 1; q[tail] = t end
            end
            if y < H - 1 then
                local t = j + W
                if dist[t] == nil then dist[t] = d; tail = tail + 1; q[tail] = t end
            end
            if x > 0 then
                local t = j - 1
                if dist[t] == nil then dist[t] = d; tail = tail + 1; q[tail] = t end
            end
            if x < W - 1 then
                local t = j + 1
                if dist[t] == nil then dist[t] = d; tail = tail + 1; q[tail] = t end
            end
        end
    end

    local MAXD = 55.0
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            if not land[i] then
                local d = (dist[i] or MAXD) / MAXD
                if d > 1 then d = 1 end
                local nz = fbm(x * 0.012, y * 0.012, 4, seed + 909)
                local depth = 0.62 * (0.10 + d * 0.82) + 0.38 * nz
                elev[i] = -depth
            end
        end
    end

    local landCount = 0
    for i = 0, n - 1 do if land[i] then landCount = landCount + 1 end end

    -- 地形参数验收桩（离屏核对用）：SHOT_TERRAIN_STATS=1 或 M.DEBUG 或离散度>0 时打印。
    --   输出陆地占比 + 连通块数 + 最大块占比，直接证明滑条是否真的生效。
    if M.DEBUG or dispersion > 0 or (os.getenv and os.getenv("SHOT_TERRAIN_STATS")) then
        local lab, sizes = components(land, W, H)
        local pieces, maxSize = 0, 0
        for _, s in pairs(sizes) do
            pieces = pieces + 1
            if s > maxSize then maxSize = s end
        end
        print(string.format(
            "[Heightmap] 参数验收：陆地设定 %.0f%% → 实际 %.1f%%，离散度 %.0f → 块数 %d，最大块 %.1f%%",
            landRatio * 100, landCount * 100.0 / n, dispersion, pieces, maxSize * 100.0 / n))
    end

    -- ⑦ 离海距离（群系湿润度要用）
    local dLand = {}
    for i = 0, n - 1 do
        if land[i] then dLand[i] = 0 else dLand[i] = nil end
    end
    do
        local q, head, tail = {}, 1, 0
        for i = 0, n - 1 do
            if not land[i] then
                dLand[i] = 0
                tail = tail + 1
                q[tail] = i
            end
        end
        while head <= tail do
            local j = q[head]
            head = head + 1
            local y = j // W
            local x = j % W
            local d = dLand[j] + 1
            if y > 0 then local t = j - W; if dLand[t] == nil then dLand[t] = d; tail = tail + 1; q[tail] = t end end
            if y < H - 1 then local t = j + W; if dLand[t] == nil then dLand[t] = d; tail = tail + 1; q[tail] = t end end
            if x > 0 then local t = j - 1; if dLand[t] == nil then dLand[t] = d; tail = tail + 1; q[tail] = t end end
            if x < W - 1 then local t = j + 1; if dLand[t] == nil then dLand[t] = d; tail = tail + 1; q[tail] = t end end
        end
    end

    -- ⑧ 群系（阈值与 WorldGenLua 保持一致，免得两套世界风格不同）
    local biome = {}
    for y = 0, H - 1 do
        local lat = math.abs(y / (H - 1) - 0.5) * 2
        local latT = lat * lat * 0.85
        local latDeg = lat * 90.0
        local humLat
        if latDeg < 25 then
            humLat = 0.95 - (latDeg / 25) * 0.55
        elseif latDeg < 50 then
            humLat = 0.40 + ((latDeg - 25) / 25) * 0.45
        elseif latDeg < 70 then
            humLat = 0.85 - ((latDeg - 50) / 20) * 0.35
        else
            humLat = 0.50 - ((latDeg - 70) / 20) * 0.30
        end
        local base = y * W
        for x = 0, W - 1 do
            local i = base + x
            if not land[i] then
                biome[i] = -1
            else
                local hv = elev[i]
                -- climate -1..1：整体升温/降温。热 → 沙漠多、冰原少
                local temp = 1.0 - latT - hv * 0.55 + climate * 0.30
                local inland = math.min(1.0, (dLand[i] or 0) / math.max(10, math.floor(math.min(W, H) * 0.10)))
                -- humidity -1..1：整体增湿/减湿
                local hum = humLat - hv * 0.25 - inland * 0.30 + humidity * 0.35
                if hum < 0 then hum = 0 elseif hum > 1 then hum = 1 end
                local b
                -- 雪峰/裸岩用分位数阈值（M.SNOW_THR / M.ROCK_THR），
                -- 否则源图的冰川会连成贯穿全图的白色条带
                if hv >= (M.SNOW_THR or 0.95) and temp < 0.55 then b = 10
                elseif hv >= (M.ROCK_THR or 0.88) then b = 9
                elseif temp < 0.02 then b = 0
                elseif temp < 0.10 then b = 1
                elseif temp < 0.26 then b = 2
                elseif temp > 0.52 and hum < 0.18 then b = 7
                elseif temp > 0.52 and hum < 0.38 then b = 6
                elseif hum < 0.22 then b = 5
                elseif hum < 0.42 then b = 4
                elseif temp > 0.62 and hum > 0.85 then b = 8
                else b = 3 end
                biome[i] = b
            end
        end
    end

    -- ⑧ D8 流量累积（河流用）
    local acc = {}
    do
        local recv = {}
        for i = 0, n - 1 do recv[i] = -1 end
        local DY = { -1, 1, 0, 0, -1, -1, 1, 1 }
        local DX = { 0, 0, -1, 1, -1, 1, -1, 1 }
        local DD = { 1, 1, 1, 1, 1.4142, 1.4142, 1.4142, 1.4142 }
        for y = 0, H - 1 do
            local base = y * W
            for x = 0, W - 1 do
                local i = base + x
                if land[i] then
                    local hv = elev[i]
                    local best, bi = 0, -1
                    for d = 1, 8 do
                        local ny, nx = y + DY[d], x + DX[d]
                        if ny >= 0 and nx >= 0 and ny < H and nx < W then
                            local j = ny * W + nx
                            if land[j] then
                                local s = (hv - elev[j]) / DD[d]
                                if s > best then best, bi = s, j end
                            end
                        end
                    end
                    recv[i] = bi
                end
            end
        end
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
    end

    if M.DEBUG then
        print(string.format("[Heightmap] %d 张图 → %dx%d，陆地 %.1f%%，耗时 %.0f ms",
            used, W, H, landCount / n * 100, (os.clock() - t0) * 1000))
    end

    return elev, biome, land, acc, W, H
end

return M
