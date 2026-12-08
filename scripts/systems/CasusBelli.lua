-- ============================================================================
-- CasusBelli.lua — 宣战理由系统（2026-10-25，用户："按 CK3 思路改，宣战理由+性格胆量"）
--
-- 背景：原来 AI 宣战用「关系 < -30」当硬门槛，但关系只有"向 0 回归"、
--   没有强力的负向来源 → 46 对邻国里 0 对满足 → AI 60 个月不开一枪。
--   性格（掠夺 1.5× / 求存 0.6×）配置写得再细也没用，根本走不到概率判定。
--
-- CK3 的思路：**有宣战理由（CB）才能打**，关系只是评分项之一。
--   本模块只负责"评理"——给每对势力算一个 CB 分，不决定打不打（那是 AIManager 的事）。
--
-- 评分口径（0 = 完全没理由，越大越想打）：
--   边境争端（接壤）        +0.30   有边界就有矛盾（EU4 border friction）
--   宿敌（关系 < -50）      +0.35   积怨已深
--   实力碾压（比对方强 2x）  +0.20   有便宜可占
--   蛮族习性（掠夺性格）    +0.25   游牧掠夺是天性
--   霸业野心（霸者性格）    +0.15   争霸需要战功
--   盟约约束（同盟）        -0.60   盟友不可打
--   和约冷却               -1.00   刚停战，不能再打
--
--   总和 clamp 到 [0, 1]。0 = 无理由（绝不能宣战），1 = 理由充分。
-- ============================================================================

local M = {}

---@type table<string, any>
local deps = {}

---@param d table
function M.setDeps(d) deps = d or {} end

local function cfg()
    ---@type table<string, any>
    local GC = require("config.GameConfig")
    return GC.CasusBelli or {}
end

--- 两势力是否接壤（用 GameState 的实时索引，不读过期缓存）
---@param gs table
---@param f1 number
---@param f2 number
---@return boolean
function M.borders(gs, f1, f2)
    if not gs or not gs.provinces then return false end
    local provs = gs.factionProvinces and gs.factionProvinces[f1]
    if not provs then
        -- 索引缺失时退化为"扫自己势力数据"
        local f = gs.factions and gs.factions[f1]
        provs = f and f.provinces or {}
    end
    for _, pid in ipairs(provs) do
        local p = gs.provinces[pid]
        if p and p.neighbors then
            for _, nid in ipairs(p.neighbors) do
                local np = gs.provinces[nid]
                if np and np.ownerId == f2 then return true end
            end
        end
    end
    return false
end

--- 评估 f1 对 f2 的宣战理由
---@param gs table
---@param f1 number 攻击方
---@param f2 number 防守方
---@return number score 0~1（0 = 无理由）
---@return table detail 各项细分（便于调试/探针）
function M.evaluate(gs, f1, f2)
    local c = cfg()
    local detail = {}
    local score = 0

    if not gs or not gs.factions or not gs.factions[f1] or not gs.factions[f2] then
        return 0, detail
    end

    local okD, D = pcall(require, "systems.DiplomacySystem")

    -- ① 边境争端：接壤才有摩擦
    if M.borders(gs, f1, f2) then
        local v = c.BORDER <= 0 and 0 or (c.BORDER or 0.30)
        score = score + v
        detail.border = v
    end

    -- ② 宿敌：关系已跌到 -50 以下
    if okD and D and D.getRelationValue then
        local rel = D.getRelationValue(gs, f1, f2) or 0
        detail.relation = rel
        if rel < (c.HATED_RELATION or -50) then
            local v = c.HATED or 0.35
            score = score + v
            detail.hated = v
        end
        -- ⑦ 盟约约束：同盟不可打
        --   ⚠️ 配置里的 ALLY_BLOCK 是**负数**（-0.60），直接累加即可。
        --      写成 `score = score - c.ALLY_BLOCK` 会变成"减负数 = 加"，
        --      结果结盟反而更容易宣战（踩过）。
        if D.isAlly and D.isAlly(gs, f1, f2) then
            local v = c.ALLY_BLOCK or -0.60
            score = score + v
            detail.ally = v
        end
    end

    -- ③ 实力碾压：强 2 倍以上才加分（"有便宜可占"）
    local function strength(fid)
        local f = gs.factions[fid]
        if not f then return 0 end
        return (f.armySize or 0)
    end
    local s1, s2 = strength(f1), strength(f2)
    if s2 > 0 and s1 / s2 >= (c.DOMINANCE_RATIO or 2.0) then
        local v = c.DOMINANCE or 0.20
        score = score + v
        detail.dominance = v
    end

    -- ④ 性格倾向：霸者更想打
    --   2026-10-25：用户取消「蛮族/掠夺」设定，性格改为开局随机（四选一等概率）
    --   → 掠夺分支已无来源，删掉，只保留霸者（争霸野心）。
    local f = gs.factions[f1]
    local pers = f.aiPersonality
    if pers == "霸者" then
        local v = c.HEGEMON or 0.15
        score = score + v
        detail.traitHegemon = v
    end

    -- ⑥ 和约冷却：刚停战不能再开
    --   ⚠️ 用 getRelationRecord（DiplomacySystem 的公开接口），
    --      不是 getRelation（那是文件内的局部函数，外部拿不到）。
    if okD and D and D.getRelationRecord then
        local r = D.getRelationRecord(gs, f1, f2)
        if r and (r.peaceCooldown or 0) > 0 then
            -- ⚠️ 同 ALLY_BLOCK：配置值是负数，直接累加（写成减会变加）。
            local v = c.COOLDOWN_BLOCK or -1.00
            score = score + v
            detail.cooldown = v
        end
    end

    if score < 0 then score = 0 end
    if score > 1 then score = 1 end
    return score, detail
end

--- 该对势力是否**有**宣战理由（分数高于阈值）
---@param gs table
---@param f1 number
---@param f2 number
---@return boolean
function M.hasCasusBelli(gs, f1, f2)
    local score = M.evaluate(gs, f1, f2)
    return score >= (cfg().MIN_SCORE or 0.25)
end

--- 找出 f1 有理由打的邻国里"最值得打"的那个
---@param gs table
---@param f1 number
---@return number|nil targetFid
---@return number score
function M.bestTarget(gs, f1)
    local best, bestScore = nil, 0
    for fid, f in pairs(gs.factions or {}) do
        if fid ~= f1 and f.alive ~= false then
            local sc = M.evaluate(gs, f1, fid)
            if sc > bestScore then best, bestScore = fid, sc end
        end
    end
    return best, bestScore
end

return M
