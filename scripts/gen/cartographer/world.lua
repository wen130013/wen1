-- 地形阶段：板块造山 → 填洼 → 各级侵蚀 → 得到最终高程（移植自 world.ts 的 terrainStage）。
-- 第一版只做地形，不含气候/群系/政区/聚落。
local terrain = require("gen.cartographer.terrain")
local erosion = require("gen.cartographer.erosion")
local hydrology = require("gen.cartographer.hydrology")
local util = require("gen.cartographer.util")
local climate = require("gen.cartographer.climate")

local M = {}

-- 与上游 TUNE 一致（world.ts:24）
M.TUNE = {
    -- cIters 从上游的 80 降到 12（2026-10-31）：粗侵蚀是最大耗时项，
    --   且我们这个版本的地形本来就比上游平缓，跑满 80 次收益很低。
    -- ⚠️ 2026-10-31 实测：cIters 不能降。
    --   试过 15 次 + ckf 加大 5 倍 → 地形停在"噪声未整理"状态（384px 纯高程一片灰雾，
    --   没有山脊和河谷）。80 次是让地形收敛到结构清晰所需的最小量，不是可以线性压缩的。
    --   要提速只能换别的方向（见 CartographerSource 的尺寸上限）。
    cBase = 1.3, cIters = 80, ckf = 0.14, cUplift = 0.07, cDiff = 0.02,
    spIters = 6, kf = 0.0028, uplift = 0.012, diffusion = 0.015, drops = 0.45,
}

-- 全部参数一律以 cartographer/src/gen/types.ts 的 DEFAULT_PARAMS 为准（2026-10-30 逐项核对）。
-- ⚠️ 之前 latSouth 抄成 −40、latNorth 抄成 62、coastRoughness 抄成 0.5，
--    纬度错到南半球，会让气候带完全反掉。
M.DEFAULTS = {
    seed = "aurelia",
    width = 512,
    height = 320,
    landRatio = 0.36,
    plates = 14,
    mountains = 1.0,
    erosion = 1.0,
    coastRoughness = 0.55,
    rainfall = 1.0,
    temperature = 0,
    latNorth = 64,
    latSouth = 14,
    naming = "auto",
    settlements = true,
    terrainVariant = 0,
    placeVariant = 0,
}

-- 高程最大值压回合理范围的抽样（每 7 格取 1，与上游一致）
local function capPeak(elev, N, mountains)
    local samples = {}
    local n = 0
    for i = 0, N - 1, 7 do
        if elev[i] > 0 then
            n = n + 1
            samples[n] = elev[i]
        end
    end
    if n == 0 then return end
    table.sort(samples)
    local mx = samples[math.floor(n * 0.998) + 1] or samples[n]
    local target = 5.0 * (0.55 + 0.45 * mountains)
    if mx > target then
        local k = target / mx
        for i = 0, N - 1 do
            if elev[i] > 0 then elev[i] = math.max(0.002, elev[i] * k) end
        end
    end
end

local function clamp01(x, a, b)
    if x < a then return a elseif x > b then return b end
    return x
end

--- 生成地形。
---@param p table 见 M.DEFAULT_PARAMS
---@param rngTerrain table
---@param rngErode table
---@param progress fun(stage:string, frac:number)|nil
---@return table { elev, basins, kmPerCell }
function M.generate(p, rngTerrain, rngErode, progress, rngClimate)
    local TUNE = M.TUNE
    local W, H = p.width, p.height
    local N = W * H
    local kmPerCell = 6000 / W
    rngClimate = rngClimate or rngTerrain

    local report = progress or function() end
    -- 分帧让出：report 里若在协程中，yield 出去让主循环刷新 UI 与进度条。
    --   不在协程里（无头测试）时 coroutine.yield 会报错，所以先判断。
    local canYield = coroutine.isyieldable and coroutine.isyieldable()
    local function tick(stage, frac)
        report(stage, frac)
        if canYield then coroutine.yield() end
    end

    tick("板块运动与造山", 0.02)
    -- 板块造山占 2%~18% 这段进度：内部逐行回报，避免进度条长时间停在 2%
    local base = terrain.buildTerrain(p, rngTerrain, kmPerCell, function(row, total)
        tick("板块运动与造山", 0.02 + 0.16 * (row / total))
    end)
    local elev, uplift = {}, {}
    for i = 0, N - 1 do
        elev[i] = base.elev[i]
        uplift[i] = base.uplift[i]
    end
    -- 🔴 2026-11-21 降峰值：base 的两个全图数组已经拷进 elev/uplift，
    --   后续只用到 base.basins → 立刻断开引用（768² 省 32MB）
    base.elev = nil
    base.uplift = nil

    -- —— 侵蚀：四道工序全部保留（2026-10-31 实测后确认缺一不可）——
    --   粗侵蚀      ：把随机噪声整理成有结构的大陆（缺 → 大团块）
    --   流水下切    ：冲出主干河谷与树枝状水系
    --   雨滴冲刷    ：细密冲沟（缺 → 画面发糊）
    --   热力风化    ：陡坡碎石、锐利坡面（缺 → 没有棱角）
    -- 之前试过砍掉后两道省时间，结果画面明显变糊（对照上游 768 纯高程一眼看出）。
    -- 2026-11-21 降峰值：阶段切换处强制回收，避免上一阶段的临时数组堆积
    collectgarbage("collect")
    tick("填平噪声洼地", 0.18)
    hydrology.fillSmallDepressions(elev, W, H, 60, 0.06)

    local cIters = util.round(TUNE.cIters * math.min(1.5, p.erosion))
    if cIters > 0 then
        local up = {}
        for i = 0, N - 1 do
            up[i] = elev[i] > 0 and (uplift[i] + TUNE.cBase * elev[i]) or 0
        end
        erosion.coarseErosion(elev, up, W, H,
            -- ⚠️ 2026-10-31：上游用 W/256 让粗网格恒为 256×256（计算量恒定），
            --   但大图上每个粗格会被拉伸成 3×3 甚至 6×6 像素 → 地形呈条带/漩涡状（768px 实测）。
            --   改成让粗网格随尺寸增长（上限 384），保住结构、代价是可接受的时间。
            math.max(2, util.round(W / math.min(384, math.max(256, W / 2)))), cIters,
            { kf = TUNE.ckf, m = 0.5, upliftRate = TUNE.cUplift, diffusion = TUNE.cDiff },
            function(i) tick("构造抬升与流水下切", 0.2 + 0.12 * (i / cIters)) end)
    end

    capPeak(elev, N, p.mountains)

    local iters = util.round(TUNE.spIters * p.erosion)
    if iters > 0 then
        erosion.streamPowerErosion(elev, uplift, W, H, iters,
            -- ⚠️ fineYield = true：这是「流水下切」，只有 6 次迭代，
            --   但每次在 1024 尺寸要跑数秒（priorityFlood 全图）。
            --   必须内部细化让出，否则浏览器判定页面无响应。
            --   （粗侵蚀 80 次迭代不走细粒度，见 coarseErosion 里的说明。）
            { kf = TUNE.kf, m = 0.5, upliftRate = TUNE.uplift,
              diffusion = TUNE.diffusion, fineYield = true },
            -- ⚠️ 2026-11-21：回调改成 (迭代号, 迭代内进度 0~1)。
            function(i, sub)
                -- 2026-11-21 降峰值：每次迭代结束回收一次
                if sub == 1.0 then collectgarbage("collect") end
                tick("流水下切 · 树枝状水系", 0.34 + 0.12 * ((i + (sub or 1)) / iters))
            end)
    end

    -- —— 细节层：雨滴冲刷 + 热力风化（2026-10-31 补回）——
    -- ⚠️ 这两道**不能砍**。实测对比上游 768 纯高程：
    --   砍掉后地形只剩大团块，出现"流动纹理"（用户说的漩涡感），
    --   补回后才有细密的树枝状冲沟和锐利坡面 —— 这正是画面的"锐度"来源。
    -- 雨滴数按格数比例给，大图自动更多；这里用 0.25 而不是上游 0.45 换取速度。
    --
    -- 🔴 2026-11-21 降峰值：uplift 只在侵蚀阶段用（粗侵蚀 + 流水下切），
    --   之后全程不再引用 → 立刻放掉（768² 省 16MB）。
    uplift = nil
    -- 2026-11-21 降峰值：阶段切换处强制回收，避免上一阶段的临时数组堆积
    collectgarbage("collect")
    tick("雨滴冲刷与沉积", 0.50)
    local protect = M.protectedBasins(elev, W, H)
    -- 2026-11-21 降峰值：protectedBasins 内部会建 priorityFlood 的
    --   filled/dir/order（各 16MB）+ findDepressions 的 label，共约 64MB。
    --   它一返回这些就都是垃圾了，立刻回收再进雨滴阶段。
    collectgarbage("collect")
    local drops = util.round(N * 0.45 * p.erosion)
    if drops > 0 then
        local __lastGc = 0
        erosion.dropletErosion(elev, W, H, drops, rngErode, 0.12,
            function(f)
                -- 2026-11-21 降峰值：雨滴阶段占总时长约 1/4，期间产生的
                --   临时垃圾不回收的话峰值会顶到 310MB。每 10% 收一次。
                if f - __lastGc >= 0.10 then
                    __lastGc = f
                    collectgarbage("collect")
                end
                tick("雨滴冲刷与沉积", 0.50 + 0.14 * f)
            end)
    end

    -- 2026-11-21 降峰值：阶段切换处强制回收，避免上一阶段的临时数组堆积
    collectgarbage("collect")
    tick("热力风化", 0.66)
    erosion.thermalErosion(elev, W, H, util.round(12 * p.erosion) + 2, 0.9 * (kmPerCell / 5.86), 0.3)

    -- 雨滴沉积会把湖盆填平，恢复湖底
    for i, h in pairs(protect) do
        if elev[i] > h then elev[i] = h end
    end

    -- 侵蚀可能挖出的新小坑再填一次
    hydrology.fillSmallDepressions(elev, W, H, 80, 0.06)

    -- —— 气候与群系（参数 rainfall / temperature / latNorth / latSouth 在这里生效）——
    -- 2026-11-21 降峰值：阶段切换处强制回收，避免上一阶段的临时数组堆积
    collectgarbage("collect")
    tick("海岸线与大陆架", 0.72)
    local land = {}
    for i = 0, N - 1 do land[i] = elev[i] > 0 and 1 or 0 end
    local coastDist = util.signedDistance(land, W, H)
    -- 2026-11-21 降峰值：land 只为算 coastDist 而建，用完立刻放掉（16MB）
    land = nil
    collectgarbage("collect")

    -- 2026-11-21 降峰值：阶段切换处强制回收，避免上一阶段的临时数组堆积
    collectgarbage("collect")
    tick("大气环流与降水", 0.78)
    -- 与上游一致：每个场各 fork 一条随机流，避免互相消耗随机数
    local temperature = climate.temperatureField(p, elev, coastDist, W, H, rngClimate:fork())
    local precip = climate.precipitationField(p, elev, temperature, W, H, kmPerCell, rngClimate:fork())

    -- —— 水文：径流 → 汇流 → 湖泊 → 河流 ——
    -- 2026-11-21 降峰值：阶段切换处强制回收，避免上一阶段的临时数组堆积
    collectgarbage("collect")
    print("[Stage] 汇流与湖泊"); tick("汇流与湖泊", 0.82)
    local runoff, lakeEvap = {}, {}
    for i = 0, N - 1 do
        local pr = precip[i]
        local e = climate.pet(temperature[i])
        -- Budyko 型径流：干旱区几乎全部蒸发
        local aridity = e / pr
        local ratio = (1 + aridity ^ 2.2) ^ (-1 / 2.2)
        runoff[i] = elev[i] > 0 and (pr * ratio) / 1000 or 0
        lakeEvap[i] = math.max(0, e * 1.05 - pr * 0.9) / 1000
    end
    local route = M.routingSurface(elev, W, H, rngClimate:fork())
    local hydro = hydrology.hydrology(route, runoff, lakeEvap, W, H)
    -- 🔴 2026-11-21 降内存峰值：route / lakeEvap 到这一步已经用完
    --   （hydrology 内部已把它们的结果折进 hydro），各 16MB（768²）。
    route = nil
    lakeEvap = nil
    -- hydro 里下游只用得到 dir / flow / lakeId / lakeLevel / lakes，
    -- order（拓扑序）只有 hydrology 内部用 → 立刻放掉，省 16MB
    if hydro.order then hydro.order = nil end
    collectgarbage("step")
    -- 湖面高度按真实地形重算（扰动只影响流向）
    for _, lk in ipairs(hydro.lakes) do
        if #lk.cells > 0 then
            local lv, rim = -math.huge, math.huge
            for _, c in ipairs(lk.cells) do
                if elev[c] > lv then lv = elev[c] end
                for _, o in ipairs({ 1, -1, W, -W }) do
                    local j = c + o
                    if j >= 0 and j < N and hydro.lakeId[j] < 0 and elev[j] > 0 then
                        if elev[j] < rim then rim = elev[j] end
                    end
                end
            end
            lk.level = math.min(lv, rim)
            for _, c in ipairs(lk.cells) do hydro.lakeLevel[c] = lk.level end
        end
    end

    -- 2026-11-21 降峰值：阶段切换处强制回收，避免上一阶段的临时数组堆积
    collectgarbage("collect")
    print("[Stage] 河流与下切"); tick("河流与下切", 0.86)
    -- 阈值按本实现的流量分位算（见 hydrology.riverThreshold 的注释）
    --
    -- 🔴 2026-11-20（用户："它这个河流同样很乱"）：
    --   原来这里硬编码 0.80 —— 那是「前 20% 的流量格都算河道」，
    --   而 hydrology.riverThreshold 自己的文档默认值就是 0.92（约 8%）。
    --   0.80 直接把河道量翻了两倍半，看起来就是乱七八糟。
    --   改成 0.92，并接到面板的「湿润度」参数（越湿 → 河越多）。
    --   湿润度在 CartographerSource 里被折成 p.rainfall（1.0 为中位，范围约 0.4~1.9）。
    --
    -- 🔴 2026-11-21 修（用户截图："attempt to call a nil value (field 'getenv')"）：
    --   **网页运行时没有 os.getenv**，直接调用会抛错 → 真实模式整个生成失败。
    --   本项目其它地方都写成 `os.getenv and os.getenv(...)`，这里漏了。
    local envQ = os.getenv and tonumber(os.getenv("RIVER_Q") or "")
    local riverQ = envQ
    if not riverQ then
        local rain = tonumber(p.rainfall) or 1.0
        riverQ = 0.92 - (rain - 1.0) * 0.05
        if riverQ < 0.86 then riverQ = 0.86 end
        if riverQ > 0.96 then riverQ = 0.96 end
    end
    local riverThr = hydrology.riverThreshold(hydro.flow, W, elev, H, riverQ)
    local rivers = M.extractRivers(hydro, elev, W, H, riverThr)
    M.carveRivers(elev, hydro, W, H, riverThr)

    -- 2026-11-21 降峰值：阶段切换处强制回收，避免上一阶段的临时数组堆积
    collectgarbage("collect")
    print("[Stage] 生物群系"); tick("生物群系", 0.9)
    local biome = {}
    local nFallback = 0
    for i = 0, N - 1 do
        if elev[i] <= 0 then
            biome[i] = climate.Biome.Ocean
        else
            -- 坡度：用中心差分估算（yp/ym 已经是行首偏移，不能再加 x）
            local x = i % W
            local y = (i - x) // W
            local xm = x > 0 and i - 1 or i
            local xp = x < W - 1 and i + 1 or i
            local ym = y > 0 and i - W or i
            local yp = y < H - 1 and i + W or i
            local gx = (elev[xp] - elev[xm]) / (2 * kmPerCell)
            local gy = (elev[yp] - elev[ym]) / (2 * kmPerCell)
            local slope = math.sqrt(gx * gx + gy * gy)
            local tv = temperature[i]
            local pv = precip[i]
            local cv = coastDist[i] or 0
            if tv == nil or pv == nil then
                nFallback = nFallback + 1
                tv = tv or 10
                pv = pv or 500
            end
            biome[i] = climate.classifyBiome(elev[i], tv, pv, slope, cv)
        end
    end
    if nFallback > 0 then
        print(string.format("[Carto] ⚠️ %d 格缺少温度/降水，已用默认值", nFallback))
    end

    print("[Stage] 完成"); tick("完成", 1.0)
    return {
        elev = elev, basins = base.basins, kmPerCell = kmPerCell, W = W, H = H,
        biome = biome, temperature = temperature, precipitation = precip, coastDist = coastDist,
        hydro = hydro, rivers = rivers, runoff = runoff,
    }
end

--- 汇流用的"扰动地表"：陆上叠加低频微地形，让平原上的水流汇成树枝状
--- 而不是一排排平行直线。真实高度不改，只用于算流向。
---@return table
function M.routingSurface(elev, W, H, rng)
    local Noise = require("gen.cartographer.noise")
    local n = Noise.new(rng)
    local out = {}
    local s = 1024 / W
    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local i = y * W + x
            local h = elev[i]
            if h <= 0 then
                out[i] = h
            else
                -- 两个尺度的微洼：~40 格的汇水盆与 ~12 格的细谷
                local u = (x * s) / 40
                local v = (y * s) / 40
                local m = n:fbm(u, v, 3) * 0.04 + n:fbm(u * 3.3 + 7, v * 3.3 - 3, 2) * 0.012
                -- 离海岸很近时收敛到原值，避免改变入海口
                local fade = math.min(1, h / 0.02)
                out[i] = math.max(0.0005, h + m * fade)
            end
        end
    end
    return out
end

--- 从汇流结果提取河流折线（源头 → 汇点），过滤掉过短和贴着干流并行的支流
---@return table[] { points = {x,y,...}, flow = {...} }
function M.extractRivers(hydro, elev, W, H, thr, reuse)
    local N = W * H
    local dir, flow, lakeId = hydro.dir, hydro.flow, hydro.lakeId

    -- 🔴 2026-11-21 修 OOM：「河流与下切」阶段实测涨 172MB，主要是这里
    --   三个全图数组（isRiver / hasUp / occ，各约 14MB）+ paths 里的 cells 小表。
    --   前两个改为复用（occ 是稀疏写、留着不影响正确性）。
    local isRiver, hasUp
    if reuse then
        isRiver, hasUp = reuse.isRiver, reuse.hasUp
        for i = 0, N - 1 do isRiver[i] = nil; hasUp[i] = nil end
    else
        isRiver, hasUp = {}, {}
    end
    for i = 0, N - 1 do
        isRiver[i] = (flow[i] >= thr and elev[i] > 0 and lakeId[i] < 0) and 1 or 0
    end
    -- 有上游河道的格不是源头
    for i = 0, N - 1 do
        if isRiver[i] == 1 and dir[i] >= 0 then hasUp[dir[i]] = 1 end
    end

    local paths = {}
    for h = 0, N - 1 do
        if isRiver[h] == 1 and not hasUp[h] then
            local cells = {}
            local c = h
            local toSea = false
            for _ = 1, N do
                cells[#cells + 1] = c
                local t = dir[c]
                if t < 0 then break end
                if elev[t] <= 0 or lakeId[t] >= 0 then
                    cells[#cells + 1] = t
                    toSea = true
                    break
                end
                c = t
            end
            paths[#paths + 1] = { cells = cells, mouthFlow = flow[cells[#cells]] or 0, toSea = toSea }
        end
    end
    table.sort(paths, function(a, b) return a.mouthFlow > b.mouthFlow end)

    -- 占据栅格：已接纳河道周围 R 格
    local R = math.max(3, util.round(6 * (W / 1024)))
    local occ = {}
    local function mark(c)
        local cx = c % W
        local cy = (c - cx) // W
        for dy = -R, R do
            local y = cy + dy
            if y >= 0 and y < H then
                for dx = -R, R do
                    local x = cx + dx
                    if x >= 0 and x < W and dx * dx + dy * dy <= R * R then
                        occ[y * W + x] = 1
                    end
                end
            end
        end
    end

    local visited = {}
    local rivers = {}
    for _, pp in ipairs(paths) do
        -- 截到与已有河道的汇合点为止
        local own, joins = {}, false
        for _, c in ipairs(pp.cells) do
            own[#own + 1] = c
            if visited[c] then joins = true; break end
        end
        if #own >= 7 then
            -- 大部分河段贴着已有河道并行 → 视觉上的"梳齿支流"，丢弃
            local upto = joins and math.max(0, #own - (R + 3)) or #own
            local near = 0
            for k = 1, upto do if occ[own[k]] then near = near + 1 end end
            local reject = upto > 0 and (near / upto) > (joins and 0.5 or 0.35)
            if not reject then
                if not joins and #own < 18 and pp.mouthFlow < thr * 3 then
                    -- 又短又小的入海小溪
                else
                    local pts, fl = {}, {}
                    for k, c in ipairs(own) do
                        pts[#pts + 1] = (c % W) + 0.5
                        pts[#pts + 1] = (c // W) + 0.5
                        fl[#fl + 1] = flow[c] or 0
                    end
                    for _, c in ipairs(own) do
                        if not visited[c] then visited[c] = 1; mark(c) end
                    end
                    rivers[#rivers + 1] = { points = pts, flow = fl, toSea = pp.toSea }
                end
            end
        end
    end
    return rivers
end

--- 河谷：沿河道轻微下切，让河流嵌在地表里
function M.carveRivers(elev, hydro, W, H, thr)
    local N = W * H
    thr = thr * 0.5
    local flow, lakeId = hydro.flow, hydro.lakeId
    local nb = util.neighbors8(W)
    local off = nb.off
    local cut = {}
    for i = W + 1, N - W - 2 do
        if not (elev[i] <= 0 or lakeId[i] >= 0 or flow[i] < thr) then
            local d = math.min(0.06, 0.012 * math.log(flow[i] / thr + 1))
            if d > (cut[i] or 0) then cut[i] = d end
            for k = 0, 7 do
                local j = i + off[k]
                if d * 0.45 > (cut[j] or 0) then cut[j] = d * 0.45 end
            end
        end
    end
    for i = 0, N - 1 do
        if (cut[i] or 0) > 0 and elev[i] > 0 and lakeId[i] < 0 then
            elev[i] = math.max(math.min(elev[i], 0.004), elev[i] - cut[i])
        end
    end
end

--- 记录大型洼地的地形高度（供 erosion 之后恢复）
---@return table 0-based 索引 → 原高度
function M.protectedBasins(elev, W, H)
    local flood = hydrology.priorityFlood(elev, W, H, 1e-6)
    local res = hydrology.findDepressions(elev, flood.filled, W, H, 0.004)
    local m = {}
    for _, d in ipairs(res.list) do
        if #d.cells >= 40 and d.maxDepth >= 0.05 then
            for _, c in ipairs(d.cells) do m[c] = elev[c] end
        end
    end
    return m
end

return M
