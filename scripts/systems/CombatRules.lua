-- 单日战斗纯规则：输入同一时刻的双方快照，一次返回伤亡、士气与结果。
-- 兵种/地形/修正器由 MilitarySystem 算有效战力；本模块不改国家、驻军或战争账。
local CombatRules = {}

-- 难度 → AI 战力倍率（2026-11-30）
--   照 AoH2/AoH3：难度不只给 AI 收入加成，也给战斗加成。
--   用户定「明显」档：简易 AI ×0.8、传奇 AI ×1.3。
--   **玩家永远 ×1.0** —— 难度只抬/压 AI，不给玩家加减战力
--   （给出"玩家变弱"的体感容易被误认成 bug）。
--   数值集中在这里，以后要调只改这一处。
---@type table<integer, number>
local DIFFICULTY_AI_COMBAT = {
    [1] = 0.8,    -- 简易
    [2] = 1.0,    -- 普通
    [3] = 1.15,   -- 困难
    [4] = 1.3,    -- 传奇
}

--- 该国在本局难度下的战力倍率。
---@param gameState table|nil
---@param faction table|nil
---@return number multiplier 1.0 = 不调整
function CombatRules.difficultyCombatMultiplier(gameState, faction)
    if not gameState or not faction then return 1.0 end
    -- 玩家（含看海时 playerFactionId 为 nil 的情况）不受难度影响
    local playerId = gameState.playerFactionId
    if playerId == nil or faction.id == playerId then return 1.0 end
    local level = math.floor(tonumber(gameState.difficulty) or 2)
    ---@type table<integer, number>
    local table_ = DIFFICULTY_AI_COMBAT
    return table_[level] or 1.0
end

---@param att table
---@param def table
---@param attPower number 已含当前士气的攻方有效战力
---@param defPower number 已含当前士气的守方有效战力
---@param rules table GameConfig.Military（沿用原数值）
---@return table
function CombatRules.resolveRound(att, def, attPower, defPower, rules)
    local attBefore, defBefore = math.max(0, att.size or 0), math.max(0, def.size or 0)
    local attMorale = math.max(0, att.morale or rules.BASE_MORALE)
    local defMorale = math.max(0, def.morale or rules.BASE_MORALE)
    local aPower, dPower = math.max(0, attPower), math.max(0, defPower)
    local result = {
        attSize = attBefore, defSize = defBefore,
        attMorale = attMorale, defMorale = defMorale,
        attLoss = 0, defLoss = 0, progressDelta = 0,
        reason = "", routSide = "", wiped = false,
    }

    -- 空军先结束，不能凭每日最少伤亡/基础士气消耗制造不存在的交战。
    if attBefore <= 0 or defBefore <= 0 then
        result.reason = "empty"
        if attBefore <= 0 and defBefore <= 0 then
            result.outcome = "draw"
        else
            result.outcome = attBefore > 0 and "att" or "def"
            result.wiped = true
        end
        return result
    end

    local total = aPower + dPower
    if total <= 0 then
        -- 两方都无有效战力：退战保兵，不把某一方兵力改成零。
        result.outcome, result.reason = "draw", "no_power"
        return result
    end

    -- 伤亡只读战前快照，两边算完才由调用方统一写回。
    result.attLoss = math.min(attBefore, math.max(rules.BATTLE_MIN_LOSS,
        math.floor(dPower / total * attBefore * rules.BATTLE_DAILY_LOSS_MAX)))
    result.defLoss = math.min(defBefore, math.max(rules.BATTLE_MIN_LOSS,
        math.floor(aPower / total * defBefore * rules.BATTLE_DAILY_LOSS_MAX)))
    result.attSize, result.defSize = attBefore - result.attLoss, defBefore - result.defLoss
    -- 士气损失由**敌方战力占比**驱动（2026-10-11 M06 修，照 EU4）。
    --   旧写法用「自身当日损失占比」：悬殊战斗里弱方每天损失占比被 12% 封顶、
    --   强方占比又极小 → 两边士气曲线几乎一样 → 1200 打 50 和 20000 打 50
    --   **都是同样天数**，增兵毫无意义（用户反馈"千余人对几十人的战斗拖延"）。
    --   新写法：士气打击 = 基础 + SCALE × (敌方战力占比)^P。
    --   占比对等(0.5)时两边一样、仍是拉锯；被压制方占比接近 1 → 士气崩得快。
    --   指数 P>1 把优势放大成"连锁崩溃"（EU4 Wiki：兵力优势让小方防御先崩；
    --   HOI4：战斗时长 ∝ 1/(攻方攻击−守方防御)；AoH3：2:1 即压倒性）。
    local pow = rules.MORALE_LOSS_IMBALANCE_POW or 4
    local attShare = dPower / total      -- 攻方承受的压力 = 守方战力占比
    local defShare = aPower / total
    result.attMorale = math.max(0, attMorale
        - (rules.MORALE_LOSS_BASE + rules.MORALE_LOSS_SCALE * (attShare ^ pow)))
    result.defMorale = math.max(0, defMorale
        - (rules.MORALE_LOSS_BASE + rules.MORALE_LOSS_SCALE * (defShare ^ pow)))
    result.progressDelta = (aPower - dPower) / total * 0.5

    -- 双归零/双崩必须先成对判断，不能因先检查攻方而偏向守方。
    if result.attSize <= 0 or result.defSize <= 0 then
        result.reason = "destroyed"
        if result.attSize <= 0 and result.defSize <= 0 then
            result.outcome = "draw"
        else
            result.outcome = result.attSize > 0 and "att" or "def"
            result.wiped = true
        end
        return result
    end
    local attRouted, defRouted = result.attMorale <= rules.ROUT_MORALE,
        result.defMorale <= rules.ROUT_MORALE
    if attRouted and defRouted then
        result.reason = "double_rout"
        -- 同一轮战前有效战力的对称比较。不能用掉到零后的士气重算而抹掉优势。
        if aPower > dPower * 1.05 then
            result.outcome, result.routSide = "att", "def"
        elseif dPower > aPower * 1.05 then
            result.outcome, result.routSide = "def", "att"
        else
            result.outcome = "draw"
        end
    elseif attRouted or defRouted then
        result.reason = "rout"
        result.outcome = attRouted and "def" or "att"
        result.routSide = attRouted and "att" or "def"
    end
    return result
end

return CombatRules
