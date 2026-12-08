-- 第二步：月结/经济耗时拆解（只读诊断，不改玩法代码）。
-- 固定同一局，多遍采样，把 MonthlyTick(63.8ms) 与 Economy(26ms) 拆到子操作。
-- 只新增本测试文件；生产代码一行不改。
--
-- 用法：
--   SHOT_MODE=1 UrhoXRuntime tests/PerfBreakdown.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--   环境变量：PERF_ROUNDS(默认7) PERF_WARMUP(默认60)

local Time = require("core.TimeSystem")
local GameState = require("core.GameState")
local Economy = require("systems.EconomySystem")
local Ledger = require("systems.MilitaryLedger")
local Units = require("data.Units")
require("main")
local gameStart = Start

local ROUNDS = tonumber(os.getenv("PERF_ROUNDS") or "") or 7
local WARMUP = tonumber(os.getenv("PERF_WARMUP") or "") or 60

local frames, started = 0, false
local out = {}

local function stat(label, samples)
    local s = {}
    for i = 1, #samples do s[i] = samples[i] end
    table.sort(s)
    local n = #s
    local sum = 0
    for _, v in ipairs(s) do sum = sum + v end
    local function p(q) local i = math.ceil(n * q); if i < 1 then i = 1 end; if i > n then i = n end; return s[i] end
    local line = string.format("%-34s 中位 %8.3f ms | 平均 %8.3f | 最小 %8.3f | 最大 %8.3f | n=%d",
        label, p(0.5), n > 0 and sum / n or 0, s[1] or 0, s[n] or 0, n)
    print("[PerfBreakdown] " .. line)
    out[#out + 1] = line
end

--- 重复 ROUNDS 次采样 fn，返回每次 ms 的样本表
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

local function breakdown()
    local season = Time.getSeason()
    local alive = {}
    for _, f in pairs(GameState.factions or {}) do
        if f.alive ~= false then alive[#alive + 1] = f end
    end
    local nProv = 0
    for _ in pairs(GameState.provinces or {}) do nProv = nProv + 1 end
    print(string.format("[PerfBreakdown] 世界：存活国家 %d，省份 %d，轮数 %d", #alive, nProv, ROUNDS))

    -- 整段基线
    stat("Economy.processMonth(整段)", sample(function() Economy.processMonth(GameState) end))
    stat("MonthlyTick.onNewMonth(整段)", sample(function()
        require("systems.MonthlyTick").onNewMonth(Time.getState())
    end))

    -- 拆：建立索引（每次月结只建一次）
    stat("  buildIndex(军账索引)", sample(function() Ledger.buildIndex(GameState) end))

    -- 拆：逐省收入计算（不含建索引，纯遍历）
    local function incomeLoop()
        for _, f in ipairs(alive) do
            local list = GameState.factionProvinces and GameState.factionProvinces[f.id] or {}
            for _, pid in ipairs(list) do
                local p = GameState.provinces[pid]
                if p and (p.occupiedBy or p.ownerId) == f.id then
                    Economy.getProvinceIncome(p, season, GameState, Time.getState())
                end
            end
        end
    end
    stat("  逐省 getProvinceIncome(不含索引)", sample(incomeLoop))

    -- 拆：对账 + 混编（索引在计时外预建，避免重复计入 4.7ms）
    local preIndex = Ledger.buildIndex(GameState)
    stat("  对账 reconcile(全部国家)", sample(function()
        for _, f in ipairs(alive) do Ledger.reconcile(GameState, f, preIndex) end
    end))
    stat("  混编 factionMix(全部国家)", sample(function()
        for _, f in ipairs(alive) do
            local armySize, entries = Ledger.reconcile(GameState, f, preIndex)
            Units.factionMix(GameState, f, entries, armySize)
        end
    end))

    -- 拆：电脑国家决策（真实月结会传共用索引；此处按旧路径测，AI 专项见 PerfAI.lua）
    local AI = require("ai.AIManager")
    stat("  AIManager.processAI(全部电脑国, 无索引)", sample(function()
        for _, f in ipairs(alive) do
            if f.id ~= GameState.playerFactionId then AI.processAI(GameState, f.id) end
        end
    end))

    -- 单省收入函数本身（用于估算 2457 省的下限成本）
    local p0 = GameState.provinces[1]
    stat("  单个 getProvinceIncome", sample(function() Economy.getProvinceIncome(p0, season, GameState, Time.getState()) end))
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandlePerfBreakdown")
end

function HandlePerfBreakdown()
    frames = frames + 1
    if frames < WARMUP then return end
    if started then return end
    started = true
    breakdown()
    print("[PerfBreakdown] 完成（headless：渲染未测，需手机复测）")
    engine:Exit()
end
