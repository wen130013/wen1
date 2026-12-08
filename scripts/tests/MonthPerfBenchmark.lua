-- 月结性能基线：真实main、真实year/month/day/hour回调，固定每帧推进1游戏日。
-- SHOT_MODE=1 MONTH_BENCH_MONTHS=14；独立进程，不读写玩家存档，不直接重复同一月。
-- 只替换玩法Update收到的dt，渲染仍由运行器驱动；不冒称手机帧率或自然墙钟速度。
local targetMonths = tonumber(os.getenv("MONTH_BENCH_MONTHS") or "14") or 14
local seed = tonumber(os.getenv("MONTH_BENCH_SEED") or "20261031") or 20261031
local captureState = os.getenv("MONTH_BENCH_STATE") == "1"
local fogSetting = os.getenv("MONTH_BENCH_FOG")
local stablePairs = os.getenv("MONTH_BENCH_ORDER") == "1"
local extraEntry = os.getenv("MONTH_BENCH_ENTRY")
local sliced = os.getenv("MONTH_BENCH_SLICED") == "1"
-- 包装公开people会有意触发聚合兼容路径；测默认快路径时两路均关闭该包装。
-- MONTH_BENCH_DIRECT_PEOPLE=1在新旧两路都保留默认people，避免性能包装主动禁用快路径。
-- MONTH_OLD_FAMILY/INTEL可注入局部旧实现；不代表全仓旧版本。
local directPeople = os.getenv("MONTH_BENCH_DIRECT_PEOPLE") == "1"
-- 只读统计：记录每次经济收入查询的输入键与产出，判断“没变却被重算”的比例。
-- 不缓存、不改结算，只在查询外记录输入/输出；默认关闭，统计轮用它代替CPU判定。
local cacheAudit = os.getenv("MONTH_BENCH_CACHE_AUDIT") == "1"
-- 人物事务只读分步计时开关；变量必须提到模块作用域，report() 才能读到。
local personProfile = os.getenv("MONTH_BENCH_PERSON_PROFILE") == "1" or nil
-- 新生产链默认计入平日日AI；旧模块ENV对照必须显式=0，不能自动猜兼容。
local staggeredEnabled = os.getenv("MONTH_BENCH_STAGGERED") ~= "0"
if staggeredEnabled then
    -- 本批只允许已核实同版错峰接口的旧候选实现，不能借此混入旧行动周期。
    local queryBaseline = os.getenv("MONTH_PERSON_QUERY_BASELINE") == "1"
    if queryBaseline then
        local source = assert(os.getenv("MONTH_OLD_PERSON"), "候选基线必须提供旧Person源码")
        local hash = 2166136261
        for i = 1, #source do hash = ((hash ~ source:byte(i)) * 16777619) & 0xffffffff end
        assert(#source == 25232 and hash == 468239478, "候选基线不是已核实fbffbc6 Person")
    end
    for _, variable in ipairs({ "MONTH_OLD_MONTHLY", "MONTH_OLD_PERSON", "MONTH_OLD_AI" }) do
        assert(os.getenv(variable) == nil or variable == "MONTH_OLD_PERSON" and queryBaseline,
            variable .. "旧行为对照必须显式MONTH_BENCH_STAGGERED=0")
    end
end
local MonthWork = require("core.MonthWork")
local StartPreparation = require("core.StartPreparation")
local rawPairs = pairs
if stablePairs then
    -- 仅测试控制变量：固定双方map遍历次序，不改变正式游戏的pairs实现。
    -- 数字/字符串键排序；带__pairs或非标量键的表保持原迭代器。
    _G.pairs = function(t)
        local mt = getmetatable(t)
        if mt and mt.__pairs then return rawPairs(t) end
        local keys = {}
        for k in rawPairs(t) do
            if type(k) ~= "number" and type(k) ~= "string" then return rawPairs(t) end
            keys[#keys + 1] = k
        end
        table.sort(keys, function(a, b)
            if type(a) ~= type(b) then return type(a) < type(b) end
            return a < b
        end)
        local i = 0
        return function()
            i = i + 1
            local k = keys[i]
            if k ~= nil then return k, t[k] end
        end
    end
end
local UI = require("urhox-libs/UI")
local randomTrace = {}
local rawRandom = math.random
if captureState then
    math.random = function(...)
        local args = table.pack(...)
        local value = rawRandom(...)
        randomTrace[#randomTrace + 1] = { n = args.n, args = { ... }, value = value }
        return value
    end
end
math.randomseed(seed)
require("main")
local gameStart, gameStop = Start, Stop
local Time = require("core.TimeSystem")
local GS = require("core.GameState")
local Monthly = require("systems.MonthlyTick")
local StaggeredAI = require("systems.StaggeredAI")
local FrameLoop = require("systems.FrameLoop")
-- 保留其余main依赖；显式0只在本测试进程关闭新日决策，供旧ENV模块使用。
FrameLoop.setDeps({ StaggeredAI = staggeredEnabled and StaggeredAI or false })
if not staggeredEnabled then
    StaggeredAI.onDay = function() end
    StaggeredAI.prepareMonth = function() end
    print("[MonthBench] STAGGERED=0；新Monthly混搭仅诊断，完整旧行为需明确注入旧Monthly/Person/AI")
end
-- 可选的旧实现只在本测试进程替换导出，不落磁盘、不改require接线或玩家存档。
-- 由本地启动器从局部checkpoint注入源码；没有设置时运行当前正式实现。
for _, item in ipairs({
    { "core.MonthWork", "MONTH_OLD_WORK" },
    { "core.PlayerContext", "MONTH_OLD_CONTEXT" },
    { "systems.LocalFinance", "MONTH_OLD_FINANCE" },
    { "systems.PersonAI", "MONTH_OLD_PERSON" },
    { "systems.FamilySystem", "MONTH_OLD_FAMILY" },
    { "ai.AIManager", "MONTH_OLD_AI" },
    { "systems.EconomySystem", "MONTH_OLD_ECONOMY" },
    { "systems.BorderIntel", "MONTH_OLD_INTEL" },
    { "systems.Modifiers", "MONTH_OLD_MODIFIERS" },
    { "systems.TechSystem", "MONTH_OLD_TECH" },
    { "systems.QuotaSystem", "MONTH_OLD_QUOTA" },
    { "systems.ProvinceOrderSystem", "MONTH_OLD_ORDER_SYSTEM" },
    { "systems.MonthlyTick", "MONTH_OLD_MONTHLY" },
}) do
    local source = os.getenv(item[2])
    if source then
        local Rules = require("systems.Modifiers").rules_
        local savedRules = {}
        for i, rule in ipairs(Rules) do savedRules[i] = rule end
        local old = assert(load(source, "@month-baseline/" .. item[1]))()
        for i = #Rules, 1, -1 do Rules[i] = nil end
        for i, rule in ipairs(savedRules) do Rules[i] = rule end
        local target = require(item[1])
        local existingDeps = {}
        if item[1] == "systems.MonthlyTick" then
            for i = 1, 100 do
                local name, value = debug.getupvalue(target.setDeps, i)
                if not name then break end
                if name == "deps" then existingDeps = value; break end
            end
            old.setDeps(existingDeps)
        end
        for k in pairs(target) do target[k] = nil end
        for k, v in pairs(old) do target[k] = v end
        if item[1] == "systems.Modifiers" then
            -- 现有经济/事件闭包持有同一公开规则数组，旧函数必须继续读这份注册表。
            target.rules_ = Rules
            old.rules_ = Rules
        end
        -- 旧闭包自引用也转发到同一导出表，避免漏统计内部find/注册调用。
        for k in pairs(old) do old[k] = nil end
        setmetatable(old, { __index = target, __newindex = target })
        print("[MonthBench] BASELINE " .. item[1])
    end
end
if extraEntry then
    -- 旧/新模块装入后复用原集成入口，不安装本脚本的固定dt或月结包装。
    assert(extraEntry == "tests.ProfessionIntegration", "未许可的集成入口")
    require(extraEntry)
    return
end
local frames, months, done = 0, 0, false
local samples = {}
local dailyBaseline = { cpuMs = 0, transactions = 0 }
local simulatedStart = {}
local intervalStart = {}
local monthDailyStart = { cpuMs = 0, transactions = 0 }
local monthDailyEnd = { cpuMs = 0, transactions = 0 }
local pendingBoundary = false
local function dailyStatus()
    local s = StaggeredAI.getStatus(GS)
    assert(type(s.cpuMs) == "number" and type(s.transactions) == "number", "日AI缺累计统计")
    assert(not s.failed and not s.error, "日AI失败：" .. tostring(s.error))
    return s
end
local function dateSnapshot()
    local year, month, day, hour = Time.getTime()
    return { year = year, month = month, day = day, hour = hour }
end
local function elapsedHours(a, b)
    -- 引擎固定12月/30日/24时；与TimeSystem一致，不以真实时间换算模拟时长。
    return (((b.year - a.year) * 12 + b.month - a.month) * 30 + b.day - a.day) * 24 + b.hour - a.hour
end
local function dailySample(t, overlap)
    local s = dailyStatus()
    local cpu, transactions = s.cpuMs - dailyBaseline.cpuMs, s.transactions - dailyBaseline.transactions
    assert(cpu >= -0.001 and transactions >= 0, "日AI累计计数回退/新局未重置")
    if not staggeredEnabled then assert(s.cpuMs == 0 and s.transactions == 0, "显式0日AI仍执行") end
    assert(cpu + 0.001 >= overlap, "月结内日AI重复计时超过整段日AI")
    local buckets, longest = {}, 0
    for index = intervalStart.year * 12 + intervalStart.month, t.year * 12 + t.month do
        local key = tostring(index)
        local bucket = s.months and s.months[key]
        if bucket then
            buckets[key] = { cpuMs = bucket.cpuMs, transactions = bucket.transactions, maxTaskMs = bucket.maxTaskMs }
            longest = math.max(longest, bucket.maxTaskMs or 0)
        end
    end
    local out = { enabled = staggeredEnabled, cpuMs = math.max(0, cpu), transactions = transactions,
        overlapMonthlyCpuMs = overlap, extraCpuMs = math.max(0, cpu - overlap),
        maxTaskMs = longest, maxTaskScope = "touched-month-buckets-including-boundary-day",
        cumulativeMaxTaskMs = s.maxTaskMs, cumulativeMaxTaskLabel = s.maxTaskLabel,
        cumulativeCpuMs = s.cpuMs, cumulativeTransactions = s.transactions,
        cumulativeCategories = s.categories,
        queued = s.queued, completed = s.completed, running = s.running, months = buckets }
    dailyBaseline = { cpuMs = s.cpuMs, transactions = s.transactions }
    return out
end
---@type table<string, {calls: number, cpuMs: number}>
local counters = {}
local active = false

local function wrap(moduleName, key, after)
    local module = require(moduleName)
    local raw = assert(module[key], moduleName .. "." .. key)
    local label = moduleName .. "." .. key
    module[key] = function(...)
        if not active then return raw(...) end
        local t0 = MonthWork.clock()
        local result = table.pack(raw(...))
        local c = counters[label]
        local elapsed = (MonthWork.clock() - t0) * 1000
        if not c then c = { calls = 0, cpuMs = 0 }; counters[label] = c end
        c.calls, c.cpuMs = c.calls + 1, c.cpuMs + elapsed
        if after then after(result, elapsed, ...) end
        return table.unpack(result, 1, result.n)
    end
end

-- ============================================================================
-- 合并遍历可行性只读统计（MONTH_BENCH_MERGE_AUDIT=1）
--   记录每个省在一个月结算里被各系统分别查询多少次、各花多少时间。
--   只记录，不合并、不改结算；用于回答“合并成一次遍历能省多少”。
-- ============================================================================
local mergeAudit = os.getenv("MONTH_BENCH_MERGE_AUDIT") == "1" and {
    actions = { income = "income", effects = "effects", ration = "ration",
        morale = "morale", taxMood = "taxMood", manpower = "manpower" },
    month = {}, months = 0,
    sumCalls = 0, sumMs = 0, maxPerProvince = 0,
} or nil

---@param action string
---@param pid any
---@param ms number
local function auditProvinceHit(action, pid, ms)
    if not mergeAudit then return end
    local m = mergeAudit.month
    local row = m[pid]
    if not row then row = { total = 0 }; m[pid] = row end
    row[action] = (row[action] or 0) + 1
    row[action .. "Ms"] = (row[action .. "Ms"] or 0) + ms
    row.total = row.total + 1
    row.ms = (row.ms or 0) + ms
    mergeAudit.sumCalls = mergeAudit.sumCalls + 1
    mergeAudit.sumMs = mergeAudit.sumMs + ms
    if row.total > mergeAudit.maxPerProvince then mergeAudit.maxPerProvince = row.total end
end

local function auditMergeMonth()
    if not mergeAudit then return nil end
    local provinces, hits, total, ms, maxHits = 0, {}, 0, 0, 0
    local byActionMs = {}
    for _, row in pairs(mergeAudit.month) do
        provinces = provinces + 1
        total, ms = total + row.total, ms + (row.ms or 0)
        maxHits = math.max(maxHits, row.total)
        for action in pairs(mergeAudit.actions) do
            if row[action] then
                hits[action] = (hits[action] or 0) + row[action]
                byActionMs[action] = (byActionMs[action] or 0) + (row[action .. "Ms"] or 0)
            end
        end
    end
    mergeAudit.months = mergeAudit.months + 1
    local out = { provinces = provinces, totalHits = total, cpuMs = ms,
        perProvince = provinces > 0 and total / provinces or 0, maxHits = maxHits,
        byAction = hits, byActionMs = byActionMs }
    mergeAudit.month = {}
    return out
end

local function stateSummary()
    local money = { gold = 0, food = 0, personalGold = 0, population = 0, armies = 0 }
    for _, f in pairs(GS.factions) do
        money.gold, money.food = money.gold + (f.gold or 0), money.food + (f.food or 0)
        for _, group in ipairs({ f.characters or {}, f.consorts or {} }) do
            for _, c in ipairs(group) do money.personalGold = money.personalGold + (c.personal and c.personal.gold or 0) end
        end
    end
    for _, p in pairs(GS.provinces) do money.population = money.population + (p.population or 0) end
    for _ in pairs(GS.armies) do money.armies = money.armies + 1 end
    return money
end

-- ============================================================================
-- 缓存可行性只读统计（MONTH_BENCH_CACHE_AUDIT=1）
--   每次 getProvinceIncome 记录“输入指纹 → 产出”。只读记录，不缓存、不改结算；
--   用于回答：有多少查询的输入与上一月完全相同、却仍被重新计算。
--   跨月比较只保留上一月指纹，避免整月全量驻留。
-- ============================================================================
local audit = cacheAudit and {
    monthCalls = 0, monthInMonthRepeats = 0, monthCrossMonthSame = 0,
    monthChanged = 0, monthFirstSeen = 0, monthZero = 0,
    months = 0, sumCalls = 0, sumCrossSame = 0, sumInMonth = 0, sumChanged = 0,
    prev = {}, next = {}, lastSignatures = {},
} or nil

---@param prov table
---@param season any
---@param gs table|nil
---@param t table|nil
---@return string
local function incomeFingerprint(prov, season, gs, t)
    -- 只记录收入公式真正读取的输入：省份经济字段、建筑/巡查/县令加成、季节。
    -- 用 gs 现算这几个加成（它们自身也是被统计的查询，只读调用不改状态）。
    local gold, food = prov.baseGold or 0, prov.baseFood or 0
    local sign = string.format("%s|%s|%s|%s|%s", tostring(gold), tostring(food),
        tostring(prov.terrain), tostring(prov.isWasteland), tostring(season))
    if not gs then
        return sign .. "|base"
    end
    local BuildingSystem = require("systems.BuildingSystem")
    local ProfessionSystem = require("systems.ProfessionSystem")
    local LocalFinance = require("systems.LocalFinance")
    local Commandery = require("systems.CommanderySystem")
    local b = BuildingSystem.effects(gs, prov.id)
    local inspected = ProfessionSystem.auditBonus(gs, prov.id, t)
    local gov = LocalFinance.governorTaxBonus(gs, prov.id)
    local jun = Commandery.junshouTaxBonus(gs, prov.id)
    return string.format("%s|b%s,%s|a%s|g%s|j%s", sign,
        tostring(b.gold), tostring(b.food), tostring(inspected), tostring(gov), tostring(jun))
end

---@param prov table
---@param outG number
---@param outF number
local function auditIncome(prov, outG, outF)
    if not audit then return end
    local timeSystem = require("core.TimeSystem")
    local sig = incomeFingerprint(prov, timeSystem.getSeason(), GS, timeSystem.getState())
    local pid = prov.id
    audit.monthCalls = audit.monthCalls + 1
    if audit.lastSignatures[pid] == sig then
        audit.monthInMonthRepeats = audit.monthInMonthRepeats + 1
    else
        audit.lastSignatures[pid] = sig
    end
    local prevSig = audit.prev[pid]
    if prevSig == nil then
        audit.monthFirstSeen = audit.monthFirstSeen + 1
    elseif prevSig == sig then
        audit.monthCrossMonthSame = audit.monthCrossMonthSame + 1
    else
        audit.monthChanged = audit.monthChanged + 1
    end
    audit.next[pid] = sig
    if (outG or 0) == 0 and (outF or 0) == 0 then audit.monthZero = audit.monthZero + 1 end
end

--- 月结结束时汇总并清空本月审计；只保留上一月指纹供下月比较。
local function auditMonth()
    if not audit then return nil end
    local s = audit
    local out = { calls = s.monthCalls, zero = s.monthZero,
        crossMonthSame = s.monthCrossMonthSame, changed = s.monthChanged,
        firstSeen = s.monthFirstSeen, inMonthRepeats = s.monthInMonthRepeats }
    -- 第一月没有上月可比：只给跨月比较留指纹，不记入 changed/same 比例。
    if audit.months > 0 then
        audit.sumCrossSame = audit.sumCrossSame + out.crossMonthSame
        audit.sumChanged = audit.sumChanged + out.changed
    end
    audit.sumCalls = audit.sumCalls + out.calls
    audit.sumInMonth = audit.sumInMonth + out.inMonthRepeats
    audit.months = audit.months + 1
    -- 本月输入发给下月；本月内的重复签名表清空。
    audit.prev, audit.next, audit.lastSignatures = audit.next, {}, {}
    audit.monthCalls, audit.monthZero = 0, 0
    audit.monthInMonthRepeats, audit.monthCrossMonthSame = 0, 0
    audit.monthChanged, audit.monthFirstSeen = 0, 0
    return out
end

--- 第一月没有上月可比；整段统计里把它单列，不并入可缓存比例。
local function auditSummary()
    if not audit or audit.months == 0 then return nil end
    local denom = audit.sumCrossSame + audit.sumChanged
    return { months = audit.months, calls = audit.sumCalls,
        crossMonthSame = audit.sumCrossSame, changed = audit.sumChanged,
        inMonthRepeats = audit.sumInMonth,
        crossSamePercent = denom > 0 and (audit.sumCrossSame / denom * 100) or 0 }
end

local function report()
    local sorted, totalSorted = {}, {}
    local totalCpuMs, monthCpuMs, dailyCpuMs, longestDaily = 0, 0, 0, 0
    for i, p in ipairs(samples) do
        totalCpuMs, monthCpuMs = totalCpuMs + p.totalCpuMs, monthCpuMs + p.cpuMs
        dailyCpuMs = dailyCpuMs + p.dailyAI.extraCpuMs
        longestDaily = math.max(longestDaily, p.dailyAI.maxTaskMs)
        if i > 1 then
            sorted[#sorted + 1] = p.cpuMs
            totalSorted[#totalSorted + 1] = p.totalCpuMs
        end
    end
    table.sort(sorted); table.sort(totalSorted)
    assert(#samples == targetMonths, "月结样本数量不足")
    assert(#sorted > 0, "需要首月之外的稳态样本")
    print("[MonthBench] SUMMARY " .. cjson.encode({ months = months, seed = seed,
        firstCpuMs = samples[1].cpuMs, medianCpuMs = sorted[math.ceil(#sorted / 2)],
        maxCpuMs = sorted[#sorted], firstTotalCpuMs = samples[1].totalCpuMs,
        medianTotalCpuMs = totalSorted[math.ceil(#totalSorted / 2)], maxTotalCpuMs = totalSorted[#totalSorted],
        totalCpuMs = totalCpuMs, monthlyCpuMs = monthCpuMs, dailyAICpuMs = dailyCpuMs,
        maxDailyTaskMs = longestDaily, staggered = staggeredEnabled,
        simulatedStart = simulatedStart, simulatedEnd = dateSnapshot(),
        simulatedHours = elapsedHours(simulatedStart, dateSnapshot()),
        boundaryDueDrained = not staggeredEnabled or not StaggeredAI.hasDueBacklog(GS),
        samples = samples }))
    print("[MonthBench] ALL PASS：连续历法、完整分段、计时副本隔离；非手机性能验收，不写玩家存档")
    local summary = auditSummary()
    if summary then
        print("[MonthBench] CACHE_AUDIT " .. cjson.encode(summary))
        print(string.format("[CacheAudit] 经济收入查询 %d 次，跨月输入完全相同 %.1f%%，同月内重复 %d 次",
            summary.calls, summary.crossSamePercent, summary.inMonthRepeats))
    end
    if mergeAudit then
        local n, hits, ms, perProv, maxHits = 0, 0, 0, 0, 0
        local act = {}
        for _, p in ipairs(samples) do
            local m = p.mergeAudit
            if m then
                n, hits, ms = n + 1, hits + m.totalHits, ms + m.cpuMs
                perProv, maxHits = perProv + m.perProvince, math.max(maxHits, m.maxHits)
                for k, v in pairs(m.byAction) do act[k] = (act[k] or 0) + v end
            end
        end
        if n > 0 then
            print(string.format("[MergeAudit] %.1f省/月，平均每省被查 %.1f 次（峰值%d）；总重复查询 %.1f 次/月，耗时 %.1fms/月",
                perProv / n, hits / (n * math.max(1, perProv / n)), maxHits,
                hits / n, ms / n))
            local parts = {}
            for k, v in pairs(act) do parts[#parts + 1] = k .. "=" .. tostring(math.floor(v / n)) end
            table.sort(parts)
            print("[MergeAudit] 分项/月 " .. table.concat(parts, " "))
            local msp = {}
            for k, _ in pairs(act) do msp[k] = 0 end
            for _, p in ipairs(samples) do
                local m = p.mergeAudit
                if m and m.byActionMs then
                    for k, v in pairs(m.byActionMs) do msp[k] = msp[k] + v end
                end
            end
            local msg = {}
            for k, v in pairs(msp) do msg[#msg + 1] = string.format("%s=%.1fms", k, v / n) end
            table.sort(msg)
            print("[MergeAudit] 分项耗时/月 " .. table.concat(msg, " "))
        end
    end
    do
        local AIManager = require("ai.AIManager")
        local prof = AIManager.profile
        if prof and prof.calls and prof.calls > 0 then
            local parts = {}
            for k, v in pairs(prof) do
                if k ~= "calls" and type(v) == "number" and v > 0 then
                    parts[#parts + 1] = string.format("%s=%.1fms", k, v)
                end
            end
            table.sort(parts)
            print(string.format("[AIDetail] %d 国次，合计分项：%s", prof.calls, table.concat(parts, " ")))
        end
        local lp = require("systems.SimulationLOD").getProfile()
        if lp and lp.refreshCalls then
            print(string.format("[LODDetail] refresh %d 次，重建 %d 次，合计 %.1fms；其中 beginMonth %.1fms（索引 %.1f／关联 %.1f）",
                lp.refreshCalls, lp.rebuilds or 0, lp.refreshMs or 0,
                lp.beginMs or 0, lp.indexMs or 0, lp.assocMs or 0))
            print(string.format("[LODDetail] 细分：peopleIndex %.1fms／taskLinks %.1fms（峰值任务 %d／提议 %d）",
                lp.peopleIndexMs or 0, lp.taskMs or 0, lp.taskCount or 0, lp.propCount or 0))
            local dist = {}
            for _, n in pairs(lp.beginByMonth or {}) do dist[n] = (dist[n] or 0) + 1 end
            local parts = {}
            for n, c in pairs(dist) do parts[#parts + 1] = string.format("%d次×%d月", n, c) end
            table.sort(parts)
            print("[LODDetail] 每月重建次数分布：" .. table.concat(parts, " "))
            local keys = {}
            for k, v in pairs(lp.why or {}) do keys[#keys+1] = string.format("%s×%d", k, v) end
            table.sort(keys)
            print("[LODDetail] 重建触发原因：" .. table.concat(keys, " "))
        end
    end
    if personProfile then
        local total, index, calls, skipped, cont, samplesWithProfile = 0, 0, 0, 0, 0, 0
        for _, p in ipairs(samples) do
            local s = p.personProfile
            if s then
                samplesWithProfile, total = samplesWithProfile + 1, total + s.totalMs
                index = index + s.indexMs
                calls, skipped, cont = calls + s.calls, skipped + s.skipped, cont + s.continued
            end
        end
        if samplesWithProfile > 0 then
            print(string.format("[PersonProfile] 月均事务 %.1f 次：未进决策 %.1f，持续任务 %.1f；候选构建 %.1f%%，决策 %.1f%%（总 %.1fms/月）",
                calls / samplesWithProfile, skipped / samplesWithProfile, cont / samplesWithProfile,
                total > 0 and index / total * 100 or 0, total > 0 and (total - index) / total * 100 or 0,
                total / samplesWithProfile))
            local cM, pM, prM, wM = 0, 0, 0, 0
            for _, p in ipairs(samples) do
                local s2 = p.personProfile
                if s2 then
                    cM, pM = cM + (s2.careMs or 0), pM + (s2.proposeMs or 0)
                    prM, wM = prM + (s2.professionMs or 0), wM + (s2.hasWorkMs or 0)
                end
            end
            local Finance = require("systems.LocalFinance")
            print(string.format("[PersonDetail] 关怀 %.1fms／提婚 %.1fms／职业决策 %.1fms／hasWork %.1fms（月均）；reconcile 调用 %d 次/14月",
                cM / samplesWithProfile, pM / samplesWithProfile, prM / samplesWithProfile,
                wM / samplesWithProfile, Finance.reconcileCalls or 0))
        end
    end
end

function Start()
    require("systems.SimulationLOD").setProfiling(true)
    if personProfile then
        require("systems.PersonAI").beginProfile()
        print("[MonthBench] PERSON_PROFILE=1：只读计时，不改人物规则")
    end
    -- 测试进程内开关，只改本进程配置，不落磁盘、不影响正式包。
    if os.getenv("MONTH_BENCH_INCOME_CACHE") == "0" then
        require("config.GameConfig").Economy.INCOME_CACHE_IN_MONTH = false
        print("[MonthBench] INCOME_CACHE=0：本进程按原逐次查询对照")
    end
    local realMonthly = Monthly.onNewMonth
    Monthly.onNewMonth = function(...)
        monthDailyStart = dailyStatus()
        local result = table.pack(realMonthly(...))
        monthDailyEnd = dailyStatus()
        return table.unpack(result, 1, result.n)
    end
    wrap("systems.EconomySystem", "getProvinceIncome", function(result, ms, prov, season, gs)
        auditIncome(prov, result[1], result[2])
        auditProvinceHit("income", type(prov) == "table" and prov.id or nil, ms)
    end)
    wrap("systems.BuildingSystem", "effects", function(_, ms, gs, pid)
        auditProvinceHit("effects", pid, ms)
    end)
    wrap("systems.LocalFinance", "governorTaxBonus", function(_, ms, gs, pid)
        auditProvinceHit("taxMood", pid, ms)
    end)
    wrap("systems.ProfessionSystem", "auditBonus", function(_, ms, gs, pid)
        auditProvinceHit("ration", pid, ms)
    end)
    wrap("systems.CommanderySystem", "commanderyOf", function(_, ms, gs, fid, pid)
        auditProvinceHit("effects", pid, ms)
    end)
    wrap("core.PlayerContext", "find")
    wrap("systems.FamilySystem", "ensure")
    wrap("systems.TechSystem", "ensureRegistered")
    wrap("systems.Modifiers", "rule")
    -- 第二层只统计月结期间的查询；嵌套耗时不可相加为独占CPU时间。
    for _, key in ipairs({ "live", "find", "people", "kinship", "opinion", "canMarry" }) do
        if key ~= "people" or not directPeople then wrap("systems.FamilySystem", key) end
    end
    wrap("systems.Modifiers", "breakdown")
    local function completed(t)
        months = months + 1
        local p = Monthly.getLastProfile()
        assert(p.year == t.year and p.month == t.month, "计时与当前月不符")
        local total, names = 0, {}
        for _, s in ipairs(p.segments) do
            assert(s.ms >= 0 and not names[s.name], "计时负值或阶段重名")
            total, names[s.name] = total + s.ms, true
        end
        assert(names["经济"] and names["郡州分组"] and names["AI决策"] and names["月钩子"], "缺月结分段")
        assert(math.abs(total - p.cpuMs) < 2, "分段未闭合")
        if samples[#samples] then
            local prior = samples[#samples]
            assert(t.year * 12 + t.month == prior.year * 12 + prior.month + 1, "重复月份或跳月")
        end
        p.dailyAI = dailySample(t, math.max(0, monthDailyEnd.cpuMs - monthDailyStart.cpuMs))
        p.totalCpuMs = p.cpuMs + p.dailyAI.extraCpuMs
        p.simulatedStart, p.simulatedEnd = intervalStart, dateSnapshot()
        p.simulatedHours = elapsedHours(intervalStart, p.simulatedEnd)
        assert(p.simulatedHours == 30 * 24, "月样本不是同一完整30日模拟时长")
        intervalStart = p.simulatedEnd
        p.calls, p.state = counters, stateSummary()
        p.work = sliced and MonthWork.getLastStatus() or nil
        local eco = require("systems.EconomySystem")
        p.economy = eco.getLastProfile and eco.getLastProfile() or nil
        if eco.getLastIncomeCacheStats then p.incomeCache = eco.getLastIncomeCacheStats() end
        if personProfile then
            local stats = require("systems.PersonAI").getProfile()
            p.personProfile = stats and { calls = stats.calls, indexed = stats.indexed,
                skipped = stats.skipped, continued = stats.continued,
                totalMs = stats.totalMs, indexMs = stats.indexMs,
                careMs = stats.careMs, proposeMs = stats.proposeMs,
                professionMs = stats.professionMs, hasWorkMs = stats.hasWorkMs,
                careCalls = stats.careCalls, proposeCalls = stats.proposeCalls } or nil
            require("systems.PersonAI").beginProfile()
        end
        p.cacheAudit = auditMonth()
        p.mergeAudit = auditMergeMonth()
        samples[#samples + 1] = p
        p.segments[1].name = "测试副本改名"
        assert(Monthly.getLastProfile().segments[1].name ~= "测试副本改名", "测量接口泄露内部table")
        p.segments[1].name = "开始"
        for name, cost in pairs(p.costs or {}) do
            for key, value in pairs(cost) do
                if type(value) == "number" then
                    cost[key] = value + 123
                    assert(Monthly.getLastProfile().costs[name][key] == value, "查询统计副本泄露")
                    cost[key] = value
                    break
                end
            end
        end
        print("[MonthBench] SAMPLE " .. cjson.encode(p))
        if captureState then
            local saved = require("save.SaveManager").collect(GS, Time.getState())
            saved.saved_at = nil -- 仅剔除现实保存时间，不剔除任何玩法字段。
            print("[MonthBench] STATE " .. cjson.encode({ year = t.year, month = t.month,
                saved = saved, messages = GS.messages, random = randomTrace }))
            randomTrace = {}
        end
        if months >= targetMonths then done = true; Time.pause(); GS.paused = true; report() end
    end
    local pendingMonth = {}
    _G.OnNewMonth = function(t)
        assert(not pendingBoundary, "前一月边界到期未清就进入下月")
        counters, active = {}, true
        pendingMonth = { year = t.year, month = t.month, day = t.day, hour = t.hour }
        if sliced then Monthly.request(t) else Monthly.onNewMonth(t) end
    end
    local ready = false
    local function entered()
        if ready then return end
        assert(GS.playerCharacterId and GS.playerFactionId, "真实main没有进入游戏")
        if fogSetting ~= nil then GS.fogOfWar = fogSetting == "1" end
        local count = 0
        for _ in pairs(GS.provinces) do count = count + 1 end
        StaggeredAI.reset(GS)
        dailyBaseline = { cpuMs = 0, transactions = 0 }
        simulatedStart, intervalStart = dateSnapshot(), dateSnapshot()
        assert(dailyStatus().cpuMs == 0 and dailyStatus().transactions == 0, "新局日AI统计未归零")
        ready = true
        print(string.format("[MonthBench] READY seed=%d provinces=%d targetMonths=%d staggered=%s；固定dt=1秒/帧，3档=1游戏日/帧", seed, count, targetMonths, tostring(staggeredEnabled)))
    end
    local rawUpdate = assert(_G.HandleUpdate)
    _G.HandleUpdate = function(eventType, eventData)
        frames = frames + 1
        if not ready then
            rawUpdate(eventType, eventData)
            assert(StartPreparation.getStatus().status ~= "failed", "开局准备失败")
            if not StartPreparation.isBusy() then entered() end
            return
        end
        if frames < 6 then
            return rawUpdate(eventType, { TimeStep = { GetFloat = function() return 0 end } })
        end
        if done then return end
        Time.setSpeed(3)
        Time.resume(); GS.paused = false
        -- 与FrameLoop同一入口，军队/战斗收到同一个固定dt，不额外手动月结。
        local fixed = { TimeStep = { GetFloat = function() return pendingBoundary and 0 or 1.0 end } }
        local boundaryDate = pendingBoundary and dateSnapshot() or nil
        rawUpdate(eventType, fixed)
        assert(not MonthWork.isFailed(), "月结作业异常")
        dailyStatus()
        if boundaryDate then
            assert(elapsedHours(boundaryDate, dateSnapshot()) == 0, "清月界日AI时偷偷推进历法")
        end
        if active and not MonthWork.isBusy() and not Time.hasContinuation() then
            active, pendingBoundary = false, true
        end
        -- 只走真实FrameLoop以dt=0清边界到期；未来日任务留队列，不强flush未来AI。
        -- 首月从reset前0计数开始，不能在第一个月结才设基线而漏掉整月日AI。
        if pendingBoundary and not MonthWork.isBusy() and not Time.hasContinuation()
            and (not staggeredEnabled or not StaggeredAI.hasDueBacklog(GS)) then
            pendingBoundary = false
            completed(pendingMonth)
        end
    end
    gameStart()
    if not StartPreparation.isBusy() then entered() end
end

function Stop()
    if not done then error("[MonthBench] 未取得完整连续月样本 months=" .. months) end
    if gameStop then gameStop() else UI.Shutdown() end
end
