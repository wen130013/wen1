-- 水文：Priority-Flood 填洼 + 汇流（移植自 cartographer/src/gen/hydrology.ts）。
-- 第一阶段只用到 priorityFlood / findDepressions / fillSmallDepressions。
local util = require("gen.cartographer.util")

local M = {}

--- Priority-Flood + ε（Barnes 2014）：从海洋向内陆淹没，得到无洼地表面与排水方向。
---@param elev table 0-based
---@param W integer
---@param H integer
---@param eps number|nil
---@param onProgress function|nil 可选的让出钩子，每处理 16384 个格调一次
---@return table { filled, dir, order }
function M.priorityFlood(elev, W, H, eps, onProgress, reuse)
    eps = eps or 1e-5
    local N = W * H
    -- 🔴 2026-11-21 修 OOM（浏览器 768 实测堆到 425MB 被杀）：
    --   原来每次调用都新建 filled/dir/order 三个全图数组 →
    --   768 尺寸约 42MB/次，而 streamPowerErosion 每次迭代调一次
    --   （粗侵蚀 80 次 + 流水 6 次），瞬时分配把堆推爆。
    --   现在接受可选的 reuse 表，由调用方在循环外建一次、反复用。
    local filled, dir, order, heap
    if reuse then
        filled, dir, order = reuse.filled, reuse.dir, reuse.order
        -- ⚠️ 必须完整覆写 0..N-1：这三个数组只在下面部分分支里被写，
        --   不清空就会读到上一轮的脏值（会算出错误地形且不报错）。
        for i = 0, N - 1 do
            filled[i] = elev[i]
            dir[i] = -2
            order[i] = nil
        end
        -- 堆复用：reset 只清 size，保留已扩容的 keys/vals 数组（省 18MB/次）
        heap = reuse.heap
        if heap then heap:reset() else heap = util.newHeap(1 << 16) end
    else
        filled = {}
        for i = 0, N - 1 do filled[i] = elev[i] end
        dir = {}
        for i = 0, N - 1 do dir[i] = -2 end
        order = {}
        heap = util.newHeap(1 << 16)
    end
    local nb = util.neighbors8(W)
    local off, dx, dy = nb.off, nb.dx, nb.dy
    local n = 0

    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local i = y * W + x
            if elev[i] <= 0 or x == 0 or y == 0 or x == W - 1 or y == H - 1 then
                dir[i] = -1
            end
        end
    end

    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local i = y * W + x
            if dir[i] ~= -1 then goto continue end
            do
                local open = false
                local edge = x == 0 or y == 0 or x == W - 1 or y == H - 1
                for k = 0, 7 do
                    local valid = true
                    if edge then
                        local nx, ny = x + dx[k + 1], y + dy[k + 1]
                        if nx < 0 or ny < 0 or nx >= W or ny >= H then valid = false end
                    end
                    if valid and dir[i + off[k]] == -2 then
                        open = true
                        break
                    end
                end
                if open then
                    heap:push(elev[i], i)
                else
                    order[n] = i
                    n = n + 1
                end
            end
            ::continue::
        end
    end

    -- 🔴 2026-11-21：1024×1024 时这个循环要跑 104 万格，桌面单次要 1 秒以上、
    --   浏览器更久。中间不让出 → 浏览器判定页面无响应。
    --
    -- ⚠️ 粒度很关键：原来定 16384 格 → 1024 尺寸下正好 64 段，
    --   而 ScenarioEditor 的"每帧最多跑 64 段"安全阀也是 64 →
    --   两者撞在一起，一帧要跑完整整一次 priorityFlood（2 秒多），
    --   浏览器照样判无响应。改成 4096 格（1024 时 256 段），
    --   保证时间检查总能先触发。
    local yieldEvery = onProgress and 4096 or 0
    local sinceYield = 0
    while heap.size > 0 do
        local c = heap:pop()
        order[n] = c
        n = n + 1
        if yieldEvery > 0 then
            sinceYield = sinceYield + 1
            if sinceYield >= yieldEvery then
                sinceYield = 0
                onProgress(n / N)
            end
        end
        local hc = filled[c]
        local cx = c % W
        local cy = (c - cx) // W
        local edge = cx == 0 or cy == 0 or cx == W - 1 or cy == H - 1
        for k = 0, 7 do
            local valid = true
            if edge then
                local x, y = cx + dx[k + 1], cy + dy[k + 1]
                if x < 0 or y < 0 or x >= W or y >= H then valid = false end
            end
            if valid then
                local j = c + off[k]
                if dir[j] == -2 then
                    dir[j] = c
                    local hj = elev[j]
                    local f = hj > hc + eps and hj or hc + eps
                    filled[j] = f
                    heap:push(f, j)
                end
            end
        end
    end

    -- ⚠️ order 是 0-based 表（order[0]..order[n-1]），Lua 的 #order 对它返回 0，
    --   必须把元素个数一并返回，否则调用方拿 #order=0 会认为没有格子。
    return { filled = filled, dir = dir, order = order, orderN = n }
end

--- 连通的洼地区域（填洼深度 > minDepth）
---@param reuse table|nil 复用缓冲 { label = {} }
---@return table { label, list }
function M.findDepressions(elev, filled, W, H, minDepth, reuse)
    local N = W * H
    -- 🔴 2026-11-21 修 OOM：label 是全图数组（768² 约 14MB），
    --   原来每次调用都新建。改为可由调用方传入复用表。
    --   ⚠️ 必须全量重置为 -1（后面只写「是洼地」的格子，不清会读到旧标签）。
    local label
    if reuse then
        label = reuse.label
        for i = 0, N - 1 do label[i] = -1 end
    else
        label = {}
        for i = 0, N - 1 do label[i] = -1 end
    end
    local list = {}
    local nb = util.neighbors8(W)
    local off, dx, dy = nb.off, nb.dx, nb.dy
    local queue = {}

    for s = 0, N - 1 do
        if label[s] == -1 and filled[s] - elev[s] > minDepth and elev[s] > 0 then
            local id = #list
            local qh, qt = 0, 0
            queue[qt] = s
            qt = qt + 1
            label[s] = id
            local spill, maxDepth = -math.huge, 0
            local cells = {}
            while qh < qt do
                local c = queue[qh]
                qh = qh + 1
                cells[#cells + 1] = c
                if filled[c] > spill then spill = filled[c] end
                local dep = filled[c] - elev[c]
                if dep > maxDepth then maxDepth = dep end
                local cx = c % W
                local cy = (c - cx) // W
                for k = 0, 7 do
                    local x, y = cx + dx[k + 1], cy + dy[k + 1]
                    if x >= 0 and y >= 0 and x < W and y < H then
                        local j = c + off[k]
                        if label[j] == -1 and filled[j] - elev[j] > minDepth and elev[j] > 0 then
                            label[j] = id
                            queue[qt] = j
                            qt = qt + 1
                        end
                    end
                end
            end
            list[#list + 1] = { cells = cells, spill = spill, maxDepth = maxDepth }
        end
    end
    return { label = label, list = list }
end

--- 部分填洼：小而浅的洼地直接填平，大而深的保留（之后成湖）。
---@return integer 保留下来的洼地数
--- 部分填洼：小而浅的洼地直接填平，大而深的保留（之后成湖）。
---@return integer 保留下来的洼地数
function M.fillSmallDepressions(elev, W, H, minArea, minDepth)
    local flood = M.priorityFlood(elev, W, H, 1e-5)
    local filled = flood.filled
    local res = M.findDepressions(elev, filled, W, H, 1e-6)
    local kept = 0
    for _, d in ipairs(res.list) do
        if #d.cells >= minArea and d.maxDepth >= minDepth then
            kept = kept + 1
        else
            for _, c in ipairs(d.cells) do elev[c] = filled[c] end
        end
    end
    return kept
end

--- 拓扑序：下游在前
---@return integer[]
function M.topoOrder(dir, N)
    local start = {}
    for i = 0, N do start[i] = 0 end
    for i = 0, N - 1 do
        if dir[i] >= 0 then start[dir[i] + 1] = start[dir[i] + 1] + 1 end
    end
    for i = 0, N - 1 do start[i + 1] = start[i + 1] + start[i] end
    local pos = {}
    for i = 0, N - 1 do pos[i] = start[i] end
    local donors = {}
    for i = 0, N - 1 do
        if dir[i] >= 0 then
            local p = pos[dir[i]]
            donors[p] = i
            pos[dir[i]] = p + 1
        end
    end
    local out = {}
    local n = 0
    for i = 0, N - 1 do
        if dir[i] < 0 then out[n] = i; n = n + 1 end
    end
    for q = 0, n - 1 do
        local c = out[q]
        for k = start[c], start[c + 1] - 1 do
            out[n] = donors[k]
            n = n + 1
        end
    end
    return out, n
end

--- 在洼地内部，从湖面（汇）向外按高度淹没，使干涸的盆地底部流向湖泊
local function rerouteToward(dir, elev, seeds, W, H, label, id)
    local nb = util.neighbors8(W)
    local off, dx, dy = nb.off, nb.dx, nb.dy
    local heap = util.newHeap(1024)
    local seen = {}
    for _, s in ipairs(seeds) do
        heap:push(elev[s], s)
        seen[s] = true
    end
    while heap.size > 0 do
        local c = heap:pop()
        local cx = c % W
        local cy = (c - cx) // W
        for k = 0, 7 do
            local x, y = cx + dx[k + 1], cy + dy[k + 1]
            if x >= 0 and y >= 0 and x < W and y < H then
                local j = c + off[k]
                if not seen[j] and label[j] == id then
                    seen[j] = true
                    dir[j] = c
                    heap:push(elev[j], j)
                end
            end
        end
    end
end

--- 水文：径流汇流 + 湖泊水量平衡。
--- 进入洼地的水量若小于湖面蒸发，湖泊退缩到能平衡的面积（内流湖/盐湖），
--- 否则注满并从溢出口流出。
---@param elev table 0-based
---@param runoff table
---@param lakeEvap table
---@return table { dir, flow, lakes, lakeId, lakeLevel }
function M.hydrology(elev, runoff, lakeEvap, W, H)
    local N = W * H
    local flood = M.priorityFlood(elev, W, H, 1e-6)
    local filled, dir, order, orderN = flood.filled, flood.dir, flood.order, flood.orderN
    local dep = M.findDepressions(elev, filled, W, H, 0.004)
    local list, label = dep.list, dep.label

    -- 过小的洼地不成湖
    local isLake = {}
    for i, d in ipairs(list) do isLake[i - 1] = (#d.cells >= 4) end

    -- 每个洼地的出口格：流向指出洼地的那一格
    local outlet = {}
    for id = 0, #list - 1 do outlet[id] = -1 end
    for id, d in ipairs(list) do
        local idx = id - 1
        for _, c in ipairs(d.cells) do
            local t = dir[c]
            if t < 0 or label[t] ~= idx then
                outlet[idx] = c
                break
            end
        end
    end
    local outletOf = {}
    for i = 0, N - 1 do outletOf[i] = -1 end
    for idx, c in pairs(outlet) do
        if c >= 0 and isLake[idx] then outletOf[c] = idx end
    end
    local evapTotal = {}
    for id, d in ipairs(list) do
        local s = 0
        for _, c in ipairs(d.cells) do s = s + lakeEvap[c] end
        evapTotal[id - 1] = s
    end

    local flow = {}
    local inflow = {}
    local function accumulate(dirArr, ord, ordN)
        for i = 0, N - 1 do flow[i] = runoff[i] or 0 end
        local seq, n = ord, ordN
        if not seq then seq, n = M.topoOrder(dirArr, N) end
        for q = n - 1, 0, -1 do
            local c = seq[q]
            local id = outletOf[c]
            if id >= 0 then
                inflow[id] = flow[c]
                flow[c] = math.max(0, flow[c] - (evapTotal[id] or 0))
            end
            local t = dirArr[c]
            if t >= 0 then flow[t] = flow[t] + flow[c] end
        end
    end
    accumulate(dir, order, orderN)

    -- 湖泊水量平衡
    local lakes = {}
    local lakeId = {}
    local lakeLevel = {}
    for i = 0, N - 1 do
        lakeId[i] = -1
        lakeLevel[i] = 0 / 0   -- NaN
    end
    local newDir = {}
    for i = 0, N - 1 do newDir[i] = dir[i] end
    local rerouted = false

    for id, d in ipairs(list) do
        local idx = id - 1
        if isLake[idx] then
            local Q = inflow[idx] or 0
            local E = evapTotal[idx] or 0
            if Q >= E or E <= 0 then
                local cells = {}
                for i, c in ipairs(d.cells) do cells[i] = c end
                for _, c in ipairs(cells) do
                    lakeId[c] = #lakes
                    lakeLevel[c] = d.spill
                end
                lakes[#lakes + 1] = { cells = cells, level = d.spill, endorheic = false, dryCells = {} }
            else
                -- 退缩：从最低处开始注水，直到蒸发面积等于来水
                local cells = {}
                for i, c in ipairs(d.cells) do cells[i] = c end
                table.sort(cells, function(a, b) return elev[a] < elev[b] end)
                local meanE = E / #cells
                local k = math.floor(Q / meanE)
                rerouted = true
                if k < 3 then
                    local sink = cells[1]
                    rerouteToward(newDir, elev, { sink }, W, H, label, idx)
                    newDir[sink] = -1
                    lakes[#lakes + 1] = {
                        cells = {}, level = elev[sink], endorheic = true, dryCells = cells,
                    }
                else
                    local wet = {}
                    for i = 1, k do wet[i] = cells[i] end
                    local level = elev[wet[#wet]]
                    for _, c in ipairs(wet) do
                        lakeId[c] = #lakes
                        lakeLevel[c] = level
                    end
                    rerouteToward(newDir, elev, wet, W, H, label, idx)
                    for _, c in ipairs(wet) do newDir[c] = -1 end
                    local dry = {}
                    for i = k + 1, #cells do dry[#dry + 1] = cells[i] end
                    lakes[#lakes + 1] = { cells = wet, level = level, endorheic = true, dryCells = dry }
                end
            end
        end
    end

    if rerouted then
        for i = 0, N - 1 do
            local li = lakeId[i]
            if li >= 0 and lakes[li + 1] and lakes[li + 1].endorheic then newDir[i] = -1 end
        end
        for k in pairs(outletOf) do outletOf[k] = -1 end
        for idx, c in pairs(outlet) do
            if c >= 0 and isLake[idx] and newDir[c] ~= -1 then outletOf[c] = idx end
        end
        accumulate(newDir, nil)
    end

    -- 🔴 2026-11-21 降峰值：下面这个 return 之后，函数内所有局部变量都会
    --   失去引用。但 Lua 的 GC 不会立刻回收——调用方还要继续跑很久。
    --   这里只返回**下游真正需要**的 5 个字段，其余（isLake / outlet /
    --   outletOf / inflow / evapTotal / filled / order）在返回前主动断开，
    --   让 GC 能尽早释放（768² 合计约 100MB）。
    isLake, outlet, outletOf, inflow, evapTotal = nil, nil, nil, nil, nil
    filled, order = nil, nil
    return { dir = newDir, flow = flow, lakes = lakes, lakeId = lakeId, lakeLevel = lakeLevel }
end

--- 河流阈值：按**本实现自己的流量分布**取百分位，不套上游的绝对值。
---
--- 为什么不用上游的 90 * (W/1024)^2：
---   那个常数是原项目在它自己的流量刻度上校准的（1024 宽时流量可达几十上百）。
---   我们的流水侵蚀结果比原项目平缓一个量级（96 宽实测最大流量 3.25 vs 69.9），
---   套同一个绝对值 → 一格都筛不出来，整张图没有河。
---   改成取分位后，无论流量绝对数值是多少，都能筛出固定比例的河道。
---
---@param flow table 0-based 流量场
---@param W integer
---@param elev table 0-based 高程（只统计陆地格）
---@param H integer
---@param quantile number|nil 取第几分位（默认 0.92，约 8% 陆地成为河道）
---@return number
function M.riverThreshold(flow, W, elev, H, quantile)
    quantile = quantile or 0.92
    local N = W * H
    local vals = {}
    local cnt = 0
    -- 抽样统计（每 3 格取 1，避免全排序）
    for i = 0, N - 1, 3 do
        if (elev[i] or 0) > 0 and (flow[i] or 0) > 1e-6 then
            cnt = cnt + 1
            vals[cnt] = flow[i]
        end
    end
    if cnt == 0 then return 1e9 end   -- 没有流量 → 阈值无限大，不生成河
    table.sort(vals)
    local idx = math.floor(cnt * quantile) + 1
    if idx < 1 then idx = 1 elseif idx > cnt then idx = cnt end
    -- 保底：至少要比最小值大一点，避免全是 0
    return math.max(vals[idx], 1e-4)
end


return M
