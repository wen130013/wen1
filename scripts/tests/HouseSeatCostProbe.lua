-- 家族领地聚合专项，独立入口；沿用制作清单0.11 Unciv短生命周期查询设计。
-- 必须注入2b784ba全文，不用手摘oracle/当前实现冒充旧版：
-- HOUSE_SEAT_OLD_FAMILY="$(git show 2b784ba:scripts/systems/FamilySystem.lua)"
-- 独立夹具world/random表示数据形状，不加载真实地图，不声称全局月结/手机性能验收。
-- 旧/当前同步/逐安全单位切片共用当前依赖；完整夹具/数组/公开回调/随机原序比较。
-- 不加载main、不写玩家槽，不关闭失败锁；由主流程官方构建后串行运行。
local Family = require("systems.FamilySystem")
local Work = require("core.MonthWork")
local checks, groups = 0, 0
local group = "bootstrap"
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, message)
    checks = checks + 1
    assert(ok, "[HouseSeatCostProbe] " .. group .. " #" .. checks .. " " .. message)
end
-- raw快照不消费被测元表getter/__pairs；比较全部原始字段（仅排函数），不排序结果数组。
local function copy(v, memo)
    if type(v) == "function" then return nil end
    if type(v) ~= "table" then return v end
    memo = memo or {}
    if memo[v] then return memo[v] end
    local out = {}; memo[v] = out
    for k, x in next, v do if type(x) ~= "function" then out[k] = copy(x, memo) end end
    return out
end
local function diff(a, b, path)
    path = path or "$"
    if type(a) ~= type(b) then return path .. " type" end
    if type(a) ~= "table" then return a ~= b and (path .. " " .. tostring(a) .. "/" .. tostring(b)) or nil end
    for k, v in next, a do
        local d = diff(v, b[k], path .. "[" .. tostring(k) .. "]")
        if d then return d end
    end
    for k in next, b do if a[k] == nil then return path .. " extra[" .. tostring(k) .. "]" end end
end
local function equal(a, b, text) local d = diff(a, b); expect(not d, text .. (d or "")) end
local function patched(fn)
    local undo = {}
    local function set(owner, key, value)
        local previous = owner[key]
        undo[#undo + 1] = function() owner[key] = previous end
        owner[key] = value
    end
    local ok, value = xpcall(function() return fn(set) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(value, 0) end
    return value
end
local function baseline()
    local source = assert(os.getenv("HOUSE_SEAT_OLD_FAMILY"), "必须提供2b784ba完整Family源码")
    source = source:gsub("\n+$", "")
    local hash = 2166136261
    for i = 1, #source do hash = ((hash ~ source:byte(i)) * 16777619) & 0xffffffff end
    expect(#source == 29573 and hash == 2032110578, "不是2b784ba全文（仅允许shell去末尾换行）")
    local old = assert(load(source, "@2b784ba/FamilySystem.lua", "t", _G))()
    expect(old.people ~= Family.people and old.houseSeatTotals ~= Family.houseSeatTotals, "旧/新闭包不独立")
    return old
end
local function person(id, fid, hid) return { id = id, factionId = fid, houseId = hid, alive = true } end
local function fixture(kind)
    local gs = { factions = {}, familyState = { houses = {}, deceased = {} } }
    local n = kind == "world" and 100 or kind == "random" and 37 or 3
    local count = kind == "world" and 8 or kind == "random" and 23 or 130
    local randoms = {}
    math.randomseed(20261101)
    for fid = 1, n do
        local f = { id = fid, characters = {}, consorts = {} }; gs.factions[fid] = f
        for i = 1, count do
            local hid = "h:" .. fid .. ":" .. (i % 13)
            gs.familyState.houses[hid] = { id = hid, seatId = i % 9 ~= 0 and i or nil }
            local c = person(fid * 10000 + i, fid, hid)
            if kind == "random" then
                local a, b, d = math.random(1, 9), math.random(1, n), math.random(1, 15)
                randoms[#randoms + 1] = { a, b, d }
                c.alive = a ~= 1; c.factionId = b
                if d == 1 then c.id = nil elseif d == 2 then c.id = 9 end
                if d == 3 then c.houseId = nil end
            end
            local list = i % 3 == 0 and f.consorts or f.characters
            list[#list + 1] = c
        end
    end
    return gs, randoms
end
local function workRun(fn, shouldYield)
    Work.configure(100000, 1)
    Work.start(group, fn)
    local pumps, stages = 0, {}
    while Work.getStatus().status == "running" do
        Work.pump(); pumps = pumps + 1
        local status = Work.getStatus()
        expect(status.status ~= "failed", tostring(status.error))
        if status.status == "running" then
            expect(status.stage == "economy.family.house-seat", "非本查询内部点让出")
            stages[#stages + 1] = status.stage
        end
        expect(pumps < 10000, "切片不收敛")
    end
    expect(Work.getStatus().status == "finished", "未完整完成")
    if shouldYield ~= nil then expect((pumps > 1) == shouldYield, "真实yield与预期不符") end
    local status = copy(Work.getStatus())
    Work.pump(); equal(Work.getStatus(), status, "完成后pump重做")
    Work.release(); Work.configure(6, 256)
    return #stages
end
local function compare(old, name, make, setup, mutate, yieldExpected)
    group = name; groups = groups + 1
    local function execute(module, slicing)
        return patched(function(set)
            local gs, randoms = make()
            local calls, results, snapshots = {}, {}, {}
            set(module, "HOUSE_SEAT_PRESTIGE", 1); set(module, "HOUSE_SEAT_RECRUIT", 0.03)
            if setup then setup(module, gs, calls, set) end
            local function business()
                for step = 1, 4 do
                    if mutate then mutate(gs, module, step, calls) end
                    for _, fid in ipairs({ 1, 2, 100 }) do
                        local p, r = module.houseSeatTotals(gs, fid)
                        results[#results + 1] = { p, r }
                    end
                    snapshots[#snapshots + 1] = copy(gs)
                end
            end
            if slicing then workRun(business, yieldExpected) else business() end
            -- 公开people输出契约单独验证，不作为快路径入口包装。
            local sorted = module.people(gs)
            local ids = {}
            for _, c in ipairs(sorted) do ids[#ids + 1] = c.id end
            for i = 2, #ids do expect(ids[i - 1] < ids[i], "公开people不再按ID严格排序/去重") end
            return copy { world = gs, results = results, snapshots = snapshots, calls = calls,
                randoms = randoms, sortedIds = ids }
        end)
    end
    local legacy = execute(old, false)
    equal(execute(Family, false), legacy, "当前同步≠2b784ba完整结果/世界/副作用/数组原序")
    equal(execute(Family, true), legacy, "逐单位切片≠2b784ba完整结果/世界/副作用/数组原序")
    print("[HouseSeatCostProbe] PASS " .. name)
end
local function edgeFixture()
    local gs = fixture("small")
    gs.factions = {
        [1] = { characters = {
            person(8, 2, "foreign-first"),
            { id = 9, alive = false, factionId = 1, houseId = "dead" },
            person(9, 1, "live"), person(9, 1, "duplicate"),
            { factionId = 1, houseId = "no-id", alive = true },
            person(10, 1, nil), person(11, 1, "missing"), person(12, 1, "no-seat"),
        }, consorts = { person(8, 1, "shadowed"), person(13, 1, "consort") } },
        [2] = { characters = { [1] = person(20, 2, "h2"), [3] = person(21, 1, "past-hole") },
            consorts = { person(22, 2, "h2"), person(14, 1, "shared") } },
    }
    gs.familyState.houses = {}
    for _, id in ipairs({ "foreign-first", "dead", "live", "duplicate", "no-id", "shadowed", "consort", "past-hole", "h2", "shared" }) do
        gs.familyState.houses[id] = { seatId = 1 }
    end
    gs.familyState.houses["no-seat"] = {}
    return gs, {}
end
local function semanticEdges(old)
    compare(old, "duplicates-dead-missing-sparse", edgeFixture, nil, nil, true)
    local gs = edgeFixture()
    local p, r = Family.houseSeatTotals(gs, 1)
    expect(p == 3 and r == 0.09, "死亡不占ID/首活人/缺ID/characters优先/稀疏ipairs/跨表成员错误")
    local members = Family.people(gs)
    local ids = {}
    for _, c in ipairs(members) do ids[#ids + 1] = c.id end
    -- 8、活9、10、11、12、13、14、20、22；缺ID/重复8和9/洞后21不进入people。
    equal(ids, { 8, 9, 10, 11, 12, 13, 14, 20, 22 }, "边界people完整有序ID错误")
    compare(old, "between-calls-mutation-public-constants", function() return fixture("small") end, nil,
        function(g, module, step)
            if step == 2 then
                g.factions[1].characters[1].alive = false
                g.familyState.houses[g.factions[2].characters[1].houseId].seatId = nil
                module.HOUSE_SEAT_PRESTIGE, module.HOUSE_SEAT_RECRUIT = 2.5, 0.125
            elseif step == 3 then
                g.factions[1].characters = { person(1, 2, "new") }
                g.factions[2].consorts[#g.factions[2].consorts + 1] = person(1, 1, "other")
                g.familyState.houses = { new = { seatId = 0 }, other = { seatId = 5 } }
            elseif step == 4 then
                g.familyState = { houses = { fresh = { seatId = 99 } } }
                g.factions = { [1] = { characters = { person(1, 1, "fresh") } } }
            end
        end, true)
    local g = fixture("small")
    local a, b = Family.houseSeatTotals(g, 1)
    expect(a == 10 and b == 0.3, "13家上限不是10")
    compare(old, "no-state", function() return { factions = {} }, {} end, nil, nil, false)
    compare(old, "no-houses", function() return { familyState = {}, factions = {} }, {} end, nil, nil, false)
end
local function replacements(old)
    local function setup(mode)
        return function(module, gs, calls, set)
            local original = module.people
            set(module, "people", function(g, includeDead)
                expect(g == gs and includeDead == nil, "people公开参数被改")
                calls[#calls + 1] = { mode, #calls + 1 }
                g.queryCount = (g.queryCount or 0) + 1
                module.HOUSE_SEAT_PRESTIGE = g.queryCount / 2
                module.HOUSE_SEAT_RECRUIT = g.queryCount / 100
                if mode == "wrapped" then return original(g, includeDead) end
                -- 自定义公开people可重复/含死者/无ID；旧houseSeatTotals不再按ID去重它。
                return { { id = 2, factionId = 1, houseId = "h:1:1", alive = false },
                    { factionId = 1, houseId = "h:1:2" },
                    { id = 2, factionId = 1, houseId = "h:1:3" } }
            end)
        end
    end
    -- replacement故意不排序，compare的公开排序断言不适用；独立完整三路消费检查。
    compare(old, "public-people-wrapper", function() return fixture("small") end, setup("wrapped"), nil, false)
    group = "public-people-replacement"; groups = groups + 1
    local function execute(module, slicing)
        return patched(function(set)
            local gs = fixture("small"); local calls, results = {}, {}
            set(module, "HOUSE_SEAT_PRESTIGE", 1); set(module, "HOUSE_SEAT_RECRUIT", 0.03)
            setup("replacement")(module, gs, calls, set)
            local function business()
                for _ = 1, 3 do results[#results + 1] = table.pack(module.houseSeatTotals(gs, 1)) end
            end
            if slicing then workRun(business, false) else business() end
            return copy { gs = gs, calls = calls, results = results }
        end)
    end
    local legacy = execute(old, false)
    equal(execute(Family, false), legacy, "替换people同步副作用/无ID结果不等")
    equal(execute(Family, true), legacy, "替换people内新增yield/结果不等")
end
local function metatables(old)
    for _, target in ipairs({ "world", "state", "houses", "house", "factions", "faction", "list", "person" }) do
        local function make()
            local gs = fixture("small")
            gs.factions = { [1] = { characters = { person(90, 1, "a"), person(2, 1, "b") }, consorts = {} } }
            gs.familyState.houses = { a = { seatId = 1 }, b = { seatId = 2 } }
            return gs, {}
        end
        local yieldExpected = false
        if target == "house" then yieldExpected = true end
        compare(old, "metatable-dynamic-" .. target, make, function(module, gs, calls, set)
            if target == "house" then
                local totals = module.houseSeatTotals
                set(module, "houseSeatTotals", function(g, fid)
                    local units = Work.isBusy() and Work.getStatus().units or 0
                    local p, r = totals(g, fid)
                    -- 仅fid1实际读取元表house a；必须原子fallback。fid2/100不读它，可安全尾yield。
                    if fid == 1 and Work.isBusy() then
                        expect(Work.getStatus().units == units, "相关house元表公开查询中增加内部yield")
                    end
                    return p, r
                end)
            end
            local f = gs.factions[1]
            local objects = { world = gs, state = gs.familyState, houses = gs.familyState.houses,
                house = gs.familyState.houses.a, factions = gs.factions, faction = f,
                list = f.characters, person = f.characters[1] }
            local object = objects[target]
            local storage = {}
            for k, v in next, object do storage[k] = v; object[k] = nil end
            -- 动态getter会改变世界；house查询必须在people排序之后，不能按原扫描顺序提前读。
            setmetatable(object, {
                __index = function(_, key)
                    calls[#calls + 1] = { target, tostring(key) }
                    local count = (rawget(gs, "readCount") or 0) + 1
                    rawset(gs, "readCount", count)
                    if target == "person" and key == "houseId" then
                        return count % 2 == 0 and "a" or "b"
                    end
                    return storage[key]
                end,
                __pairs = function()
                    calls[#calls + 1] = { target, "pairs" }
                    return next, storage, nil
                end,
                __metatable = "protected-query-data",
            })
        end, nil, yieldExpected)
    end
end
local function profileChecks()
    group = "profile-disabled-copy-reset-wait"; groups = groups + 1
    local gs = fixture("small")
    Family.endProfile()
    patched(function(set)
        local reads = 0
        set(Work, "clock", function() reads = reads + 1; return reads / 1000 end)
        Family.houseSeatTotals(gs, 1)
        expect(reads == 0, "关闭profile仍读时钟")
        Family.beginProfile()
        Family.houseSeatTotals(gs, 1)
        local stats = Family.getProfile()
        expect(reads == 4 and stats.calls == 1 and stats.fastCalls == 1 and stats.fallbackCalls == 0,
            "profile调用/路径/采样次数不符")
        expect(stats.peopleVisited == 390 and stats.preflightVisited == 390, "融合单遍访问数缺失（两个视角不可相加）")
        expect(math.abs(stats.cpuMs - 3) < 1e-9 and math.abs(stats.maxCallMs - 3) < 1e-9, "完整调用计时不符")
        expect(math.abs(stats.preflightMs - 1) < 1e-9 and stats.maxPreflightMs == stats.preflightMs,
            "无切点融合扫描计时缺失/未计入完整调用")
        stats.calls, stats.cpuMs = -99, -99
        expect(Family.getProfile().calls == 1 and Family.getProfile().cpuMs > 0, "profile副本泄漏")
        local original = Family.people
        set(Family, "people", function(...) return original(...) end)
        Family.houseSeatTotals(gs, 1)
        expect(Family.getProfile().fallbackCalls == 1, "包装people没回退")
        Family.endProfile(); local saved = Family.getProfile()
        Family.houseSeatTotals(gs, 1)
        equal(Family.getProfile(), saved, "endProfile后仍累计")
        expect(reads == 6, "endProfile后仍计时")
        Family.beginProfile(); expect(Family.getProfile().calls == 0, "begin未清上一轮")
        Family.houseSeatTotals({}, 1)
        expect(Family.getProfile().emptyCalls == 1, "空输入未记诊断")
        Family.endProfile()
    end)
    -- 真MonthWork时钟排除泵间其他CPU工作；此段不是速度基准，不改变6ms/256生产默认。
    Family.beginProfile()
    Work.configure(100000, 1); Work.start(group, function() Family.houseSeatTotals(gs, 1) end)
    local externalMs, pumps = 0, 0
    while Work.getStatus().status == "running" do
        Work.pump(); pumps = pumps + 1
        expect(Work.getStatus().status ~= "failed", tostring(Work.getStatus().error))
        if Work.getStatus().status == "running" then
            local started = os.clock()
            while os.clock() - started < 0.003 do end
            externalMs = externalMs + (os.clock() - started) * 1000
        end
    end
    local status, stats = Work.getStatus(), Family.getProfile()
    expect(pumps == 2 and status.units == 1, "390人融合扫描成功后应仅整组尾1点（不按每国/每人堆点）")
    expect(externalMs >= 3 and stats.cpuMs <= status.cpuMs + 0.1, "profile把泵间CPU等待算入查询")
    expect(stats.calls == 1 and stats.fastCalls == 1, "跨yield调用被重记")
    Work.release(); Work.configure(6, 256); Family.endProfile()
end
local function benchmark(old)
    if os.getenv("HOUSE_SEAT_BENCH") ~= "1" then return end
    Family.endProfile()
    local gs = { factions = {}, familyState = { houses = {} } }
    for fid = 1, 24 do
        local f = { characters = {}, consorts = {} }; gs.factions[fid] = f
        for i = 1, 8 do
            local hid = "bench:" .. fid .. ":" .. i
            gs.familyState.houses[hid] = { seatId = fid }
            f.characters[i] = person(fid * 100 + i, fid, hid)
        end
    end
    local n = math.floor(tonumber(os.getenv("HOUSE_SEAT_BENCH_N")) or 2400)
    expect(n > 0 and n <= 240000, "微基准N范围1..240000")
    local function measure(module, count)
        collectgarbage("collect")
        local sum, started = 0, os.clock()
        for i = 1, count do
            local p, r = module.houseSeatTotals(gs, (i - 1) % 24 + 1)
            sum = sum + p + r
        end
        return (os.clock() - started) * 1000, sum
    end
    -- 两路相同预热；每轮先显式GC，再带正常GC测完整调用，无profile/people包装。
    measure(old, 240); measure(Family, 240)
    for round = 1, 6 do
        local first, second = round % 2 == 1 and old or Family, round % 2 == 1 and Family or old
        local a, sa = measure(first, n)
        local b, sb = measure(second, n)
        expect(sa == sb, "微基准两路数值和不同")
        print(string.format("[HouseSeatBench] round=%d order=%s N=%d people=192 oldMs=%.3f newMs=%.3f；含资格与raw聚合单遍完整CPU，非手机性能",
            round, first == old and "old/new" or "new/old", n, first == old and a or b, first == old and b or a))
    end
    Family.beginProfile()
    Family.houseSeatTotals(gs, 1)
    local p = Family.getProfile(); Family.endProfile()
    print(string.format("[HouseSeatBenchProfile] calls=%d preflightVisited=%d peopleVisited=%d cpuMs=%.3f preflightMs=%.3f maxPreflightMs=%.3f",
        p.calls, p.preflightVisited, p.peopleVisited, p.cpuMs, p.preflightMs, p.maxPreflightMs))
end
local function run()
    expect(not Work.isBusy(), "只能独立专项，不能借玩家局")
    local old = baseline()
    for _, kind in ipairs({ "world", "random" }) do
        compare(old, kind .. "-fixture", function() return fixture(kind) end, nil, nil, true)
    end
    semanticEdges(old); replacements(old); metatables(old); profileChecks(); benchmark(old)
end
function Start()
    local ok, err = xpcall(run, trace)
    Family.endProfile()
    if not Work.isBusy() then Work.configure(6, 256) end
    if not ok then print("[HouseSeatCostProbe] FAIL " .. tostring(err)); error(err, 0) end
    print(string.format("[HouseSeatCostProbe] ALL PASS %d组 %d断言；局部完整对照，非手机性能验收", groups, checks))
    engine:Exit()
end
