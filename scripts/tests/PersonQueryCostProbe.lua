-- 人物候选成本专项：fbffbc6完整旧Person/Family源码ENV，不手摘oracle，不加载main/玩家槽。
-- PERSON_QUERY_OLD_PERSON="$(git show fbffbc6:scripts/systems/PersonAI.lua)"
-- PERSON_QUERY_OLD_FAMILY="$(git show fbffbc6:scripts/systems/FamilySystem.lua)"
-- PERSON_QUERY_BENCH=1 可选AB/BA自然pairs微测；profile/公开回调包装关闭，不代表手机收益。
local Person = require("systems.PersonAI")
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local Profession = require("systems.ProfessionSystem")
local Work = require("core.MonthWork")
local Time = require("core.TimeSystem")
local checks, groups = 0, 0
local group = "bootstrap"
local stamp = { year = -770, month = 9, day = 12, hour = 0 }
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, why)
    checks = checks + 1; assert(ok, "[PersonQueryCostProbe] " .. group .. " #" .. checks .. " " .. why)
end
-- 不触发被测getter/__pairs，保全部原始字段与数组原序；只排函数。
local function copy(v, memo)
    if type(v) == "function" then return nil end
    if type(v) ~= "table" then return v end
    memo = memo or {}; if memo[v] then return memo[v] end
    local out = {}; memo[v] = out
    for k, x in next, v do if type(x) ~= "function" then out[k] = copy(x, memo) end end
    return out
end
local function difference(a, b, path, seen, reverse)
    path, seen, reverse = path or "$", seen or {}, reverse or {}
    if type(a) ~= type(b) then return path .. " type" end
    if type(a) ~= "table" then return a ~= b and (path .. " " .. tostring(a) .. "/" .. tostring(b)) or nil end
    if seen[a] then return seen[a] ~= b and (path .. " alias") or nil end
    if reverse[b] then return path .. " reverse alias" end
    seen[a], reverse[b] = b, a
    for k, v in next, a do
        local d = difference(v, b[k], path .. "[" .. tostring(k) .. "]", seen, reverse)
        if d then return d end
    end
    for k in next, b do if a[k] == nil then return path .. " extra[" .. tostring(k) .. "]" end end
end
local function equal(a, b, why) local d = difference(a, b); expect(not d, why .. (d or "")) end
local function patched(fn)
    local undo = {}
    local function set(owner, key, value)
        local old = owner[key]; undo[#undo + 1] = function() owner[key] = old end; owner[key] = value
    end
    local ok, value = xpcall(function() return fn(set) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(value, 0) end
    return value
end
local function child(fn, name)
    for i = 1, 100 do
        local key, value = debug.getupvalue(fn, i)
        if not key then break end
        if key == name then return value end
    end
    error("真实闭包缺少 " .. name)
end
local function baseline(env, bytes, fingerprint, key, current)
    local source = assert(os.getenv(env), "必须注入fbffbc6全文 " .. env):gsub("\n+$", "")
    local hash = 2166136261
    for i = 1, #source do hash = ((hash ~ source:byte(i)) * 16777619) & 0xffffffff end
    expect(#source == bytes and hash == fingerprint, "不是fbffbc6完整源码 " .. env)
    local module = assert(load(source, "@fbffbc6/" .. env, "t", _G))()
    expect(module[key] ~= current[key], "旧/新闭包不独立")
    return module
end
local function person(id, fid, pid)
    return { id = id, name = "候选" .. id, factionId = fid, alive = true, age = 30,
        gender = id % 2 == 0 and "女" or "男", ancestryKnown = true, learning = 3,
        personal = { provinceId = pid, gold = 20, living = 100, stress = 0,
            personality = { responsibility = 80, ambition = 20, thrift = 20, trust = 80, courage = 50, grudge = 0 } } }
end
local function fixture()
    local gs = { _personQueryProbe = true, factions = {}, provinces = {}, relations = {},
        wars = {}, armies = {}, battles = {}, warPrep = {}, wanderers = {}, playerCharacterId = 999, playerFactionId = 3 }
    for fid = 1, 3 do
        gs.factions[fid] = { id = fid, name = "候选国" .. fid, characters = {}, consorts = {},
            leaderId = fid * 100 + 1, capitalId = fid, provinces = { fid }, gold = 2500, food = 1000, alive = true }
        gs.provinces[fid] = { id = fid, ownerId = fid, neighbors = {}, population = 10000, garrison = 0 }
        for i = 1, 8 do
            local c = person(fid * 100 + i, fid, fid)
            gs.factions[fid].characters[i] = c
        end
    end
    -- 异国同省ID交错：同省bucket必须是101,102,103,104,105,106,107,108,150,250。
    gs.factions[2].characters[#gs.factions[2].characters + 1] = person(150, 2, 1)
    gs.factions[3].consorts[1] = person(250, 3, 1)
    gs.factions[1].characters[2].householdId = "shared:foreign"
    gs.factions[2].characters[2].householdId = "shared:foreign"
    Family.ensure(gs, stamp); Profession.ensure(gs)
    gs.factions[2].characters[2].personal.gold = 37
    for _, c in ipairs(Family.people(gs)) do c.personal.lastMarriageProposal = Family.month(stamp) end
    return gs
end
local function actor(gs) return gs.factions[1].characters[2] end
local function observe(set, calls, owner, key, indexArgument)
    local original = owner[key]
    set(owner, key, function(...)
        local args = table.pack(...)
        local values = {}
        for i = 1, args.n do
            local v = args[i]
            values[i] = i == 1 and "world" or type(v) == "table" and v.id and { id = v.id } or copy(v)
        end
        calls[#calls + 1] = { key, values }
        if indexArgument then
            local idx = assert(args[indexArgument]) --[[@as PersonAISnapshot]]
            local ids = {}; for _, c in ipairs(idx.provinces[1] or {}) do ids[#ids + 1] = c.id end
            equal(ids, { 101, 102, 103, 104, 105, 106, 107, 108, 150, 250 }, "异国同省完整原序")
            expect(idx.byId[202] == args[1].factions[2].characters[2], "异国异地家庭真实对象")
        end
        local result = table.pack(original(...))
        calls[#calls + 1] = { key .. ":return", copy(result) }
        return table.unpack(result, 1, result.n)
    end)
end
local function compare(old, name, setup, steps, mutate, inspectIndex)
    group = name; groups = groups + 1
    local function execute(module)
        return patched(function(set)
            local gs, calls, randoms, results, snapshots = fixture(), {}, {}, {}, {}
            math.randomseed(20261101)
            local rng = math.random
            set(math, "random", function(...)
                local result = table.pack(rng(...))
                randoms[#randoms + 1] = { table.pack(...), copy(result) }
                return table.unpack(result, 1, result.n)
            end)
            if setup then setup(gs, calls, set) end
            for _, key in ipairs({ "care", "startWork", "startStudy", "startRest", "proposeMarriage", "hasWork" }) do
                observe(set, calls, Actions, key)
            end
            observe(set, calls, Profession, "decide", inspectIndex and 3 or nil)
            for step = 1, steps or 1 do
                if mutate then mutate(gs, step) end
                results[#results + 1] = table.pack(module.processStaggered(gs, 102, stamp,
                    { ["person.plan"] = true, ["person.social"] = true }))
                snapshots[#snapshots + 1] = copy(gs)
            end
            return copy { world = gs, calls = calls, randoms = randoms, results = results, snapshots = snapshots }
        end)
    end
    equal(execute(Person), execute(old), "真实processStaggered完整世界/返回/随机/调用原序不同 ")
    print("[PersonQueryCostProbe] PASS " .. name)
end
local function callbackTests(old)
    for _, mode in ipairs({ "people-wrap", "people-replace", "task-wrap", "task-replace", "household-wrap", "household-replace" }) do
        compare(old, mode, function(gs, calls, set)
            local key = mode:match("^[^-]+")
            local original = Family[key] --[[@as function]]
            set(Family, key, function(...)
                local args = table.pack(...) --[[@as table]]
                local second = select(2, ...) --[[@as table?]]
                calls[#calls + 1] = { mode, second and second.id or 0 }
                gs.callbackReads = (gs.callbackReads or 0) + 1
                -- 真正消费RNG并改变钱，不能只比较最终候选数量。
                actor(gs).personal.gold = actor(gs).personal.gold + math.random() * 0.01
                if mode == "people-replace" then
                    local out = original(...)
                    local reversed = {}; for i = #out, 1, -1 do reversed[#reversed + 1] = out[i] end
                    return reversed
                elseif mode == "task-replace" then
                    actor(gs).training_ = { mod = true }
                    return nil
                elseif mode == "household-replace" then
                    return gs.familyState.households[actor(gs).householdId]
                end
                return original(...)
            end)
        end)
    end
    compare(old, "people-callback-clears-task-before-decide", function(gs, calls, set)
        local c = actor(gs)
        c.personal.taskId = "probe:task"
        gs.familyState.tasks[c.personal.taskId] = { id = c.personal.taskId, workerId = c.id, kind = "work", status = "active", progress = 1, months = 3 }
        local original = Family.people
        set(Family, "people", function(g)
            calls[#calls + 1] = { "people-clears-task" }; c.personal.taskId = nil; return original(g)
        end)
    end)
end
local function metaTests(old)
    for _, kind in ipairs({ "world", "factions", "faction", "list", "person", "personal", "state", "households", "home" }) do
        compare(old, "protected-meta-" .. kind, function(gs, calls)
            local c = actor(gs)
            local objects = { world = gs, factions = gs.factions, faction = gs.factions[2], list = gs.factions[2].characters,
                person = gs.factions[2].characters[2], personal = gs.factions[2].characters[2].personal,
                state = gs.familyState, households = gs.familyState.households, home = gs.familyState.households[c.householdId] }
            local object, storage = objects[kind], {}
            for k, v in next, object do storage[k] = v; object[k] = nil end
            setmetatable(object, { __metatable = "protected-person-query",
                __index = function(_, key)
                    calls[#calls + 1] = { kind, tostring(key) }
                    rawset(gs, "metaReads", (rawget(gs, "metaReads") or 0) + 1)
                    return storage[key]
                end,
                __pairs = function() calls[#calls + 1] = { kind, "pairs" }; return next, storage, nil end })
            rawset(gs, "metaStorage", storage) -- 连同代理背后的全部业务字段严格比较。
        end)
    end
end
local function queryTests(oldFamily)
    group = "first-live-id-and-profile"; groups = groups + 1
    local gs = fixture()
    local f, c = gs.factions[1], actor(gs)
    -- 同一数组固定先后，不靠跨国pairs顺序猜测首次重复对象。
    f.characters[#f.characters + 1] = person(400, 1, 3)
    f.characters[#f.characters + 1] = person(400, 1, 1)
    local dead = person(401, 1, 3); dead.alive = false
    f.characters[#f.characters + 1] = dead
    f.characters[#f.characters + 1] = person(401, 1, 1)
    f.consorts = { [1] = person(402, 1, 1), [3] = person(403, 1, 1) }
    local want = {}
    for _, p in ipairs(oldFamily.people(gs)) do
        if p.householdId == c.householdId or p.personal.provinceId == c.personal.provinceId then want[#want + 1] = p end
    end
    Family.beginPersonQueryProfile()
    local actual = Family.personDecisionPeople(gs, c.householdId, c.personal.provinceId)
    equal(copy(actual), copy(want), "首次活ID/非目标shadow/死者/ipairs洞错误 ")
    local profile = Family.getPersonQueryProfile()
    expect(profile.fastCalls == 1 and profile.fallbackCalls == 0, "默认纯数据没走快路径")
    expect(profile.unique > #actual and profile.sortItems == #actual, "未真正从全域N降到K排序")
    expect(profile.scanned == 31 and profile.unique == 29, "扫描/去重计数不符")
    local ids = {}; for _, p in ipairs(actual) do ids[p.id] = true end
    expect(not ids[400] and ids[401] and ids[402] and not ids[403], "首个非目标/死亡/稀疏语义错误")
    profile.calls = -1; expect(Family.getPersonQueryProfile().calls == 1, "profile泄露内部表")
    Family.endPersonQueryProfile()
    local saved = Family.getPersonQueryProfile()
    Family.personDecisionPeople(gs, c.householdId, c.personal.provinceId)
    equal(Family.getPersonQueryProfile(), saved, "关闭后仍计量")
    patched(function(set)
        local original = Family.people
        set(Family, "people", function(g) return original(g) end)
        Family.beginPersonQueryProfile(); Family.personDecisionPeople(gs, c.householdId, c.personal.provinceId)
        expect(Family.getPersonQueryProfile().fallbackCalls == 1, "公开people包装没回退")
        Family.endPersonQueryProfile()
    end)
    patched(function(set)
        local reads = 0
        set(Work, "clock", function() reads = reads + 1; return 0 end)
        Family.personDecisionPeople(gs, c.householdId, c.personal.provinceId)
        expect(reads == 0, "profile默认关闭仍采时钟")
    end)
end
local function benchmark(old)
    if os.getenv("PERSON_QUERY_BENCH") ~= "1" then return end
    group = "AB-BA-natural-pairs"; groups = groups + 1
    Family.endPersonQueryProfile()
    local oldIndex, newIndex = child(old.processStaggered, "decisionIndex"), child(Person.processStaggered, "decisionIndex")
    local gs = fixture()
    for fid = 1, 24 do
        gs.factions[fid] = { characters = {}, consorts = {} }
        for i = 1, 8 do
            local c = person(fid * 100 + i, fid, fid)
            c.householdId = "bench:" .. fid
            gs.factions[fid].characters[i] = c
        end
        gs.familyState.households["bench:" .. fid] = { id = "bench:" .. fid, gold = 2, members = {} }
    end
    local n = math.floor(tonumber(os.getenv("PERSON_QUERY_BENCH_N")) or 1200)
    expect(n > 0 and n <= 120000, "bench N范围1..120000")
    local function measure(fn, count)
        collectgarbage("collect")
        local started, sum = os.clock(), 0
        for i = 1, count do
            local c = gs.factions[(i - 1) % 24 + 1].characters[2]
            local idx = fn(gs, c)
            sum = sum + #idx.people + idx.reserves[c.householdId] + idx.costs[c.householdId]
        end
        return (os.clock() - started) * 1000, sum
    end
    measure(oldIndex, 120); measure(newIndex, 120)
    for round = 1, 6 do
        local first, second = round % 2 == 1 and oldIndex or newIndex, round % 2 == 1 and newIndex or oldIndex
        local a, sa = measure(first, n); local b, sb = measure(second, n)
        expect(sa == sb, "bench结果和不同")
        print(string.format("[PersonQueryBench] round=%d order=%s N=%d worldPeople=192 K=8 oldMs=%.3f newMs=%.3f；含融合资格，计量关闭，非手机收益",
            round, first == oldIndex and "old/new" or "new/old", n, first == oldIndex and a or b, first == oldIndex and b or a))
    end
end
local function run()
    expect(not Work.isBusy(), "必须独立入口")
    local old = baseline("PERSON_QUERY_OLD_PERSON", 25232, 468239478, "processStaggered", Person)
    local oldFamily = baseline("PERSON_QUERY_OLD_FAMILY", 35488, 427155147, "people", Family)
    -- 旧Person与新Person共用当前真实事务依赖；Family注册/家庭聚合未改，不伪称全仓旧世界。
    compare(old, "cross-faction-location-and-household", nil, 1, nil, true)
    compare(old, "real-entry-duplicates-dead-and-sparse", function(gs)
        local f = gs.factions[1]
        f.characters[#f.characters + 1] = person(400, 1, 3)
        f.characters[#f.characters + 1] = person(400, 1, 1)
        local dead = person(401, 1, 3); dead.alive = false
        f.characters[#f.characters + 1] = dead
        f.characters[#f.characters + 1] = person(401, 1, 1)
        f.consorts = { [1] = person(402, 1, 1), [3] = person(403, 1, 1) }
    end)
    compare(old, "same-day-repeat-and-live-mutations", nil, 4, function(gs, step)
        local c = actor(gs)
        if step == 2 then
            c.personal.taskId = nil; c.personal.gold = 0.2
            gs.factions[2].characters[2].personal.gold = 0.3
            gs.factions[3].consorts[1].personal.provinceId = 3
        elseif step == 3 then
            c.personal.taskId = nil; c.personal.provinceId = 2
            gs.factions[2].characters[2].householdId = gs.factions[2].characters[3].householdId
        elseif step == 4 then
            local replacement = copy(c); replacement.personal.taskId = nil
            gs.factions[1].characters[2] = replacement
            Family.ensure(gs, stamp) -- 原实时索引生命周期，不缓存旧对象。
        end
    end)
    for _, mode in ipairs({ "task", "training", "no-location" }) do
        compare(old, mode .. "-reason-history-stats", function(gs)
            local c = actor(gs)
            if mode == "task" then
                c.personal.taskId = "probe:continue"
                gs.familyState.tasks[c.personal.taskId] = { id = c.personal.taskId, workerId = c.id,
                    kind = "work", status = "active", progress = 1, months = 3 }
            elseif mode == "training" then c.training_ = { active = true }
            else c.personal.provinceId = nil end
        end)
    end
    callbackTests(old); metaTests(old); queryTests(oldFamily); benchmark(old)
end
function Start()
    local previous = Time.getState()
    Time.restore(stamp)
    local ok, err = xpcall(run, trace)
    Family.endPersonQueryProfile(); Time.restore(previous)
    if not ok then print("[PersonQueryCostProbe] FAIL " .. tostring(err)); error(err, 0) end
    print(string.format("[PersonQueryCostProbe] ALL PASS %d组 %d断言；局部真实入口/全域候选，非整月或手机性能验收", groups, checks))
end
