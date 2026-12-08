-- 经济切片专项；沿用制作清单0.11 timeslicing/Unciv一致输入研究及现有专项骨架。
-- 独立入口，不加载main、不写玩家槽。启动器必须注入源码全文（不是路径）：
-- ECON_SLICE_OLD="$(git show ff3bba0:scripts/systems/EconomySystem.lua)"
-- 只替换测试进程中的观测包装；三路均调用真实processMonth及当前真实依赖。
-- 旧源码对照范围仅EconomySystem，不冒称整个ff3bba0世界；不做性能基准。
local Economy = require("systems.EconomySystem")
local Work = require("core.MonthWork")
local Finance = require("systems.LocalFinance")
local Ledger = require("systems.MilitaryLedger")
local Military = require("systems.MilitarySystem")
local AI = require("ai.AIManager")
local Modifiers = require("systems.Modifiers")
local Order = require("systems.ProvinceOrderSystem")
local Building = require("systems.BuildingSystem")
local Profession = require("systems.ProfessionSystem")
local Commandery = require("systems.CommanderySystem")
local Time = require("core.TimeSystem")
local checks, groups = 0, 0
local group = "bootstrap"
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, message)
    checks = checks + 1
    assert(ok, "[EconomySliceProbe] " .. group .. " assert#" .. checks .. " " .. message)
end
-- 保留全部数据字段/数字键/空表/共享引用；唯一排除项是函数（包括addMessage闭包）。
local function copy(v, memo)
    if type(v) == "function" then return nil end
    if type(v) ~= "table" then return v end
    memo = memo or {}
    if memo[v] then return memo[v] end
    local out = {}; memo[v] = out
    for k, x in pairs(v) do
        if type(k) ~= "function" and type(x) ~= "function" then out[copy(k, memo)] = copy(x, memo) end
    end
    return out
end
local function difference(a, b, path, seen, reverse)
    path, seen, reverse = path or "$", seen or {}, reverse or {}
    if type(a) ~= type(b) then return path .. " type " .. type(a) .. "/" .. type(b) end
    if type(a) ~= "table" then
        if a ~= b then return path .. " " .. tostring(a) .. "/" .. tostring(b) end
        return nil
    end
    if seen[a] then return seen[a] ~= b and (path .. " alias") or nil end
    if reverse[b] then return path .. " reverse alias" end
    seen[a], reverse[b] = b, a
    for k, v in pairs(a) do
        local diff = difference(v, b[k], path .. "[" .. tostring(k) .. "]", seen, reverse)
        if diff then return diff end
    end
    for k in pairs(b) do if a[k] == nil then return path .. " extra[" .. tostring(k) .. "]" end end
    return nil
end
local function equal(a, b, message)
    local diff = difference(a, b)
    expect(not diff, message .. (diff and (" " .. diff) or ""))
end
-- 全部临时包装/规则/随机API逆序finally恢复；失败仍assert传播，绝不打印假ALL PASS。
local function patched(body)
    local undo = {}
    local function field(owner, key, value)
        local old = owner[key]
        undo[#undo + 1] = function() owner[key] = old end
        owner[key] = value
    end
    local ok, result = xpcall(function() return body(field) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(result, 0) end
    return result
end
local function oldEconomy()
    local source = os.getenv("ECON_SLICE_OLD")
    expect(type(source) == "string" and #source > 1000, "必须注入ff3bba0真实旧源码全文")
    -- rule()可原地覆盖同source旧槽，不能只截掉尾部新增项；完整恢复槽位和表identity。
    local rules, entries = Modifiers.rules_, {}
    for i, rule in ipairs(rules) do entries[i] = rule end
    local ok, result = xpcall(function()
        local chunk, err = load(source --[[@as string]], "@ff3bba0/EconomySystem.lua", "t", _G)
        expect(chunk ~= nil, "旧源码load失败 " .. tostring(err))
        return assert(chunk)()
    end, trace)
    Modifiers.rules_ = rules
    for i = #rules, 1, -1 do rules[i] = nil end
    for i, rule in ipairs(entries) do rules[i] = rule end
    if not ok then error(result, 0) end
    expect(type(result) == "table" and type(result.processMonth) == "function", "旧源码未返回经济接口")
    expect(result.processMonth ~= Economy.processMonth, "旧/新不是独立真实闭包")
    expect(result.getLastProfile == nil, "注入的不是切片前EconomySystem")
    for i, rule in ipairs(entries) do expect(rules[i] == rule, "重复rule登记没有恢复 " .. i) end
    return result
end
local function faction(id, ids)
    return { id = id, name = "切片" .. id, alive = true, provinces = ids, capitalId = ids[1],
        armySize = 99999, gold = 10000, food = 10000, morale = 70, stability = 50,
        mainUnitId = "light_inf", characters = {}, policies = {} }
end
local function fixture(kind)
    local gs = { factions = { [2] = faction(2, { 9, 3, 9, 700 }), [7] = faction(7, { 42 }),
        [42] = faction(42, {}) }, provinces = {}, playerFactionId = 2, difficulty = 3,
        factionProvinces = { [2] = { 9, 3, 9, 700 }, [7] = { 42 } },
        manpower = {}, relations = {}, wars = {}, armies = {}, battles = {}, modifierReads = {} }
    local function province(id, owner, occupied, troops, terrain)
        gs.provinces[id] = { id = id, ownerId = owner, occupiedBy = occupied, name = "省" .. id,
            garrison = troops, population = 10000, baseGold = id / 11, baseFood = id / 7,
            baseGrowthRate = 0.002, terrain = terrain or "平原", neighbors = {}, morale = 65,
            unitMix = { light_inf = 0.7, archer = 0.3 }, taxSiphon = 0.125 }
    end
    province(9, 2, nil, 101); province(3, 2, 7, 250, "山地")
    province(42, 7, 2, 207, "丘陵"); province(100, 2, nil, 0, "森林")
    province(701, 42, 2, 333); province(800, nil, nil, 90)
    province(900, 2, nil, 25); gs.provinces[900].isOcean = true
    province(901, 2, nil, 30); gs.provinces[901].isWasteland = true
    gs.armies = { { factionId = 7, size = 78 }, { factionId = 2, size = 123,
        unitMix = { heavy_cav = 1 }, morale = 35 }, { factionId = 2, size = 0 } }
    gs.battles = { [500] = { att = { factionId = 2, size = 145 }, def = { factionId = 7, size = 87 } },
        [10] = { att = { factionId = 7, size = 60 }, def = { factionId = 2, size = 79 } } }
    gs.factions[42].alive, gs.factions[7].vassalOf = false, 2
    if kind == "bankrupt" then
        for _, f in pairs(gs.factions) do f.gold, f.food, f.morale = 0, 0, 10 end
        for _, p in pairs(gs.provinces) do p.baseGold, p.baseFood = 0, 0 end
    elseif kind == "supply" then
        gs.provinces[3].garrison, gs.provinces[9].garrison = 20000, 20000
        gs.provinces[3].neighbors, gs.provinces[100].neighbors = { 9, 100 }, { 3 }
        gs.provinces[100].occupiedBy = 7
    elseif kind == "replenish" then
        local f = gs.factions[2]
        f.provinces = { 9, 3, 100 }
        gs.manpower[9], gs.manpower[100] = 600, 600
        -- 用当前真实军账/配置留出余量，不沿用旧版人口→兵力上限假设。
        gs.provinces[9].garrison = 0
        local _, actual = Ledger.snapshot(gs, f)
        local cfg = require("config.GameConfig").Military
        local ratio = cfg.FORCE_LIMIT_POP_RATIO or 0.015
        expect(ratio > 0, "补员夹具需正人口兵力上限系数")
        gs.provinces[9].population = math.ceil((actual * 2 + gs.manpower[9]) / ratio)
        local military = Military --[[@as table]]
        expect(military.forceLimit(gs, f) > actual, "补员夹具没有全国兵力余量")
    elseif kind == "lazy" then
        gs.localFinanceState = { accounts = { ["local:7:100"] = { id = "local:7:100", gold = 37 } },
            appointments = { [9] = { id = 1, provinceId = 9, factionId = 2, actorId = 60001 } } }
        gs.factions[2].characters = { { id = 60001, alive = true, age = 33, factionId = 2, management = 5 } }
    end
    return gs
end
-- 真实函数入口/返回标量轨迹；世界/人物/省份用语义ID，月内优化索引不算玩法参数。
---@param gs table
local function observe(field, owner, key, label, gs, calls)
    ---@type function
    local original = assert(owner[key], "缺业务函数 " .. key)
    field(owner, key, function(...)
        ---@type table
        local args = table.pack(...)
        local semantic = {}
        local recruitBefore = key == "recruit" and copy({ faction = gs.factions[args[2]], province = gs.provinces[args[3]],
            pool = gs.manpower[args[3]] }) or nil
        for i = 1, args.n do
            local v = args[i]
            if v == gs then semantic[i] = "world"
            elseif type(v) == "table" and v.gameState == gs then semantic[i] = "month-index"
            elseif type(v) == "table" and v.id then semantic[i] = { id = v.id }
            else semantic[i] = copy(v) end
        end
        -- sharedIndex是可选执行细节；只比较实际业务对象/数值，不比较是否显式传索引。
        if key == "snapshot" or key == "reconcile" or key == "reduceTroops" then
            semantic[key == "reduceTroops" and 4 or 3] = nil
        end
        calls[#calls + 1] = { name = label .. "." .. key, args = semantic }
        ---@type table
        local result = table.pack(original(...))
        if recruitBefore and result[1] then
            local f, p = gs.factions[args[2]], gs.provinces[args[3]]
            local count = assert(tonumber(result[2]))
            -- recruitCostFor由Logistics.install动态导出，局部收窄，不屏蔽诊断。
            local military = Military --[[@as table]]
            local gold, food = military.recruitCostFor(f, count)
            expect(count > 0 and p.garrison == recruitBefore.province.garrison + count, "真实补员人数未守恒")
            expect(p.population == recruitBefore.province.population - count, "真实补员人口未守恒")
            expect(f.gold == recruitBefore.faction.gold - gold and f.food == recruitBefore.faction.food - food,
                "真实补员费用未扣或重复扣")
            expect(gs.manpower[args[3]] <= (recruitBefore.pool or math.huge) - count, "真实补员兵源未扣")
            local after = { faction = copy(f), province = copy(p), pool = gs.manpower[args[3]] }
            calls[#calls + 1] = { name = "Military.recruit:evidence", provinceId = args[3],
                count = count, before = recruitBefore, after = after }
            print(string.format("[EconomySliceProbe] RECRUIT pid=%s count=%s pool=%s→%s pop=%s→%s gold=%s→%s food=%s→%s",
                tostring(args[3]), tostring(count), tostring(recruitBefore.pool), tostring(after.pool),
                tostring(recruitBefore.province.population), tostring(p.population),
                tostring(recruitBefore.faction.gold), tostring(f.gold), tostring(recruitBefore.faction.food), tostring(f.food)))
        end
        local scalar = {}
        for i = 1, result.n do if type(result[i]) ~= "table" then scalar[i] = result[i] end end
        calls[#calls + 1] = { name = label .. "." .. key .. ":return", values = scalar }
        return table.unpack(result, 1, result.n)
    end)
end
local function profileChecks()
    local p = Economy.getLastProfile()
    expect(type(p) == "table" and type(p.segments) == "table", "缺经济profile/segments")
    expect(type(p.cpuMs) == "number" and p.cpuMs >= 0, "profile CPU非法")
    expect(type(p.calls) == "number" and p.calls > 0, "profile没有原子单位")
    expect(type(p.maxUnitMs) == "number" and p.maxUnitMs >= 0, "profile单元计时非法")
    expect(#p.segments > 1, "只有总计时，没有经济内部分段")
    local totalCalls, incomeCalls, rationCalls = 0.0, 0.0, 0.0
    for _, segment in ipairs(p.segments) do
        expect(type(segment.name) == "string" and segment.cpuMs >= 0
            and segment.calls >= 0 and segment.maxUnitMs >= 0, "profile分段非法")
        totalCalls = totalCalls + segment.calls
        if segment.name:find("income", 1, true) then incomeCalls = incomeCalls + segment.calls end
        if segment.name:find("ration", 1, true) then rationCalls = rationCalls + segment.calls end
    end
    expect(totalCalls == p.calls and incomeCalls > 1 and rationCalls > 1, "收入/口粮未细分或profile计数不守恒")
    local t = Time.getState()
    expect(p.year == t.year and p.month == t.month, "profile不是当前已完成月份")
    local before, first = copy(p), assert(p.segments[1])
    p.cpuMs, first.name, first.cpuMs = -99, "污染副本", -99
    p.segments[#p.segments + 1] = { name = "poison", cpuMs = -99, calls = -99, maxUnitMs = -99 }
    equal(Economy.getLastProfile(), before, "profile嵌套副本泄漏")
end
local function execute(module, kind, sliced, depth)
    return patched(function(field)
        local gs, messages, randoms, calls, months = fixture(kind), {}, {}, {}, {}
        gs.addMessage = function(...) messages[#messages + 1] = copy(table.pack(...)) end
        local rng = math.random
        math.randomseed(20261101)
        field(math, "random", function(...)
            local args, result = table.pack(...), table.pack(rng(...))
            randoms[#randoms + 1] = { args = args, result = result }
            return table.unpack(result, 1, result.n)
        end)
        field(Modifiers, "rules_", { table.unpack(Modifiers.rules_) })
        for _, spec in ipairs({ { module, "Economy", { "getProvinceIncome", "applyRation", "incomeMultiplier" } },
            { Ledger, "Ledger", { "snapshot", "reconcile", "reduceTroops" } },
            { Military, "Military", { "applySupply", "autoReplenish", "recruit" } },
            { AI, "AI", { "avoidSupplyAttrition" } }, { Order, "Order", { "adjust" } },
            { Finance, "Finance", { "beginBatch", "endBatch", "appointment", "governorTaxBonus" } },
            { Building, "Building", { "economicBonus", "effects" } },
            { Profession, "Profession", { "auditBonus" } }, { Commandery, "Commandery", { "junshouTaxBonus" } } }) do
            for _, key in ipairs(spec[3]) do observe(field, spec[1], key, spec[2], gs, calls) end
        end
        for month = 1, 3 do
            Time.restore({ year = month == 1 and -770 or -769, month = month == 1 and 12 or month - 1,
                day = 1, hour = 6, paused = true })
            if month == 2 then gs.provinces[42].occupiedBy = nil end
            if month == 3 then
                gs.provinces[100].occupiedBy = 2
                gs.armies[#gs.armies + 1] = { factionId = 7, size = 71, unitMix = { archer = 1 } }
            end
            if kind == "dynamic" then
                Modifiers.rule({ scope = "faction", key = "prestigeDelta", op = "flat", source = "probe:dynamic",
                    value = function(g, ctx)
                        local f, p = ctx.faction, g.provinces[9]
                        local reading = { month = month, factionId = f.id, gold = f.gold,
                            population = p.population, balance = p.foodBalance, roll = math.random(1, 3) }
                        g.modifierReads[#g.modifierReads + 1] = reading
                        return reading.roll + reading.population / 100000 + reading.gold / 10000
                    end })
                if month == 3 then Modifiers.unrule("probe:dynamic") end
            end
            if depth > 0 then Finance.ensure(gs) end -- 正式外层batch契约；非batch组保留真实lazy首次查询。
            for _ = 1, depth do Finance.beginBatch(gs) end
            local dead, before = copy(gs.factions[42]), copy(gs)
            local stages, finishCount = {}, 0
            local function business() module.processMonth(gs); finishCount = finishCount + 1 end
            if sliced then
                Work.configure(6, 1); Work.start(group .. "/" .. month, business)
                local pumps, previous = 0, 0
                while Work.getStatus().status == "running" do
                    Work.pump(); pumps = pumps + 1
                    local status = Work.getStatus()
                    expect(status.status ~= "failed", tostring(status.error))
                    expect(status.units - previous <= 1, "maxUnits=1却跨过多个原子步骤")
                    previous = status.units
                    stages[status.stage] = true
                    expect(pumps < 20000, "切片未收敛")
                    expect((gs._financeBatchDepth or 0) == depth, "切片泄漏/提前结束外层财政batch")
                end
                local status = Work.getStatus()
                expect(status.status == "finished" and status.units > 1 and status.slices > 1, "未真实逐单位切片")
                local incomeYield, rationYield = false, false
                for stage in pairs(stages) do
                    incomeYield = incomeYield or stage:find("income", 1, true) ~= nil
                    rationYield = rationYield or stage:find("ration", 1, true) ~= nil
                end
                expect(incomeYield and rationYield, "未在收入/口粮两个逐省循环实际让出")
                local frozen = copy({ world = gs, messages = messages, randoms = randoms, calls = calls, status = status })
                for _ = 1, 3 do Work.pump() end
                equal({ world = copy(gs), messages = messages, randoms = randoms, calls = calls, status = Work.getStatus() },
                    frozen, "完成后pump重复业务/随机/消息")
                Work.release(); Work.configure(6, 32)
            else business() end
            expect(finishCount == 1, "processMonth没有恰好完成一次")
            expect((gs._financeBatchDepth or 0) == depth, "同步调用改变外层batch深度")
            if module == Economy then profileChecks() end
            equal(gs.factions[42], dead, "死国被经济结算")
            for _, f in pairs(gs.factions) do
                if f.alive ~= false then
                    local _, actual = Ledger.snapshot(gs, f)
                    expect(f.armySize == actual, "真实月末军账不守恒 " .. f.id)
                end
            end
            if month == 1 and kind == "bankrupt" then
                expect(#messages > 0 and gs.factions[2].morale < before.factions[2].morale, "未真正覆盖破产/哗变消息")
            elseif month == 1 and kind == "supply" then
                expect(gs.provinces[9].garrison < before.provinces[9].garrison, "未真正触发玩家补给损耗")
            elseif month == 1 and kind == "replenish" then
                local evidence = false
                for _, call in ipairs(calls) do
                    if call.name == "Military.recruit:evidence" and call.provinceId == 9 and call.count > 0 then
                        evidence = true
                        expect(call.after.pool < call.before.pool and call.after.province.population < call.before.province.population,
                            "补员事务未实际扣兵源/人口")
                    end
                end
                expect(evidence and gs.provinces[9].garrison > 0, "未实际进入首都补员事务")
                -- 月末兵源有后续恢复/人口有口粮处理，净变化不能替代recruit当时的扣减证据。
            end
            for i = depth, 1, -1 do expect(Finance.endBatch(gs) == (i == 1), "嵌套batch结束配对错误") end
            expect((gs._financeBatchDepth or 0) == 0, "外层batch未守恒")
            months[month] = copy({ world = gs, messages = messages, randoms = randoms, calls = calls })
        end
        if kind == "dynamic" then expect(#randoms > 0 and #gs.modifierReads > 0, "动态规则/随机轨迹空跑") end
        expect(gs.localFinanceState ~= nil and gs.commanderyState ~= nil, "真实财政/郡州lazy查询未执行")
        return months
    end)
end
local function run()
    expect(not Work.isBusy(), "必须使用独立专项入口，不接正在运行的玩家局")
    local old = oldEconomy()
    for _, kind in ipairs({ "normal", "bankrupt", "supply", "replenish", "lazy", "dynamic" }) do
        for _, depth in ipairs({ 0, 2 }) do
            groups = groups + 1; group = kind .. "/batch=" .. depth
            print("[EconomySliceProbe] GROUP " .. group)
            local legacy = execute(old, kind, false, depth)
            local synchronous = execute(Economy, kind, false, depth)
            local sliced = execute(Economy, kind, true, depth)
            equal(synchronous, legacy, "当前同步≠ff3bba0旧源码（全部世界/消息/随机/业务轨迹）")
            equal(sliced, synchronous, "逐单位切片≠当前同步（全部世界/消息/随机/业务轨迹）")
            print("[EconomySliceProbe] PASS " .. group)
        end
    end
end
function Start()
    local savedTime = Time.getState()
    local ok, err = xpcall(run, trace)
    if not Work.isBusy() then Time.restore(savedTime); Work.configure(6, 32) end
    if not ok then print("[EconomySliceProbe] FAIL " .. group .. " " .. tostring(err)); error(err, 0) end
    print(string.format("[EconomySliceProbe] ALL PASS %d组 %d断言；仅逻辑等价，不是手机性能验收", groups, checks))
    engine:Exit()
end
