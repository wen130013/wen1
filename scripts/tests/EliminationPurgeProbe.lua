-- 灭国残军清理验证（只读）：跑 N 年，检查"国家灭亡后是否还有军队/战斗"。
--   SHOT_MODE=1 PROBE_YEARS=20 <runtime> tests/EliminationPurgeProbe.lua -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Mil = require("systems.MilitarySystem")
require("main")
local gameStart = Start

local YEARS = tonumber(os.getenv("PROBE_YEARS") or "") or 20
local frames, started = 0, false

-- 静音高频输出
do
    local rawPrint = print
    local MUTE = { "[PersonBudget]", "[PersonAI]", "[Month]", "[Tech]", "[WarDBG]", "[Supply]", "[War]", "[Military]" }
    _G.print = function(...)
        local first = tostring((...))
        for _, p in ipairs(MUTE) do if first:sub(1, #p) == p then return end end
        return rawPrint(...)
    end
end

--- 检查：有没有"已灭亡国家"还持有军队或参与战斗
local function audit(tag)
    local deadWithArmy, deadInBattle = {}, {}
    local dead = {}
    for fid, f in pairs(GS.factions) do
        if f.alive == false then dead[fid] = true end
    end
    -- 亡国军队
    for _, a in ipairs(GS.armies or {}) do
        if dead[a.factionId] then deadWithArmy[a.factionId] = (deadWithArmy[a.factionId] or 0) + 1 end
    end
    -- 亡国参战
    for _, b in pairs(GS.battles or {}) do
        for _, side in ipairs({ b.att, b.def }) do
            if side and dead[side.factionId] then
                deadInBattle[side.factionId] = (deadInBattle[side.factionId] or 0) + 1
            end
        end
    end
    local nArmy, nBattle = 0, 0
    for _, v in pairs(deadWithArmy) do nArmy = nArmy + v end
    for _, v in pairs(deadInBattle) do nBattle = nBattle + v end
    print(string.format("[ElimAudit] %s | 已灭国=%d | 亡国军队残留=%d | 亡国参战=%d",
        tag, (function() local c=0 for _ in pairs(dead) do c=c+1 end return c end)(), nArmy, nBattle))
    return nArmy, nBattle
end

---@param eventType string
---@param eventData UpdateEventData
function HandleElimProbe(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end
    started = true

    local t0 = os.clock()
    local maxResidual = 0
    local ok, err = xpcall(function()
        for i = 1, YEARS * 12 do
            local y, m = Time.getTime()
            Time.restore({ year = y, month = m, day = 1, hour = 0, speedIndex = 1, paused = false })
            _G.OnNewMonth(Time.getState())
            for _ = 1, 30 do
                Mil.updateArmies(GS, 24, 1)
                Mil.processBattles(GS, 24)
            end
            -- 每月检查一次残留
            local na, nb = audit("")
            if na + nb > maxResidual then maxResidual = na + nb end
            local ny, nm = y, m + 1
            if nm > 12 then ny, nm = ny + 1, 1 end
            Time.restore({ year = ny, month = nm, day = 1, hour = 0, speedIndex = 1, paused = false })
        end
    end, debug.traceback)

    print(string.format("[ElimAudit] %d 年耗时 %.0f 秒", YEARS, os.clock() - t0))
    local na, nb = audit(YEARS .. "年后")
    print(string.format("[ElimAudit] 全程最大残留=%d（应为 0）", maxResidual))
    print((maxResidual == 0 and na + nb == 0)
        and "[ElimAudit] ALL PASS：灭国后无军队/战斗残留"
        or "[ElimAudit] FAIL：仍有亡国残留")
    if not ok then print("[ElimAudit] FAIL " .. tostring(err)) end
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleElimProbe")
end
