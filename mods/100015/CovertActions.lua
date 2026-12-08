-- ============================================================================
-- CovertActions.lua — 国交四行动（2026-10-22）
--
-- 背景：Interactions.lua 里 赠礼/暗杀/间谍/挑拨 四条早就摆出来了，
--   但 impl = false —— 点了只提示"尚未开放"。本模块把它们实现。
--
-- 设计口径（照 EU4 / AoH3 的密谋玩法）：
--   ① **花钱**：每次行动扣国库，失败不退
--   ② **有概率**：不是想成功就成功
--   ③ **失败有反噬**：败露 → 关系暴跌，甚至引来宣战
--   ⚠️ 不做"无脑强"：暗杀成功率 30%，失败还有 35% 败露概率 —— 高风险高回报。
--
-- 四个行动：
--   gift        赠礼   —— 纯正面，无风险（但贵）
--   assassinate 暗杀   —— 刺杀对方君主，成功则对方陷入继承危机
--   spy         间谍   —— 削弱对方稳定度 + 获取军力情报
--   instigate   挑拨   —— 恶化对方与所有邻国关系（可能引发战争）
-- ============================================================================

local M = {}

---@return table GameConfig.Diplomacy
local function cfg()
    return require("config.GameConfig").Diplomacy or {}
end

--- 玩家势力（校验存在）
---@param gs table
---@return table|nil
local function playerFaction(gs)
    if not gs or not gs.playerFactionId then return nil end
    return gs.factions and gs.factions[gs.playerFactionId]
end

--- 统一扣费（不足返回 false + 原因）
---@param gs table
---@param faction table
---@param cost number
---@param actionName string
---@return boolean ok, string|nil reason
local function pay(gs, faction, cost, actionName)
    if (faction.gold or 0) < cost then
        return false, string.format("国库不足（%s 需 %d 金，现有 %d）",
            actionName, cost, math.floor(faction.gold or 0))
    end
    faction.gold = faction.gold - cost
    return true, nil
end

--- 调整两国关系（复用 DiplomacySystem 的关系表，带 clamp）
---@param gs table
---@param f1 number
---@param f2 number
---@param delta number
local function adjustRelation(gs, f1, f2, delta)
    local D = require("systems.DiplomacySystem")
    local rel = D.getRelationRecord(gs, f1, f2)
    if rel then
        local minR = cfg().MIN_RELATION or -100
        local maxR = cfg().MAX_RELATION or 100
        rel.value = math.max(minR, math.min(maxR, (rel.value or 0) + delta))
    end
end

--- 败露处理：关系暴跌 + 记消息
---@param gs table
---@param pid number
---@param tid number
---@param tname string
---@param actionName string
---@param hit number 关系惩罚
local function expose(gs, pid, tid, tname, actionName, hit)
    adjustRelation(gs, pid, tid, -hit)
    if gs.addMessage then
        gs.addMessage(string.format(
            "【败露】%s 察觉了你的%s！两国关系暴跌 %d",
            tname, actionName, hit), "war", true)
    end
end

-- ---------------------------------------------------------------------------
-- 赠礼：一次性砸钱，大幅提关系
-- ---------------------------------------------------------------------------
---@param gs table
---@param tid number
---@param tname string
---@return boolean ok, string|nil reason
function M.gift(gs, tid, tname)
    local c = cfg()
    local f = playerFaction(gs)
    if not f then return false, "无玩家势力" end

    local D = require("systems.DiplomacySystem")
    local rel = D.getRelationRecord(gs, f.id, tid)
    if rel and rel.atWar then
        return false, "战争期间无法赠礼"
    end
    if rel and (rel.value or 0) >= (c.MAX_RELATION or 100) then
        return false, "关系已达上限，赠礼无意义"
    end

    local ok, reason = pay(gs, f, c.GIFT_COST or 120, "赠礼")
    if not ok then return false, reason end

    adjustRelation(gs, f.id, tid, c.GIFT_RELATION or 18)
    if gs.addMessage then
        gs.addMessage(string.format(
            "向 %s 赠礼，两国关系 +%d", tname, c.GIFT_RELATION or 18), "diplomacy")
    end
    return true, nil
end

-- ---------------------------------------------------------------------------
-- 暗杀：刺杀对方君主
-- ---------------------------------------------------------------------------
---@param gs table
---@param tid number
---@param tname string
---@return boolean ok, string|nil reason
function M.assassinate(gs, tid, tname)
    local c = cfg()
    local f = playerFaction(gs)
    if not f then return false, "无玩家势力" end

    local target = gs.factions and gs.factions[tid]
    if not target or target.alive == false then
        return false, "目标势力已灭亡"
    end

    local CS = require("systems.CharacterSystem")
    local ruler = target.leaderId and CS.getById(gs, target.leaderId)
    if not ruler or not ruler.alive then
        return false, "对方君主已不在位"
    end

    local ok, reason = pay(gs, f, c.ASSASSINATE_COST or 250, "暗杀")
    if not ok then return false, reason end

    -- 成功率受双方「谋略」影响（对方君主谋略越高越难杀）
    local myRuler = f.leaderId and CS.getById(gs, f.leaderId)
    local myIntrigue = (myRuler and myRuler.intrigue) or 3
    local theirIntrigue = ruler.intrigue or 3
    local chance = (c.ASSASSINATE_CHANCE or 0.30) + (myIntrigue - theirIntrigue) * 0.05
    chance = math.max(0.08, math.min(0.70, chance))

    if math.random() < chance then
        -- 成功：君主死亡 → 走已有的继承链路
        local Family = require("systems/FamilySystem")
        local TimeSystem = require("core.TimeSystem")
        Family.archive(gs, ruler, TimeSystem)
        -- 立刻触发继承（照 LeaderSystem.reconcileDeaths 的同款流程）
        local heir = CS.inheritanceOrder(gs, tid)[1]
        local newRuler = heir and CS.applySuccession(gs, tid, heir)
        if not newRuler then
            target.leaderId = nil
        end
        if gs.addMessage then
            gs.addMessage(string.format(
                "【刺杀】%s 君主 %s 遇刺身亡！%s",
                tname, tostring(ruler.name),
                newRuler and ("新君 " .. tostring(newRuler.name) .. " 继位，国中震动")
                       or "该国陷入无主之乱！"), "war", true)
        end
        print(string.format("[Covert] 暗杀成功：%s 君主 %s（成功率%.0f%%）",
            tname, tostring(ruler.name), chance * 100))
        return true, nil
    end

    -- 失败：可能败露
    if math.random() < (c.ASSASSINATE_EXPOSE_CHANCE or 0.35) then
        expose(gs, f.id, tid, tname, "暗杀企图", 35)
        print(string.format("[Covert] 暗杀失败并败露 → %s", tname))
    else
        if gs.addMessage then
            gs.addMessage(string.format("刺杀 %s 君主未果，死士已灭口（未败露）", tname), "diplomacy")
        end
        print(string.format("[Covert] 暗杀失败但未败露 → %s", tname))
    end
    return true, nil
end

-- ---------------------------------------------------------------------------
-- 间谍：削弱对方稳定度 + 获取军力情报
-- ---------------------------------------------------------------------------
---@param gs table
---@param tid number
---@param tname string
---@return boolean ok, string|nil reason
function M.spy(gs, tid, tname)
    local c = cfg()
    local f = playerFaction(gs)
    if not f then return false, "无玩家势力" end
    local target = gs.factions and gs.factions[tid]
    if not target or target.alive == false then
        return false, "目标势力已灭亡"
    end

    local ok, reason = pay(gs, f, c.SPY_COST or 80, "间谍")
    if not ok then return false, reason end

    -- 谋略影响成功率
    local CS = require("systems.CharacterSystem")
    local myRuler = f.leaderId and CS.getById(gs, f.leaderId)
    local chance = (c.SPY_CHANCE or 0.60) + ((myRuler and myRuler.intrigue or 3) - 3) * 0.06
    chance = math.max(0.20, math.min(0.90, chance))

    if math.random() < chance then
        -- 成功：削民心 + 给情报（2026-11-06 省级治安取消，改为直接打击民心）
        local hit = c.SPY_STABILITY_HIT or 8
        target.mood = math.max(0, (target.mood or 60) - hit)

        -- 情报：军力对比
        local D = require("systems.DiplomacySystem")
        local myPow = D.getStrength(gs, f.id) or 0
        local theirPow = D.getStrength(gs, tid) or 0
        local ratio = theirPow > 0 and (myPow / theirPow) or 99
        local verdict = (ratio >= 1.5 and "我军远强于彼")
                     or (ratio >= 1.1 and "我军略强")
                     or (ratio >= 0.9 and "两军相当")
                     or (ratio >= 0.6 and "我军略弱")
                     or "我军远弱于彼"

        if gs.addMessage then
            gs.addMessage(string.format(
                "【细作】%s 稳定度 -%d；情报：其兵力 %d，%s（我方 %d）",
                tname, hit, math.floor(theirPow), verdict, math.floor(myPow)), "diplomacy")
        end
        print(string.format("[Covert] 间谍成功：%s 稳定-%d，兵力%0.f vs %0.f",
            tname, hit, theirPow, myPow))
        return true, nil
    end

    if math.random() < (c.SPY_EXPOSE_CHANCE or 0.25) then
        expose(gs, f.id, tid, tname, "细作活动", 20)
        print(string.format("[Covert] 间谍失败并败露 → %s", tname))
    else
        if gs.addMessage then
            gs.addMessage(string.format("细作在 %s 失手，但未暴露身份", tname), "diplomacy")
        end
    end
    return true, nil
end

-- ---------------------------------------------------------------------------
-- 挑拨：恶化对方与所有邻国的关系
-- ---------------------------------------------------------------------------
---@param gs table
---@param tid number
---@param tname string
---@return boolean ok, string|nil reason
function M.instigate(gs, tid, tname)
    local c = cfg()
    local f = playerFaction(gs)
    if not f then return false, "无玩家势力" end
    local target = gs.factions and gs.factions[tid]
    if not target or target.alive == false then
        return false, "目标势力已灭亡"
    end

    local ok, reason = pay(gs, f, c.INSTIGATE_COST or 150, "挑拨")
    if not ok then return false, reason end

    local CS = require("systems.CharacterSystem")
    local myRuler = f.leaderId and CS.getById(gs, f.leaderId)
    local chance = (c.INSTIGATE_CHANCE or 0.45) + ((myRuler and myRuler.intrigue or 3) - 3) * 0.06
    chance = math.max(0.15, math.min(0.80, chance))

    if math.random() < chance then
        -- 收集对方的所有邻国（排除玩家自己和对方）
        local neighbors = {}
        local seen = {}
        for _, pid in ipairs(target.provinces or {}) do
            local p = gs.provinces and gs.provinces[pid]
            for _, npid in ipairs((p and p.neighbors) or {}) do
                local np = gs.provinces and gs.provinces[npid]
                local nfid = np and np.ownerId
                if nfid and nfid ~= tid and nfid ~= f.id and not seen[nfid] then
                    local nf = gs.factions[nfid]
                    if nf and nf.alive ~= false then
                        seen[nfid] = true
                        neighbors[#neighbors + 1] = nfid
                    end
                end
            end
        end

        local hit = c.INSTIGATE_RELATION_HIT or 25
        local count = 0
        for _, nfid in ipairs(neighbors) do
            adjustRelation(gs, tid, nfid, -hit)
            count = count + 1
        end

        if count > 0 then
            if gs.addMessage then
                gs.addMessage(string.format(
                    "【挑拨】成功！%s 与 %d 个邻国关系恶化 -%d，边境暗流涌动",
                    tname, count, hit), "war", true)
            end
            print(string.format("[Covert] 挑拨成功：%s 与 %d 国关系 -%d", tname, count, hit))
        else
            if gs.addMessage then
                gs.addMessage(string.format("%s 已无其他邻国可挑拨", tname), "diplomacy")
            end
        end
        return true, nil
    end

    if math.random() < (c.INSTIGATE_EXPOSE_CHANCE or 0.30) then
        expose(gs, f.id, tid, tname, "挑拨离间", 25)
        print(string.format("[Covert] 挑拨失败并败露 → %s", tname))
    else
        if gs.addMessage then
            gs.addMessage(string.format("挑拨 %s 未果，使者已悄然撤离", tname), "diplomacy")
        end
    end
    return true, nil
end

--- 统一分发
---@param actionId string "gift" | "assassinate" | "spy" | "instigate"
---@param gs table
---@param tid number
---@param tname string
---@return boolean handled, string|nil reason
function M.run(actionId, gs, tid, tname)
    if actionId == "gift" then return M.gift(gs, tid, tname) end
    if actionId == "assassinate" then return M.assassinate(gs, tid, tname) end
    if actionId == "spy" then return M.spy(gs, tid, tname) end
    if actionId == "instigate" then return M.instigate(gs, tid, tname) end
    return false, "未知行动"
end

-- =========================================================================
-- 模组开关（2026-11-16 改）：阴谋已并入「外交与联盟」（模组 100015）
--
--   原来跟 Features.on("covert")（独立模组 100006）。合并理由：
--   阴谋不拥有任何自己的数据 —— 它改的全是外交关系表和人物字段，
--   是外交的一种激进手段，不是独立玩法。
--
--   现在「密谋」只在两种开关同时为真时可用：
--     ① Features.on("alliance")  外交与联盟模组
--     ② （可选）人物模块在，暗杀才有作用对象 —— 由各行动自己 pcall 判断
-- =========================================================================

---@return boolean
function M.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "alliance")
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

    local function refuse() return false, "外交与联盟模组未启用" end
    proxy.gift = refuse
    proxy.assassinate = refuse
    proxy.spy = refuse
    proxy.instigate = refuse
    proxy.run = refuse

    return proxy
end

if not M.isEnabled() then
    print("[CovertActions] 外交与联盟模组未启用 → 空代理模式（密谋四手段不可用）")
    return makeDisabled()
end

return M
