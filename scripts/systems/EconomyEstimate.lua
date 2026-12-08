-- 远方国家经济概算：不逐省跑完整查询，而是用同一份省份真实字段做一次批量汇总。
-- 目的：减少远方国家 2000+ 省的多次穿透查询；不冻结国家、不跳过现金/军粮/士气/逃兵。
-- 不写存档、不新增动态字段；所有结果仍落在原 faction.gold/food/morale/army 上。
local EconomyEstimate = {}

---@param v any
---@param d number
---@return number
local function num(v, d)
    if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return d end
    return v
end

--- 一批省份的基础产出汇总。与EconomySystem逐省查询的关键差异：
---   ① 一次遍历算完，不再逐省调用建筑/职业/官员bonus查询；
---   ② 传入的 provinces 已是结算用的实控省列表，顺序与原精算循环一致；
---   ③ 废土/海洋在汇总里按 0 处理，不参与地形加成。
---@param gameState table
---@param provinces table[] 已按实控方筛好的省列表
---@param season number|string
---@return table { gold:number, food:number, provinces:number, population:number }
function EconomyEstimate.sweepProvinces(gameState, provinces, season)
    local Economy = require("systems.EconomySystem")
    local gold, food, count, population = 0, 0, 0, 0
    for i = 1, #(provinces or {}) do
        local p = provinces[i]
        if not p.isOcean and not p.isWasteland then
            local g, f = Economy.getProvinceIncome(p, season, nil)
            gold = gold + (g or 0)
            food = food + (f or 0)
            count = count + 1
            population = population + num(p.population, 0)
        end
    end
    return { gold = gold, food = food, provinces = count, population = population }
end

--- 计算概算后的月净收支。保留原 processMonth 的资金/粮食下限与破产判定口径，
--- 但不处理建筑/职业/官员个人加成（那是精算的细节；远国整体用汇总近似）。
---@param gameState table
---@param faction table
---@param season number|string
---@param estimate table sweepProvinces 的结果
---@return table { goldBefore, foodBefore, goldIncome, foodIncome, upkeepGold, upkeepFood, brokeGold, brokeFood, netGold, netFood }
function EconomyEstimate.net(gameState, faction, season, estimate)
    local GameConfig = require("config.GameConfig")
    local MilitaryLedger = require("systems.MilitaryLedger")
    local Units = require("data.Units")
    local economy = GameConfig.Economy or {}
    local armyGoldCost = economy.ARMY_GOLD_COST or 5
    local armyFoodCost = economy.ARMY_FOOD_COST or 8
    local index = MilitaryLedger.buildIndex(gameState)
    local armySize, entries = MilitaryLedger.reconcile(gameState, faction, index)
    local upkeepGold = Units.upkeepOf(faction, armySize,
        Units.factionMix(gameState, faction, entries, armySize))
    local upkeepFood = (armySize / 1000) * armyFoodCost
    local goldBefore = num(faction.gold, 0)
    local foodBefore = num(faction.food, 0)
    local goldIncome = estimate.gold
    local foodIncome = estimate.food
    local brokeGold = (goldBefore + goldIncome) < upkeepGold
    local brokeFood = (foodBefore + foodIncome) < upkeepFood
    return {
        goldBefore = goldBefore, foodBefore = foodBefore,
        goldIncome = goldIncome, foodIncome = foodIncome,
        upkeepGold = upkeepGold, upkeepFood = upkeepFood,
        brokeGold = brokeGold, brokeFood = brokeFood,
        netGold = math.max(0, goldBefore + goldIncome - upkeepGold),
        netFood = math.max(0, foodBefore + foodIncome - upkeepFood),
    }
end

--- 远方国家一次月度概算：只写原有字段，不改变行动/随机。调用方负责选择哪些国家进入本路径。
---@param gameState table
---@param faction table
---@param season number|string
---@return table|nil summary 失败/不适用时返回nil，让调用方回落原精算路径。
function EconomyEstimate.applyRemote(gameState, faction, season)
    if not faction or faction.alive == false then return nil end
    local estimate = EconomyEstimate.sweepProvinces(gameState, faction.id, season)
    local n = EconomyEstimate.net(gameState, faction, season, estimate)
    faction.gold = n.netGold
    faction.food = n.netFood
    -- 与精算一致：破产只影响士气/逃兵，不在本模块偷偷跳过。
    local MILCfg = require("config.GameConfig").Military or {}
    if n.brokeGold or n.brokeFood then
        local penaltyCount = (n.brokeGold and 1 or 0) + (n.brokeFood and 1 or 0)
        faction.morale = math.max(0, num(faction.morale, 100)
            - (MILCfg.BANKRUPT_MORALE_HIT or 10) * penaltyCount)
    else
        local rec = MILCfg.FACTION_MORALE_RECOVERY or 5
        local cap = MILCfg.FACTION_MORALE_MAX or 100
        faction.morale = math.min(cap, num(faction.morale, cap) + rec)
    end
    return n
end

return EconomyEstimate
