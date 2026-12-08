-- 地图按需加载：先画可见省份，屏幕外的多边形和花费高的底图/占领/驻军徽章延后。
-- 只改绘制顺序和裁剪，不改地图数据、不改变点击/坐标换算。
-- 设计原则：任何帧内都必须完整作完当前可见屏幕；离开屏幕时直接跳过，靠后续帧补齐。
local MapFrameBudget = {}

local DEFAULT = {
    maxDetailUnits = 1200,  -- 一帧最多处理的高成本单位（省多边形/徽章）
    maxTileLoads = 2,       -- 一帧最多新建的地图瓦片（原有逻辑沿用）
}

---@return table
function MapFrameBudget.new(opts)
    opts = opts or {}
    return {
        maxDetailUnits = math.max(1, math.floor(opts.maxDetailUnits or DEFAULT.maxDetailUnits)),
        maxTileLoads = math.max(0, math.floor(opts.maxTileLoads or DEFAULT.maxTileLoads)),
        detailUnits = 0,
        tileLoads = 0,
        deferred = 0,
    }
end

--- 每帧开始时重置额度；不保存跨帧计数，避免异常后永久停用。
---@param budget table
function MapFrameBudget.begin(budget)
    if not budget then return end
    budget.detailUnits = 0
    budget.tileLoads = 0
    budget.deferred = 0
end

--- 尝试领取一个高成本绘制单位；超出本帧额度返回false，调用方必须跳过本轮而不是画一半。
---@param budget table|nil
---@return boolean
function MapFrameBudget.takeDetail(budget)
    if not budget then return true end
    if budget.detailUnits >= budget.maxDetailUnits then
        budget.deferred = budget.deferred + 1
        return false
    end
    budget.detailUnits = budget.detailUnits + 1
    return true
end

--- 尝试领取一张瓦片加载额度；超出返回false。
---@param budget table|nil
---@return boolean
function MapFrameBudget.takeTile(budget)
    if not budget then return true end
    if budget.tileLoads >= budget.maxTileLoads then
        budget.deferred = budget.deferred + 1
        return false
    end
    budget.tileLoads = budget.tileLoads + 1
    return true
end

--- 可见省判断：矩形裁剪，不建新表、不改省份数据。
---@param poly table|nil 省多边形
---@param minX number
---@param minY number
---@param maxX number
---@param maxY number
---@return boolean
function MapFrameBudget.polygonVisible(poly, minX, minY, maxX, maxY)
    if not poly or #poly < 6 then return false end
    -- 多边形按 x1,y1,x2,y2... 展平；先算包围盒，再与视口相交。
    local x1, y1 = poly[1], poly[2]
    local bx0, by0, bx1, by1 = x1, y1, x1, y1
    for i = 3, #poly - 1, 2 do
        local x, y = poly[i], poly[i + 1]
        if x < bx0 then bx0 = x elseif x > bx1 then bx1 = x end
        if y < by0 then by0 = y elseif y > by1 then by1 = y end
    end
    return bx1 >= minX and bx0 <= maxX and by1 >= minY and by0 <= maxY
end

--- 供调试/统计：本帧跳过了多少单位。
---@param budget table|nil
---@return number
function MapFrameBudget.deferredCount(budget)
    return budget and budget.deferred or 0
end

return MapFrameBudget
