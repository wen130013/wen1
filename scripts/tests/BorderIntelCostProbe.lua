-- 独立边境成本/语义专项；不加载main、不写玩家槽，不冒称整个旧版本。
-- 启动器必须注入2b784ba完整源码（shell尾部换行可省）：
-- BORDER_COST_OLD_INTEL="$(git show 2b784ba:scripts/systems/BorderIntel.lua)"
-- BORDER_COST_OLD_AI="$(git show 2b784ba:scripts/ai/AIManager.lua)"
-- 默认全世界省份拓扑+确定性random世界，旧同步/新同步/真实MonthWork逐单位三路。
-- 可选BORDER_COST_BENCH=1输出独立CPU样本；不以调用数减少冒充加速。
-- 沿用制作清单0.11 Unciv e5f74b79 MPL-2.0临时缓存/动态重验研究，仅借方法。
local Intel = require("systems.BorderIntel")
local D = require("systems.DiplomacySystem")
local CB = require("systems.CasusBelli")
local AI = require("ai.AIManager")
local Work = require("core.MonthWork")
local Provinces = require("data.Provinces")
local checks, groups = 0, 0
local group = "bootstrap"
local function expect(ok, text)
    checks = checks + 1
    assert(ok, "[BorderIntelCostProbe] " .. group .. " #" .. checks .. " " .. text)
end
local function copy(v, memo)
    if type(v) ~= "table" then return v end
    memo = memo or {}; if memo[v] then return memo[v] end
    local t = {}; memo[v] = t
    for k, x in pairs(v) do t[k] = copy(x, memo) end
    return t
end
local function same(a, b, seen, reverse)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    seen, reverse = seen or {}, reverse or {}
    if seen[a] then return seen[a] == b end
    if reverse[b] then return false end
    seen[a], reverse[b] = b, a
    for k, v in pairs(a) do if not same(v, b[k], seen, reverse) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function equal(a, b, text) expect(same(a, b), text) end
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
    local source = assert(os.getenv(variable), "必须提供2b784ba真实源码 " .. variable):gsub("\n+$", "")
    local h = 2166136261
    for i = 1, #source do h = ((h ~ source:byte(i)) * 16777619) & 0xffffffff end
    expect(#source == bytes and h == hash, "不是2b784ba完整源码 " .. variable)
    return assert(load(source, "@2b784ba/" .. variable, "t", _G))()
end
local function child(fn, wanted)
    for i = 1, 200 do
        local key, value = debug.getupvalue(fn, i)
        if not key then break end
        if key == wanted then return value end
    end
    error("缺少真实闭包 " .. wanted, 0)
end
local function orderedPairs(raw)
    return function(t)
        local mt = getmetatable(t)
        if mt and mt.__pairs then return raw(t) end
        local keys = {}; for k in raw(t) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b)
            if type(a) ~= type(b) then return type(a) < type(b) end
            return a < b
        end)
        local i = 0
        return function() i = i + 1; local k = keys[i]; if k ~= nil then return k, t[k] end end
    end
end
local function sliced(fn, onResume)
    Work.configure(100000, 1); Work.start(group, fn)
    local n, seen = 0, {}
    while Work.getStatus().status == "running" do
        Work.pump(); n = n + 1
        local status = Work.getStatus()
        expect(status.status ~= "failed", tostring(status.error))
        expect(n < 20000, "切片未收敛")
        seen[status.stage] = (seen[status.stage] or 0) + 1
        if status.status == "running" and onResume then onResume(status, n) end
    end
    expect(Work.getStatus().status == "finished" and n > 1, "必须真实yield")
    Work.release(); Work.configure(6, 256)
    return seen
end
local function world(count, random)
    local gs = { fogOfWar = true, factions = {}, provinces = {}, factionProvinces = {}, armies = {}, relations = {} }
    for fid = 1, 8 do
        local ids = {}
        gs.factionProvinces[fid] = ids
        gs.factions[fid] = { id = fid, name = "专项国" .. fid, alive = true, provinces = ids,
            armySize = 10000, aiPersonality = "守成", gold = 1000, food = 1000 }
    end
    local seed = 731
    local function nextInt(n) seed = (seed * 48271) % 2147483647; return seed % n + 1 end
    for pid = 1, count do
        local fid = random and nextInt(8) or (pid % 8 + 1)
        local ids = gs.factionProvinces[fid]; ids[#ids + 1] = pid
        gs.factions[fid].capitalId = gs.factions[fid].capitalId or pid
        gs.provinces[pid] = { id = pid, ownerId = fid, occupiedBy = pid % 23 == 0 and nextInt(8) or nil,
            garrison = pid % 17 == 0 and 0 or nextInt(500) / 8,
            neighbors = { pid % count + 1, (pid + count - 2) % count + 1, nextInt(count) } }
    end
    for i = 1, 160 do
        local army = { factionId = nextInt(8), size = nextInt(1000) / 8 }
        local at = nextInt(count + 1)
        if i % 4 == 0 then army.to = at
        elseif i % 4 == 1 then army.toProvinceId = at
        elseif i % 4 == 2 then army.from = at
        else army.fromProvinceId = at end
        if i % 11 == 0 then army.to, army.toProvinceId, army.from = nil, nil, nil; army.fromProvinceId = nil end
        gs.armies[i] = army
    end
    D.isAlly(gs, 1, 3); gs.relations[1][3].ally = true
    return gs
end
local function realTopology()
    local ids = {}; for id in pairs(Provinces.byId) do ids[#ids + 1] = id end
    table.sort(ids)
    expect(#ids > 1000, "全世界拓扑未加载，禁止空跑")
    local gs = world(#ids, false)
    gs.provinces = {}
    for fid = 1, 8 do gs.factionProvinces[fid] = {}; gs.factions[fid].provinces = gs.factionProvinces[fid] end
    for i, id in ipairs(ids) do
        local p, fid = Provinces.byId[id], i % 8 + 1
        local list = gs.factionProvinces[fid]; list[#list + 1] = id
        gs.provinces[id] = { id = id, ownerId = fid, garrison = i % 17 == 0 and 0 or i % 500 / 8,
            occupiedBy = i % 23 == 0 and 2 or nil, neighbors = copy(p.neighbors or {}) }
        if #list == 1 then gs.factions[fid].capitalId = id end
    end
    for i, army in ipairs(gs.armies) do army.to = ids[(i * 31) % #ids + 1] end
    return gs
end
local function queries(module, seed, slice)
    local gs, values = copy(seed), {}
    local function run()
        for observer = 1, 8 do
            values[#values + 1] = table.pack(module.visibleEnemyStrength(gs, observer))
            values[#values + 1] = table.pack(module.borderStrength(gs, observer))
            for target = 1, 8 do values[#values + 1] = table.pack(module.ratio(gs, observer, target)) end
        end
    end
    if slice then
        local stages = sliced(run)
        expect(stages["faction.intel.visible-provinces"] and stages["faction.intel.border-provinces"], "驻军安全点未覆盖")
        expect(stages["faction.intel.visible-armies"] and stages["faction.intel.border-armies"], "军令安全点未覆盖")
    else run() end
    return { gs = gs, values = values }
end
local function triples(old)
    group = "full-world-and-random-three-ways"; groups = groups + 1
    for _, seed in ipairs({ realTopology(), world(193, true) }) do
        for _, fog in ipairs({ false, true }) do
            seed.fogOfWar = fog
            local wanted = queries(old, seed, false)
            equal(queries(Intel, seed, false), wanted, "当前同步≠旧真实模块，含lazy完整关系/数组")
            equal(queries(Intel, seed, true), wanted, "当前逐单位≠旧真实模块，含小数顺序")
        end
    end
    local gs = world(1, false)
    gs.factions[1].provinces, gs.factionProvinces[1], gs.armies = {}, {}, {}
    gs.provinces[1].ownerId = 2
    local r = table.pack(Intel.ratio(gs, 1, 7))
    expect(r.n == 3 and r[1] == nil and r[3] == 0, "不可见nil不可当零比率")
end
local function replacements(old)
    group = "public-callbacks-and-state-changes"; groups = groups + 1
    local function conduct(module)
        return patched(function(set)
            local gs, calls = world(129, true), {}
            local default = D.isAlly
            set(D, "isAlly", function(g, a, b)
                expect(g == gs, "替换函数被用于外部世界")
                calls[#calls + 1] = { a, b }
                g.provinces[129].garrison = #calls / 8
                local ally = default(g, a, b)
                if #calls % 7 == 0 then g.relations[math.min(a, b)][math.max(a, b)].ally = not ally end
                return ally
            end)
            local values = { table.pack(module.visibleEnemyStrength(gs, 1)), table.pack(module.ratio(gs, 1, 2)) }
            return { gs = gs, calls = calls, values = values }
        end)
    end
    equal(conduct(Intel), conduct(old), "isAlly替换必须逐项调用且后续状态即时可见")
    for _, name in ipairs({ "borderStrength", "visibleEnemyStrength" }) do
        local function run(module)
            return patched(function(set)
                local calls = 0
                set(module, name, function(gs)
                    calls = calls + 1; gs.changed = calls
                    if name == "borderStrength" then return 77 end
                    return 11, { [2] = 11 }
                end)
                local gs = world(5, false)
                return { value = table.pack(module.ratio(gs, 1, 2)), calls = calls, world = gs }
            end)
        end
        equal(run(Intel), run(old), "ratio必须动态调用公开" .. name)
    end
    -- relations的元表可能有副作用，不得把它当普通记录快读。
    local function meta(module)
        local gs, n = world(70, true), 0
        gs.relations = setmetatable({}, { __index = function(t, key)
            n = n + 1; local row = {}; rawset(t, key, row); return row
        end })
        local value = table.pack(module.visibleEnemyStrength(gs, 1))
        return { value = value, n = n }
    end
    equal(meta(Intel), meta(old), "元表关系必须回退原公开lazy路径")
    local function armyGetter(module)
        local gs = world(130, false)
        gs.fogOfWar, gs.relations = false, {}
        for _, p in pairs(gs.provinces) do p.ownerId, p.occupiedBy, p.garrison = 2, nil, 1 end
        gs.armies = {
            setmetatable({ size = 1000, to = 1 }, { __index = function(_, key)
                if key == "factionId" then gs.relations[1][2].ally = true; return 2 end
            end }),
            { factionId = 2, size = 1000, to = 1 },
        }
        local value = table.pack(module.visibleEnemyStrength(gs, 1))
        return { value = value, ally = gs.relations[1][2].ally }
    end
    equal(armyGetter(Intel), armyGetter(old), "army getter改盟约之前必须禁用同步段cache")
end
local function resumeChanges()
    group = "resume-real-work-and-profile-copy"; groups = groups + 1
    -- 64个观察省令旧邻接构建会在计兵半项暂停；现在首暂停只能在完整64项后。
    local boundary = world(130, false)
    boundary.fogOfWar, boundary.armies, boundary.relations = true, {}, {}
    boundary.factionProvinces[1] = {}
    for id = 1, 130 do
        boundary.provinces[id] = { id = id, ownerId = id <= 64 and 1 or 2,
            garrison = id <= 64 and 0 or 1, neighbors = { 65, 129, 130 } }
        if id <= 64 then boundary.factionProvinces[1][id] = id end
    end
    ---@type table|nil
    local boundaryResult = nil
    local boundaryChanged = false
    local boundaryStages = sliced(function()
        boundaryResult = table.pack(Intel.visibleEnemyStrength(boundary, 1))
    end, function(s)
        expect(s.stage ~= "faction.intel.adjacency", "邻接中间不得切开计兵事务")
        if not boundaryChanged and s.stage == "faction.intel.visible-provinces" then
            boundaryChanged = true
            D.isAlly(boundary, 1, 2); boundary.relations[1][2].ally = true
            boundary.provinces[129].occupiedBy, boundary.provinces[129].garrison = 1, 999999
            boundary.provinces[130].garrison = 888888
        end
    end)
    expect(boundaryChanged and boundaryStages["faction.intel.adjacency"] == nil, "64观察省边界未覆盖")
    expect(assert(boundaryResult)[1] == 0 and next(boundaryResult[2]) == nil,
        "结盟/改实控后未来项被旧isEnemy结果误计")
    local gs = world(129, true)
    gs.fogOfWar = false
    Intel.beginProfile()
    ---@type table|nil
    local result = nil
    local changed = false
    -- 只改尚未处理的军令/盟约/容器；已累计驻军不回滚，不伪装全查询原子快照。
    sliced(function() result = table.pack(Intel.visibleEnemyStrength(gs, 1)) end, function(s)
        if not changed and s.stage == "faction.intel.visible-provinces" then
            changed = true
            gs.relations = {}; D.isAlly(gs, 1, 2); gs.relations[1][2].ally = true
            gs.armies = { { factionId = 2, size = 999999, to = 1 }, { factionId = 4, size = 123.125, to = 1 } }
            gs.provinces[129].garrison = 0
            gs.factionProvinces[1] = { 1 }; gs.provinces[1].neighbors = { 129 }
        end
    end)
    expect(changed and result ~= nil, "恢复夹具未触发")
    expect(result[2][2] == nil or result[2][2] < 999999, "恢复后沿用了旧盟约/军令")
    expect((result[2][4] or 0) >= 123.125, "恢复后未读取新军令")
    local profile = Intel.getProfile()
    expect(profile.allyQueries > 0 and profile.scanPasses == 2 and profile.provincesVisited == 129, "profile扫描计数缺失")
    expect(profile.cpuMs >= 0 and profile.maxCallMs >= 0, "profile CPU缺失")
    profile.cpuMs, profile.scanPasses = -1, -1
    expect(Intel.getProfile().cpuMs >= 0 and Intel.getProfile().scanPasses == 2, "profile返回活表")
    local ended = Intel.endProfile(); expect(ended.visibleCalls == 1 and next(Intel.getProfile()) == nil, "endProfile未关闭")
    Intel.beginProfile(false); Intel.visibleEnemyStrength(gs, 1)
    expect(next(Intel.getProfile()) == nil, "关闭采样仍累计")
    -- 实际yield后替换公开isAlly，后续每项必须用替换函数。
    local hits, applied = 0, false
    patched(function(set)
        local original = D.isAlly
        sliced(function() Intel.visibleEnemyStrength(world(130, true), 1) end, function(s)
            if not applied and s.stage == "faction.intel.visible-provinces" then
                applied = true
                set(D, "isAlly", function(g, a, b) hits = hits + 1; return original(g, a, b) end)
            end
        end)
    end)
    expect(applied and hits > 0, "恢复后未动态调用替换isAlly")
end
local function aiCallbacks(oldAI)
    group = "real-ai-target-order-dynamic-revalidation"; groups = groups + 1
    local function conduct(module)
        return patched(function(set)
            local gs, calls = world(8, false), {}
            gs.factions[1].provinces, gs.factionProvinces[1] = { 1 }, { 1 }
            gs.provinces[1].ownerId, gs.provinces[1].neighbors = 1, { 2, 3, 4 }
            gs.provinces[2].ownerId, gs.provinces[3].ownerId, gs.provinces[4].ownerId = 2, 3, 4
            -- aiEvaluateWar邻国枚举仍读静态Provinces.byId；只替本专项seed目录。
            set(Provinces, "byId", gs.provinces)
            set(D, "canDeclareWar", function(g, a, b)
                calls[#calls + 1] = { "can", b }; g.provinces[1].garrison = b * 3; return true
            end)
            set(Intel, "ratio", function(g, a, b)
                calls[#calls + 1] = { "ratio", b, g.provinces[1].garrison }; return 10, 100, 10
            end)
            set(CB, "evaluate", function(g, a, b)
                calls[#calls + 1] = { "cb", b }; g.provinces[1].garrison = b * 7; return 1
            end)
            set(math, "random", function(...) calls[#calls + 1] = { "rng", table.pack(...) }; return 1 end)
            child(module.processAI, "aiEvaluateWar")(gs, 1, { attackRatio = 1, boldness = 100 })
            expect(#calls >= 8, "真实目标遍历空跑")
            return { gs = gs, calls = calls }
        end)
    end
    equal(conduct(AI), conduct(oldAI), "BI.ratio/canDeclareWar/CB.evaluate替换及目标随机顺序改变")
end
local function benchmark(old)
    if os.getenv("BORDER_COST_BENCH") ~= "1" then return end
    group = "cpu-not-a-pass-gate"; groups = groups + 1
    local seed = realTopology()
    for _, fog in ipairs({ false, true }) do
        seed.fogOfWar = fog
        for _, item in ipairs({ { "old", old }, { "new", Intel } }) do
            local gs = copy(seed); item[2].visibleEnemyStrength(gs, 1) -- 先执行真实lazy初始化
            local samples = {}
            for round = 1, 7 do
                collectgarbage("collect")
                local start = os.clock()
                for observer = 1, 8 do for _ = 1, 5 do item[2].visibleEnemyStrength(gs, observer) end end
                samples[round] = (os.clock() - start) * 1000
            end
            table.sort(samples)
            print(string.format("[BorderIntelCostProbe:CPU] %s fog=%s 40查询 中位=%.3fms 最大=%.3fms", item[1], tostring(fog), samples[4], samples[7]))
        end
    end
end
function Start()
    local ok, err = xpcall(function()
        expect(not Work.isBusy(), "只允许独立专项")
        local old = baseline("BORDER_COST_OLD_INTEL", 7320, 4228899603)
        local oldAI = baseline("BORDER_COST_OLD_AI", 60543, 1152873732)
        patched(function(set)
            set(_G, "pairs", orderedPairs(pairs))
            triples(old); replacements(old); resumeChanges(); aiCallbacks(oldAI)
        end)
        benchmark(old)
    end, trace)
    Intel.endProfile()
    if not Work.isBusy() then Work.configure(6, 256) end
    if not ok then print("[BorderIntelCostProbe] FAIL " .. tostring(err)); error(err, 0) end
    print(string.format("[BorderIntelCostProbe] ALL PASS %d组 %d断言；不代表手机性能验收", groups, checks))
    engine:Exit()
end
