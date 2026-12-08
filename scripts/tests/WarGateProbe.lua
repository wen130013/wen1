-- 宣战门槛诊断（只读）：逐条检查 aiEvaluateWar 的三个条件在真实开局里卡在哪一步。
--   SHOT_MODE=1 <runtime> tests/WarGateProbe.lua -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Dip = require("systems.DiplomacySystem")
local AI = require("ai.AIManager")
local Provinces = require("data.Provinces")
local Config = require("config.GameConfig")
require("main")
local gameStart = Start

local frames, started = 0, false

local function calcStrength(gameState, fid)
    local f = gameState.factions[fid]
    if not f then return 0 end
    local pop, n = 0, 0
    local list = (gameState.factionProvinces and gameState.factionProvinces[fid]) or f.provinces or {}
    for _, pid in ipairs(list) do
        local p = Provinces.byId[pid]
        if p then pop = pop + (p.population or 0) end
        n = n + 1
    end
    return (f.armySize or 0) + pop / 100 + n * 100
end

local function neighborsOf(gameState, fid)
    local f = gameState.factions[fid]
    local out, seen = {}, {}
    for _, pid in ipairs(f.provinces or {}) do
        local p = Provinces.byId[pid]
        for _, nid in ipairs((p and p.neighbors) or {}) do
            local of = gameState.provinces[nid] and gameState.provinces[nid].ownerId
            if of and of ~= fid and not seen[of] then seen[of] = true; out[#out + 1] = of end
        end
    end
    return out
end

---@param eventType string
---@param eventData UpdateEventData
function HandleWarGate(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end
    started = true

    local maxRel = Config.AI.DECLARE_WAR_MAX_RELATION or 0
    print(string.format("[WarGate] 门槛：关系必须 < %d；DECLARE_WAR_MAX_RELATION=%d", maxRel, maxRel))

    -- 统计所有国家的实力与邻国关系
    local passRatio, passRel, passBoth, totalPairs = 0, 0, 0, 0
    local samples = {}
    for fid, f in pairs(GS.factions) do
        if f.alive then
            local myStr = calcStrength(GS, fid)
            local pers = AI.getPersonalityConfig(AI.getPersonalityName(GS, fid)) or {}
            local atkRatio = pers.attackRatio or 1.5
            local atkChance = pers.attackChance or 0
            for _, nid in ipairs(neighborsOf(GS, fid)) do
                local nf = GS.factions[nid]
                if nf and nf.alive then
                    totalPairs = totalPairs + 1
                    local nStr = calcStrength(GS, nid)
                    local ratio = nStr > 0 and myStr / nStr or 0
                    local rel = Dip.getRelationValue(GS, fid, nid)
                    local okRatio = ratio > atkRatio
                    local okRel = rel < maxRel
                    local canWar = Dip.canDeclareWar(GS, fid, nid)
                    if okRatio then passRatio = passRatio + 1 end
                    if okRel then passRel = passRel + 1 end
                    if okRatio and okRel then
                        passBoth = passBoth + 1
                        if #samples < 6 then
                            samples[#samples + 1] = string.format(
                                "%s->%s 实力比=%.2f(需>%.1f) 关系=%d(需<%d) 可宣=%s 概率=%.0f%%",
                                f.name, (nf.name or "?"), ratio, atkRatio,
                                rel, maxRel, tostring(canWar), atkChance * 100)
                        end
                    end
                end
            end
        end
    end

    print(string.format("[WarGate] 邻国对总数=%d | 过实力比=%d | 过关系=%d | 两个都过=%d",
        totalPairs, passRatio, passRel, passBoth))
    if #samples > 0 then
        print("[WarGate] 两个都过的样本：")
        for _, s in ipairs(samples) do print("  " .. s) end
    else
        print("[WarGate] ⚠️ 没有任何邻国对同时满足「实力比 + 关系<0」→ 永远不宣战")
    end

    -- 单独看关系值分布
    local relHist = {}
    for fid, f in pairs(GS.factions) do
        if f.alive then
            for _, nid in ipairs(neighborsOf(GS, fid)) do
                local rel = Dip.getRelationValue(GS, fid, nid)
                relHist[rel] = (relHist[rel] or 0) + 1
            end
        end
    end
    local rels = {}
    for v, n in pairs(relHist) do rels[#rels + 1] = string.format("%d:%d对", v, n) end
    table.sort(rels)
    print("[WarGate] 关系值分布（值:对数）：" .. table.concat(rels, " "))

    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleWarGate")
end
