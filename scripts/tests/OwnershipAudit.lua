-- 无主省审计（只读）：开局后统计各省状态分类，回答"为什么这么多省没人占"。
--   SHOT_MODE=1 <runtime> tests/OwnershipAudit.lua -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Factions = require("data.Factions")
require("main")
local gameStart = Start

local frames, started = 0, false

---@param eventType string
---@param eventData UpdateEventData
function HandleAudit(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end
    started = true

    local ocean, wasteland, owned, emptyLand = 0, 0, 0, 0
    local emptySamples = {}
    for pid, p in pairs(GS.provinces) do
        if p.isOcean then
            ocean = ocean + 1
        elseif p.isWasteland then
            wasteland = wasteland + 1
        elseif p.ownerId then
            owned = owned + 1
        else
            emptyLand = emptyLand + 1
            if #emptySamples < 10 then
                emptySamples[#emptySamples + 1] = string.format("%d(%s)", pid, tostring(p.name))
            end
        end
    end

    local total = 0
    for _ in pairs(GS.provinces) do total = total + 1 end

    print(string.format("[Audit] 全图 %d 省 | 海洋=%d | 废土=%d | 有主=%d | 可占但无主=%d",
        total, ocean, wasteland, owned, emptyLand))
    print(string.format("[Audit] 可占领省合计 = 有主%d + 无主%d = %d",
        owned, emptyLand, owned + emptyLand))
    if #emptySamples > 0 then
        print("[Audit] 无主陆地省样本：" .. table.concat(emptySamples, " "))
    end

    -- 势力数据侧：看 Factions 定义的省数与实际占有是否一致
    local defined = 0
    for _, f in ipairs(Factions.data) do
        defined = defined + #(f.provinces or {})
    end
    print(string.format("[Audit] Factions 定义省数合计=%d（对应 %d 个势力）", defined, #Factions.data))

    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleAudit")
end
