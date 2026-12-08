-- 驻军、征召与补给的共用规则；正式归属与军事控制权分开。
local GameConfig = require("config.GameConfig")
local Modifiers = require("systems.Modifiers")
local Units = require("data.Units")
local MIL = GameConfig.Military
local Logistics = {}
local MonthWork = require("core.MonthWork")

local SUPPLY_BASE = {
    ["平原"] = 5000, ["草原"] = 4000, ["丘陵"] = 3000, ["森林"] = 3000,
    ["山地"] = 2000, ["沼泽"] = 2000, ["沙漠"] = 1000, ["农田"] = 6000,
    ["针叶林"] = 2500, ["丛林"] = 1500, ["冻土"] = 1000,
}

---@param province table|nil
---@return number|nil
function Logistics.controller(province)
    return province and (province.occupiedBy or province.ownerId) or nil
end

-- 本次月结索引 → 已过滤（排除海洋/废土）并按省 ID 升序的实控省列表。
-- 弱键：索引不再被引用时随之回收，绝不跨月/读档复用。
local filteredCache = setmetatable({}, { __mode = "k" })

--- 返回该势力实控的省 ID（升序，排除海洋/废土）。
--- 传入本月共用索引时直接复用其预过滤列表，避免每月每国重复全表扫描；
--- 结果与不传索引时完全一致（内容、顺序都不变）。
---@param gameState table
---@param factionId number
---@param index MilitaryLedgerIndex|nil 本次月结共用索引（可选）
---@return number[]
function Logistics.controlledProvinces(gameState, factionId, index)
    if index and index.gameState == gameState then
        local cache = filteredCache[index]
        if not cache then cache = {}; filteredCache[index] = cache end
        local hit = cache[factionId]
        if hit then return hit end
        local ids = {}
        for _, pid in ipairs(index.controlledProvinceIds[factionId] or {}) do
            local p = gameState.provinces[pid]
            if p and not p.isOcean and not p.isWasteland then
                ids[#ids + 1] = pid
            end
        end
        table.sort(ids)
        cache[factionId] = ids
        return ids
    end
    local ids = {}
    for pid, p in pairs(gameState.provinces or {}) do
        if not p.isOcean and not p.isWasteland and Logistics.controller(p) == factionId then
            ids[#ids + 1] = pid
        end
    end
    table.sort(ids)
    return ids
end

--- 并兵同时加权构成和士气，转移不改变国家总兵力。
---@param target table
---@param field string garrison 或 size
---@param incoming table
---@param faction table|nil
function Logistics.mergeTroops(target, field, incoming, faction)
    local before, add = target[field] or 0, incoming.size or 0
    if add <= 0 then return end
    Units.mergeMix(target, before, incoming.unitMix, add, faction)
    target.morale = (before * (target.morale or MIL.BASE_MORALE)
        + add * (incoming.morale or MIL.BASE_MORALE)) / (before + add)
    target[field] = before + add
end

---@param province table
---@param isFriendly boolean|nil
---@return number
function Logistics.supplyCapacity(province, isFriendly)
    if not province then return 0 end
    local cap = (SUPPLY_BASE[province.terrain] or 3000)
        + math.floor((province.population or 0) / 1000) * 150
    return math.floor(cap * (isFriendly and 1.3 or 1.0))
end

--- 一次安装，保留 MilitarySystem 的公开接口，避免循环 require。
---@param MilitarySystem table
function Logistics.install(MilitarySystem)
    MilitarySystem.controller = Logistics.controller
    MilitarySystem.controlledProvinces = Logistics.controlledProvinces
    MilitarySystem.mergeTroops = Logistics.mergeTroops
    MilitarySystem.supplyCapacity = Logistics.supplyCapacity

    function MilitarySystem.canRecruitIn(gameState, factionId, provinceId)
        local p = gameState.provinces[provinceId]
        return p ~= nil and not p.isOcean and not p.isWasteland
            and p.ownerId == factionId and Logistics.controller(p) == factionId
            and not (gameState.battles and gameState.battles[provinceId])
    end

    --- 兵源池上限。
    --- ⚠️ ctx 可由调用方传入复用：经济月结逐省调用，原本每省新建一个表
    ---    （107 省 × 24 国 ≈ 2500 次/月），是这一段的主要开销。
    ---@param ctx table|nil 复用修正器上下文 { gameState, faction }
    --- 兵源池上限。
    --- ⚠️ 修正器 scope 是 "faction"：同一国家下所有省拿到同一个倍率。
    ---   原来每省都调一次 Modifiers.apply（遍历全部规则 + 拼字符串），
    ---   现在把 (scope,key) 的规则结果拆成 flat/mul/scale 三部分按国家缓存，
    ---   每省只需代入自己的 base —— 与 Modifiers.apply 的求值顺序完全一致。
    ---@param ctx table|nil 复用修正器上下文 { gameState, faction }
    function MilitarySystem.manpowerCapacity(gameState, faction, province, ctx)
        local c = ctx or { gameState = gameState, faction = faction }
        local parts = c.recruitParts
        if not parts then
            -- 用 base=0 探一次，拿到的就是纯加成部分（flat/mul/scale）
            parts = { }
            local _, flat, mul, scale = Modifiers.applyFloat(0, "faction", "recruit", c)
            parts.flat, parts.mul, parts.scale = flat or 0, mul or 0, scale or 1
            c.recruitParts = parts
        end
        -- 与 evaluate() 同序：base + flat → ×(1+mul) → ×scale
        local v = (province.population or 0) * (MIL.MANPOOL_RATIO or 0.15)
        v = (v + parts.flat) * (1 + parts.mul) * parts.scale
        return math.max(0, math.floor(v))
    end

    --- 兵力上限（force limit，2026-10-26 照 EU4）。
    ---   以前只有 AI 受 ARMY_CAP_PER_PROVINCE 约束，玩家完全无上限 → 实测兵力
    ---   12 个月从 6,640 涨到 9,875，全国 106 省全插旗。
    ---   现在改为「领土名额 + 人口加成」双驱动，玩家与 AI 共用，随扩张自然提高。
    ---@param gameState table
    ---@param faction table
    ---@return number
    function MilitarySystem.forceLimit(gameState, faction)
        if not faction then return 0 end
        local nProv, pop = 0, 0
        for _, pid in ipairs(faction.provinces or {}) do
            local p = gameState.provinces and gameState.provinces[pid]
            if p and not p.isOcean and not p.isWasteland then
                nProv = nProv + 1
                pop = pop + (p.population or 0)
            end
        end
        if nProv <= 0 then return 0 end
        local cap = nProv * (MIL.FORCE_LIMIT_PER_PROVINCE or 4)
            + math.floor(pop * (MIL.FORCE_LIMIT_POP_RATIO or 0.015))
        return math.max(nProv, cap)
    end

    --- 还能再招多少兵（force limit 余量）。玩家与 AI 同规则。
    function MilitarySystem.recruitRoom(gameState, faction)
        if not faction then return 0 end
        local room = MilitarySystem.forceLimit(gameState, faction) - (faction.armySize or 0)
        return math.max(0, room)
    end

    function MilitarySystem.recruitRate(faction)
        local factor = (Units.mainOf(faction).maintenance or 0.4) / 0.4
        return (MIL.RECRUIT_COST_GOLD or 20) * 5 * factor,
               (MIL.RECRUIT_COST_FOOD or 30) * 5 * factor
    end

    function MilitarySystem.recruitCostFor(faction, count)
        local gold, food = MilitarySystem.recruitRate(faction)
        local n = math.max(0, math.floor(count))
        return math.ceil(gold * n / 1000), math.ceil(food * n / 1000)
    end

    --- 玩家、AI、补员共用一次扣费/扣兵源/扣人口的事务。
    --- keepMix=true 是补员：保留原兵种比例和原士气，不用新兵洗满士气。
    function MilitarySystem.recruit(gameState, factionId, provinceId, wanted, keepMix)
        local faction = gameState.factions[factionId]
        local p = gameState.provinces[provinceId]
        if not faction then return false, "势力不存在" end
        if not p then return false, "郡县不存在" end
        if not MilitarySystem.canRecruitIn(gameState, factionId, provinceId) then
            return false, "只能在本国控制且未交战的郡县征召"
        end
        local requested = math.floor(wanted or MIL.RECRUIT_BATCH)
        if requested <= 0 then return false, "征召人数必须大于零" end
        gameState.manpower = gameState.manpower or {}
        local maxPool = MilitarySystem.manpowerCapacity(gameState, faction, p)
        local recorded = gameState.manpower[provinceId]
        local pool = math.min(recorded == nil and maxPool or recorded, maxPool)
        local goldRate, foodRate = MilitarySystem.recruitRate(faction)
        -- 费用向上取整，所以支付能力必须先取整钱粮再反推人数。
        local goldRoom = goldRate > 0 and math.floor(math.floor(faction.gold or 0) * 1000 / goldRate) or math.huge
        local foodRoom = foodRate > 0 and math.floor(math.floor(faction.food or 0) * 1000 / foodRate) or math.huge
        local count = math.floor(math.min(requested, pool, p.population or 0,
            goldRoom, foodRoom, MilitarySystem.recruitRoom(gameState, faction)))
        if count <= 0 then return false, "兵源、钱粮不足或已达兵力目标" end
        local goldCost, foodCost = MilitarySystem.recruitCostFor(faction, count)
        faction.gold = (faction.gold or 0) - goldCost
        faction.food = (faction.food or 0) - foodCost
        local oldMix = Units.mixOf(p, faction)
        p.garrison = (p.garrison or 0) + count
        if keepMix then
            p.unitMix = oldMix
        else
            Units.addTroops(p, faction, Units.mainOf(faction).id, count)
        end
        faction.armySize = (faction.armySize or 0) + count
        gameState.manpower[provinceId] = math.max(0, pool - count)
        p.population = math.max(0, (p.population or 0) - count)

        -- ⚠️ 2026-10-22 招兵压民心（接上 ProvinceOrder 的 MOOD_RECRUIT_HIT）：
        --   该常量早就定义好但**从没被调用过** —— 征召抽壮丁而百姓毫无反应。
        --   按征召人数占该省人口的比例缩放，避免"抽 1 个兵和抽 5000 个一样痛"。
        do
            local Order = require("systems.ProvinceOrderSystem")
            local cfg = (require("config.GameConfig").ProvinceOrder) or {}
            local base = cfg.MOOD_RECRUIT_HIT or -2
            -- 比例系数：抽走人口的 5% ≈ 1.0 倍；上限 3 倍（抽空一省最多 -6）
            -- ⚠️ 2026-10-25：人口缩小 10 倍 → 基准比例同步放大 10 倍（0.05 → 0.5），
            --   否则同样抽 100 兵会自动顶到 3 倍上限，民心被无差别压死。
            local popBefore = (p.population or 0) + count
            local ratio = popBefore > 0 and (count / popBefore) / 0.5 or 1.0
            if ratio > 3.0 then ratio = 3.0 end
            if ratio < 0.3 then ratio = 0.3 end
            Order.adjust(gameState, provinceId, "mood", math.floor(base * ratio))
        end
        print(string.format("[Military] %s 省%d %s%d，金-%d 粮-%d，兵源余%.0f",
            tostring(faction.name), provinceId, keepMix and "补员" or "征召", count,
            goldCost, foodCost, gameState.manpower[provinceId]))
        return true, count
    end

    function MilitarySystem.commanderCapacity(gameState, faction, provinceId)
        if not gameState or not faction then return nil end
        local id = faction.provinceCommanders and faction.provinceCommanders[provinceId]
        if not id then return nil end
        local c = require("systems.CharacterSystem").getById(gameState, id)
        if not c or not c.alive then return nil end
        return (c.military or 3) * (MIL.COMMANDER_TROOPS_PER_MILITARY or 500)
    end

    function MilitarySystem.setProvinceCommander(gameState, factionId, provinceId, charId)
        if not gameState or not factionId or not provinceId then return false, "参数不全" end
        local faction = gameState.factions[factionId]
        local p = gameState.provinces[provinceId]
        if not faction then return false, "势力不存在" end
        if not p or Logistics.controller(p) ~= factionId then return false, "不是本国控制的省" end
        faction.provinceCommanders = faction.provinceCommanders or {}
        if charId == nil then faction.provinceCommanders[provinceId] = nil; return true, "已卸任" end
        local c = require("systems.CharacterSystem").getById(gameState, charId)
        if not c or not c.alive then return false, "人物不存在" end
        if c.factionId ~= factionId then return false, "不是本国人物" end
        faction.provinceCommanders[provinceId] = charId
        -- 2026-10-13 E1：驻军统帅记成"将军"官职（一人可多职，用 posts 表）
        c.posts = c.posts or {}
        c.posts["generalissimo"] = true
        return true, string.format("%s 就任 %s 驻军统帅（统兵上限 %d）",
            tostring(c.name), tostring(p.name),
            (c.military or 3) * (MIL.COMMANDER_TROOPS_PER_MILITARY or 500))
    end

    function MilitarySystem.getProvinceCommander(gameState, factionId, provinceId)
        local faction = gameState and gameState.factions and gameState.factions[factionId]
        local id = faction and faction.provinceCommanders and faction.provinceCommanders[provinceId]
        if not id then return nil end
        local c = require("systems.CharacterSystem").getById(gameState, id)
        if c and c.alive then return c end
        return nil
    end

    --- 省份基础驻军容量（2026-10-18 照 CK3 Levies）：**按人口自动产兵，不需要统帅**。
    ---   CK3 的征召兵随领地/建筑自动增长，AI 无需决策；这里用人口作为对应。
    ---   有统帅时取两者较大值（统帅仍能提升上限，但不再是补兵的前提）。
    ---@param gameState table
    ---@param faction table
    ---@param province table
    ---@return number
    function MilitarySystem.garrisonCapacity(gameState, faction, province)
        if not province then return 0 end
        local base = math.max(0, (province.population or 0) * (MIL.BASE_GARRISON_RATIO or 0.15))
        local cmd = MilitarySystem.commanderCapacity(gameState, faction, province.id)
        if cmd and cmd > base then return cmd end
        return base
    end

    --- 驻军省名额（照 P 社：地图上只有几支"军"，其它省全空）。
    ---   与 GameState 开局分配用同一套口径，避免"开局 36 面旗、一年后 73 面"的漂移。
    ---   ≤3 省 → 1 个（只有首都）  4~10 → 2 个  11~25 → 3 个  26~40 → 4 个  40+ → 5 个
    ---@param provinceCount number
    ---@return number slots
    function MilitarySystem.garrisonSlots(provinceCount)
        local n = provinceCount or 0
        if n > 40 then return 5 end
        if n > 25 then return 4 end
        if n > 10 then return 3 end
        if n > 3 then return 2 end
        return 1
    end

    --- 该省是否应驻兵（首都 + 威胁最高的前 N 个边境省）。
    ---   2026-10-27：开局 garrison 分配（GameState）本来就只放「首都 40% + 边境平分」，
    ---   但 autoReplenish 会按人口容量给**所有**省补兵 → 12 个月后 106 个省全插旗，
    ---   违背「常备军集中在首都与边境」的原设计（用户多次截图："军队太多"）。
    ---   现在补员沿用同一套名额：内地的 garrison 一旦被抽走就保持 0。
    ---@param gameState table
    ---@param faction table
    ---@return table<number, boolean> posts  省 ID → true
    function MilitarySystem.garrisonPosts(gameState, faction)
        local posts = {}
        if not faction then return posts end
        local provs = faction.provinces or {}
        local slots = MilitarySystem.garrisonSlots(#provs)
        if faction.capitalId then posts[faction.capitalId] = true end
        if slots <= 1 then return posts end
        -- 边境省按"接壤几个外部势力"降序（夹在两国之间比只挨一个更危险）
        local border = {}
        for _, pid in ipairs(provs) do
            if pid ~= faction.capitalId then
                local p = gameState.provinces and gameState.provinces[pid]
                if p then
                    local seen, threat = {}, 0
                    for _, nid in ipairs(p.neighbors or {}) do
                        local np = gameState.provinces[nid]
                        local oid = np and (np.occupiedBy or np.ownerId)
                        if oid and oid ~= faction.id and not seen[oid] then
                            seen[oid] = true
                            threat = threat + 1
                        end
                    end
                    if threat > 0 then border[#border + 1] = { pid = pid, threat = threat } end
                end
            end
            MonthWork.checkpoint("经济:驻军岗位扫描")
        end
        table.sort(border, function(a, b)
            if a.threat ~= b.threat then return a.threat > b.threat end
            return a.pid < b.pid
        end)
        for i = 1, math.min(#border, slots - 1) do posts[border[i].pid] = true end
        return posts
    end

    function MilitarySystem.autoReplenish(gameState, faction)
        if not gameState or not faction then return 0 end
        local added = 0
        local posts = MilitarySystem.garrisonPosts(gameState, faction)
        for _, pid in ipairs(faction.provinces or {}) do
            -- 全国兵力已到 force limit → 停止补员
            --   2026-10-27：原逻辑只看单省容量，AI 把兵抽出去进攻后，被抽空的省又按容量补满
            --   → 等于凭空造兵。实测兵力 1,348（开局）12 个月涨到 2,116，全国 106 省全插旗。
            --   force limit 是国家级硬上限，补员必须先过这一关。
            if (faction.armySize or 0) >= MilitarySystem.forceLimit(gameState, faction) then break end
            -- 内地省不补兵（只有首都和边境设防）
            if posts[pid] and MilitarySystem.canRecruitIn(gameState, faction.id, pid) then
                local p = gameState.provinces[pid]
                -- 2026-10-18：容量改为"人口基础容量"（CK3 Levies 思路），不再要求该省有统帅。
                --   原来只认 commanderCapacity（需统帅）→ 无统帅的省永不补兵 →
                --   新世界 82 国多数省无统帅，兵力停在初始值，AI 打不起来。
                local cap = MilitarySystem.garrisonCapacity(gameState, faction, p)
                if cap > (p.garrison or 0) then
                    local want = math.max(1, math.floor((cap - (p.garrison or 0)) * (MIL.REPLENISH_RATE or 0.25)))
                    local room = MilitarySystem.recruitRoom(gameState, faction)
                    if room <= 0 then break end
                    if want > room then want = room end
                    local ok, count = MilitarySystem.recruit(gameState, faction.id, pid, want, true)
                    if ok then added = added + count end
                end
            end
            MonthWork.checkpoint("经济:自动补员")
        end
        return added
    end

    function MilitarySystem.applySupply(gameState, faction, controlledIds)
        if not gameState or not faction then return 0 end
        local lost = 0
        -- 月结传入共用索引；其他调用仍按当前世界即时查询。
        for _, pid in ipairs(controlledIds or Logistics.controlledProvinces(gameState, faction.id)) do
            local p = gameState.provinces[pid]
            local g = p.garrison or 0
            -- 无驻军的省不可能超编（cap ≥ 0），跳过容量计算 —— 大多数省都是空的。
            if g > 0 then
                local cap = Logistics.supplyCapacity(p, p.ownerId == faction.id)
                if g > cap and not (gameState.battles and gameState.battles[pid]) then
                    local loss = math.min(g, math.max(1, math.floor((g - cap) * (MIL.SUPPLY_ATTRITION or 0.08))))
                    p.garrison = g - loss
                    lost = lost + loss
                end
            end
            MonthWork.checkpoint("经济:补给损耗")
        end
        faction.armySize = math.max(0, (faction.armySize or 0) - lost)
        MilitarySystem.autoReplenish(gameState, faction)
        return lost
    end
end

return Logistics
