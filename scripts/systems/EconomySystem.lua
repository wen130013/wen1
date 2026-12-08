--- EconomySystem.lua
--- Monthly economic processing for the Spring and Autumn grand strategy game.
--- Handles tax collection, food production, army upkeep, desertion, and population growth.

local EconomySystem = {}

local GameConfig = require("config.GameConfig")
local TimeSystem = require("core.TimeSystem")
local LeaderSystem = require("systems.LeaderSystem")
local PolicySystem = require("systems.PolicySystem")
local Modifiers = require("systems.Modifiers")
local MilitaryLedger = require("systems.MilitaryLedger")
-- 逐省收入计算每月对 2000+ 省各调用一次；提到模块顶部避免每次 require 的重复开销。
local BuildingSystem = require("systems.BuildingSystem")
-- ⚠️ 2026-11-16：ProfessionSystem 已搬进 mods/100007，与 EconomySystem 成环
--   （Profession → LocalFinance → Economy）。改成懒加载，首次调用时才 require。
local ProfessionSystem_
local function getProfessionSystem()
    if not ProfessionSystem_ then ProfessionSystem_ = require("systems.ProfessionSystem") end
    return ProfessionSystem_
end
local MonthWork = require("core.MonthWork")
-- 循环依赖模块仍在原首次调用点加载，只复用模块表，不缓存权限/收益或函数返回值。
---@type table|nil
local Finance_ = nil
---@type table|nil
local Commandery_ = nil

---@class EconomyProfileSegment
---@field name string
---@field cpuMs number
---@field calls number
---@field maxUnitMs number 完整子步骤的CPU；内部有checkpoint时不等于单个不可中断单元
---@class EconomyMonthProfile
---@field year number
---@field month number
---@field cpuMs number
---@field calls number
---@field maxUnitMs number
---@field segments EconomyProfileSegment[]

-- 只公布最近一次完整结算；作业局部计时不写世界/存档，失败不冒充已完成。
---@type EconomyMonthProfile
local lastProfile_ = { year = 0, month = 0, cpuMs = 0, calls = 0, maxUnitMs = 0, segments = {} }

---@return EconomyMonthProfile
function EconomySystem.getLastProfile()
    ---@type EconomyProfileSegment[]
    local segments = {}
    for i, entry in ipairs(lastProfile_.segments) do
        segments[i] = { name = entry.name, cpuMs = entry.cpuMs, calls = entry.calls, maxUnitMs = entry.maxUnitMs }
    end
    return { year = lastProfile_.year, month = lastProfile_.month, cpuMs = lastProfile_.cpuMs,
        calls = lastProfile_.calls, maxUnitMs = lastProfile_.maxUnitMs, segments = segments }
end

-- ---------------------------------------------------------------------------
-- 修正器管道登记（2026-09-13）
--   把原来"手写在公式里"的加成搬成管道规则 —— 运算方式用 scale（连乘），
--   与原来 `total × 君主 × 政策` 完全等价 → **数值一点没变**，
--   但从此资源/事件/模组都能往同一个键上加东西。
-- ---------------------------------------------------------------------------
Modifiers.rule{
    scope = "faction", key = "goldIncome", op = "scale", source = "leader:admin",
    value = function(_, ctx) return LeaderSystem.getAdminModifier(ctx.faction) end,
}
Modifiers.rule{
    scope = "faction", key = "goldIncome", op = "scale", source = "policy:gold",
    value = function(_, ctx) return PolicySystem.getGoldModifier(ctx.faction) end,
}
Modifiers.rule{
    scope = "faction", key = "foodIncome", op = "scale", source = "policy:food",
    value = function(_, ctx) return PolicySystem.getFoodModifier(ctx.faction) end,
}
-- 洞 4（2026-09-14）：人口增长也接进管道
--   原来是 `1.0 + PolicySystem.getPopGrowthModifier(fac)` 硬写在公式里 →
--   模组挂 popGrowth **不会生效**。现在注册成 scale 规则，调用方读管道。
--   （scale 值 = 1.0 + Σ政策，和原来那个式子一模一样 → 数值不变）
Modifiers.rule{
    scope = "faction", key = "popGrowth", op = "scale", source = "policy:popGrowth",
    value = function(_, ctx) return 1.0 + PolicySystem.getPopGrowthModifier(ctx.faction) end,
}

----------------------------------------------------------------------------
-- Terrain bonuses: { goldMultiplier, foodMultiplier }
----------------------------------------------------------------------------
local TERRAIN_BONUS = {
    ["平原"] = { gold = 1.0, food = 1.2 },
    ["丘陵"] = { gold = 0.9, food = 0.9 },
    ["山地"] = { gold = 0.7, food = 0.6 },
    ["森林"] = { gold = 0.8, food = 1.0 },
    ["沿海"] = { gold = 1.3, food = 0.8 },
    ["沼泽"] = { gold = 0.5, food = 0.7 },
    -- 2026-09-22 真实地理地形接入后新增
    ["农田"]  = { gold = 1.3, food = 1.4 },
    ["草原"]  = { gold = 0.7, food = 0.9 },
    ["沙漠"]  = { gold = 0.4, food = 0.5 },
    ["针叶林"] = { gold = 0.7, food = 0.8 },
    ["丛林"]  = { gold = 0.5, food = 0.6 },
    ["冻土"]  = { gold = 0.3, food = 0.3 },
}

----------------------------------------------------------------------------
-- Season food multipliers (1-indexed: 1=spring, 2=summer, 3=autumn, 4=winter)
----------------------------------------------------------------------------
local SEASON_FOOD_MULTIPLIER = {
    [1] = 0.8,   -- spring
    [2] = 1.0,   -- summer
    [3] = 1.5,   -- autumn (harvest)
    [4] = 0.5,   -- winter
}

--- Convenience: map season name strings to the same values for flexible lookup.
local SEASON_NAME_MULTIPLIER = {
    ["春"] = 0.8,
    ["夏"] = 1.0,
    ["秋"] = 1.5,
    ["冬"] = 0.5,
}

----------------------------------------------------------------------------
-- Desertion rate when food is negative (fraction of army lost per month)
----------------------------------------------------------------------------
local DESERTION_RATE = 0.05

----------------------------------------------------------------------------
-- Internal helpers
----------------------------------------------------------------------------

-- ============================================================================
-- 省份收入缓存（2026-11-02，按省失效）
--   只有“这座省的输入变了”才丢这条缓存，不因别省升迁/建楼而全表重算。
--   失效分两类：
--     ① 影响单省的写入（建筑、该省任命、该省巡查、该省人物管理属性、该省人口）
--        → dropProvince(gs, pid)
--     ② 影响多省或无法精确定位的写入（郡/州分组变化、读档、模组直接改表）
--        → invalidateAll(gs)
--   另有一个全局“结构性版本号”：分组/势力等大范围变化时整表作废。
-- ⚠️ 不写入存档；读档时缓存对象随旧世界丢弃，新世界自然重算。
-- ============================================================================
---@type table|nil
local incomeCache_ = nil

--- 整表作废：只递增版本号，真正清空在下一次访问时做。
---@param gs table
function EconomySystem.invalidateAll(gs)
    if not gs then return end
    gs.incomeCacheEpoch = (gs.incomeCacheEpoch or 0) + 1
end

--- 单省失效：只丢掉这一省的缓存条目。
---@param gs table
---@param pid any
function EconomySystem.dropProvince(gs, pid)
    local c = incomeCache_
    if not c or c.gs ~= gs or pid == nil then return end
    c.entries[pid] = nil
end

---@param gs table
---@return number
local function epochOf(gs)
    return gs.incomeCacheEpoch or 0
end

--- 开始一轮月结：复用同一份缓存；只有整表版本变化或季节变化才清空。
---@param gs table
---@param season number|string
---@return table
function EconomySystem.beginIncomeCache(gs, season)
    local cache = incomeCache_
    if not cache or cache.gs ~= gs then
        cache = { entries = {}, hits = 0, misses = 0, season = season,
            epoch = epochOf(gs), gs = gs }
        incomeCache_ = cache
    end
    if cache.epoch ~= epochOf(gs) or cache.season ~= season then
        cache.entries, cache.hits, cache.misses = {}, 0, 0
        cache.epoch, cache.season = epochOf(gs), season
    end
    return cache
end

---@param gs table
---@return table|nil
function EconomySystem.getIncomeCache(gs)
    local c = incomeCache_
    if c and c.gs == gs then return c end
    return nil
end

--- 统计：命中数、未命中数、当前整表版本与已缓存省数。
---@return table|nil
function EconomySystem.getLastIncomeCacheStats()
    local c = incomeCache_
    if not c then return nil end
    local n = 0
    for _ in pairs(c.entries) do n = n + 1 end
    return { hits = c.hits, misses = c.misses, epoch = c.epoch, entries = n }
end

---@param cache table
---@param prov table
---@param season number|string
---@param gs table|nil
---@param timeState? table
---@return number gold
---@return number food
function EconomySystem.getCachedIncome(cache, prov, season, gs, timeState)
    if not cache then
        return EconomySystem.getProvinceIncome(prov, season, gs, timeState)
    end
    -- 带结算时间的调用走精确路径（不读也不写缓存），避免和“按当前历法”的结果混淆。
    if timeState ~= nil then
        return EconomySystem.getProvinceIncome(prov, season, gs, timeState)
    end
    -- 整表版本或季节变化 → 整表作废；单省变化由写入点 dropProvince 处理。
    if cache.epoch ~= epochOf(gs) or cache.season ~= season then
        cache.entries, cache.hits, cache.misses = {}, 0, 0
        cache.epoch, cache.season = epochOf(gs), season
    end
    local entry = cache.entries[prov.id]
    if entry then
        cache.hits = cache.hits + 1
        return entry.gold, entry.food
    end
    cache.misses = cache.misses + 1
    local gold, food = EconomySystem.getProvinceIncome(prov, season, gs)
    cache.entries[prov.id] = { gold = gold, food = food }
    return gold, food
end

--- Resolve the terrain bonus table for a province. Falls back to neutral 1.0/1.0.
---@param province table
---@return table {gold: number, food: number}
local function getTerrainBonus(province)
    local terrain = province.terrain or "平原"
    return TERRAIN_BONUS[terrain] or { gold = 1.0, food = 1.0 }
end

--- Resolve the season food multiplier from either a numeric index (1-4) or a
--- single-character season name ("春"/"夏"/"秋"/"冬").
---@param season number|string
---@return number
local function getSeasonMultiplier(season)
    if type(season) == "number" then
        return SEASON_FOOD_MULTIPLIER[season] or 1.0
    end
    if type(season) == "string" then
        return SEASON_NAME_MULTIPLIER[season] or 1.0
    end
    return 1.0
end

-- 2026-09-16 删：**税率档位**（getTaxEntry / TAX_RATES）
--   用户："国家面板里的税率和政策那里好像重复了" → 经济杠杆（收入/人口/稳定）
--   全部交给**政策卡**（得一失一那套），税率四档整体废弃。
--   原来税率提供的三项：收入倍率（rate）、人口增长（growth）、每月稳定（stability），现在都不再参与结算。

--- Gather all provinces under a faction's control:
---   * 自己拥有的省（ownerId）
---   * 被自己占领的省（occupiedBy，2026-09-01：占领期间产出归占领方）
---@param gameState table
---@param factionId any
---@param index MilitaryLedgerIndex|nil
---@return table[] provinces
local function getOwnedProvinces(gameState, factionId, index)
    ---@type table[]
    local result = {}
    local seen = {}
    ---@type table<number, table>
    local provinces = gameState.provinces or {}
    local faction = gameState.factions and gameState.factions[factionId]
    local list = (gameState.factionProvinces and gameState.factionProvinces[factionId])
        or (faction and faction.provinces) or {}
    for _, pid in ipairs(list) do
        local prov = provinces[pid]
        if prov and (prov.occupiedBy or prov.ownerId) == factionId and not seen[pid] then
            result[#result + 1] = prov
            seen[pid] = true
        end
    end
    -- 保留正式领土列表优先、pairs 补省的原顺序，避免收入浮点累加顺序改变。
    if index and index.gameState == gameState then
        for _, pid in ipairs(index.controlledProvinceIds[factionId] or {}) do
            if not seen[pid] then
                result[#result + 1] = provinces[pid]
                seen[pid] = true
            end
        end
        return result
    end
    -- 占领区和旧档缺失索引的自省均补入一次；敌占的本省不归原主结算。
    -- ⚠️ 荒地/海洋永远无主也永远不可被占领，跳过它们（占全图 92%）。
    for pid, prov in pairs(provinces) do
        if not prov.isWasteland and not prov.isOcean
            and (prov.occupiedBy or prov.ownerId) == factionId and not seen[pid] then
            result[#result + 1] = prov
            seen[pid] = true
        end
    end
    return result
end

----------------------------------------------------------------------------
-- Public API
----------------------------------------------------------------------------

--- Calculate the gold and food income for a single province.
--- Does NOT include upkeep. Building upkeep is settled once by BuildingSystem.
--- (2026-09-16：税率倍率已废弃 → 不再乘 rate)
---@param province table  Province data (fields: baseGold, baseFood, terrain)
---@param season    number|string  Current season (1-4 or name)
---@param gameState table|nil Optional live state; two-argument calls keep base income only.
---@param timeState table|nil Optional current month snapshot for building queries.
---@return number goldIncome
---@return number foodIncome
function EconomySystem.getProvinceIncome(province, season, gameState, timeState)
    -- 沙漠化地块：无任何产出（历史时代3 式废土）
    if province.isWasteland then
        return 0, 0
    end
    -- 命中本轮缓存直接返回；版本号/季节变化时缓存整表作废，不会返回过期值。
    -- ⚠️ 只缓存与“月份”无关的部分：巡查按具体月份过期，必须每次现算，
    --    否则跨月复用会把已过期的巡查加成算进来。
    -- ⚠️ 带 timeState 的调用（月结传了结算时间）不读缓存：它能精确判断巡查是否过期，
    --    比“用当前历法猜”更准，宁可不省这一次。
    if gameState and timeState == nil then
        local cache = incomeCache_
        if cache and cache.gs == gameState then
            -- 只有“整表失效”（分组变化/读档/模组改表）或换季才清空；
            -- 单省变化由写入点 dropProvince，不连累其它省。
            if cache.epoch ~= epochOf(gameState) or cache.season ~= season then
                cache.entries, cache.hits, cache.misses = {}, 0, 0
                cache.epoch, cache.season = epochOf(gameState), season
            end
            local entry = cache.entries[province.id]
            if entry then
                cache.hits = cache.hits + 1
                local auditGold = (province.baseGold or 0)
                    * getProfessionSystem().auditBonus(gameState, province.id)
                return entry.gold + auditGold, entry.food
            end
            -- 缓存基值：建筑/县令/郡守等与月份无关的加成。
            local gold, food = EconomySystem._incomeCachedBase(province, season, gameState, timeState)
            cache.entries[province.id] = { gold = gold, food = food }
            cache.misses = cache.misses + 1
            local auditGold = (province.baseGold or 0)
                * getProfessionSystem().auditBonus(gameState, province.id)
            return gold + auditGold, food
        end
    end
    return EconomySystem._incomeUncached(province, season, gameState)
end

--- 非核心领土产出倍率（2026-11-06）
---   核心 = province.cores[当前实控方] 存在。CoreSystem 在持有满 N 年时授予，
---   所以"没有核心"就是"刚打下来的敌国地" → 产出打折。
---   ⚠️ 纯读判断，不写状态；无 cores 字段的旧档按核心处理（不惩罚）。
---@param province table
---@return number mul
local function nonCoreMul(province)
    local cores = province.cores
    if not cores then return 1.0 end
    local owner = province.occupiedBy or province.ownerId
    if not owner then return 1.0 end
    if cores[owner] then return 1.0 end
    local c = GameConfig.ProvinceOrder or {}
    return c.NONCORE_INCOME_MUL or 0.5
end

--- 缓存基值：除“按月份过期的巡查加成”以外的收入。
--- ⚠️ timeState 必须继续透传：建筑经济加成会用它判断当月状态。
---@param province table
---@param season number|string
---@param gameState table
---@param timeState? table
---@return number goldIncome
---@return number foodIncome
function EconomySystem._incomeCachedBase(province, season, gameState, timeState)
    local terrain = getTerrainBonus(province)
    local seasonMul = getSeasonMultiplier(season)
    local goldIncome = (province.baseGold or 0) * terrain.gold
    local foodIncome = (province.baseFood or 0) * seasonMul * terrain.food
    -- 纯查询额外产出；维护已在月结经济之前扣过，这里不能重复扣。
    local extraGold, extraFood = BuildingSystem.economicBonus(gameState, province, timeState)
    Finance_ = Finance_ or require("systems.LocalFinance")
    local govBonus = Finance_.governorTaxBonus(gameState, province.id)
    Commandery_ = Commandery_ or require("systems.CommanderySystem")
    local junshouBonus = Commandery_.junshouTaxBonus(gameState, province.id)
    local adminBonus = math.max(govBonus, junshouBonus)
    local mul = nonCoreMul(province)
    return (goldIncome + extraGold + (province.baseGold or 0) * adminBonus) * mul,
        (foodIncome + extraFood * seasonMul * terrain.food + (province.baseFood or 0) * adminBonus) * mul
end

--- 原逐省收入公式（不含缓存）。保留原签名语义，供缓存未命中和带 timeState 的查询使用。
---@param province table
---@param season number|string
---@param gameState table|nil
---@param timeState table|nil
---@return number goldIncome
---@return number foodIncome
function EconomySystem._incomeUncached(province, season, gameState, timeState)
    local terrain = getTerrainBonus(province)
    local seasonMul = getSeasonMultiplier(season)

    local goldIncome = (province.baseGold or 0) * terrain.gold
    local foodIncome = (province.baseFood or 0) * seasonMul * terrain.food

    if gameState then
        -- 纯查询额外产出；维护已在月结经济之前扣过，这里不能重复扣。
        local extraGold, extraFood = BuildingSystem.economicBonus(gameState, province, timeState)
        -- 有效巡查只给本省原始金收入加一份；履职工资已从真实公库托管支付。
        local auditGold = (province.baseGold or 0) * getProfessionSystem().auditBonus(gameState, province.id, timeState)
        -- 县令管理加成（2026-10-18，方案 A）：任命了县令 → 本省税/粮按管理属性加减。
        --   照 CK3 Stewardship 的"基准+每点"结构，基准/系数按我们属性范围调整（见 GameConfig）。
        --   函数内 require 避免与 LocalFinance 的循环依赖。
        Finance_ = Finance_ or require("systems.LocalFinance")
        local govBonus = Finance_.governorTaxBonus(gameState, province.id)
        -- 郡守加成（2026-10-20 补）：郡守"掌治其郡"（行政），给该郡每省加税/粮。
        --   ⚠️ 与县令加成**取最高**（用户拍板"叠加方式取最高"，不累加）。
        Commandery_ = Commandery_ or require("systems.CommanderySystem")
        local junshouBonus = Commandery_.junshouTaxBonus(gameState, province.id)
        local adminBonus = math.max(govBonus, junshouBonus)
        local govGold = (province.baseGold or 0) * adminBonus
        local govFood = (province.baseFood or 0) * adminBonus
        local mul = nonCoreMul(province)
        return (goldIncome + extraGold + auditGold + govGold) * mul,
            (foodIncome + extraFood * seasonMul * terrain.food + govFood) * mul
    end
    local mul = nonCoreMul(province)
    return goldIncome * mul, foodIncome * mul
end

--- 单省「口粮 → 饥荒」处理（2026-10-25）
---
--- 用户口径的完整链条：
---   ① 土地承载力 = 产粮 ÷ 口粮系数 × 安全系数（留缓冲，不做到刚好相等）
---   ② 人口 < 承载力 → 正常增长；人口 ≥ 承载力 → **停止增长**（"别生那么多"）
---   ③ 缺粮（产粮 < 口粮）→ 饿死人
---      饿死人数少 → 只是人口减少
---      饿死人数多（超过阈值）→ 扣民心，累积到叛乱线才起义
---
--- ⚠️ 这里只算【本省自给】。势力级军粮由 processMonth 的 upkeepFood 单独扣，
---    两笔不重复：本省驻军吃本地粮，调出去的野战军吃国库。
---@param gameState table
---@param prov table 省份
---@param season number|string 季节（传给产粮计算）
---@param popMod number 人口增长修正（政策/事件）
---@param incomeCache? table 本月结内的收入缓存；不传则保持原逐次查询
---@return number foodBalance 净粮（负数 = 缺粮）
function EconomySystem.applyRation(gameState, prov, season, popMod, incomeCache)
    if not prov then return 0 end
    local c = GameConfig.ProvinceOrder or {}
    local rationPerPop = c.RATION_PER_POP or 0.0004
    local garrisonFoodPer1000 = c.GARRISON_FOOD_PER_1000 or 2
    local starvePopLossMax = c.STARVE_POP_LOSS_MAX or 0.02
    local safety = c.CAPACITY_SAFETY or 0.9
    local famineMoodRatio = c.FAMINE_MOOD_RATIO or 0.005
    local pop = prov.population or 0

    local foodProd = 0
    if not prov.isWasteland then
        -- ⚠️ 只取第二个返回值（粮）。写成单个赋值会拿到金。
        -- ⚠️ 不能用 and/or 串联：那会只保留第一个返回值，fp 会变成金。
        local fp
        if incomeCache then
            fp = select(2, EconomySystem.getCachedIncome(incomeCache, prov, season, gameState))
        else
            fp = select(2, EconomySystem.getProvinceIncome(prov, season, gameState))
        end
        foodProd = fp or 0
    end
    local garrisonEat = (prov.garrison or 0) / 1000 * garrisonFoodPer1000
    local localEat = pop * rationPerPop
    local foodBalance = foodProd - localEat - garrisonEat
    prov.foodBalance = foodBalance            -- 给 UI / 探针读

    -- 承载力：这块地最多能养活多少人（含安全系数，留缓冲）
    --   建筑/科技抬高产粮 → 承载力自动跟着涨，不用另写逻辑
    --   2026-10-26：井渠/桑园/社稷坛等有 popCap 通道 → 直接放大承载力
    -- 只复用本原子步骤相邻两次纯effects查询；不跨收入查询里的权限/巡查回调，
    -- 不跨省份/阶段缓存，也不把这次effects提前到写foodBalance之前。
    local rationEffects = BuildingSystem.effects and BuildingSystem.effects(gameState, prov.id)
    local popCapBonus = (rationEffects and rationEffects.popCap) or 0
    prov.capacity = foodProd / math.max(1e-9, rationPerPop) * safety * (1 + popCapBonus)

    -- 民心固定加成（2026-10-26）：宗庙/义仓/常平仓等建筑每月直接加减民心
    local mf = (rationEffects and rationEffects.moodFlat) or 0
    if mf ~= 0 then
        local Order = EconomySystem._ProvinceOrder
        if not Order then
            Order = require("systems.ProvinceOrderSystem")
            EconomySystem._ProvinceOrder = Order
        end
        Order.adjust(gameState, prov.id, "mood", mf)
    end

    if foodBalance < 0 then
        -- ── 缺粮：先饿死 ─────────────────────────────────────────
        local shortageRatio = math.min(1.0, (-foodBalance) / math.max(1, localEat))
        local loss = math.floor(pop * starvePopLossMax * shortageRatio)
        prov.population = math.max(0, pop - loss)

        -- 饿死人数少 → 只是人口减少，**不算饥荒**
        -- 饿死超过 人口×FAMINE_MOOD_RATIO 才算"大饥荒"，扣民心（累积到叛乱线才起义）
        local famineThreshold = pop * famineMoodRatio
        if loss >= famineThreshold and loss > 0 then
            -- 2026-10-25 分级（用户："缺口越大扣越多"）：
            --   按缺口占口粮需求的比例分三档，不再一律 -3。
            local shortagePct = math.min(1.0, (-foodBalance) / math.max(1e-9, localEat))
            local hit
            if shortagePct >= (c.MOOD_STARVE_TIER3 or 0.60) then
                hit = c.MOOD_STARVE_HIT3 or -4
            elseif shortagePct >= (c.MOOD_STARVE_TIER2 or 0.30) then
                hit = c.MOOD_STARVE_HIT2 or -2
            else
                hit = c.MOOD_STARVE_HIT1 or -1
            end
            local Order = EconomySystem._ProvinceOrder
            if not Order then
                Order = require("systems.ProvinceOrderSystem")
                EconomySystem._ProvinceOrder = Order
            end
            Order.adjust(gameState, prov.id, "mood", hit)
            prov.famineMonth = (prov.famineMonth or 0) + 1
        end
        -- 缺粮不增长（跳过 growth）
    else
        -- ── 有粮：只有人口低于承载力才增长 ──────────────────────
        --   到顶就停（"别生那么多"），避免涨到必然缺粮
        if pop < prov.capacity then
            local baseGrowthRate = prov.baseGrowthRate or 0.002
            -- 非核心领土：人口增长打折（与税收同一判据，2026-11-06）
            local growthMul = nonCoreMul(prov)
            local effectiveRate = baseGrowthRate * (popMod or 1.0) * growthMul
            local growth = math.floor(pop * effectiveRate)
            -- 接近上限时自然减速：越接近承载力长得越慢
            local room = prov.capacity - pop
            if growth > room then growth = math.floor(room) end
            prov.population = math.max(0, pop + growth)
        end
        prov.famineMonth = 0
    end
    return foodBalance
end

--- Build a full economic summary for one faction without mutating game state.
---@param gameState table
---@param factionId any
---@return table summary {income, foodIncome, armyUpkeepGold, armyUpkeepFood, buildingUpkeep, netGold, netFood}
function EconomySystem.getFactionSummary(gameState, factionId)
    -- ⚠️ 2026-10-27：这是**纯查询**（UI/考课/月结都会调），内部 snapshot 若不传 index
    --   会全图排序 2457 个键。实测月结「军账索引」一项 414ms 主要来自这里。
    --   用月内共享索引（同一 gameState）避免重复排序；索引不存在时自建一次。
    local index = nil
    do
        local Ledger = MilitaryLedger
        local shared = Ledger._monthIndex
        if shared and shared.gameState == gameState then
            index = shared
        else
            index = Ledger.buildIndex(gameState)
        end
    end
    -- 🔴 2026-11-17：原来这里 `for _, f in pairs(gameState.factions)` 找 faction，
    --   但 factions 本来就是 **id -> faction** 的键值表，直接索引即可。
    --   这个函数被考课（24 国 × 10 官职）和 UI 面板反复调用，
    --   每次多扫一遍 24 国纯属浪费。
    local faction = gameState.factions and gameState.factions[factionId]
    if not faction then
        return {
            income = 0, foodIncome = 0,
            armyUpkeepGold = 0, armyUpkeepFood = 0, buildingUpkeep = 0,
            netGold = 0, netFood = 0,
        }
    end

    local economy = GameConfig.Economy or {}
    local armyGoldCost = economy.ARMY_GOLD_COST or 5
    local armyFoodCost = economy.ARMY_FOOD_COST or 8

    local season = TimeSystem.getSeason()

    local provinces = getOwnedProvinces(gameState, factionId, index)
    local totalGold = 0
    local totalFood = 0
    local totalSiphon = 0
    for i = 1, #provinces do
        local g, f = EconomySystem.getProvinceIncome(provinces[i], season, gameState)
        totalGold = totalGold + g
        totalFood = totalFood + f
        -- 税收处置（2026-10-19 批 2）：与 processMonth/getBreakdown 同口径，
        --   否则 UI 显示的预计收入会比实际到账高（少了县令私吞的部分）。
        totalSiphon = totalSiphon + (provinces[i].taxSiphon or 0)
    end
    totalGold = math.max(0, totalGold - totalSiphon)
    -- 修正器管道（2026-09-13）：君主文治 + 政策/变法 + 资源/模组加成，一次性套完
    --   （原来这里是手写连乘；现在走管道，运算方式仍是 scale 连乘 → 数值不变）
    local modCtx = { gameState = gameState, faction = faction }
    totalGold = Modifiers.applyFloat(totalGold, "faction", "goldIncome", modCtx)
    totalFood = Modifiers.applyFloat(totalFood, "faction", "foodIncome", modCtx)

    -- ⚠️ 2026-10-27：传 index（不传时 snapshot 内部要全图排序 2457 键，实测 414ms/月）
    local entries, armySize = MilitaryLedger.snapshot(gameState, faction, index)
    -- 金钱维护费照 CK3（2026-09-19）：按兵种的 maintenance × 团数（兵/size）
    --   混编（2026-09-24）：按**全国实际兵种构成**加权 —— 精锐兵占比越高，养兵越贵
    local Units = require("data.Units")
    local upkeepGold = Units.upkeepOf(faction, armySize, Units.factionMix(gameState, faction, entries, armySize))
    -- 粮草是我们自己的资源（CK3 无），保持"每 1000 兵"口径
    local upkeepFood = (armySize / 1000) * armyFoodCost
    -- 纯查询本月实付维护（未结月份为运行建筑预测）；真实扣款只在建筑月结。
    local buildingUpkeep = require("systems.BuildingSystem").maintenanceCost(gameState, factionId)

    return {
        income         = totalGold,
        foodIncome     = totalFood,
        armyUpkeepGold = upkeepGold,
        armyUpkeepFood = upkeepFood,
        buildingUpkeep = buildingUpkeep,
        netGold        = totalGold - upkeepGold - buildingUpkeep,
        netFood        = totalFood - upkeepFood,
    }
end

--- 收支明细（2026-09-25）
---   给"收支面板"用：把每月收入/支出**按来源拆开**，而不是只给一个净额。
---   照 EU4 的收支面板口径 —— **按来源列，不按省列**（省份一多就爆屏，
---   而且玩家想知道的是"钱从哪来、花到哪去"，不是"每个省各出多少"）。
---
---   返回两张表（收入项 / 支出项），每项 { label, gold, food }，外加净额。
---@param gameState table
---@param factionId any
---@return table { incomeItems, expenseItems, netGold, netFood, totalGold, totalFood, totalUpkeepGold, totalUpkeepFood, buildingUpkeep }
function EconomySystem.getBreakdown(gameState, factionId)
    local faction = gameState.factions and gameState.factions[factionId]
    if not faction then
        return { incomeItems = {}, expenseItems = {}, netGold = 0, netFood = 0,
                 totalGold = 0, totalFood = 0, totalUpkeepGold = 0, totalUpkeepFood = 0,
                 buildingUpkeep = 0 }
    end
    -- ⚠️ 2026-10-27：同 getFactionSummary —— 纯查询，用当月共享索引避免全图排序
    local index = nil
    do
        local shared = MilitaryLedger._monthIndex
        if shared and shared.gameState == gameState then
            index = shared
        else
            index = MilitaryLedger.buildIndex(gameState)
        end
    end

    local economy = GameConfig.Economy or {}
    local armyFoodCost = economy.ARMY_FOOD_COST or 8
    local season = TimeSystem.getSeason()
    local modCtx = { gameState = gameState, faction = faction }

    -- ── 收入：先按来源汇总，再套修正器 ──────────────────────────
    --   省份税收（含占领省；占领期间产出归占领方）
    local provinces = getOwnedProvinces(gameState, factionId, index)
    local rawGold, rawFood = 0, 0
    local occupiedGold, occupiedFood = 0, 0
    local ownGold, ownFood = 0, 0
    local siphonOwn, siphonOccupied = 0, 0
    for i = 1, #provinces do
        local prov = provinces[i]
        local g, fd = EconomySystem.getProvinceIncome(prov, season, gameState)
        rawGold = rawGold + g
        rawFood = rawFood + fd
        -- 税收处置（2026-10-19 批 2）：与 processMonth 同口径扣同一份 p.taxSiphon，
        --   否则收支面板显示的国库收入会和实际对不上。
        local sip = prov.taxSiphon or 0
        -- 区分"自有省"与"占领省"：占领是临时的，玩家该看得出来
        if prov.occupiedBy == factionId and prov.ownerId ~= factionId then
            occupiedGold = occupiedGold + g
            occupiedFood = occupiedFood + fd
            siphonOccupied = siphonOccupied + sip
        else
            ownGold = ownGold + g
            ownFood = ownFood + fd
            siphonOwn = siphonOwn + sip
        end
    end

    -- 修正器（君主/政策/科技/事件）对总收入的乘算 —— 与 getFactionSummary 同口径
    local multGold = (rawGold > 0)
        and (Modifiers.applyFloat(rawGold, "faction", "goldIncome", modCtx) / rawGold) or 1
    local multFood = (rawFood > 0)
        and (Modifiers.applyFloat(rawFood, "faction", "foodIncome", modCtx) / rawFood) or 1

    local incomeItems = {}
    incomeItems[#incomeItems + 1] = {
        label = "领地赋税", gold = math.max(0, ownGold - siphonOwn) * multGold, food = 0,
    }
    if occupiedGold > 0 or occupiedFood > 0 then
        incomeItems[#incomeItems + 1] = {
            label = "占领区产出", gold = math.max(0, occupiedGold - siphonOccupied) * multGold, food = 0,
        }
    end
    incomeItems[#incomeItems + 1] = {
        label = "田亩收成", gold = 0, food = ownFood * multFood + occupiedFood * multFood,
    }
    -- 修正器净影响单独列一行（让玩家看到政策/君主带来的增减）
    local modGoldDelta = rawGold * multGold - rawGold
    local modFoodDelta = rawFood * multFood - rawFood
    if math.abs(modGoldDelta) > 0.5 or math.abs(modFoodDelta) > 0.5 then
        incomeItems[#incomeItems + 1] = {
            label = "政策与君主加成", gold = modGoldDelta, food = modFoodDelta,
        }
    end

    local totalGold = math.max(0, rawGold - siphonOwn - siphonOccupied) * multGold
    local totalFood = rawFood * multFood

    -- ── 支出 ────────────────────────────────────────────────────
    local Units = require("data.Units")
    -- ⚠️ 2026-10-27：传 index（不传时 snapshot 内部要全图排序 2457 键，实测 414ms/月）
    local entries, armySize = MilitaryLedger.snapshot(gameState, faction, index)
    local upkeepGold = Units.upkeepOf(faction, armySize, Units.factionMix(gameState, faction, entries, armySize))
    local upkeepFood = (armySize / 1000) * armyFoodCost
    local buildingUpkeep = require("systems.BuildingSystem").maintenanceCost(gameState, factionId)

    local expenseItems = {}
    expenseItems[#expenseItems + 1] = {
        label = string.format("军饷（%d 兵）", math.floor(armySize)), gold = upkeepGold, food = 0,
    }
    expenseItems[#expenseItems + 1] = {
        label = "军粮", gold = 0, food = upkeepFood,
    }
    if buildingUpkeep > 0 then
        expenseItems[#expenseItems + 1] = {
            label = "建筑维护", gold = buildingUpkeep, food = 0,
        }
    end
    -- 附庸进贡（宗主收、附庸付）
    local tributeGold, tributeFood = 0, 0
    for _, other in pairs(gameState.factions or {}) do
        if other.vassalOf == factionId and other.alive ~= false then
            tributeGold = tributeGold + (other.gold or 0) * 0.10
            tributeFood = tributeFood + (other.food or 0) * 0.10
        end
    end
    if tributeGold > 0 or tributeFood > 0 then
        incomeItems[#incomeItems + 1] = {
            label = "附庸进贡", gold = tributeGold, food = tributeFood,
        }
    end

    return {
        incomeItems     = incomeItems,
        expenseItems    = expenseItems,
        totalGold       = totalGold,
        totalFood       = totalFood,
        totalUpkeepGold = upkeepGold + buildingUpkeep,
        totalUpkeepFood = upkeepFood,
        buildingUpkeep  = buildingUpkeep,
        netGold         = totalGold - upkeepGold - buildingUpkeep,
        netFood         = totalFood - upkeepFood,
    }
end

--- 难度收入倍率（2026-10-24，照 AoH3：难度给 AI 加成、给玩家加减）
---   1简易 2普通 3困难 4传奇；未知值按普通处理。
---   只影响收入，不改战斗力/维护费——调战斗数值会让已有的战斗节奏全乱。
---@param gameState table
---@param faction table
---@return number multiplier
function EconomySystem.incomeMultiplier(gameState, faction)
    local difficulty = (gameState and gameState.difficulty) or 2
    local playerId = gameState and gameState.playerFactionId
    local isPlayer = (playerId ~= nil and faction and faction.id == playerId)
    if difficulty == 1 then          -- 简易：AI 少收，玩家多收
        return isPlayer and 1.2 or 0.8
    elseif difficulty == 3 then      -- 困难：AI 多收
        return isPlayer and 1.0 or 1.2
    elseif difficulty == 4 then      -- 传奇：AI 多收，玩家少收
        return isPlayer and 0.9 or 1.5
    end
    return 1.0                        -- 普通
end

--- 势力总人口：自己拥有的省 + 被自己占领的省
--- （口径与税收一致 —— 占领期间产出归占领方，人口也就按实际控制算）
---@param gameState table
---@param factionId any
---@return number totalPopulation
function EconomySystem.getFactionPopulation(gameState, factionId)
    local provinces = gameState.provinces or {}
    local total = 0
    ---@type table<number, boolean>
    local seen = {}
    local idx = gameState.factionProvinces and gameState.factionProvinces[factionId]
    if idx then
        for i = 1, #idx do
            local prov = provinces[idx[i]]
            if prov then
                total = total + (prov.population or 0)
                seen[prov.id] = true
            end
        end
    end
    for _, prov in pairs(provinces) do
        -- 荒地/海洋没有人口也不可被占领，跳过。
        if not prov.isWasteland and not prov.isOcean
            and prov.occupiedBy == factionId and not seen[prov.id] then
            total = total + (prov.population or 0)
        end
    end
    return total
end

--- 该国这个月是否需要结算兵源/士气这类"可跨月合并"的量。
---   返回本次跨了几个月的间隔（1 = 每月结算）。
---   档位来自 DeviceTier（与可选通道同源），只对非玩家、非边境国家降频。
---@param gameState table
---@param factionId number
---@return number months 1..N
---@return boolean settled 本月是否结算
--- 纯查询，不推进状态。多个循环共用同一次判断。
function EconomySystem.settleGap(gameState, factionId)
    -- 2026-11-11：间隔改为连续推算（DeviceTier.interval），不再有档位表。
    --   玩家国也降频；RELATED（含玩家国/交战/盟友/边境）用 related，REMOTE 用 remote。
    local relatedEvery, remoteEvery = EconomySystem.settleIntervals(gameState)
    if relatedEvery <= 1 and remoteEvery <= 1 then return 1, true end
    local every = relatedEvery
    local attention = EconomySystem._settleAttention
    if attention and attention.relatedFactions then
        local mod = EconomySystem._settleAttentionMod
        local tier = mod and mod.settleTier(attention, factionId) or nil
        if tier == (mod and mod.REMOTE) then every = remoteEvery end
    end
    if every <= 1 then return 1, true end
    local last = EconomySystem._lastSettle and EconomySystem._lastSettle[factionId]
    local now = EconomySystem._monthNow or 0
    -- 首次结算：没有基线时必须立即建，否则新国家要等 every 个月。
    --   之后相位接管，gap 会精确等于 every（见下）。
    if last == nil then return 1, true end
    local gap = now - last

    -- 相位错开（2026-11-11）：不能只用 `gap >= every` 判定。
    --   若那样，所有国家同时在 month 0 建基线、同月到期，于是每 every 个月
    --   出现一次"24 国挤在同一个月"的尖峰。实测日志：
    --     [ECON-GAP] 间隔9月｜本月补算 24 国，最大间隙 9 月，经济段 796.4ms
    --   —— 平均值降了，峰值一点没降。
    --   改成按 factionId 的固定相位槽判定，24 国均匀摊到 every 个月里。
    --   相位命中间隔恰好是 every，所以 gap 会收敛到 every，补算倍数仍精确。
    local okMP, MonthPhase = pcall(require, "core.MonthPhase")
    if okMP and MonthPhase and MonthPhase.isDue then
        if not MonthPhase.isDue(factionId, "economy.settle", every, now) then
            return gap, false
        end
        return gap, true
    end
    -- 兜底（模块缺失时退回旧的纯 gap 判定，不会卡死）
    if gap < every then return gap, false end
    return gap, true
end

--- 提交"本月已结算"。必须在所有可跨月循环跑完后调用一次。
function EconomySystem.commitSettle(gameState, factionId)
    EconomySystem._lastSettle = EconomySystem._lastSettle or {}
    EconomySystem._lastSettle[factionId] = EconomySystem._monthNow or 0
end

--- 全局结算间隔（月）。返回 related / remote 两档。
---@param gameState table
---@return number relatedEvery
---@return number remoteEvery
function EconomySystem.settleIntervals(gameState)
    -- 2026-11-11：设备自适应改为连续推算（DeviceTier.compute），没有档位表。
    --   related/remote 目前同源：都取连续间隔 N。保留两档签名是为了
    --   以后若要按 AttentionLayer 再分级时不用改所有调用点。
    local okDT, DT = pcall(require, "core.DeviceTier")
    if not okDT or not DT or type(DT.interval) ~= "function" then return 1, 1 end
    local okN, n = pcall(DT.interval)
    local nn = (okN and type(n) == "number" and n >= 1) and math.floor(n) or 1
    return nn, nn
end

--- 兼容旧接口：返回 related 档（调用方只关心"至少多少个月"时用）。
---@param gameState table
---@return number
function EconomySystem.settleInterval(gameState)
    local related = EconomySystem.settleIntervals(gameState)
    return related
end

--- Main entry point: process one game month for every alive faction.
--- Mutates gameState in place (faction gold/food/armySize/morale, province population).
---@param gameState table  The authoritative game-state table.
---@param sharedIndex MilitaryLedgerIndex|nil 本次月结共用索引；不传时自建（旧调用保持可用）。
function EconomySystem.processMonth(gameState, sharedIndex)
    local started = MonthWork.clock()
    local t = TimeSystem.getState()
    ---@type EconomyMonthProfile
    local profile = { year = t.year, month = t.month, cpuMs = 0, calls = 0, maxUnitMs = 0, segments = {} }
    ---@type table<string, EconomyProfileSegment>
    local byName = {}
    local unitStarted = started
    -- 阶段按首次执行顺序汇总；跨帧等待由MonthWork.clock扣除。
    -- income.query先记时但不让出，保持整省查询/累加/民心调整为一个安全单元。
    ---@param name string
    ---@param allowYield? boolean
    local function finish(name, allowYield)
        local now = MonthWork.clock()
        local ms = math.max(0, (now - unitStarted) * 1000)
        local entry = byName[name]
        if not entry then
            entry = { name = name, cpuMs = 0, calls = 0, maxUnitMs = 0 }
            byName[name] = entry
            profile.segments[#profile.segments + 1] = entry
        end
        entry.cpuMs = entry.cpuMs + ms
        entry.calls = entry.calls + 1
        entry.maxUnitMs = math.max(entry.maxUnitMs, ms)
        profile.calls = profile.calls + 1
        profile.maxUnitMs = math.max(profile.maxUnitMs, ms)
        if allowYield ~= false then MonthWork.checkpoint("economy." .. name) end
        unitStarted = MonthWork.clock()
    end

    local economy = GameConfig.Economy or {}
    local armyGoldCost = economy.ARMY_GOLD_COST or 5
    local armyFoodCost = economy.ARMY_FOOD_COST or 8
    local season = TimeSystem.getSeason()
    -- 省份收入缓存：本轮月结内复用，跨版本/跨季自动整表失效。
    local incomeCache
    if economy.INCOME_CACHE_IN_MONTH ~= false then
        incomeCache = EconomySystem.beginIncomeCache(gameState, season)
    else
        incomeCache_ = nil
        incomeCache = nil
    end
    -- 玩家关联快照在本次结算开头只建一次：玩家/边境/交战相关关系算完后固定，
    -- 不在每个国家的循环里重复扫边境省。模组运行中改关系时下个月自然重建。
    local attention
    if economy.ECONOMY_ESTIMATE_REMOTE ~= false then
        attention = require("systems.AttentionLayer").snapshot(gameState)
    end
    -- 结算降频用的同一份快照（可被 settleTier 复用，不必再建）。
    EconomySystem._settleAttention = attention
    EconomySystem._settleAttentionMod = attention and require("systems.AttentionLayer") or nil
    local Attention = nil
    if attention then
        local mod = require("systems.AttentionLayer")
        if mod then Attention = mod end
    end

    -- 跨月摊销（2026-11-07）：按设备档位决定"这个国家多少个月结算一次"。
    --   跳过 N 月时用公式一次算完，不是少算。
    --   只对纯线性且可精确合并的量生效：兵源池、驻军士气（都是 min(cap, cur+rate×N)）。
    --   收入/人口/民心等有其他状态依赖，仍逐月。
    local settleEvery = EconomySystem.settleInterval(gameState)
    -- 补算月统计（只观测）：本月中 gap>1 的国家数与最大间隙。
    local catchup
    local monthNow = math.floor(t.year * 12 + t.month)
    EconomySystem._monthNow = monthNow

    local factions = gameState.factions or {}
    -- B：本次同步月结共用分组索引，不缓存到 gameState，不跨月/读档复用。
    local index = (sharedIndex and sharedIndex.gameState == gameState) and sharedIndex
        or MilitaryLedger.buildIndex(gameState)
    finish("index")

    for _, faction in pairs(factions) do

        -- Skip dead factions
        if faction.alive == false then
            goto continueFaction
        end

        local provinces = getOwnedProvinces(gameState, faction.id, index)
        finish("owned-list")
        -- 本月该势力是否真正结算（由士气循环的 settleGap 判定，末尾据此提交）。
        local settledThisMonth = true
        -- 士气循环算出的 (gap, settled)，供后面的兵源循环复用同一判定。
        local mgap, msettled = 1, true

        -- 玩家关联分层：远方国家改走概算；玩家/边境/交战国家继续逐省精算。
        -- 概算只改变收入查询方式，不提前结束国家循环——士气、逃兵、补给、驻军
        -- 恢复等原链路必须继续执行，否则远国会永久满士气且不受破产影响。
        local estimate
        if attention then
            local tier = Attention.factionTier(attention, faction.id)
            if tier == Attention.REMOTE then
                local Estimate = require("systems.EconomyEstimate")
                estimate = Estimate.sweepProvinces(gameState, provinces, season)
                finish("income.estimated")
            end
        end

        ----------------------------------------------------------------
        -- 1. Income from provinces
        ----------------------------------------------------------------
        local totalGoldIncome = 0
        local totalFoodIncome = 0
        local totalSiphon = 0
        -- 修正器上下文只建一次；概算分支复用它，避免每国重复分配。
        local modCtx = { gameState = gameState, faction = faction }

        if estimate then
            -- 远方国家：收入/军费一次汇总；下面的民心、补给、驻军恢复等原链路继续跑。
            -- 基础汇总是逐省汇总的近似，不套用建筑/职业/官员个人加成；修正器与难度倍率照旧。
            totalGoldIncome = estimate.gold
            totalFoodIncome = estimate.food
        else
            for pi = 1, #provinces do
            local prov = provinces[pi]
            -- 与原实现一致：不传 timeState，巡查加成按当前历法判断是否过期。
            local g, f = EconomySystem.getCachedIncome(incomeCache, prov, season, gameState)
            finish("income.query", false)
            totalGoldIncome = totalGoldIncome + g
            totalFoodIncome = totalFoodIncome + f
            -- 税收处置（2026-10-19 批 2）：县令按性格私吞的税，国库**少收**这么多。
            --   私吞额由 TaxDisposal.settle 在月结前算好存于 p.taxSiphon（纯读，不重算）。
            totalSiphon = totalSiphon + (prov.taxSiphon or 0)

            -- ⚠️ 2026-10-22 收税/征粮压民心（接上 ProvinceOrder 的两个常量）：
            --   MOOD_TAX_HIT / MOOD_GRAIN_HIT 早就定义好但**从没被调用过**，
            --   导致"横征暴敛而百姓无感"。现在有税就有怨，有粮就有怨。
            --   ⚠️ 只在本月**真的有产出**时才扣（g/f > 0）—— 荒地/无主省不该背这笔账。
            --
            -- 2026-10-25 改（用户："当过一个值它才会减少民心，比这个值少就反而增加"）：
            --   改按**有无官吏**判定税负轻重：
            --     有县令 → 治理到位、税负可承受 → 民心 **+**（MOOD_TAX_RELIEF）
            --     无县令 → 无人治理、横征暴敛 → 民心 **-**（原 MOOD_TAX_HIT/MOOD_GRAIN_HIT）
            --   这比"一律扣"合理：玩家可以通过任命官吏换来民心。
            if g > 0 or f > 0 then
                local Order = EconomySystem._ProvinceOrder
                if not Order then
                    Order = require("systems.ProvinceOrderSystem")
                    EconomySystem._ProvinceOrder = Order
                end
                local oc = GameConfig.ProvinceOrder or {}
                local hasGov = false
                do
                    local okF, Finance = true, Finance_
                    if not Finance then
                        okF, Finance = pcall(require, "systems.LocalFinance")
                        if okF then Finance_ = Finance end
                    end
                    if okF and Finance and Finance.appointment then
                        local a = Finance.appointment(gameState, prov.id)
                        hasGov = a ~= nil and a.actorId ~= nil
                    end
                end
                if hasGov then
                    -- 有官吏：轻徭薄赋 → 民心回升
                    Order.adjust(gameState, prov.id, "mood", oc.MOOD_TAX_RELIEF or 0.5)
                else
                    -- 无官吏：横征 → 民心下降
                    if g > 0 then
                        Order.adjust(gameState, prov.id, "mood", oc.MOOD_TAX_HIT or -0.3)
                    end
                    if f > 0 then
                        Order.adjust(gameState, prov.id, "mood", oc.MOOD_GRAIN_HIT or -0.3)
                    end
                end
            end
            finish("income.tax-mood")
        end
        end
        totalGoldIncome = math.max(0, totalGoldIncome - totalSiphon)
        -- 修正器管道（2026-09-13）：君主文治 + 政策/变法 + 资源/模组加成
        totalGoldIncome = Modifiers.applyFloat(totalGoldIncome, "faction", "goldIncome", modCtx)
        finish("income.gold-modifiers")
        totalFoodIncome = Modifiers.applyFloat(totalFoodIncome, "faction", "foodIncome", modCtx)
        finish("income.food-modifiers")
        -- 难度倍率（2026-10-24，照 AoH3）：只调收入，不改战斗数值。
        --   玩家与 AI 分开取倍率；修正器之后再乘，避免被其他加成抵消掉难度差。
        local diffMul = EconomySystem.incomeMultiplier(gameState, faction)
        if diffMul ~= 1.0 then
            totalGoldIncome = totalGoldIncome * diffMul
            totalFoodIncome = totalFoodIncome * diffMul
        end
        finish("income.difficulty")

        ----------------------------------------------------------------
        -- 2. Army upkeep
        ----------------------------------------------------------------
        -- 从实控驻军、在途和战斗方对账；旧档 armySize 低估不能少付维护费。
        local armySize, entries = MilitaryLedger.reconcile(gameState, faction, index)
        finish("military.ledger")
        local Units = require("data.Units")
        -- 混编（2026-09-24）：按全国实际兵种构成加权（与上面 computeIncome 同口径）
        local upkeepGold = Units.upkeepOf(faction, armySize, Units.factionMix(gameState, faction, entries, armySize))
        local upkeepFood = (armySize / 1000) * armyFoodCost
        finish("military.mix-upkeep")

        ----------------------------------------------------------------
        -- 3. Apply net income
        ----------------------------------------------------------------
        -- ⚠️ 下限保护（2026-09-25）：扣到 0 就停，**不允许滚成负数**。
        --   旧代码直接相减 → 军费超过收入时 faction.gold 会一直往下掉，
        --   账面挂着 -5000、-12000 这种数字，UI 显示怪、而且惩罚判定也乱。
        --   现在改成：能扣多少扣多少，扣到 0 为止（欠的部分不记账）。
        local goldBefore = faction.gold or 0
        faction.gold = math.max(0, goldBefore + totalGoldIncome - upkeepGold)
        local foodBefore = faction.food or 0
        faction.food = math.max(0, foodBefore + totalFoodIncome - upkeepFood)

        -- 是否真的"付不起"：收入 + 存粮 < 军费（不是看余额为负，因为已经夹到 0 了）
        local brokeGold = (goldBefore + totalGoldIncome) < upkeepGold
        local brokeFood = (foodBefore + totalFoodIncome) < upkeepFood
        finish("apply-net")

        ----------------------------------------------------------------
        -- 4. 养不起兵 → 士气崩 + 逃兵（2026-09-25 扩写）
        --    旧版只处理粮草为负；金钱为负**什么都不发生**（漏了）。
        --    现在金/粮任一不足都罚，两者都不足则叠加（照 CK3"逐渐崩溃"）。
        --    照 CK3/EU4 的通行做法：**不是立即解散**，而是先掉士气、再逃兵，
        --    持续赤字把士气耗光后才哗变 —— 给玩家反应时间。
        ----------------------------------------------------------------
        local penaltyCount = (brokeGold and 1 or 0) + (brokeFood and 1 or 0)
        local MILCfg = require("config.GameConfig").Military or {}
        if penaltyCount > 0 then
            local MIL2 = MILCfg
            -- 士气惩罚（叠加）
            local moraleBefore = faction.morale or 100
            faction.morale = math.max(0, moraleBefore
                - (MIL2.BANKRUPT_MORALE_HIT or 10) * penaltyCount)
            -- 掉到预警线以下 → 明确告诉玩家"再破产就要哗变了"（2026-09-26）
            --   以前这个数字界面看不到，玩家不知道自己在滑向崩溃
            local warnAt = MIL2.FACTION_MORALE_WARN or 30
            if moraleBefore > warnAt and (faction.morale or 0) <= warnAt
               and faction.id == gameState.playerFactionId then
                if gameState.addMessage then
                    gameState.addMessage(string.format(
                        "军心不稳！国库再亏空 %d 次，军队就会哗变溃散",
                        math.max(1, math.floor((faction.morale or 0) / (MIL2.BANKRUPT_MORALE_HIT or 10)))), "war", true)
                end
            end
            -- 逃兵（叠加）：按真实驻军/在途/战斗方比例扣数，并同步总账与安全返人口。
            local desertRate = (MIL2.DESERTION_RATE or DESERTION_RATE) * penaltyCount
            local deserted = MilitaryLedger.reduceTroops(gameState, faction, math.floor(armySize * desertRate), index)
            if deserted > 0 then
                if gameState.addMessage and faction.id == gameState.playerFactionId then
                    gameState.addMessage(string.format(
                        "%s不足，逃兵 %d 人（士气 %d）",
                        brokeGold and brokeFood and "钱粮" or (brokeGold and "军饷" or "粮草"),
                        deserted, math.floor(faction.morale or 0)), "warning", true)
                end
            end
            -- 持续赤字 → 士气归零 → 哗变；基数必须取逃兵后的剩余，不能覆盖逃兵损失。
            local remainingArmy = faction.armySize or 0
            if (faction.morale or 0) <= 0 and remainingArmy > 0 then
                local mutiny = MilitaryLedger.reduceTroops(gameState, faction,
                    math.floor(remainingArmy * (MIL2.REVOLT_ARMY_RATE or 0.15)), index)
                if mutiny > 0 then
                    if gameState.addMessage then
                        gameState.addMessage(string.format(
                            "%s国库空虚，军队哗变溃散 %d 人！",
                            faction.fullName or faction.name or tostring(faction.id), mutiny),
                            "war", faction.id == gameState.playerFactionId)
                    end
                    print(string.format("[Economy] %s 哗变解散 %d 兵",
                        faction.name or faction.id or "?", mutiny))
                end
            end
        else
            -- 4.9 国家士气回升（2026-09-26 修）
            --   不欠饷的月份 → 军心慢慢回来（照 EU4 的"每月回士气"）。
            --   修掉的老问题：faction.morale 只减不加，破产几次后永久归零，
            --   之后每月都哗变，玩家没有任何翻身机会。
            local rec = MILCfg.FACTION_MORALE_RECOVERY or 5
            local cap = MILCfg.FACTION_MORALE_MAX or 100
            local cur = faction.morale or cap
            if cur < cap then
                faction.morale = math.min(cap, cur + rec)
            end
        end
        finish("bankruptcy-morale")

        ----------------------------------------------------------------
        -- 4.4 跨月摊销判定（2026-11-08）
        --   这是本月"该势力到底结不结算"的**唯一判定点**，必须在任何
        --   可摊销段之前执行。原来放在补给段之后，导致补给段永远读到
        --   初始值 settledThisMonth=true，摊销对补给完全失效。
        --   ⚠️ 后续士气/兵源/补给段全部复用这里的 (mgap, msettled)。
        ----------------------------------------------------------------
        do
            local g2, s2 = EconomySystem.settleGap(gameState, faction.id)
            mgap, msettled = g2, s2
            settledThisMonth = msettled
            -- 补算统计（只观测，不改变行为）：gap>1 说明这个国家本月是补算月。
            if msettled and mgap > 1 then
                catchup = catchup or { factions = 0, maxGap = 1 }
                catchup.factions = catchup.factions + 1
                if mgap > catchup.maxGap then catchup.maxGap = mgap end
            end
        end
        finish("settle-gate")

        ----------------------------------------------------------------
        -- 4.5 补给损耗（2026-09-19 照 CK3）：驻军超过该省"养兵容量"的部分
        --     每月饿死/逃散（容量看地形：山地/沙漠只有平原的一半上下）
        ----------------------------------------------------------------
        do
            -- 公开方法由MilitaryLogistics.install运行时挂入，不改变调用对象/次序。
            local MilitarySystem = require("systems.MilitarySystem") --[[@as table<string, any>]]
            -- AI 先避损耗（2026-09-19 照 CK3）：AI 讨厌损耗，会把超编的兵就近调走。
            --   顺序很重要：**先搬家、再算损耗**，玩家则自己管（手动调兵）。
            local controlledIds = index.supplyProvinceIds[faction.id] or {}
            -- 跨月摊销：本月不结算的势力跳过避损耗与补给结算。
            --   ⚠️ 补给损耗是指数衰减（每月扣超编部分的 8%），跳过后不能简单地
            --      按 gap 倍补算；这里选择"跳过整段"，即远方势力在跳过的月份里
            --      既不受损耗也不补员 —— 兵力和士气在下次结算时一并修正。
            if settledThisMonth then
            if gameState.playerFactionId and faction.id ~= gameState.playerFactionId then
                local AIManager = require("ai.AIManager")
                local moved = AIManager.avoidSupplyAttrition(gameState, faction, controlledIds)
                if moved > 0 then
                    print(string.format("[Supply] %s 避损耗：就近调走 %d 兵",
                        faction.name or faction.id or "?", moved))
                end
            end
            finish("supply.avoid")
            local supplyLost = MilitarySystem.applySupply(gameState, faction, controlledIds)
            if supplyLost > 0 then
                print(string.format("[Supply] %s 补给不足，损失 %d 兵",
                    faction.name or faction.id or "?", supplyLost))
            end
            -- applySupply内部包含自动补员；不把这段误称为只扣补给损耗。
            end
            finish("supply.loss-replenish")
        end

        ----------------------------------------------------------------
        -- 4.95 驻军士气恢复（2026-09-26 用户："接战掉、不战回"）
        --   每个省有自己的 morale（默认 100）。打仗时按战斗规则掉，打剩多少就驻防多少；
        --   这里让**不接战**的省每月慢慢回满（接战中的省由战斗对象接管，不动它的值）。
        --   为什么要有：没有恢复 → 一个省被打残一次就永远低士气，
        --   下次接战一触即溃，玩家没有任何翻盘余地（照 EU4 的每月回士气）。
        ----------------------------------------------------------------
        do
            local recRate = MILCfg.FACTION_MORALE_RECOVERY or 5   -- 复用同一档恢复速度
            local cap = MILCfg.FACTION_MORALE_MAX or 100
            local battles = gameState.battles or {}
            -- 跨月摊销：gap 个月没结算的国家，恢复量按 gap 倍算（min 截断仍精确）。
            --   判定已在 4.4 统一做过，这里直接用 (mgap, msettled)。
            if msettled then
            for pi = 1, #provinces do
                local prov = provinces[pi]
                -- 列表已包含占领区；只恢复实际控制且脱战省，不能给敌占本省回士气。
                if (prov.occupiedBy or prov.ownerId) == faction.id and not battles[prov.id] then
                    local m = prov.morale
                    if m and m < cap then
                        -- 2026-10-26：马厩/驿传等建筑加速士气恢复（morale 通道）
                        local bonus = 0
                        local BS = BuildingSystem
                        if BS and BS.effects then
                            bonus = (BS.effects(gameState, prov.id).morale) or 0
                        end
                        prov.morale = math.min(cap, m + recRate * (1 + bonus) * mgap)
                    end
                end
                MonthWork.checkpoint("economy.garrison-morale")
            end
            finish("garrison-morale.province")
            end
        end

        ----------------------------------------------------------------
        -- 5. Population growth per province (policies only; 税率已废弃)
        --    2026-10-25 改：人口增长受【本地粮食盈亏】约束 ——
        --      净粮为负的省不再增长，并按缺口饿死一部分人口（见下面 5.1）。
        ----------------------------------------------------------------
        -- 政策/变法人口增长加成（如轻徭 +20%）
        -- 洞 4：改成读管道 → 模组/事件挂 popGrowth 也能生效（政策那条规则在上面注册过，数值不变）
        local popMod = Modifiers.applyFloat(1.0, "faction", "popGrowth",
            { gameState = gameState, faction = faction })
        finish("population.modifiers")
        for pi = 1, #provinces do
            EconomySystem.applyRation(gameState, provinces[pi], season, popMod, incomeCache)
            MonthWork.checkpoint("economy.ration")
        end
        finish("ration.province")

        ----------------------------------------------------------------
        -- 5.5 兵源池每月恢复（2026-09-25）
        --     征兵从池子里扣，这里按月补回一部分（照 EU4 人力池 / CK3 征召兵缓回）。
        --     恢复量 = 池子上限 × MANPOOL_REGEN（默认 4%）。
        ----------------------------------------------------------------
        do
            -- 公开方法由MilitaryLogistics.install运行时挂入，不改变调用对象/次序。
            local MilitarySystem = require("systems.MilitarySystem") --[[@as table<string, any>]]
            local regen = MILCfg.MANPOOL_REGEN or 0.04
            gameState.manpower = gameState.manpower or {}
            -- 与手动征召/自动补员共用资格和修正后上限；敌占、接战、占领他国省不恢复。
            -- 修正器上下文只建一次：manpowerCapacity 内部原本每省都新建一个
            -- { gameState = gs, faction = f } 表（107 省 × 24 国 ≈ 2500 次/月）。
            -- 跨月摊销：gap 个月没结算的国家，恢复量按 gap 倍算（min 截断仍精确）。
            --   复用士气循环已算出的判定，避免同一月里两处 settleGap 结果不一致。
            local gap, settled = mgap, msettled
            if settled then
            local mpCtx = { gameState = gameState, faction = faction }
            for pi = 1, #provinces do
                local prov = provinces[pi]
                if MilitarySystem.canRecruitIn(gameState, faction.id, prov.id) then
                    local cap = MilitarySystem.manpowerCapacity(gameState, faction, prov, mpCtx)
                    local cur = gameState.manpower[prov.id]
                    if cur == nil then cur = cap end
                    if cur < cap then
                        -- 2026-10-26：校场/铁冶/兵械坊加速兵源恢复（recruit 通道）
                        local rBonus = 0
                        local BS = BuildingSystem
                        if BS and BS.effects then
                            rBonus = (BS.effects(gameState, prov.id).recruit) or 0
                        end
                        gameState.manpower[prov.id] = math.min(cap, cur + cap * regen * (1 + rBonus) * gap)
                    elseif cur > cap then
                        gameState.manpower[prov.id] = cap   -- 人口掉了 → 池子上限跟着降
                    end
                end
                MonthWork.checkpoint("economy.manpower")
            end
            finish("manpower.province")
            end
        end

        ----------------------------------------------------------------
        -- 6. Stability adjustment from policies (仁政/严法)
        ----------------------------------------------------------------
        -- 修正器管道（2026-09-13）：政策/变法 + 文化不满 + 事件，一次性套完
        local stabilityDelta = Modifiers.applyFloat(PolicySystem.getStabilityDelta(faction),
                "faction", "stabilityDelta", { gameState = gameState, faction = faction })
        if stabilityDelta ~= 0 then
            local current = faction.stability or 0
            faction.stability = math.max(-100, math.min(100, current + stabilityDelta))
        end
        finish("stability")

        ----------------------------------------------------------------
        -- 6.5 名声（2026-09-17，原「威望」）：特质/事件的每月增减
        --     flat 口：0 = 不变。名义上的"名声"贵在细水长流（忠义 +0.5/月，弑亲 −1/月）
        ----------------------------------------------------------------
        local prestigeDelta = Modifiers.applyFloat(0, "faction", "prestigeDelta", modCtx)
        if prestigeDelta ~= 0 then
            faction.prestige = (faction.prestige or 0) + prestigeDelta
        end
        finish("prestige")

        ----------------------------------------------------------------
        -- 7. 附庸进贡（2026-09-01）：附庸每月上贡 10% 金/粮给宗主
        ----------------------------------------------------------------
        if faction.vassalOf then
            local suzerain = gameState.factions[faction.vassalOf]
            if suzerain and suzerain.alive ~= false then
                local tribute = math.floor((faction.gold or 0) * 0.1)
                local tributeFood = math.floor((faction.food or 0) * 0.1)
                faction.gold = (faction.gold or 0) - tribute
                faction.food = (faction.food or 0) - tributeFood
                suzerain.gold = (suzerain.gold or 0) + tribute
                suzerain.food = (suzerain.food or 0) + tributeFood
            end
        end
        finish("tribute")

        ----------------------------------------------------------------
        -- 8. 资源注册表的"每月结算"**已挪走**（2026-09-14）
        --    原先在这里调 Resources.settleMonthly，但那是**归属错误**：
        --      经济是**模组**（可以关），资源结算属于**插座**（本体的一部分）。
        --      留在经济里 → 经济模组一关，所有模组的"每月 +N"全停（"每天 +N"却没事）。
        --    现在挪到 main.lua 的 OnNewMonth，紧跟在本函数之后跑。
        --    **顺序没变**：仍然在经济结算之后，incomeMonth 的公式照样能读到
        --    本月结算完的金/粮/人口 —— 原来那条注释要的是"顺序"，不是"归属"。
        ----------------------------------------------------------------

        -- 所有可跨月循环跑完后，统一提交"本月已结算"。
        -- ⚠️ 只在**本月真的结算了**才提交；否则 _lastSettle 被每月刷新，
        --    gap 永远小于档位间隔，跨月摊销等于没开。
        -- ⚠️ 放在 continueFaction 标记之前：死人跳过的国家不需要提交。
        if settledThisMonth then
            EconomySystem.commitSettle(gameState, faction.id)
        end

        ::continueFaction::
    end
    finish("complete", false)
    profile.cpuMs = math.max(0, (MonthWork.clock() - started) * 1000)
    -- 补算月观测：跳过 N 月的国家会在结算月一次补齐，用来看补算月是否明显变慢。
    if catchup and catchup.factions > 0 and settleEvery > 1 then
        print(string.format("[ECON-GAP] 间隔%d月｜本月补算 %d 国，最大间隙 %d 月，经济段 %.1fms",
            settleEvery, catchup.factions, catchup.maxGap, profile.cpuMs))
    end
    lastProfile_ = profile
    if EconomySystem._modN then
        print(string.format("[ModProbe] Modifiers.apply %d 次，%.2fms（单次 %.1fμs）",
            EconomySystem._modN, EconomySystem._modMs, EconomySystem._modMs / EconomySystem._modN * 1000))
        EconomySystem._modMs, EconomySystem._modN = nil, nil
    end
end

return EconomySystem
