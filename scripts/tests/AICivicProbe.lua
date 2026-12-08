-- AI 内政验证（只读）：跑 N 年，统计各国科技/建筑/政策状态，回答"AI 到底有没有在发展"。
--   SHOT_MODE=1 PROBE_YEARS=30 <runtime> tests/AICivicProbe.lua -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Mil = require("systems.MilitarySystem")
require("main")
local gameStart = Start

local YEARS = tonumber(os.getenv("PROBE_YEARS") or "") or 30
local frames, started = 0, false

do
    local rawPrint = print
    local MUTE = { "[PersonBudget]", "[PersonAI]", "[Month]", "[Tech]", "[WarDBG]", "[Supply]", "[War]", "[Military]" }
    _G.print = function(...)
        local first = tostring((...))
        for _, p in ipairs(MUTE) do if first:sub(1, #p) == p then return end end
        return rawPrint(...)
    end
end

--- 统计各国科技数 / 在研 / 建筑数 / 政策档位
local function audit(tag)
    local totalTech, withTech, researching, totalBld, withBld = 0, 0, 0, 0, 0
    local topTech = 0
    for _, f in pairs(GS.factions) do
        if f.alive ~= false then
            local n = 0
            for _ in pairs(f.techs or {}) do n = n + 1 end
            totalTech = totalTech + n
            if n > 0 then withTech = withTech + 1 end
            if n > topTech then topTech = n end
            if f.research then researching = researching + 1 end
            -- 建筑（buildingState.provinces 的键是**字符串**，见 BuildingSystem key()）
            local bcount = 0
            local bs = GS.buildingState and GS.buildingState.provinces
            if bs then
                for _, pid in ipairs(f.provinces or {}) do
                    local rec = bs[string.format("%.0f", pid)]
                    if rec and rec.buildings then
                        for _ in pairs(rec.buildings) do bcount = bcount + 1 end
                    end
                end
            end
            totalBld = totalBld + bcount
            if bcount > 0 then withBld = withBld + 1 end
        end
    end
    print(string.format("[CivicAudit] %s | 有科技国=%d 科技总数=%d 最多=%d 在研=%d | 有建筑国=%d 建筑总数=%d",
        tag, withTech, totalTech, topTech, researching, withBld, totalBld))
    -- 诊断：直接看几个国家的原始字段
    local n = 0
    for _, f in pairs(GS.factions) do
        if f.alive ~= false and f.id ~= GS.playerFactionId and n < 3 then
            print(string.format("[CivicAudit]   %s: techs类型=%s research=%s gold=%s",
                tostring(f.name), type(f.techs), tostring(f.research ~= nil),
                tostring(require("data.Resources").get(f, "gold"))))
            n = n + 1
        end
    end
end

---@param eventType string
---@param eventData UpdateEventData
function HandleCivic(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end
    started = true

    audit("开局")
    local t0 = os.clock()
    local ok, err = xpcall(function()
        for i = 1, YEARS * 12 do
            local y, m = Time.getTime()
            Time.restore({ year = y, month = m, day = 1, hour = 0, speedIndex = 1, paused = false })
            _G.OnNewMonth(Time.getState())
            for _ = 1, 30 do
                Mil.updateArmies(GS, 24, 1)
                Mil.processBattles(GS, 24)
            end
            local ny, nm = y, m + 1
            if nm > 12 then ny, nm = ny + 1, 1 end
            Time.restore({ year = ny, month = nm, day = 1, hour = 0, speedIndex = 1, paused = false })
        end
    end, debug.traceback)
    print(string.format("[CivicAudit] %d 年耗时 %.0f 秒", YEARS, os.clock() - t0))
    audit(YEARS .. "年后")
    if not ok then print("[CivicAudit] FAIL " .. tostring(err)) end
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleCivic")
end
