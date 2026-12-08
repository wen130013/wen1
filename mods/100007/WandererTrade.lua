-- ============================================================================
-- WandererTrade.lua — 侠客倒卖（2026-10-24，侠客批 5B）
--
-- 用户口径（2026-10-24）："简单粗暴，直接倒卖赚差价。"
--   → 不做复杂供需模拟。**按省的产出定价格**：产得多的地方便宜，产得少的地方贵。
--     在便宜处买 → 运到贵处卖 → 赚差价。
--
-- 价格模型（简单粗暴）：
--   基准价 = BASE_PRICE
--   省的产出越高 → 当地越便宜（供大于求）
--   所以京畿这种不产粮但人多的地方最贵，粮仓最便宜。
--
-- ⚠️ 不接入现有 ProfessionSystem 的 merchant（那是"本地卖粮给本国百姓"，
--   有国君授权、预算托管等一堆条件）。侠客倒卖是**自己的本钱自己倒**。
-- ============================================================================

local M = {}

--- 基准价（每单位货物）
M.BASE_PRICE = 1.0

--- 价格波动范围（避免所有地方一个价）
M.PRICE_FLOOR = 0.35
M.PRICE_CEIL = 3.0

--- 货物 → 用哪个省产字段算价格
---   food：粮（看 baseFood）  gold：金（看 baseGold，代表布帛器械等）
M.GOODS = {
    food = { name = "粮", field = "baseFood", base = 3 },
    gold = { name = "货", field = "baseGold", base = 2 },
}

--- 某省某货的**买入价**（产得多就便宜）
---@param gs table
---@param pid number
---@param goodId string
---@return number|nil price
function M.buyPrice(gs, pid, goodId)
    local def = M.GOODS[goodId]
    local p = gs.provinces and gs.provinces[pid]
    if not def or not p or p.isOcean or p.isWasteland then return nil end
    local out = p[def.field] or def.base
    -- ⚠️ 2026-10-24 修（第二次）：实测省份产出范围只有 10~110，第一版公式
    --   把价差压到 0.47~0.61（30%），倒 20 件才赚 2.8 金，太薄。
    --   改成**平方根压平 + 放大系数**，把区间拉到约 4 倍：
    --     产出 110（粮仓）→ 约 0.5    产出 10（贫地）→ 约 2.0
    local ratio = math.sqrt(def.base / math.max(0.1, out))   -- 产出越高越小
    local price = M.BASE_PRICE * (0.25 + 1.85 * ratio)
    if price < M.PRICE_FLOOR then price = M.PRICE_FLOOR end
    if price > M.PRICE_CEIL then price = M.PRICE_CEIL end
    return price
end

--- 某省某货的**本地回收价**（在自己买的地方卖，只值六成）
---@param gs table
---@param pid number
---@param goodId string
---@return number|nil price
function M.sellPrice(gs, pid, goodId)
    local buy = M.buyPrice(gs, pid, goodId)
    if not buy then return nil end
    return buy * 0.6
end

--- 某省某货在**异地卖出的市场价**
---@param gs table
---@param pid number
---@param goodId string
---@return number|nil price
function M.marketPrice(gs, pid, goodId)
    return M.buyPrice(gs, pid, goodId)
end

--- 侠客当前持有的某货数量
---@param c table
---@param goodId string
---@return number
function M.holding(c, goodId)
    local g = c and c.personal and c.personal.goods
    if not g then return 0 end
    return g[goodId] or 0
end

--- 总载重（部曲越多能带越多；保底 20）
---   单位：货物件数
---@param c table
---@return number
function M.capacityOf(c)
    local Host = require("systems.WandererHost")
    local men = 0
    local okH, h = pcall(Host.totalOf, c)
    if okH and type(h) == "number" then men = h end
    return 20 + math.floor(men / 10)   -- 100 部曲 = +10 载重
end

--- 当前载重
---@param c table
---@return number
function M.loadOf(c)
    return M.holding(c, "food") + M.holding(c, "gold")
end

--- 劫得的货物没有采购成本；混仓保留旧货产地，不能把原地买卖洗成异地。
---@param c table
---@param goodId string
---@param qty number
---@param pid number
function M.addLoot(c, goodId, qty, pid)
    if not c or not c.personal or not M.GOODS[goodId] or qty <= 0 then return end
    local personal = c.personal
    local have = M.holding(c, goodId)
    personal.goods = personal.goods or {}
    -- 旧档成本记录可能损坏；不要在已落金粮账后索引布尔值造成半提交。
    if type(personal.goodsCost) ~= "table" then personal.goodsCost = {} end
    local stored = personal.goodsCost[goodId]
    local prev = type(stored) == "table" and stored or nil
    local total = prev and prev.total
    if type(total) ~= "number" or total ~= total or total < 0 or total == math.huge then total = 0 end
    local fromPid = prev and prev.fromPid
    if type(fromPid) ~= "number" or fromPid ~= fromPid or fromPid <= 0
        or fromPid == math.huge or fromPid % 1 ~= 0 then fromPid = pid end
    personal.goods[goodId] = have + qty
    personal.goodsCost[goodId] = {
        qty = have + qty,
        total = total,
        fromPid = have > 0 and fromPid or pid,
    }
end

--- 买入
---@param gs table
---@param c table
---@param goodId string
---@param qty number
---@return boolean ok
---@return string msg
function M.buy(gs, c, goodId, qty)
    if not c or not c.isWanderer then return false, "只有布衣之身才能自己跑买卖" end
    local def = M.GOODS[goodId]
    if not def then return false, "没有这种货" end
    if c.personal.travel then return false, "旅途中不能买卖" end
    qty = math.floor(qty or 0)
    if qty <= 0 then return false, "数量必须大于 0" end

    local pid = c.personal.provinceId
    local price = M.buyPrice(gs, pid, goodId)
    if not price then return false, "这里不是能做买卖的地方" end

    local room = M.capacityOf(c) - M.loadOf(c)
    if qty > room then
        return false, string.format("带不了那么多（还能装 %d 件）", math.max(0, room))
    end

    local total = price * qty
    local gold = c.personal.gold or 0
    if gold < total then
        return false, string.format("盘缠不足（需 %.1f，现有 %d）", total, math.floor(gold))
    end

    c.personal.gold = gold - total
    c.personal.goods = c.personal.goods or {}
    c.personal.goods[goodId] = (c.personal.goods[goodId] or 0) + qty
    -- 记下买入均价与买入地，用于卖出时算盈亏、判断是否原地倒手
    c.personal.goodsCost = c.personal.goodsCost or {}
    local prev = c.personal.goodsCost[goodId] or { qty = 0, total = 0, fromPid = pid }
    c.personal.goodsCost[goodId] = {
        qty = prev.qty + qty,
        total = prev.total + total,
        fromPid = (prev.qty == 0) and pid or prev.fromPid,   -- 混仓时保留最早的产地
    }

    print(string.format("[Trade] %s 买入 %s×%d @%.2f（共 %.1f 金）",
        tostring(c.name), def.name, qty, price, total))
    return true, string.format("买入 %s %d 件，花了 %.1f 金", def.name, qty, total)
end

--- 卖出（按当前所在地的市场价）
---   ⚠️ 2026-10-24 修：原实现用本地市场价卖出，导致"原地买卖不亏"。
---   现在分两种情况：
---     · 货是在**当前省**买的（没走动）→ 只能按回收价（六成）
---     · 货是在**别的省**买的（运过来了）→ 按本地市场价（赚差价）
---   用 goodsCost[goodId].fromPid 记录买入地。
---@param gs table
---@param c table
---@param goodId string
---@param qty number
---@return boolean ok
---@return string msg
---@return number|nil profit
function M.sell(gs, c, goodId, qty)
    if not c or not c.isWanderer then return false, "只有布衣之身才能自己跑买卖" end
    local def = M.GOODS[goodId]
    if not def then return false, "没有这种货" end
    if c.personal.travel then return false, "旅途中不能买卖" end
    qty = math.floor(qty or 0)
    if qty <= 0 then return false, "数量必须大于 0" end

    local have = M.holding(c, goodId)
    if qty > have then return false, string.format("你只有 %d 件%s", have, def.name) end

    local pid = c.personal.provinceId
    local market = M.marketPrice(gs, pid, goodId)
    if not market then return false, "这里不是能做买卖的地方" end

    -- 判断是不是原地倒手
    local costInfo = c.personal.goodsCost and c.personal.goodsCost[goodId]
    local samePid = costInfo and costInfo.fromPid == pid
    local price = samePid and (market * 0.6) or market

    local total = price * qty
    c.personal.gold = (c.personal.gold or 0) + total
    c.personal.goods[goodId] = have - qty
    if c.personal.goods[goodId] <= 0 then c.personal.goods[goodId] = nil end

    -- 算这批货的盈亏（按买入均价）
    local avgCost = 0
    if costInfo and costInfo.qty > 0 then avgCost = costInfo.total / costInfo.qty end
    local profit = total - avgCost * qty
    if costInfo then
        local ratio = qty / math.max(1, costInfo.qty)
        costInfo.qty = math.max(0, costInfo.qty - qty)
        costInfo.total = math.max(0, costInfo.total - costInfo.total * ratio)
        if costInfo.qty <= 0 then c.personal.goodsCost[goodId] = nil end
    end

    print(string.format("[Trade] %s 卖出 %s×%d @%.2f%s（得 %.1f 金，盈亏 %+.1f）",
        tostring(c.name), def.name, qty, price, samePid and " 原地" or " 异地",
        total, profit))
    return true, string.format("卖出 %s %d 件，得 %.1f 金（%s%.1f%s）",
        def.name, qty, total, profit >= 0 and "赚 " or "亏 ", math.abs(profit),
        samePid and "，原地出手折价" or ""), profit
end

--- 当前所在地的行情（给 UI 用）
---@param gs table
---@param c table
---@return table[] rows { id, name, buy, holding, avgCost }
function M.localMarket(gs, c)
    local pid = c and c.personal and c.personal.provinceId
    local out = {}
    for goodId, def in pairs(M.GOODS) do
        local buy = pid and M.buyPrice(gs, pid, goodId)
        local costInfo = c and c.personal and c.personal.goodsCost and c.personal.goodsCost[goodId]
        out[#out + 1] = {
            id = goodId,
            name = def.name,
            buy = buy or 0,
            holding = M.holding(c, goodId),
            avgCost = (costInfo and costInfo.qty > 0) and (costInfo.total / costInfo.qty) or nil,
        }
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

-- ============================================================================
-- 模组开关（2026-11-15）：侠客倒卖归属「人物与官制」（模组 100007）
--
--   没有人物就没有侠客，也就没有侠客倒卖。关掉后模块整体返回空代理：
--   动作明确失败、查询返回中性值，不再空转。
-- ============================================================================

---@return boolean
function M.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "people")
    if not okOn then return true end
    return on == true
end

local function makeDisabled()
    local proxy = {}
    for k, v in pairs(M) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 数值：没有侠客就没有货
    proxy.holding = function() return 0 end
    proxy.loadOf = function() return 0 end
    proxy.capacityOf = function() return 20 end   -- 与真实实现的下限一致，避免除零
    -- 价格：nil = 此地不交易此货
    proxy.buyPrice = function() return nil end
    proxy.sellPrice = function() return nil end
    proxy.marketPrice = function() return nil end
    -- 集合
    proxy.localMarket = function() return {} end
    -- 动作：明确失败
    local refuse = function() return false, "人物模块未启用（侠客买卖已关闭）" end
    proxy.buy = refuse
    proxy.sell = refuse
    proxy.addLoot = function() end

    return proxy
end

if not M.isEnabled() then
    print("[WandererTrade] 人物模组未启用 → 空代理模式（无侠客倒卖）")
    return makeDisabled()
end

return M
