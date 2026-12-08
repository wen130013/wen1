-- 局部月结减负专项；沿用制作清单0.11 Unciv/timeslicing的一致输入方法。
-- 独立入口，不写存档、不测性能。必须注入427def4完整源码（shell末尾换行可省）：
-- MONTH_COST_OLD_ECONOMY / MONTH_COST_OLD_TECH / MONTH_COST_OLD_MODIFIERS。
-- 三路只替换这几个模块，其余依赖是当前真实实现，不冒称整个旧版本世界。
local Economy = require("systems.EconomySystem")
local Tech = require("systems.TechSystem")
local Mod = require("systems.Modifiers")
local Defs = require("data.Techs")
local Building = require("systems.BuildingSystem")
local Catalog = require("data.Buildings")
local Finance = require("systems.LocalFinance")
local Commandery = require("systems.CommanderySystem")
local Profession = require("systems.ProfessionSystem")
local Work = require("core.MonthWork")
local Time = require("core.TimeSystem")
-- 三路进入前预热processMonth的真实惰性模块及它们的rule注册副作用；
-- 不然首条旧路径第一次require军事/兵种，后两条输入rules已经不同。
local Military = require("systems.MilitarySystem")
local Units = require("data.Units")
local AI = require("ai.AIManager")
local Order = require("systems.ProvinceOrderSystem")
local checks, groups = 0, 0
local group = "bootstrap"
local function expect(ok, message)
    checks = checks + 1
    assert(ok, "[MonthCostProbe] " .. group .. " #" .. checks .. " " .. message)
end
local function copy(v, memo)
    if type(v) == "function" then return nil end
    if type(v) ~= "table" then return v end
    memo = memo or {}; if memo[v] then return memo[v] end
    local out = {}; memo[v] = out
    for k, x in pairs(v) do if type(x) ~= "function" then out[k] = copy(x, memo) end end
    return out
end
local function diff(a, b, path)
    path = path or "$"
    if type(a) ~= type(b) then return path .. " type" end
    if type(a) ~= "table" then return a ~= b and (path .. " " .. tostring(a) .. "/" .. tostring(b)) or nil end
    for k, v in pairs(a) do local d = diff(v, b[k], path .. "." .. tostring(k)); if d then return d end end
    for k in pairs(b) do if a[k] == nil then return path .. " extra " .. tostring(k) end end
end
local function equal(a, b, message) local d = diff(a, b); expect(not d, message .. (d or "")) end
local function trace(e) return debug.traceback(tostring(e), 2) end
local function patched(fn)
    local undo = {}
    local function set(t, k, v)
        local old = t[k]; undo[#undo + 1] = function() t[k] = old end; t[k] = v
    end
    local ok, result = xpcall(function() return fn(set) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(result, 0) end
    return result
end
local function baseline(variable, bytes, hash)
    local source = assert(os.getenv(variable), "必须注入427def4源码 " .. variable):gsub("\n+$", "")
    local h = 2166136261
    for i = 1, #source do h = ((h ~ source:byte(i)) * 16777619) & 0xffffffff end
    expect(#source == bytes and h == hash, "不是427def4完整源码 " .. variable)
    return assert(load(source, "@427def4/" .. variable, "t", _G))()
end
local function sliced(fn)
    Work.configure(100000, 1); Work.start(group, fn)
    local seen, n = {}, 0
    while Work.getStatus().status == "running" do
        Work.pump(); n = n + 1
        local s = Work.getStatus()
        expect(s.status ~= "failed", tostring(s.error))
        seen[s.stage] = (seen[s.stage] or 0) + 1
        expect(n < 10000, "切片未收敛")
    end
    expect(Work.getStatus().status == "finished" and n > 1, "未实际切片")
    local status = copy(Work.getStatus())
    Work.pump(); equal(Work.getStatus(), status, "完成后pump重做")
    Work.release(); Work.configure(6, 256)
    return seen
end
local function rulesSnapshot()
    local out = {}
    for i, r in ipairs(Mod.rules_) do
        out[i] = { scope = r.scope, key = r.key, source = r.source, op = r.op,
            done = r.value, values = {} }
        -- 不比较旧每次新建的函数identity，比较顺序、内容和不同上下文求值。
        out[i].done = nil
        if type(r.source) == "string" and r.source:find("^tech:") then
            for _, owned in ipairs({ false, true }) do
                local f = { techs = {} }
                if owned then for _, d in ipairs(Defs.all()) do f.techs[d.id] = true end end
                local value = type(r.value) == "function" and r.value({}, { faction = f }) or r.value
                out[i].values[#out[i].values + 1] = value
            end
        elseif type(r.value) ~= "function" then
            out[i].values[1] = r.value
        end
    end
    return out
end
local function world()
    local gs = { factions = {}, provinces = {}, factionProvinces = {}, armies = {}, battles = {},
        relations = {}, wars = {}, manpower = {}, playerFactionId = 1, difficulty = 2 }
    for id = 1, 3 do
        gs.factions[id] = { id = id, name = "国" .. id, alive = id ~= 3, gold = 500, food = 100,
            stability = 30, morale = 100, armySize = 0, prestige = 0, provinces = { id },
            characters = {}, policies = {}, techs = {}, mainUnitId = "light_inf" }
        gs.factionProvinces[id] = { id }
        gs.provinces[id] = { id = id, name = "省" .. id, ownerId = id, terrain = "平原", population = 10000,
            baseFood = 2 + id * 6, baseGold = id, garrison = 0, morale = 100, neighbors = {}, mood = 70 }
        local state = Building.get(gs, id)
        for _, d in ipairs(Catalog.list) do
            state.buildings[d.id] = { active = true, condition = 70, level = 1 }
        end
    end
    return gs
end
local function modifiers(old)
    group = "modifier-value-order"; groups = groups + 1
    for _, method in ipairs({ "breakdown", "applyFloat", "apply" }) do
        local function execute(module)
            return patched(function(set)
                local calls = {}
                set(module, "rules_", {}); set(module, "range_", {})
                local function rule(source, op, value)
                    module.rule { key = "goldIncome", source = source, op = op, value = value }
                end
                rule("a", "flat", function(gs, ctx)
                    calls[#calls + 1] = { "a", gs.marker, ctx.n }
                    ctx.n = ctx.n + 1
                    module.rules_[2].value = 0.25
                    rule("late", "scale", function() calls[#calls + 1] = { "late" }; return 0.75 end)
                    return "3.5"
                end)
                rule("b", "mul", 0.1)
                rule("c", "scale", function(_, ctx) calls[#calls + 1] = { "c", ctx.n }; return 1.2 end)
                rule("err", "flat", function() calls[#calls + 1] = { "err" }; error("expected-probe-error", 0) end)
                rule("range", "flat", function()
                    calls[#calls + 1] = { "range" }; module.setRange("faction", "goldIncome", 0, 17.7); return 0
                end)
                local ctx = { gameState = { marker = "world" }, n = 0 }
                local value = module[method](20.1, "faction", "goldIncome", ctx)
                return { value = value, calls = calls, ctx = ctx }
            end)
        end
        equal(execute(Mod), execute(old), method .. "数值/动态回调/错误回退/追加规则次序")
    end
    patched(function(set)
        set(Mod, "rules_", {}); set(Mod, "range_", {})
        Mod.rule { scope = "faction", key = "goldIncome", source = "probe", op = "mul", value = 0.1 }
        local b = Mod.breakdown(11, "faction", "goldIncome")
        expect(Mod.applyFloat(11, "faction", "goldIncome") == b.value, "明细与数值不一致")
        expect(Mod.apply(11, "faction", "goldIncome") == math.floor(b.value), "整数出口不是floor")
        set(Mod, "breakdown", function() error("数值出口不应创建明细表") end)
        expect(Mod.applyFloat(11, "faction", "goldIncome") == b.value, "数值出口仍依赖明细")
    end)
end
local function registration(old)
    group = "registration-reset-order"; groups = groups + 1
    local function execute(module, slicing)
        return patched(function(set)
            set(Mod, "rules_", {}); set(Mod, "range_", {})
            local snapshots, rules = {}, 0
            local original = Mod.rule
            set(Mod, "rule", function(d) rules = rules + 1; return original(d) end)
            local function ensure()
                if slicing then
                    sliced(function() module.ensureRegistered() end)
                else module.ensureRegistered() end
                snapshots[#snapshots + 1] = rulesSnapshot()
                local f = { techs = {}, order = {} }
                local value = Mod.applyFloat(10, "faction", "goldIncome", { faction = f })
                snapshots[#snapshots + 1] = { value = value, callbackOrder = f.order }
            end
            Mod.rule { scope = "faction", key = "goldIncome", source = "nontech:before", op = "scale",
                value = function(_, ctx)
                    ctx.faction.order[#ctx.faction.order + 1] = "before"
                    ctx.faction.techs[Defs.list_[1].id] = false
                    return 1.1
                end }
            ensure(); local count = rules; ensure()
            if module == Tech then expect(rules == count, "无变化仍重注册科技") end
            Mod.rule { scope = "faction", key = "goldIncome", source = "nontech:after", op = "scale",
                value = function(_, ctx)
                    ctx.faction.order[#ctx.faction.order + 1] = "after"
                    ctx.faction.techs[Defs.list_[1].id] = true
                    return 1.2
                end }; ensure()
            expect(Mod.rules_[1].source == "nontech:before" and Mod.rules_[2].source == "nontech:after", "nontech顺序被改")
            -- 原地删、改value/source、换表、重复/伪造科技前缀；必须恢复旧版结果。
            table.remove(Mod.rules_, #Mod.rules_); ensure()
            Mod.rules_[#Mod.rules_].value = function() return 999 end; ensure()
            Mod.rules_[#Mod.rules_].source = "nontech:renamed"; ensure()
            Mod.rules_ = { table.unpack(Mod.rules_) }; ensure()
            table.insert(Mod.rules_, 1, { scope = "faction", key = "goldIncome", op = "flat", value = 99, source = "tech:forged" }); ensure()
            Mod.clear(); ensure()
            -- 定义原位修改（effect内容、删/添、顺序、id）；还原是finally，非写生产定义。
            local a = Defs.list_[1]
            set(a.effects[1], "value", 0.543); ensure()
            set(a.effects[1], "op", "scale"); ensure()
            set(a.effects[1], "key", "foodIncome"); ensure()
            set(a, "effects", {}); ensure()
            set(a, "id", "probe_changed_id"); ensure()
            set(Defs, "list_", { Defs.list_[2], a }); ensure()
            return snapshots
        end)
    end
    local legacy = execute(old, false)
    equal(execute(Tech, false), legacy, "注册内容/原位置/直接编辑/定义变更≠旧版")
    equal(execute(Tech, true), legacy, "注册切片≠旧同步")
end
local function months(oldEconomy, oldTech)
    group = "month-old-sync-slice"; groups = groups + 1
    local initialRules = rulesSnapshot()
    local function execute(economy, tech, slicing)
        return patched(function(set)
            set(Mod, "rules_", { table.unpack(Mod.rules_) }); set(Mod, "range_", {})
            equal(rulesSnapshot(), initialRules, "三路开跑前管道输入不同")
            local gs, events, randoms, snapshots = world(), {}, {}, {}
            gs.addMessage = function(...) events[#events + 1] = copy(table.pack(...)) end
            gs.factions[1].research = { id = "barter", monthsLeft = 1, total = 4, fractionProgress = 0.9 }
            gs.factions[2].research = { id = "barter", monthsLeft = 1, total = 4, fractionProgress = 0.9 }
            local rng = math.random
            math.randomseed(20261101)
            set(math, "random", function(...)
                local result = table.pack(rng(...)); randoms[#randoms + 1] = { args = table.pack(...), result = result }
                return table.unpack(result, 1, result.n)
            end)
            for month = 1, 3 do
                Time.restore { year = -770, month = month, day = 1, hour = 0, paused = true }
                if month == 2 then gs.provinces[2].occupiedBy = 1; Mod.clear() end
                if month == 3 then Mod.rules_ = {} end
                local function business() economy.processMonth(gs); tech.monthlyTick(gs) end
                if slicing then
                    local stages = sliced(business)
                    expect(stages["tech.faction.complete"], "科技逐国未让出")
                    if month == 1 then
                        expect(stages["tech.candidate.filter"] and stages["tech.score.candidate"], "候选/完整评分未真实让出")
                        expect((stages["tech.candidate.filter"] or 0) <= math.floor(#Defs.list_ / 16) + 1,
                            "候选筛选未按16项采样+尾部兜底")
                        expect((stages["tech.candidate.index"] or 0) <= math.floor(#Defs.list_ / 16) + 1,
                            "候选索引未按16项采样+尾部兜底")
                    end
                else business() end
                if month == 1 then
                    expect(gs.factions[1].techs.barter and gs.factions[1].research == nil, "玩家完工后不应自动开题")
                    expect(gs.factions[2].techs.barter and gs.factions[2].research ~= nil, "AI同月完工未开下一题")
                end
                expect(gs.factions[3].techs.barter == nil, "死国被推进")
                snapshots[month] = copy { world = gs, events = events, randoms = randoms, rules = rulesSnapshot() }
            end
            expect(#randoms > 0, "随机轨迹空跑")
            return snapshots
        end)
    end
    local old = execute(oldEconomy, oldTech, false)
    equal(execute(Economy, Tech, false), old, "新同步≠427def4完整局部月结/数组/随机")
    equal(execute(Economy, Tech, true), old, "新切片≠427def4完整局部月结/数组/随机")
end
local function ration(old)
    group = "ration-effects-lifetime"; groups = groups + 1
    for _, wasteland in ipairs({ false, true }) do
        local function execute(module)
            return patched(function(set)
                local gs, count = world(), 0
                local p = gs.provinces[1]; p.isWasteland = wasteland
                local original = Building.effects
                set(Building, "effects", function(...) count = count + 1; return original(...) end)
                -- 真实收入查询的巡查回调之后改建筑，检查没有跨该回调复用早期effects。
                set(Profession, "auditBonus", function()
                    for _, b in pairs(Building.get(gs, p.id).buildings) do b.condition = (b.condition or 100) * 0.5 end
                    return 0.1
                end)
                module.applyRation(gs, p, "春", 1.1)
                local first = copy(p)
                for _, b in pairs(Building.get(gs, p.id).buildings) do b.condition = 0 end
                module.applyRation(gs, p, "夏", 1.1)
                return { first = first, final = copy(p), count = count }
            end)
        end
        local a, b = execute(old), execute(Economy)
        equal(a.first, b.first, "口粮首步≠旧实现"); equal(a.final, b.final, "跨调用建筑失效未生效")
        expect(a.count - b.count == 2, "每原子步骤应少一次effects（无跨收入回调缓存）")
    end
end
local function candidates(old)
    group = "candidate-index-definition-changes"; groups = groups + 1
    local function execute(module, slicing, wrapped)
        return patched(function(set)
            local list = {
                { id = "root", name = "root", cost = 1, months = 1, effects = { { key = "goldIncome", value = 0.1, op = "mul" } } },
                { id = "child", name = "child", cost = 5, months = 1, effects = { { key = "foodIncome", value = 0.2, op = "mul" } } },
                { id = "future", name = "future", cost = 999, months = 1, effects = {} },
                { id = "child", name = "duplicate", cost = 1, months = 3, effects = { { key = "goldIncome", value = 0.8, op = "mul" } } },
            }
            set(Defs, "list_", list); set(Defs, "PREREQ", { child = "root", future = "child" })
            set(Mod, "rules_", {}); set(Mod, "range_", {})
            local gets, randoms, snapshots = {}, {}, {}
            if wrapped then
                local get = Defs.get
                set(Defs, "get", function(id) gets[#gets + 1] = id; return get(id) end)
            end
            local rng = math.random; math.randomseed(20261101)
            set(math, "random", function(...)
                local r = table.pack(rng(...)); randoms[#randoms + 1] = { args = table.pack(...), result = r }
                return table.unpack(r, 1, r.n)
            end)
            local gs = { playerFactionId = 1, factions = { [2] = { id = 2, name = "AI", alive = true,
                gold = 30, food = 0, stability = 10, techs = {},
                research = { id = "root", monthsLeft = 1, fractionProgress = 0, total = 1 } } } }
            for m = 1, 3 do
                if m == 2 then list[2].cost, list[2].months = 29, 2; Defs.PREREQ.future = "root" end
                if m == 3 then list[3].cost = 0; list[1], list[3] = list[3], list[1] end
                if slicing then
                    local stages = sliced(function() module.monthlyTick(gs) end)
                    if m == 1 then
                        expect(stages["tech.candidate.filter"] == 1 and stages["tech.score.candidate"],
                            "不足16项候选仍须尾部让出，完整评分点保留")
                        if not wrapped then expect(stages["tech.candidate.index"] == 1, "不足16项索引缺尾部检查") end
                    end
                else module.monthlyTick(gs) end
                snapshots[m] = copy { world = gs, gets = wrapped and gets or nil, randoms = randoms, rules = rulesSnapshot() }
            end
            expect(gs.factions[2].techs.root and snapshots[1].world.factions[2].research, "候选重复ID/完工开题空跑")
            return snapshots
        end)
    end
    for _, wrapped in ipairs({ false, true }) do
        local legacy = execute(old, false, wrapped)
        equal(execute(Tech, false, wrapped), legacy, "候选索引/自定义get/定义与前置变更同步≠旧版")
        equal(execute(Tech, true, wrapped), legacy, "候选索引切片≠旧版")
    end
end
local function run()
    expect(not Work.isBusy(), "只能独立专项入口运行")
    local oldMod = baseline("MONTH_COST_OLD_MODIFIERS", 10027, 2208502287)
    local oldTech = baseline("MONTH_COST_OLD_TECH", 12026, 528256606)
    -- 旧经济加载时登记4条规则，完整保留槽identity/顺序，不能影响后续三路输入。
    local oldEconomy = patched(function(set)
        set(Mod, "rules_", { table.unpack(Mod.rules_) })
        return baseline("MONTH_COST_OLD_ECONOMY", 51207, 3931247023)
    end)
    modifiers(oldMod); registration(oldTech); ration(oldEconomy); months(oldEconomy, oldTech); candidates(oldTech)
    local p = Tech.getLastProfile(); expect(p.cpuMs >= 0 and p.candidateMs >= 0, "科技clock计时缺失")
    local saved = copy(p); p.cpuMs = -1; equal(Tech.getLastProfile(), saved, "科技profile副本泄漏")
end
function Start()
    local saved = Time.getState()
    local ok, err = xpcall(run, trace)
    if not Work.isBusy() then Time.restore(saved); Work.configure(6, 256) end
    if not ok then print("[MonthCostProbe] FAIL " .. tostring(err)); error(err, 0) end
    print(string.format("[MonthCostProbe] ALL PASS %d组 %d断言；不代表手机性能验收", groups, checks))
    engine:Exit()
end
