-- 玩家关联分层：决定哪些对象值得精算、哪些可以概算。
-- 纯判定模块：不写世界、不掷随机、不消费行动机会；只给出精度档位和原因。
-- 经济/人物调用方按档位选择既有算法或概算，不因调用本模块改变任何业务结果。
local AttentionLayer = {}

AttentionLayer.CORE, AttentionLayer.RELATED, AttentionLayer.REMOTE = 1, 2, 3
local TIER_NAME = { [1] = "core", [2] = "related", [3] = "remote" }

---@param t any
---@return boolean
local function plain(t)
    return type(t) == "table" and getmetatable(t) == nil
end

---@param id any
---@return boolean
local function validId(id)
    return type(id) == "number" and id == id and id > 0 and id ~= math.huge
end

---@param c table|nil
---@return number|nil
local function personProvince(c)
    local p = c and c.personal
    return p and p.provinceId or nil
end

--- 当前玩家所控国家。旁观/无人物/幼主未亲政时返回nil；调用方保持原精度规则。
---@param gs table
---@return number|nil
function AttentionLayer.playerFaction(gs)
    if not plain(gs) then return nil end
    local Context = require("core.PlayerContext")
    local id = Context.controlledFactionId(gs)
    return validId(id) and id or nil
end

--- 一次月结内复用的只读快照：玩家人物、所控国家、相关国家集合。
--- 不存 gameState、不跨月保留；世界变化后重新调用即可。
---@class AttentionLayerSnapshot
---@field player table|nil
---@field playerFactionId number|nil
---@field relatedFactions table<number, string>
---@field alive boolean

---@param gs table
---@return AttentionLayerSnapshot
function AttentionLayer.snapshot(gs)
    local Context = require("core.PlayerContext")
    local player = plain(gs) and Context.find(gs, gs.playerCharacterId) or nil
    local snapshot = {
        player = player,
        playerFactionId = AttentionLayer.playerFaction(gs),
        relatedFactions = {},
        alive = plain(gs),
    }
    if not snapshot.playerFactionId then return snapshot end
    local pf = snapshot.playerFactionId
    local related = snapshot.relatedFactions
    local wars = gs.wars
    if wars then
        for _, war in pairs(wars) do
            if war.aId == pf then related[war.dId] = "交战" end
            if war.dId == pf then related[war.aId] = "交战" end
        end
    end
    local preps = gs.warPrep
    if preps then
        for _, prep in pairs(preps) do
            if prep.attackerId == pf then related[prep.targetId] = "备战" end
            if prep.targetId == pf then related[prep.attackerId] = "备战" end
        end
    end
    local relations = gs.relations
    if relations then
        -- 关系表按较小国号为行、较大国号为列；只读与玩家国家相关的配对。
        for fid in pairs(gs.factions or {}) do
            if validId(fid) and fid ~= pf then
                local row = relations[math.min(pf, fid)]
                local r = row and row[math.max(pf, fid)]
                if r and (r.ally == true or r.atWar == true) then
                    related[fid] = r.ally and "盟友" or "敌对"
                end
            end
        end
    end
    -- 边境关系只扫一遍玩家自己的省及邻居，不逐国扫全图。
    local provinces = gs.provinces
    if provinces then
        for _, p in pairs(provinces) do
            if (p.occupiedBy or p.ownerId) == pf then
                for _, nid in ipairs(p.neighbors or {}) do
                    local n = provinces[nid]
                    local owner = n and (n.occupiedBy or n.ownerId)
                    if validId(owner) and owner ~= pf then related[owner] = related[owner] or "边境" end
                end
            end
        end
    end
    return snapshot
end

---@param snapshot AttentionLayerSnapshot
---@param factionId any
---@return number tier
---@return string reason
function AttentionLayer.factionTier(snapshot, factionId)
    if not snapshot.playerFactionId then return AttentionLayer.CORE, "无玩家控制国-不降精度" end
    if factionId == snapshot.playerFactionId then return AttentionLayer.CORE, "玩家控制国" end
    local why = snapshot.relatedFactions[factionId]
    if why then return AttentionLayer.RELATED, why end
    return AttentionLayer.REMOTE, "远方国家可概算"
end

--- 结算降频用的档位：与 factionTier 不同，**玩家国也参与降频**。
---   2026-11-08 用户："玩家国必须降频，否则手机端还是卡"。
---   factionTier 仍保持"玩家国 = CORE"，因为它还决定收入是否走概算、
---   UI 显示哪一档 —— 那些语义不该被降频改动污染。
---   本函数只给"隔 N 月结算一次"用。
---@param snapshot AttentionLayerSnapshot
---@param factionId any
---@return number tier
---@return string reason
function AttentionLayer.settleTier(snapshot, factionId)
    if not snapshot.playerFactionId then return AttentionLayer.CORE, "无玩家控制国-不降精度" end
    -- 玩家国不再特判为 CORE：与关联国同档（交战/盟友/边境仍是 RELATED，其余 REMOTE）。
    local why = snapshot.relatedFactions[factionId]
    if why then return AttentionLayer.RELATED, why end
    if factionId == snapshot.playerFactionId then return AttentionLayer.RELATED, "玩家控制国" end
    return AttentionLayer.REMOTE, "远方国家"
end

---@param snapshot AttentionLayerSnapshot
---@param c table|nil
---@return number tier
---@return string reason
function AttentionLayer.personTier(snapshot, c)
    if not c then return AttentionLayer.REMOTE, "无对象" end
    local player = snapshot.player
    if not player then return AttentionLayer.CORE, "无玩家人物-不降精度" end
    if c.id == player.id then return AttentionLayer.CORE, "玩家人物" end
    if c.factionId ~= player.factionId then return AttentionLayer.REMOTE, "外国人物" end
    if player.householdId and c.householdId == player.householdId then return AttentionLayer.RELATED, "同住家庭" end
    if player.houseId and c.houseId == player.houseId then return AttentionLayer.RELATED, "同宗族" end
    if c.parentId == player.id or c.motherId == player.id
        or player.parentId == c.id or player.motherId == c.id then return AttentionLayer.RELATED, "近亲" end
    if c.spouseId == player.id or player.spouseId == c.id then return AttentionLayer.RELATED, "配偶" end
    local pp, hp = personProvince(c), personProvince(player)
    if pp and hp and pp == hp then return AttentionLayer.RELATED, "同地" end
    return AttentionLayer.REMOTE, "远人物"
end

--- 一次查询入口：按需建快照，适合事件/面板等低频调用。
---@param gs table
---@param kind string person|faction
---@param id any
---@return string|nil tier
---@return string reason
function AttentionLayer.tierOf(gs, kind, id)
    if not plain(gs) or (kind ~= "person" and kind ~= "faction") then return nil, "未知类型" end
    local snapshot = AttentionLayer.snapshot(gs)
    if kind == "faction" then
        local tier, reason = AttentionLayer.factionTier(snapshot, id)
        return TIER_NAME[tier], reason
    end
    local c = require("core.PlayerContext").find(gs, id)
    if not c then return nil, "找不到人物" end
    local tier, reason = AttentionLayer.personTier(snapshot, c)
    return TIER_NAME[tier], reason
end

return AttentionLayer
