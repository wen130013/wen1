-- 通用工具：分位数、欧氏距离变换、最小堆、邻域（移植自 cartographer/src/gen/util.ts）。
-- 数组一律 0-based 扁平表，与上游对齐；调用方负责不混用 1-based。
local dmath = require("gen.cartographer.dmath")

local M = {}

M.INF = 1e20

--- Lua 5.4 没有 math.round，上游 TS 用到它。
---@param x number
---@return integer
function M.round(x)
    return math.floor(x + 0.5)
end

local function utilRound(x)
    return math.floor(x + 0.5)
end


---@param x number
---@param a number
---@param b number
---@return number
function M.clamp(x, a, b)
    if x < a then return a elseif x > b then return b end
    return x
end

---@param a number
---@param b number
---@param x number
---@return number
function M.smoothstep(a, b, x)
    local t = M.clamp((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)
end

---@param a number
---@param b number
---@param t number
---@return number
function M.lerp(a, b, t)
    return a + (b - a) * t
end

--- 分位数（对副本排序）。arr 是 0-based 扁平表，长度 n。
---@param arr table
---@param n integer
---@param q number
---@return number
function M.quantile(arr, n, q)
    local tmp = {}
    for i = 0, n - 1 do tmp[i + 1] = arr[i] end
    table.sort(tmp)
    if n == 0 then return 0 end
    local idx = M.clamp(math.floor(q * (n - 1)), 0, n - 1) + 1
    return tmp[idx]
end

--- 最小堆（浮点键 + 整数值），移植自上游 MinHeap。
local MinHeap = {}
MinHeap.__index = MinHeap

---@param cap integer
---@return table
function M.newHeap(cap)
    local self = setmetatable({}, MinHeap)
    self.keys = {}
    self.vals = {}
    self.size = 0
    self.lastKey = 0
    return self
end

--- 清空但**保留已分配的数组容量**（2026-11-21，修 OOM 用）。
---   ⚠️ 为什么要保留：768² 时 keys+vals 会涨到约 59 万项 / 18MB，
---      而 priorityFlood 在侵蚀循环里被反复调用（粗侵蚀 80 次 + 流水 6 次）。
---      每次都新建 → 每次瞬时分配 18MB，浏览器 Lua 堆扛不住直接 OOM。
---   保留容量后只清 size，下一轮从下标 0 重新覆写，不会读到旧值
---   （push 总是先写 keys[i]/vals[i] 再自增，size 归零即等价于空堆）。
function MinHeap:reset()
    self.size = 0
    self.lastKey = 0
end

---@param k number
---@param v integer
function MinHeap:push(k, v)
    local i = self.size
    self.size = i + 1
    local keys, vals = self.keys, self.vals
    while i > 0 do
        local p = (i - 1) >> 1
        if keys[p] <= k then break end
        keys[i] = keys[p]
        vals[i] = vals[p]
        i = p
    end
    keys[i] = k
    vals[i] = v
end

--- 弹出最小值，返回值（键在 lastKey）
---@return integer
function MinHeap:pop()
    local keys, vals = self.keys, self.vals
    local top = vals[0]
    self.lastKey = keys[0]
    local n = self.size - 1
    self.size = n
    local k, v = keys[n], vals[n]
    local i = 0
    while true do
        local c = 2 * i + 1
        if c >= n then break end
        if c + 1 < n and keys[c + 1] < keys[c] then c = c + 1 end
        if keys[c] >= k then break end
        keys[i] = keys[c]
        vals[i] = vals[c]
        i = c
    end
    keys[i] = k
    vals[i] = v
    return top
end

--- 8 邻域偏移。off/dist 为 0-based。
---@param W integer
---@return table
function M.neighbors8(W)
    local dx = { 1, -1, 0, 0, 1, 1, -1, -1 }
    local dy = { 0, 0, 1, -1, 1, -1, 1, -1 }
    local off = {}
    local dist = {}
    for k = 0, 7 do
        off[k] = dy[k + 1] * W + dx[k + 1]
        dist[k] = k < 4 and 1.0 or math.sqrt(2)
    end
    return { off = off, dx = dx, dy = dy, dist = dist }
end

--- Felzenszwalb 精确欧氏距离变换：返回每格到最近 feature 格（mask=1）的距离。
---@param mask table 0-based，长度 W*H
---@param W integer
---@param H integer
---@return table 0-based Float32 等价表
function M.edt(mask, W, H, reuse)
    local n = math.max(W, H)
    local f, d, v, z = {}, {}, {}, {}
    -- 🔴 2026-11-21 降峰值：grid/out 各是全图数组（768² 各 16MB），
    --   而 signedDistance 会连着调两次 edt（正/负两张 mask）。
    --   传入 reuse 后两次共用同一对缓冲，省 32MB。
    local grid, out
    if reuse then
        grid, out = reuse.grid, reuse.out
    else
        grid, out = {}, {}
    end
    local total = W * H
    for i = 0, total - 1 do grid[i] = mask[i] ~= 0 and 0 or M.INF end

    local function pass(len)
        local k = 0
        v[0] = 0
        z[0] = -M.INF
        z[1] = M.INF
        for q = 1, len - 1 do
            local denom = 2 * q - 2 * v[k]
            local s = (f[q] + q * q - (f[v[k]] + v[k] * v[k])) / denom
            while s <= z[k] do
                k = k - 1
                denom = 2 * q - 2 * v[k]
                s = (f[q] + q * q - (f[v[k]] + v[k] * v[k])) / denom
            end
            k = k + 1
            v[k] = q
            z[k] = s
            z[k + 1] = M.INF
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
    end
    local out = out or {}
    for y = 0, H - 1 do
        local row = y * W
        for x = 0, W - 1 do f[x] = grid[row + x] end
        pass(W)
        for x = 0, W - 1 do out[row + x] = math.sqrt(d[x]) end
    end
    return out
end

--- 三次盒式模糊 ≈ 高斯模糊（原地）。
---@param src table 0-based
---@param W integer
---@param H integer
---@param radius number
---@param passes integer|nil
---@return table
function M.blur(src, W, H, radius, passes)
    passes = passes or 3
    local r = math.max(1, utilRound(radius))
    local tmp = {}
    local a = src
    local denom = 2 * r + 1
    local function cl(v, lo, hi)
        if v < lo then return lo elseif v > hi then return hi end
        return v
    end
    for _ = 0, passes - 1 do
        -- 横向
        for y = 0, H - 1 do
            local row = y * W
            local acc = 0.0
            for x = -r, r do acc = acc + a[row + cl(x, 0, W - 1)] end
            for x = 0, W - 1 do
                tmp[row + x] = acc / denom
                acc = acc + a[row + cl(x + r + 1, 0, W - 1)] - a[row + cl(x - r, 0, W - 1)]
            end
        end
        -- 纵向
        for x = 0, W - 1 do
            local acc = 0.0
            for y = -r, r do acc = acc + tmp[cl(y, 0, H - 1) * W + x] end
            for y = 0, H - 1 do
                a[y * W + x] = acc / denom
                acc = acc + tmp[cl(y + r + 1, 0, H - 1) * W + x] - tmp[cl(y - r, 0, H - 1) * W + x]
            end
        end
    end
    return a
end

--- 有符号距离（格）：inside=1 的格取到外部的正距离，其余取负距离。
---@param inside table
---@param W integer
---@param H integer
---@return table
function M.signedDistance(inside, W, H)
    local total = W * H
    -- 🔴 2026-11-21 降峰值：两次 edt 内部只用 grid 共用缓冲（省 16MB），
    --   ⚠️ out 必须**各自独立**：dIn/dOut 后面要一起用，共用会互相覆盖。
    local gridReuse = { grid = {}, out = {} }
    local dIn = M.edt(inside, W, H, gridReuse)
    local outside = {}
    for i = 0, total - 1 do outside[i] = inside[i] ~= 0 and 0 or 1 end
    gridReuse.out = {}                    -- 给第二次换一个 out，不复用 dIn 的
    local dOut = M.edt(outside, W, H, gridReuse)
    outside = nil
    gridReuse = nil
    collectgarbage("step")
    local out = {}
    for i = 0, total - 1 do
        out[i] = inside[i] ~= 0 and dOut[i] or -dIn[i]
    end
    return out
end

return M
