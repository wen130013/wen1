-- 剩余白地为何占不动（只读）：检查那 37 个无主省"是否与任何国家相邻"。
--   若不与任何国家相邻 → 永远没人能去占（不可达）。
--   SHOT_MODE=1 PROBE_YEARS=30 <runtime> tests/ClaimBlockProbe.lua -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Mil = require("systems.MilitarySystem")
require("main")
local gameStart = Start

local YEARS = tonumber(os.getenv("PROBE_YEARS") or "") or 30
local frames, started = 0, false

local function analyze(tag)
    -- 找出所有无主陆地省
    local empty = {}
    for pid, p in pairs(GS.provinces) do
        if not p.isOcean and not p.isWasteland and not p.ownerId then empty[pid] = p end
    end
    -- 对每个无主省：检查是否有"有主的邻省"（即可被谁占）
    local reachable, isolated = 0, 0
    local isoSamples = {}
    for pid, p in pairs(empty) do
        local hasOwnerNeighbor = false
        for _, nid in ipairs(p.neighbors or {}) do
            local np = GS.provinces[nid]
            if np and not np.isOcean and not np.isWasteland and np.ownerId then
                hasOwnerNeighbor = true; break
            end
        end
        if hasOwnerNeighbor then reachable = reachable + 1
        else
            isolated = isolated + 1
            if #isoSamples < 12 then isoSamples[#isoSamples + 1] = string.format("%d(%s)", pid, tostring(p.name)) end
        end
    end
    print(string.format("[ClaimBlock] %s | 无主省=%d | 有主邻省(可占)=%d | 孤立(占不到)=%d",
        tag, reachable + isolated, reachable, isolated))
    if #isoSamples > 0 then
        print("[ClaimBlock] 孤立省样本：" .. table.concat(isoSamples, " "))
    end
end

---@param eventType string
---@param eventData UpdateEventData
function HandleClaimBlock(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end
    started = true

    analyze("开局")
    local ok, err = xpcall(function()
        for i = 1, YEARS * 12 do
            local y, m = Time.getTime()
            Time.restore({ year = y, month = m, day = 1, hour = 0, speedIndex = 1, paused = false })
            _G.OnNewMonth(Time.getState())
            Mil.updateArmies(GS, 720, 1)
            Mil.processBattles(GS, 720)
            local ny, nm = y, m + 1
            if nm > 12 then ny, nm = ny + 1, 1 end
            Time.restore({ year = ny, month = nm, day = 1, hour = 0, speedIndex = 1, paused = false })
        end
    end, debug.traceback)
    analyze(YEARS .. "年后")
    if not ok then print("[ClaimBlock] FAIL " .. tostring(err)) end
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleClaimBlock")
end
