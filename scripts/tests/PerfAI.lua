-- AI 决策耗时拆解（只读诊断，不改玩法代码）。
-- 用 debug.getupvalue 取出 AIManager 内部的 5 个阶段局部函数，分别计时。
-- 只新增本测试文件；AIManager 等生产代码一行不改。
--
-- 用法：
--   SHOT_MODE=1 UrhoXRuntime tests/PerfAI.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--   环境变量：PERF_ROUNDS(默认7) PERF_WARMUP(默认60)

local Time = require("core.TimeSystem")
local GameState = require("core.GameState")
local AIManager = require("ai.AIManager")
require("main")
local gameStart = Start

local ROUNDS = tonumber(os.getenv("PERF_ROUNDS") or "") or 7
local WARMUP = tonumber(os.getenv("PERF_WARMUP") or "") or 60

local frames, started = 0, false

local function pctl(s, q)
    local n = #s; if n == 0 then return 0 end
    local i = math.ceil(n * q); if i < 1 then i = 1 end; if i > n then i = n end
    return s[i]
end

local function stat(label, samples)
    local s = {}
    for i = 1, #samples do s[i] = samples[i] end
    table.sort(s)
    local n = #s
    local sum = 0
    for _, v in ipairs(s) do sum = sum + v end
    print(string.format("[PerfAI] %-34s 中位 %8.3f ms | 平均 %8.3f | 最大 %8.3f | n=%d",
        label, pctl(s, 0.5), n > 0 and sum / n or 0, s[n] or 0, n))
end

local function sample(fn)
    local t = {}
    for i = 1, ROUNDS do
        collectgarbage("collect")
        local t0 = os.clock()
        fn()
        t[i] = (os.clock() - t0) * 1000
    end
    return t
end

--- 从 processAI 的 upvalue 里找出指定名字的局部函数
local function findUpvalue(fn, want)
    local i = 1
    while true do
        local name, val = debug.getupvalue(fn, i)
        if not name then return nil end
        if name == want and type(val) == "function" then return val end
        i = i + 1
    end
end

local function breakdown()
    local alive = {}
    for _, f in pairs(GameState.factions or {}) do
        if f.alive ~= false then alive[#alive + 1] = f end
    end
    print(string.format("[PerfAI] 存活国家 %d，轮数 %d", #alive, ROUNDS))

    -- 整体（真实月结：共用索引）
    local Ledger = require("systems.MilitaryLedger")
    stat("AIManager.processAI(全部国家, 带索引)", sample(function()
        local idx = Ledger.buildIndex(GameState)
        for _, f in ipairs(alive) do AIManager.processAI(GameState, f.id, idx) end
    end))

    -- 对照：不传索引（旧路径）
    stat("AIManager.processAI(全部国家, 无索引)", sample(function()
        for _, f in ipairs(alive) do AIManager.processAI(GameState, f.id) end
    end))

    -- 取阶段函数
    local phases = {}
    for _, name in ipairs({ "getPersonality", "aiHandleWars", "aiEvaluateWar",
        "aiImproveRelations", "aiRecruit", "aiConductWar" }) do
        local fn = findUpvalue(AIManager.processAI, name)
        if fn then phases[name] = fn
        else print("[PerfAI] 未能取到 upvalue: " .. name) end
    end

    local personalityFn = phases.getPersonality
    if personalityFn and phases.aiHandleWars then
        stat("  aiHandleWars(全部国家)", sample(function()
            for _, f in ipairs(alive) do phases.aiHandleWars(GameState, f.id, personalityFn(GameState, f.id)) end
        end))
        stat("  aiEvaluateWar(全部国家)", sample(function()
            for _, f in ipairs(alive) do phases.aiEvaluateWar(GameState, f.id, personalityFn(GameState, f.id)) end
        end))
        stat("  aiImproveRelations(全部国家)", sample(function()
            for _, f in ipairs(alive) do phases.aiImproveRelations(GameState, f.id, personalityFn(GameState, f.id)) end
        end))
        stat("  aiRecruit(全部国家)", sample(function()
            for _, f in ipairs(alive) do phases.aiRecruit(GameState, f.id) end
        end))
        stat("  aiConductWar(全部国家, 带索引)", sample(function()
            local idx = Ledger.buildIndex(GameState)
            for _, f in ipairs(alive) do phases.aiConductWar(GameState, f.id, idx) end
        end))
        stat("  aiConductWar(全部国家, 无索引)", sample(function()
            for _, f in ipairs(alive) do phases.aiConductWar(GameState, f.id) end
        end))
    end

    -- calcStrength 的成本：从 aiHandleWars 的 upvalue 取
    local calcStrength = findUpvalue(phases.aiHandleWars, "calcStrength")
    if calcStrength then
        stat("  calcStrength(全部国家 x1)", sample(function()
            for _, f in ipairs(alive) do calcStrength(GameState, f.id) end
        end))
        local nProv = 0
        for _ in pairs(GameState.provinces or {}) do nProv = nProv + 1 end
        print(string.format("[PerfAI] calcStrength 单次成本见上；全省 %d，各国逐省累加人口", nProv))
    else
        print("[PerfAI] 未能取到 calcStrength upvalue")
    end

    -- 逐国实控省查询（aiConductWar 每月每国调用一次，内部全表扫描 + 排序）
    local Logistics = require("systems.MilitaryLogistics")
    stat("  Logistics.controlledProvinces(全部国家)", sample(function()
        for _, f in ipairs(alive) do Logistics.controlledProvinces(GameState, f.id) end
    end))
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandlePerfAI")
end

function HandlePerfAI()
    frames = frames + 1
    if frames < WARMUP then return end
    if started then return end
    started = true
    breakdown()
    print("[PerfAI] 完成（headless：渲染未测）")
    engine:Exit()
end
