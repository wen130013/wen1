-- 二维 simplex 噪声与分形组合（移植自 cartographer/src/gen/noise.ts）。
-- 索引：上游用 0-based 的 Uint8Array(512)；这里用 Lua 表但保持 0-based 键，逐位对齐。
local RNG = require("gen.cartographer.rng")

local M = {}

local SQRT3 = math.sqrt(3)
local F2 = 0.5 * (SQRT3 - 1)
local G2 = (3 - SQRT3) / 6

-- 12 个梯度方向（0-based 交替存 x,y）
local GRAD = {}
for i = 0, 11 do
    local a = (i / 12) * math.pi * 2 + 0.13
    GRAD[i * 2] = math.cos(a)
    GRAD[i * 2 + 1] = math.sin(a)
end

local Noise = {}
Noise.__index = Noise

---@param rng table
---@return table
function M.new(rng)
    local self = setmetatable({}, Noise)
    local p = {}
    for i = 0, 255 do p[i] = i end
    for i = 255, 1, -1 do
        local j = math.floor(rng:next() * (i + 1))
        p[i], p[j] = p[j], p[i]
    end
    local perm, permMod12 = {}, {}
    for i = 0, 511 do
        perm[i] = p[i & 255]
        permMod12[i] = perm[i] % 12
    end
    self.perm = perm
    self.permMod12 = permMod12
    return self
end

--- 约 [-1, 1]
---@param xin number
---@param yin number
---@return number
function Noise:simplex(xin, yin)
    local perm, pm = self.perm, self.permMod12
    local s = (xin + yin) * F2
    local i = math.floor(xin + s)
    local j = math.floor(yin + s)
    local t = (i + j) * G2
    local x0 = xin - (i - t)
    local y0 = yin - (j - t)
    local i1 = x0 > y0 and 1 or 0
    local j1 = 1 - i1
    local x1 = x0 - i1 + G2
    local y1 = y0 - j1 + G2
    local x2 = x0 - 1 + 2 * G2
    local y2 = y0 - 1 + 2 * G2
    local ii = i & 255
    local jj = j & 255

    local n = 0.0

    local t0 = 0.5 - x0 * x0 - y0 * y0
    if t0 > 0 then
        local g = pm[ii + perm[jj]] * 2
        t0 = t0 * t0
        n = n + t0 * t0 * (GRAD[g] * x0 + GRAD[g + 1] * y0)
    end

    local t1 = 0.5 - x1 * x1 - y1 * y1
    if t1 > 0 then
        local g = pm[ii + i1 + perm[jj + j1]] * 2
        t1 = t1 * t1
        n = n + t1 * t1 * (GRAD[g] * x1 + GRAD[g + 1] * y1)
    end

    local t2 = 0.5 - x2 * x2 - y2 * y2
    if t2 > 0 then
        local g = pm[ii + 1 + perm[jj + 1]] * 2
        t2 = t2 * t2
        n = n + t2 * t2 * (GRAD[g] * x2 + GRAD[g + 1] * y2)
    end

    return 99 * n
end

--- 分形布朗运动，约 [-1, 1]
---@param x number
---@param y number
---@param octaves integer
---@param lacunarity number|nil
---@param gain number|nil
---@return number
function Noise:fbm(x, y, octaves, lacunarity, gain)
    lacunarity = lacunarity or 2
    gain = gain or 0.5
    local sum, amp, norm, f = 0.0, 1.0, 0.0, 1.0
    for o = 0, octaves - 1 do
        local rx = x * f
        local ry = y * f
        sum = sum + amp * self:simplex(rx * 0.8 - ry * 0.6 + o * 17.3,
                                       rx * 0.6 + ry * 0.8 - o * 9.1)
        norm = norm + amp
        amp = amp * gain
        f = f * lacunarity
    end
    return sum / norm
end

--- Musgrave 脊状多重分形：尖锐山脊线，[0, 1]
---@param x number
---@param y number
---@param octaves integer
---@param lacunarity number|nil
---@param gain number|nil
---@return number
function Noise:ridged(x, y, octaves, lacunarity, gain)
    lacunarity = lacunarity or 2.05
    gain = gain or 0.5
    local sum, amp, norm, prev, f = 0.0, 0.5, 0.0, 1.0, 1.0
    for o = 0, octaves - 1 do
        local rx = x * f
        local ry = y * f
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

return M
