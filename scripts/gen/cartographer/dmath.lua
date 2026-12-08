-- 确定性数学封装。
-- 上游 dmath.ts 用 fdlibm 逐位重写 exp/log/sin/cos，目的是让不同浏览器得到同一个世界。
-- 本项目只有一个引擎，math.* 已足够确定；这里保留同名接口，方便与上游对照。
local M = {}

M.exp = math.exp
M.log = math.log
M.sin = math.sin
M.cos = math.cos
M.atan = math.atan
M.sqrt = math.sqrt
M.PI = math.pi

---@param x number
---@param y number
---@return number
function M.pow(x, y) return x ^ y end

---@param a number
---@param b number
---@param c number|nil
---@return number
function M.hypot(a, b, c)
    c = c or 0
    return math.sqrt(a * a + b * b + c * c)
end

return M
