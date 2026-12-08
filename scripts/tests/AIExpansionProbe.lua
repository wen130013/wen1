-- AI 扩张诊断探针（只读）：跑 N 年，逐段打点，定位"宣战了但占不到地"卡在哪一环。
-- 链路：宣战 → 征兵 → launchOffensive 出兵 → moveArmy 行军 → 战斗 → occupy 占领
-- 不改玩法、不写存档。
--   SHOT_MODE=1 PROBE_YEARS=30 <runtime> tests/AIExpansionProbe.lua -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Mil = require("systems.MilitarySystem")
local War = require("systems.WarSystem")
local Logistics = require("systems.MilitaryLogistics")
local AI = require("ai.AIManager")
local Config = require("config.GameConfig")
require("main")
local gameStart = Start

local YEARS = tonumber(os.getenv("PROBE_YEARS") or "") or 30
local frames, started = 0, false
---@type table<string, number>
local stats = { declare = 0, offenseSent = 0, offenseCalls = 0, battles = 0, occupy = 0 }

-- 包装关键函数计数
local function wrap(label, tbl, key, counter)
    local raw = tbl[key]
    if type(raw) ~= "function" then print("[AIProbe] 跳过 " .. label); return end
    tbl[key] = function(...)
        stats[counter] = (stats[counter] or 0) + 1
        return raw(...)
    end
end

--- 统计各国"前线省驻军是否够门槛"
local function frontierReport()
    local min = Config.AI.ATTACK_MIN_GARRISON or 180
    local rows = {}
    for fid, f in pairs(GS.factions) do
        if f.alive then
            local ctrl = Logistics.controlledProvinces(GS, fid)
            local maxG, frontierN, enemyAdj = 0, 0, 0
            for _, pid in ipairs(ctrl) do
                local prov = GS.provinces[pid]
                local g = prov.garrison or 0
                if g > maxG then maxG = g end
                for _, nid in ipairs(prov.neighbors or {}) do
                    local np = GS.provinces[nid]
                    local c = np and Logistics.controller(np)
                    if c and c ~= fid then enemyAdj = enemyAdj + 1; break end
                end
                if g >= min then frontierN = frontierN + 1 end
            end
            rows[#rows + 1] = { id = fid, name = f.name, provs = #ctrl,
                maxGar = maxG, frontierReady = frontierN, enemyAdj = enemyAdj }
        end
    end
    table.sort(rows, function(a, b) return a.provs > b.provs end)
    return rows, min
end

---@param eventType string
---@param eventData UpdateEventData
function HandleAIProbe(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end
    started = true

    wrap("declareWar", require("systems.DiplomacySystem"), "declareWar", "declare")
    wrap("launchOffensive", Mil, "launchOffensive", "offenseCalls")
    wrap("occupy", Mil, "occupy", "occupy")
    wrap("moveArmy", Mil, "moveArmy", "moveArmy")

    local rows, min = frontierReport()
    print(string.format("[AIProbe] === 开局 === 门槛 ATTACK_MIN_GARRISON=%d 国家=%d", min, #rows))
    for i = 1, math.min(8, #rows) do
        local r = rows[i]
        print(string.format("[AIProbe]   %s(%d) 省=%d 最大驻军=%d 达门槛省=%d 接敌省=%d",
            r.name, r.id, r.provs, r.maxGar, r.frontierReady, r.enemyAdj))
    end

    local t0 = os.clock()
    local months = YEARS * 12
    Time.setSpeed(1); Time.resume()
    -- 每月按"一个月的小时数"推进行军与战斗。
    --   ⚠️ updateArmies/processBattles 只在帧循环里跑；本探针不跑帧，
    --      必须自己补推，否则军队永远在路上、打不起来（踩过：occupy 恒为 0）。
    local HOURS_PER_MONTH = 30 * 24
    local ok, err = xpcall(function()
        for _ = 1, months do
            local y, m = Time.getTime()
            Time.restore({ year = y, month = m, day = 1, hour = 0, speedIndex = 1, paused = false })
            _G.OnNewMonth(Time.getState())
            Mil.updateArmies(GS, HOURS_PER_MONTH, 1)
            Mil.processBattles(GS, HOURS_PER_MONTH)
            local ny, nm = y, m + 1
            if nm > 12 then ny, nm = ny + 1, 1 end
            Time.restore({ year = ny, month = nm, day = 1, hour = 0, speedIndex = 1, paused = false })
        end
    end, debug.traceback)
    local dt = os.clock() - t0
    Time.pause()

    print(string.format("[AIProbe] === %d 年后（%.1f 秒）=== 宣战=%d launchOffensive=%d moveArmy=%d occupy=%d 战斗=%d",
        YEARS, dt, stats.declare, stats.offenseCalls, stats.moveArmy, stats.occupy, stats.battles))

    local rows2 = frontierReport()
    print(string.format("[AIProbe] 存活国家=%d", #rows2))
    for i = 1, math.min(8, #rows2) do
        local r = rows2[i]
        print(string.format("[AIProbe]   %s(%d) 省=%d 最大驻军=%d 达门槛省=%d 接敌省=%d",
            r.name, r.id, r.provs, r.maxGar, r.frontierReady, r.enemyAdj))
    end
    if not ok then print("[AIProbe] FAIL " .. tostring(err)) end
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleAIProbe")
end
