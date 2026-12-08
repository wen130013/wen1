-- 性能分段计时（只读诊断，不改玩法代码）。
-- 走真实开局，直接对真实子系统函数做 CPU 计时，回答「哪一段慢」。
-- 只新增本测试文件；FrameLoop/TimeSystem/GameUI 等生产代码一行不改。
--
-- ⚠️ -graphicsheadless 不渲染像素 → 渲染耗时测不到，必须到目标手机复测。
--
-- 用法：
--   SHOT_MODE=1 UrhoXRuntime tests/PerfProfile.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--   环境变量：PERF_FRAMES(默认240) PERF_WARMUP(默认60) PERF_REPEAT(默认5) PERF_SPEED(可选)

local Time = require("core.TimeSystem")
local GameState = require("core.GameState")
require("main")
local gameStart = Start

local FRAMES = tonumber(os.getenv("PERF_FRAMES") or "") or 240
local WARMUP = tonumber(os.getenv("PERF_WARMUP") or "") or 60
local REPEAT = tonumber(os.getenv("PERF_REPEAT") or "") or 5
local SPEED  = tonumber(os.getenv("PERF_SPEED") or "")

local frames, started, lastClock = 0, false, nil
local frameMs, rolloverMs = {}, {}
local lastMonth, lastYear
local results = {}   -- {label, totalMs, perCallMs, calls}

local function pctl(sorted, p)
    local n = #sorted
    if n == 0 then return 0 end
    local i = math.ceil(n * p); if i < 1 then i = 1 end; if i > n then i = n end
    return sorted[i]
end

--- 对真实函数重复计时
---@param label string
---@param n integer
---@param fn fun()
local function bench(label, n, fn)
    collectgarbage("collect")
    local t0 = os.clock()
    local ok, err = pcall(function() for _ = 1, n do fn() end end)
    local dt = (os.clock() - t0) * 1000
    if not ok then
        print(string.format("[PerfProfile] %-28s FAILED: %s", label, tostring(err)))
        return
    end
    results[#results + 1] = { label = label, perCallMs = dt / n, calls = n }
    print(string.format("[PerfProfile] %-28s x%-3d 共 %8.2f ms  单次 %7.3f ms", label, n, dt, dt / n))
end

local function measureAll()
    local t = Time.getState()
    local fid = GameState.playerFactionId
    print(string.format("[PerfProfile] 真实世界：存活国家 %d，省份 %d，玩家国 %s，日期 %d-%d",
        (function() local c = 0 for _, f in pairs(GameState.factions or {}) do if f.alive ~= false then c = c + 1 end end return c end)(),
        (function() local c = 0 for _ in pairs(GameState.provinces or {}) do c = c + 1 end return c end)(),
        tostring(fid), t.year, t.month))

    -- 1) 时间推进（含跨日/月/年回调）—— 推进 24 游戏小时
    bench("Time.update(1/60)", REPEAT, function() Time.update(1 / 60) end)

    -- 2) 每帧军队/战斗
    local Military = require("systems.MilitarySystem")
    bench("Military.updateArmies", REPEAT, function() Military.updateArmies(GameState, 1, 1 / 60) end)
    bench("Military.processBattles", REPEAT, function() Military.processBattles(GameState, 1) end)

    -- 3) 每帧 UI
    local GameUI = require("ui.GameUI")
    bench("GameUI.update", REPEAT, function() GameUI.update(GameState, Time) end)
    local UIPanelHost = require("ui.UIPanelHost")
    bench("UIPanelHost.refresh", REPEAT, function() UIPanelHost.refresh() end)

    -- 4) 月结总耗时 + 子段
    local MonthlyTick = require("systems.MonthlyTick")
    bench("MonthlyTick.onNewMonth(总)", 3, function() MonthlyTick.onNewMonth(Time.getState()) end)

    local CS = require("systems.CharacterSystem")
    bench("  Month.CS.processMonthTraining", REPEAT, function() CS.processMonthTraining(GameState) end)
    bench("  Month.CS.processMonthSchemes", REPEAT, function() CS.processMonthSchemes(GameState) end)
    local Buildings = require("systems.BuildingSystem")
    bench("  Month.Building.processMonth", REPEAT, function() Buildings.processMonth(GameState, Time.getState()) end)
    local Economy = require("systems.EconomySystem")
    bench("  Month.Economy.processMonth", REPEAT, function() Economy.processMonth(GameState) end)
    local PersonAI = require("systems.PersonAI")
    bench("  Month.PersonAI.processMonth", REPEAT, function() PersonAI.processMonth(GameState, Time.getState()) end)
    local Diplomacy = require("systems.DiplomacySystem")
    bench("  Month.Diplomacy.processMonthly", REPEAT, function() Diplomacy.processMonthlyDiplomacy(GameState) end)
    local AI = require("ai.AIManager")
    bench("  Month.AIManager.processAI", REPEAT, function()
        for _, f in pairs(GameState.factions) do
            if f.alive and f.id ~= GameState.playerFactionId then AI.processAI(GameState, f.id) end
        end
    end)
    local Tech = require("systems.TechSystem")
    bench("  Month.TechSystem.monthlyTick", REPEAT, function() Tech.monthlyTick(GameState) end)

    -- 月结剩余子段（闭合 67.6ms 的账）
    local Resources = require("data.Resources")
    bench("  Month.Resources.settleMonthly", REPEAT, function()
        for _, f in pairs(GameState.factions) do
            if f.alive then Resources.settleMonthly(GameState, f) end
        end
    end)
    local War = require("systems.WarSystem")
    bench("  Month.War.launchOffensive", REPEAT, function()
        local seen = {}
        for _, w in ipairs(War.getWars(GameState)) do
            for _, fid2 in ipairs({ w.aId, w.dId }) do
                if not seen[fid2] then seen[fid2] = true; Military.launchOffensive(GameState, fid2) end
            end
        end
    end)
    local Culture = require("systems.CultureSystem")
    bench("  Month.Culture.processMonthly", REPEAT, function() Culture.processMonthly(GameState) end)
    local Core = require("systems.CoreSystem")
    bench("  Month.Core.processMonthly", REPEAT, function() Core.processMonthly(GameState) end)
    local Event = require("systems.EventSystem")
    bench("  Month.Event.processMonthly", REPEAT, function() Event.processMonthly(GameState) end)
    local Policy = require("systems.PolicySystem")
    bench("  Month.Policy.processMonthly", REPEAT, function() Policy.processMonthly(GameState) end)
    bench("  Month.PersonSuccession.process", REPEAT, function()
        require("systems.PersonSuccession").process(GameState, Time.getState())
    end)

    -- 5) 人物接续/权限（本次新增链路）
    local Succ = require("systems.PersonSuccession")
    bench("PersonSuccession.process", REPEAT, function() Succ.process(GameState, Time.getState()) end)
    local Context = require("core.PlayerContext")
    bench("PlayerContext.sync", REPEAT, function() Context.sync(GameState) end)
end

local function report()
    local sorted = {}
    for i = 1, #frameMs do sorted[i] = frameMs[i] end
    table.sort(sorted)
    local n = #sorted
    local sum, over16, over33, over100 = 0, 0, 0, 0
    for _, ms in ipairs(sorted) do
        sum = sum + ms
        if ms > 16.67 then over16 = over16 + 1 end
        if ms > 33.33 then over33 = over33 + 1 end
        if ms > 100 then over100 = over100 + 1 end
    end
    print(string.format("[PerfProfile] 帧间隔 %d 样本 | 平均 %.2fms | P50 %.2f | P95 %.2f | P99 %.2f | 最大 %.2f",
        n, n > 0 and sum / n or 0, pctl(sorted, 0.50), pctl(sorted, 0.95), pctl(sorted, 0.99), sorted[n] or 0))
    print(string.format("[PerfProfile] >16.7ms %d | >33.3ms %d | >100ms %d", over16, over33, over100))
    local spike, roll = 0, 0
    for i = 1, n do if frameMs[i] > 33.33 then spike = spike + 1; if rolloverMs[i] then roll = roll + 1 end end end
    print(string.format("[PerfProfile] 慢帧(>33ms) %d 帧，其中跨月/年帧 %d 帧", spike, roll))
end

function Start()
    gameStart()
    if SPEED then Time.setSpeed(SPEED) end
    local st = Time.getState()
    lastMonth, lastYear = st.month, st.year
    SubscribeToEvent("Update", "HandlePerfProfile")
end

function HandlePerfProfile()
    frames = frames + 1
    local now = os.clock()
    if frames < WARMUP then lastClock = now; return end

    if not started then
        started = true
        print("[PerfProfile][diag] phase=" .. tostring(_G.__getPhase and _G.__getPhase())
            .. " paused=" .. tostring(Time.isPaused()))
    end

    local st = Time.getState()
    local rollover = (st.month ~= lastMonth) or (st.year ~= lastYear)
    lastMonth, lastYear = st.month, st.year
    if lastClock then
        frameMs[#frameMs + 1] = (now - lastClock) * 1000
        rolloverMs[#rolloverMs + 1] = rollover
    end
    lastClock = now

    if frames >= WARMUP + FRAMES then
        report()
        measureAll()
        print("[PerfProfile] 完成（headless：渲染段未测，需手机复测）")
        engine:Exit()
    end
end
