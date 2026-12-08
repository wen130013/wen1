-- 经济 A+B 回归：同一固定输入对照优化前版本；验证输出而非只看进程退出码。
-- ECONOMY_BASELINE_* 由测试启动器从优化前 git 提交注入，仅测试进程使用。
local baseline = os.getenv("ECONOMY_BASELINE") == "1"
local Ledger = require("systems.MilitaryLedger")
local Economy = require("systems.EconomySystem")
local Units = require("data.Units")
local Military = require("systems.MilitarySystem")
local Time = require("core.TimeSystem")
local cjson = require("cjson")

if baseline then
    -- 引擎有自己的 require 搜索器，不能靠 package.preload 假定替换成功。
    -- 在本测试进程中替换实际导出表，再用断言确认版本；不改任何磁盘源码。
    local Modifiers = require("systems.Modifiers")
    for _, item in ipairs({
        { "systems.MilitaryLedger", "LEDGER" }, { "data.Units", "UNITS" },
        { "systems.MilitaryLogistics", "LOGISTICS" }, { "ai.AIManager", "AI" },
        { "systems.EconomySystem", "ECONOMY" },
    }) do
        local source = assert(os.getenv("ECONOMY_BASELINE_" .. item[2]), "缺优化前源码")
        local ruleCount = #Modifiers.rules_
        local original = assert(load(source, "@baseline/" .. item[1]))()
        -- 加载对照经济会注册相同规则，去掉本次重复登记，保留正常初始化规则。
        while #Modifiers.rules_ > ruleCount do table.remove(Modifiers.rules_) end
        local target = require(item[1])
        for key in pairs(target) do target[key] = nil end
        for key, value in pairs(original) do target[key] = value end
        if item[2] == "LOGISTICS" then target.install(Military) end
    end
end

local function clone(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, item in pairs(value) do out[key] = clone(item) end
    return out
end

local function faction(id, provinces)
    return { id = id, name = "验证" .. id, alive = true, provinces = provinces,
        capitalId = provinces[1], armySize = 99999, gold = 10000, food = 10000,
        morale = 70, stability = 50, mainUnitId = "light_inf", characters = {}, policies = {} }
end

local function fixture()
    local gs = { factions = { [2] = faction(2, { 9, 3, 9, 700 }),
        [7] = faction(7, { 42 }), [42] = faction(42, {}) },
        playerFactionId = 2, manpower = {}, relations = {}, wars = {}, armies = {}, battles = {},
        factionProvinces = { [2] = { 9, 3, 9, 700 }, [7] = { 42 } }, provinces = {} }
    local function province(id, owner, occupied, troops, mix, terrain)
        gs.provinces[id] = { id = id, ownerId = owner, occupiedBy = occupied,
            garrison = troops, population = 10000, baseGold = id / 11,
            baseFood = id / 7, baseGrowthRate = 0.002, terrain = terrain or "平原",
            neighbors = {}, morale = 65, unitMix = mix }
    end
    province(9, 2, nil, 101, { light_inf = 0.4, archer = 0.6 })
    province(3, 2, 7, 250, { heavy_cav = 1 }, "山地")
    province(42, 7, 2, 207, { archer = 1 }, "丘陵")
    province(100, 2, nil, 0, nil, "森林") -- 缺失正式索引的本省也要收入与增长
    province(701, 42, 2, 333, { unknown = 1, light_inf = 2, heavy_cav = 1 })
    province(800, nil, nil, 90, nil)
    province(900, 2, nil, 25, nil); gs.provinces[900].isOcean = true
    province(901, 2, nil, 30, nil); gs.provinces[901].isWasteland = true
    gs.armies = { { factionId = 7, size = 78 }, { factionId = 2, size = 123,
        unitMix = { heavy_cav = 1 }, morale = 35 }, { factionId = 2, size = 0 } }
    gs.battles = {
        [500] = { att = { factionId = 2, size = 145, unitMix = { archer = 1 } },
            def = { factionId = 7, size = 87 } },
        [10] = { att = { factionId = 7, size = 60 }, def = { factionId = 2, size = 79 } },
    }
    gs.factions[42].alive = false
    gs.factions[7].vassalOf = 2
    return gs
end

local function checkSnapshot(gs, f, index)
    local expected, total = Ledger.snapshot(gs, f)
    local indexed, indexedTotal = Ledger.snapshot(gs, f, index)
    assert(total == indexedTotal and #expected == #indexed, "索引人数/条目不一致")
    for i, entry in ipairs(expected) do
        assert(entry.source == indexed[i].source and entry.field == indexed[i].field
            and entry.size == indexed[i].size, "快照顺序或来源不一致 " .. i)
    end
    local direct = Units.factionMix(gs, f)
    local shared = Units.factionMix(gs, f, indexed, indexedTotal)
    for id, ratio in pairs(direct) do assert(ratio == shared[id], "混编不一致 " .. id) end
    assert(Units.upkeepOf(f, total, direct) == Units.upkeepOf(f, indexedTotal, shared), "维护费不一致")
end

local function stateRows(gs)
    local out = { factions = {}, provinces = {}, armies = clone(gs.armies), battles = {}, manpower = {} }
    for id, f in pairs(gs.factions) do out.factions[tostring(id)] = clone(f) end
    for id, p in pairs(gs.provinces) do out.provinces[tostring(id)] = clone(p) end
    for id, b in pairs(gs.battles) do out.battles[tostring(id)] = clone(b) end
    for id, n in pairs(gs.manpower) do out.manpower[tostring(id)] = n end
    return out
end

local function indexChecks()
    if baseline then return end
    local gs = fixture()
    local index = Ledger.buildIndex(gs)
    for _, f in pairs(gs.factions) do checkSnapshot(gs, f, index) end
    assert(#index.supplyProvinceIds[2] == 4, "补给索引漏占领省/未排海洋废土")
    -- 原零兵驻军增长、已存在军令减员，索引必须读取新数值与混编。
    gs.provinces[100].garrison = 231
    gs.provinces[100].unitMix = { heavy_cav = 1 }
    gs.armies[2].size = 37
    checkSnapshot(gs, gs.factions[2], index)
    print("[EcoOpt] PASS 快照顺序、占领区、稀疏ID、混编、零兵补员")

    local a, b = clone(gs), clone(gs)
    a.factions[2].capitalId, b.factions[2].capitalId = 3, 3 -- 首都敌占，须回最小安全本省9
    local before = a.provinces[9].population
    for _, n in ipairs({ 1, 101, 37, 0, 999999 }) do
        local x, xr = Ledger.reduceTroops(a, a.factions[2], n)
        local y, yr = Ledger.reduceTroops(b, b.factions[2], n, Ledger.buildIndex(b))
        assert(x == y and xr == yr, "减员/返人口数量不一致")
        assert(cjson.encode(stateRows(a)) ~= "", "状态为空")
        for pid, p in pairs(a.provinces) do
            assert(p.garrison == b.provinces[pid].garrison
                and p.population == b.provinces[pid].population, "最大余数分摊/人口落点改变")
        end
        for i, army in ipairs(a.armies) do assert(army.size == b.armies[i].size, "军令减员不一致") end
        for pid, battle in pairs(a.battles) do
            assert(battle.att.size == b.battles[pid].att.size
                and battle.def.size == b.battles[pid].def.size, "战斗减员不一致")
        end
    end
    assert(a.provinces[9].population > before and a.provinces[3].population == gs.provinces[3].population,
        "安全返人口规则改变")
    -- 同一短期索引连减两次：第二次必须以剩余兵为基数。
    gs = fixture(); index = Ledger.buildIndex(gs)
    local _, original = Ledger.snapshot(gs, gs.factions[2], index)
    Ledger.reduceTroops(gs, gs.factions[2], 101, index)
    Ledger.reduceTroops(gs, gs.factions[2], 37, index)
    local _, after = Ledger.snapshot(gs, gs.factions[2], index)
    assert(after == original - 138, "连续减员复用旧人数")
    print("[EcoOpt] PASS 减员平局顺序、安全返人口、连续减员")
    local tie = { factions = {}, provinces = {
        [9] = { id = 9, ownerId = 2, garrison = 1, population = 0 },
        [3] = { id = 3, ownerId = 2, garrison = 1, population = 0 },
    }, armies = { { factionId = 2, size = 1 } }, battles = {} }
    local tf = faction(2, { 9, 3 }); tf.capitalId = 9
    Ledger.reduceTroops(tie, tf, 1, Ledger.buildIndex(tie))
    assert(tie.provinces[3].garrison == 0 and tie.provinces[9].garrison == 1
        and tie.armies[1].size == 1 and tie.provinces[9].population == 1,
        "余数相同未优先省ID最小驻军，或未优先安全首都返人口")
    print("[EcoOpt] PASS 三支等兵力减1：平局按省ID分摊、安全首都优先")

    -- 世界成员变化后新建索引，不跨月/读档保存。
    gs.provinces[42].occupiedBy = nil
    gs.provinces[100] = nil
    gs.provinces[777] = { id = 777, ownerId = 2, garrison = 60 }
    table.remove(gs.armies, 2)
    gs.armies[#gs.armies + 1] = { factionId = 2, size = 27 }
    gs.battles[10] = nil
    gs.battles[90] = { att = { factionId = 2, size = 19 } }
    index = Ledger.buildIndex(gs)
    for _, f in pairs(gs.factions) do checkSnapshot(gs, f, index) end
    local loaded = clone(gs)
    checkSnapshot(loaded, loaded.factions[2], index) -- 跨世界旧索引必须回退即时扫描
    checkSnapshot(loaded, loaded.factions[2], Ledger.buildIndex(loaded))
    print("[EcoOpt] PASS 控制权/增删省/军令/战斗变化重建、换世界旧索引回退")
end

local function run()
    Time.init({ START_YEAR = -770 })
    assert((Ledger.buildIndex ~= nil) ~= baseline, "未实际载入对应版本的账本")
    indexChecks()
    local states = {}
    for _, scenario in ipairs({ "normal", "bankrupt", "supply", "replenish" }) do
        local gs = fixture()
        if scenario == "bankrupt" then
            for _, f in pairs(gs.factions) do f.gold, f.food, f.morale = 0, 0, 10 end
            for _, p in pairs(gs.provinces) do p.baseGold, p.baseFood = 0, 0 end
        elseif scenario == "supply" then
            gs.provinces[3].garrison = 20000
            gs.provinces[3].neighbors = { 9, 100 }
            gs.provinces[100].occupiedBy = 7
            gs.provinces[100].neighbors = { 3 }
            gs.factions[7].provinceCommanders = {}
        elseif scenario == "replenish" then
            local f = gs.factions[2]
            f.provinces = { 9, 3, 100 }
            f.characters = { { id = 60001, factionId = 2, alive = true, military = 2 } }
            f.provinceCommanders = { [9] = 60001, [3] = 60001, [100] = 60001 }
            gs.manpower[9], gs.manpower[100] = 600, 600
            gs.provinces[100].garrison = 0
            gs.provinces[100].unitMix = { archer = 0.3, light_inf = 0.7 }
        end
        for month = 1, 3 do
            if month == 2 then gs.provinces[42].occupiedBy = nil end
            if month == 3 then
                gs.provinces[100].occupiedBy = 2
                gs.armies[#gs.armies + 1] = { factionId = 7, size = 71, unitMix = { archer = 1 } }
            end
            Economy.processMonth(gs)
            if scenario == "replenish" and month == 1 then
                assert(gs.provinces[100].garrison == 250 and gs.provinces[9].garrison == 325,
                    string.format("真实自动补员未按容量推进：零兵省=%s 原驻军=%s",
                        gs.provinces[100].garrison, gs.provinces[9].garrison))
                assert(gs.provinces[3].garrison == 250, "补员进入敌占本土")
                assert(gs.manpower[100] < 600 and gs.manpower[9] < 600, "补员未实际扣兵源")
                assert(gs.provinces[100].population < 10000 and gs.provinces[9].population < 10000,
                    "补员未扣人口")
                assert(gs.provinces[100].unitMix.archer == 0.3, "补员洗掉原混编")
                print("[EcoOpt] PASS 真实自动补员：零兵省0→250、原驻军101→325，费用/兵源/人口参与对照")
            end
            states[scenario .. month] = stateRows(gs)
            local f = gs.factions[2]
            local _, actual = Ledger.snapshot(gs, f)
            assert(f.armySize == actual, "月末兵力总账不一致")
            assert(gs.factions[42].gold == (scenario == "bankrupt" and 0 or 10000), "死国被结算")
        end
    end
    local gs = fixture()
    local before = cjson.encode(stateRows(gs))
    states.summary = Economy.getFactionSummary(gs, 2)
    states.breakdown = Economy.getBreakdown(gs, 2)
    assert(before == cjson.encode(stateRows(gs)), "收支查询修改了状态")
    print("[EcoOpt] STATE_JSON " .. cjson.encode(states))
    print("[EcoOpt] PASS 正常/破产/补给/自动补员连续月结、控制变化、摘要只读")

    local large = { factions = {}, provinces = {}, armies = {}, battles = {}, relations = {},
        wars = {}, manpower = {}, playerFactionId = 1 }
    for i = 1, 24 do large.factions[i] = faction(i, {}) end
    for i = 1, 2457 do
        local fid = (i - 1) % 24 + 1
        local f = large.factions[fid]
        f.provinces[#f.provinces + 1] = i
        large.provinces[i] = { id = i, ownerId = fid, garrison = 100 + i % 47,
            population = 10000, baseGold = 3.17, baseFood = 4.29, terrain = "平原",
            neighbors = {}, unitMix = { light_inf = 0.7, archer = 0.3 } }
    end
    local samples = {}
    for i = 1, 7 do
        local gsCopy = clone(large) -- 克隆、GC不计入经济计时，各次输入完全相同
        collectgarbage("collect")
        local started = os.clock()
        Economy.processMonth(gsCopy)
        samples[i] = (os.clock() - started) * 1000
    end
    print("[EcoOpt] PERF_JSON " .. cjson.encode({ countries = 24, provinces = 2457, samples = samples }))
    print("[EcoOpt] ALL PASS " .. (baseline and "baseline" or "optimized"))
end

local function realRun()
    local GameState = require("core.GameState")
    assert(GameState.phase == "playing" and GameState.playerFactionId, "未真正进入游戏局")
    Time.pause()
    local seedState = { factions = clone(GameState.factions), provinces = clone(GameState.provinces),
        armies = clone(GameState.armies or {}), battles = clone(GameState.battles or {}),
        relations = clone(GameState.relations or {}), wars = clone(GameState.wars or {}),
        manpower = clone(GameState.manpower or {}), factionProvinces = clone(GameState.factionProvinces or {}),
        playerFactionId = GameState.playerFactionId }
    local countries, provinces = 0, 0
    for _, f in pairs(seedState.factions) do if f.alive ~= false then countries = countries + 1 end end
    for _ in pairs(seedState.provinces) do provinces = provinces + 1 end
    local samples, firstState = {}, {}
    for i = 1, 7 do
        local gs = clone(seedState)
        collectgarbage("collect")
        local started = os.clock()
        Economy.processMonth(gs)
        samples[i] = (os.clock() - started) * 1000
        for _, f in pairs(gs.factions) do
            if f.alive ~= false then
                local _, actual = Ledger.snapshot(gs, f)
                assert(actual == f.armySize, "真实世界月末总账不一致 " .. f.id)
            end
        end
        if i == 1 then
            firstState = { factions = {}, provinces = {}, manpower = {}, armies = clone(gs.armies), battles = {} }
            for id, f in pairs(gs.factions) do
                firstState.factions[tostring(id)] = { gold = f.gold, food = f.food, armySize = f.armySize,
                    morale = f.morale, stability = f.stability, prestige = f.prestige }
            end
            for id, p in pairs(gs.provinces) do
                firstState.provinces[tostring(id)] = { garrison = p.garrison, population = p.population,
                    morale = p.morale, unitMix = p.unitMix, ownerId = p.ownerId, occupiedBy = p.occupiedBy }
            end
            for id, value in pairs(gs.manpower) do firstState.manpower[tostring(id)] = value end
            for id, b in pairs(gs.battles) do firstState.battles[tostring(id)] = clone(b) end
        end
    end
    print("[EcoOpt] STATE_JSON " .. cjson.encode(firstState))
    print("[EcoOpt] PERF_JSON " .. cjson.encode({ countries = countries, provinces = provinces, samples = samples }))
    print("[EcoOpt] ALL PASS " .. (baseline and "baseline" or "optimized"))
end

if os.getenv("ECONOMY_REAL") == "1" then
    math.randomseed(20261013)
    require("main")
    local gameStart = Start
    function Start()
        local ok, err = pcall(function() gameStart(); realRun() end)
        if not ok then log:Write(LOG_ERROR, "[EcoOpt] FAIL " .. tostring(err)) end
        engine:Exit()
    end
else
    function Start()
        local ok, err = pcall(run)
        if not ok then log:Write(LOG_ERROR, "[EcoOpt] FAIL " .. tostring(err)) end
        engine:Exit()
    end
end
