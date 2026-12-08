-- 种子化随机数（移植自 cartographer/src/gen/rng.ts）。
-- sfc32，用 splitmix 展开种子。同一种子永远生成同一个世界。
-- ⚠️ 所有中间结果都必须 & 0xFFFFFFFF 截回 32 位：Lua 5.4 的整数是 64 位，
--    不截断的话左移会溢出成负数，后续取模/比较会得到与 JS 不同的序列。
local M = {}

local MASK = 0xFFFFFFFF
local sfc32 = {}
sfc32.__index = sfc32

---@param seed integer
---@return table
function M.new(seed)
    local s = seed & MASK
    local function nextSeed()
        s = (s + 0x9e3779b9) & MASK
        local z = s
        z = ((z ~ (z >> 16)) * 0x21f0aaad) & MASK
        z = ((z ~ (z >> 15)) * 0x735a2d97) & MASK
        return (z ~ (z >> 15)) & MASK
    end
    local self = setmetatable({}, sfc32)
    self.a = nextSeed()
    self.b = nextSeed()
    self.c = nextSeed()
    self.d = nextSeed()
    for _ = 1, 12 do self:next() end
    return self
end

--- [0, 1)
---@return number
function sfc32:next()
    local t = ((self.a + self.b) + self.d) & MASK
    self.d = (self.d + 1) & MASK
    self.a = (self.b ~ (self.b >> 9)) & MASK
    self.b = (self.c + ((self.c << 3) & MASK)) & MASK
    local c = (((self.c << 21) & MASK) | (self.c >> 11)) & MASK
    self.c = (c + t) & MASK
    return (t & MASK) / 4294967296.0
end

---@param lo number
---@param hi number
---@return number
function sfc32:range(lo, hi)
    return lo + (hi - lo) * self:next()
end

---@param lo integer
---@param hi integer
---@return integer
function sfc32:int(lo, hi)
    return math.floor(self:range(lo, hi + 1))
end

--- 标准正态（Box–Muller）
---@return number
function sfc32:normal()
    local u = math.max(1e-12, self:next())
    local v = self:next()
    return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v)
end

---@param arr table
---@return any
function sfc32:pick(arr)
    return arr[math.floor(self:next() * #arr) + 1]
end

---@return table
function sfc32:fork()
    return M.new(math.floor(self:next() * 4294967296))
end

--- 字符串 → 32 位种子（FNV-1a + 搅拌）
---@param str string
---@return integer
function M.hashString(str)
    local h = 2166136261
    for i = 1, #str do
        h = (h ~ str:byte(i)) & MASK
        h = (h * 16777619) & MASK
    end
    h = (h ~ (h >> 16)) & MASK
    h = (h * 0x85ebca6b) & MASK
    h = (h ~ (h >> 13)) & MASK
    h = (h * 0xc2b2ae35) & MASK
    h = (h ~ (h >> 16)) & MASK
    return h & MASK
end

return M
