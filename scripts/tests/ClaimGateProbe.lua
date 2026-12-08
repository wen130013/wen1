-- 占白地门槛诊断（只读）：跑 N 年，统计"无主白地"和"有多少省驻军够门槛去占"。
--   SHOT_MODE=1 PROBE_YEARS=30 <runtime> tests/ClaimGateProbe.lua -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Mil = require("systems.MilitarySystem")
local Logistics = require("systems.MilitaryLogistics")
local AI = require("ai.AIManager")
local Config = require("config.GameConfig")
require("main")
local gameStart = Start

local YEARS = tonumber(os.getenv("PROBE_YEARS") or "") or 30
local frames, started = 0, false
local moveCalls, claimCalls = 0, 0

local function wrap(tbl, key, counter)
    local raw = tbl[key]
    if type(raw) ~= "function" then return end
    tbl[key] = function(...) counter(); return raw(...) end
end

--- 统计无主白地数 + 有多少己方省驻军够"占白地"门槛
local function report(tag)
    local empty, claimReady, maxG = 0, 0, 0
    for _, p in pairs(GS.provinces) do
        if not p.isOcean and not p.isWasteland and not p.ownerId then empty = empty + 1 end
    end
    local keep = Config.AI.CLAIM_KEEP_GARRISON or 200
    local minT = Config.AI.CLAIM_MIN_TROOPS or 100
    local need = keep + minT
    for _, f in pairs(GS.factions) do
        if f.alive then
            for _, pid in ipairs(Logistics.controlledProvinces(GS, f.id)) do
                local g = GS.provinces[pid].garrison or 0
                if g > maxG then maxG = g end
                if g - keep >= minT then claimReady = claimReady + 1 end
            end
        end
    end
    print(string.format("[ClaimGate] %s | 无主白地=%d | 需驻军>%d | 达门槛省=%d | 全图最大驻军=%d",
        tag, empty, need, claimReady, maxG))
end

---@param eventType string
---@param eventData UpdateEventData
function HandleClaimGate(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end
    started = true

    wrap(Mil, "moveArmy", function() moveCalls = moveCalls + 1 end)
    report("开局")

    local t0 = os.clock()
    local Mil2 = Mil
    local ok, err = xpcall(function()
        for i = 1, YEARS * 12 do
            local y, m = Time.getTime()
            Time.restore({ year = y, month = m, day = 1, hour = 0, speedIndex = 1, paused = false })
            _G.OnNewMonth(Time.getState())
            Mil2.updateArmies(GS, 720, 1)
            Mil2.processBattles(GS, 720)
            local ny, nm = y, m + 1
            if nm > 12 then ny, nm = ny + 1, 1 end
            Time.restore({ year = ny, month = nm, day = 1, hour = 0, speedIndex = 1, paused = false })
        end
    end, debug.traceback)

    print(string.format("[ClaimGate] %d 年耗时 %.0f 秒 | moveArmy 调用=%d", YEARS, os.clock() - t0, moveCalls))
    report(YEARS .. "年后")
    if not ok then print("[ClaimGate] FAIL " .. tostring(err)) end
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleClaimGate")
end
