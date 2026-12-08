-- 开局减重局部oracle：独立入口，不运行main、不写玩家槽/日志/网络。
-- 必须注入checkpoint 1e5a0b6完整源码（git show，不接受更旧规则）：
-- START_WEIGHT_OLD_STATE / START_WEIGHT_OLD_CHARACTER。
-- START_WEIGHT_MODE=correctness（默认）：固定pairs仅为完整世界/随机原序三路对照。
-- START_WEIGHT_MODE=perf：自然pairs局部计时，不声称手机/全开局改善；不要与其他runtime并跑。
local Preparation = require("core.StartPreparation")
local Factions = require("data.Factions")
local Provinces = require("data.Provinces")
local Character = require("systems.CharacterSystem")
local Family = require("systems.FamilySystem")
local Context = require("core.PlayerContext")
local mode = os.getenv("START_WEIGHT_MODE") or "correctness"
local rawPairs, rawRandom = pairs, math.random
local checks, groups = 0, 0
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, why)
    checks = checks + 1
    assert(ok, "[StartWeightProbe] #" .. checks .. " " .. tostring(why))
end
local function copy(value, memo)
    if type(value) ~= "table" then return value end
    memo = memo or {}
    if memo[value] then return memo[value] end
    local out = {}; memo[value] = out
    for k, v in rawPairs(value) do out[k] = copy(v, memo) end
    return out
end
local function compare(a, b, path, visited)
    path = path or "$"
    expect(type(a) == type(b), path .. " type")
    if type(a) ~= "table" then expect(a == b, path .. " value"); return end
    visited = visited or {}
    if visited[a] then expect(visited[a] == b, path .. " alias"); return end
    visited[a] = b
    for k, v in rawPairs(a) do compare(v, b[k], path .. "." .. tostring(k), visited) end
    for k in rawPairs(b) do expect(a[k] ~= nil, path .. " extra " .. tostring(k)) end
end
local function patched(fn)
    local undo = {}
    local function field(t, key, value)
        local old = t[key]; undo[#undo + 1] = function() t[key] = old end; t[key] = value
    end
    local ok, result = xpcall(function() return fn(field) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(result, 0) end
    return result
end
local function test(name, fn)
    groups = groups + 1
    print("[StartWeightProbe] CASE " .. name)
    fn()
    print("[StartWeightProbe] PASS " .. name)
end
local function source(variable, bytes, hash)
    local text = assert(os.getenv(variable), "必须ENV注入1e5a0b6源码 " .. variable):gsub("\n+$", "")
    local h = 2166136261
    for i = 1, #text do h = ((h ~ text:byte(i)) * 16777619) & 0xffffffff end
    expect(#text == bytes and h == hash, variable .. " 非1e5a0b6完整源码")
    return text
end
local function currentSource(path)
    local file = assert(cache:GetFile(path), "需要主统一官方构建后的源文件 " .. path)
    local text = file:ReadString(); file:Dispose()
    return text
end
local function module(text, label)
    return assert(load(text, "@StartWeightProbe/" .. label, "t", _G))()
end
local function upvalue(fn, wanted)
    for i = 1, 100 do
        local name, value = debug.getupvalue(fn, i)
        if not name then break end
        if name == wanted then return value end
    end
    error("未找到真实局部函数 " .. wanted)
end
local function orderedPairs(t)
    local mt = getmetatable(t)
    if type(mt) == "table" and mt.__pairs then return rawPairs(t) end
    local keys = {}
    for k in rawPairs(t) do
        if type(k) ~= "string" and type(k) ~= "number" then return rawPairs(t) end
        keys[#keys + 1] = k
    end
    table.sort(keys, function(a, b)
        if type(a) ~= type(b) then return type(a) < type(b) end
        return a < b
    end)
    local i = 0
    return function() i = i + 1; local k = keys[i]; if k ~= nil then return k, t[k] end end
end
local function noAlias(src, dst)
    if type(src) ~= "table" then return end
    expect(src ~= dst, "源数据/运行时嵌套表共享")
    for k, v in rawPairs(src) do if type(v) == "table" and type(dst[k]) == "table" then noAlias(v, dst[k]) end end
end
local function getters(gs, cs)
    local out = { factions = {}, provinces = {}, people = {}, visible = gs.getVisibleProvinces() }
    for id in pairs(gs.factions) do
        out.factions[id] = { faction = copy(gs.getFaction(id)), list = copy(cs.listOf(gs, id)),
            active = copy(cs.activeOf(gs, id)), relation = {} }
        for other in pairs(gs.factions) do
            if other ~= id then out.factions[id].relation[other] = gs.getRelation(id, other) end
        end
        for _, c in ipairs(cs.listOf(gs, id)) do
            local found = cs.getById(gs, c.id)
            expect(found == gs._charIndex[c.id], "公开getById保持真实索引对象")
            out.people[c.id] = { value = copy(found), context = copy(Context.find(gs, c.id)),
                family = copy(Family.find(gs, c.id)), location = Context.locationOf(gs, c) }
        end
    end
    for id in pairs(gs.provinces) do
        out.provinces[id] = { value = copy(gs.getProvince(id)), visible = gs.isProvinceVisible(id) }
    end
    return copy(out)
end
local function complete(fn, sliced)
    if not sliced then fn(); return {} end
    return patched(function(field)
        local frame = 0
        field(_G, "time", { GetFrameNumber = function() return frame end,
            GetElapsedTime = function() return frame / 60 end })
        Preparation.stop(); Preparation.configure(0.000001)
        expect(Preparation.start("start-weight-correctness", fn), "准备作业接受")
        local pumps = 0
        while Preparation.isBusy() do
            frame = frame + 1; pumps = pumps + 1; Preparation.pump()
            expect(not Preparation.isFailed(), tostring(Preparation.getStatus().error))
            expect(pumps < 300000, "切片未收敛")
        end
        local status = Preparation.getLastStatus()
        expect(status.slices > 1 and status.units > 0, "必须实际切片")
        return status
    end)
end
local function actualWorld(oldStateSource, oldCharacterSource, newStateSource)
    patched(function(field)
        field(_G, "pairs", orderedPairs)
        field(_G, "File", function() error("专项禁止玩家文件API") end)
        -- 仅一次预热规则注册；三路都不靠首次require/rule副作用区别输入。
        Character.registerModifiers(); Family.registerModifiers()
        local randomTrace, ownerTrace = {}, {}
        local actualOwnerGetter = Factions.getFactionByProvince
        field(Factions, "getFactionByProvince", function(id)
            local result = actualOwnerGetter(id)
            ownerTrace[#ownerTrace + 1] = { id = id, result = result }
            return result
        end)
        field(math, "random", function(...)
            local result = table.pack(rawRandom(...))
            randomTrace[#randomTrace + 1] = { args = table.pack(...), returns = result }
            return table.unpack(result, 1, result.n)
        end)
        local initialNextId = Character._nextId or 1
        local function run(label, stateText, characterText, sliced)
            Preparation.stop(); Preparation.configure(6)
            local gs = module(stateText, label .. "/GameState")
            local cs = characterText and module(characterText, label .. "/CharacterSystem") or Character
            field(package.loaded, "systems.CharacterSystem", cs)
            cs._nextId, cs._modsReady = initialNextId, true
            randomTrace, ownerTrace = {}, {}; math.randomseed(20261101)
            local status = complete(function()
                gs.init(2)
                cs.ensureInit(gs, true)
                gs.phase = "playing" -- 与main完整提交相同；不比较合法中间preparing。
            end, sliced)
            for _, src in ipairs(Provinces.data) do noAlias(src, gs.provinces[src.id]) end
            for _, src in ipairs(Factions.data) do noAlias(src, gs.factions[src.id]) end
            local world = {}
            for k, v in rawPairs(gs) do if type(v) ~= "function" then world[k] = v end end
            local snapshot = { world = copy(world), random = copy(randomTrace), nextId = cs._nextId,
                ownershipGetterTrace = copy(ownerTrace), getters = getters(gs, cs) }
            -- 所有getter副作用也对照，而不是在第一次快照后悄悄忽略。
            local after = {}; for k, v in rawPairs(gs) do if type(v) ~= "function" then after[k] = v end end
            snapshot.afterGetters = copy(after)
            print(string.format("[StartWeightProbe] actual %s provinces=%d factions=%d random=%d slices=%s units=%s",
                label, #Provinces.data, #Factions.data, #randomTrace, tostring(status.slices), tostring(status.units)))
            return snapshot
        end
        local old = run("old-sync", oldStateSource, oldCharacterSource, false)
        local sync = run("new-sync", newStateSource, nil, false)
        local slice = run("new-sliced", newStateSource, nil, true)
        compare(old, sync, "actual.old-new-sync")
        compare(old, slice, "actual.old-new-sliced")
        Preparation.stop(); Preparation.configure(6)
        Character._nextId = initialNextId
    end)
end
local function copyAndNeighbors(oldStateSource, newStateSource)
    local old, new = module(oldStateSource, "helpers-old"), module(newStateSource, "helpers-new")
    local oldCopy, newCopy = upvalue(old.init, "deepCopy"), upvalue(new.init, "deepCopy")
    local oldNeighbor, newNeighbor = upvalue(old.init, "factionsAreNeighbors"), upvalue(new.init, "factionsAreNeighbors")
    local callback = function() return "mod-function-survives" end
    local mt = { __pairs = function() return next, { a = { false, 0, callback }, hidden = { more = 7 } }, nil end }
    local fixture = { polygon = { { 0, 1 }, { 2, 3 } }, polygonParts = { { { 1, 2 } } },
        customMod = { flag = false, fn = callback, deep = { "retained" } }, proxy = setmetatable({}, mt) }
    compare(oldCopy(fixture), newCopy(fixture), "mod-fields-copy")
    local copied = newCopy(fixture)
    expect(copied.customMod.fn == callback, "函数原样保留，旧注释并非真实语义")
    expect(getmetatable(copied.proxy) == nil, "旧复制不保留元表")
    noAlias(fixture, copied)
    copied.polygon[1][1] = 991
    expect(fixture.polygon[1][1] == 0, "修改动态几何不影响数据源")
    copied.customMod.deep[1] = "changed"
    expect(fixture.customMod.deep[1] == "retained", "mod嵌套数据不共享")
    patched(function(field)
        local a = { 1, 2 }
        ---@type table
        local b = { 4, 5, 5 }
        local byId = { [1] = { neighbors = { 3 } }, [2] = { neighbors = { 4 } } }
        field(Provinces, "byId", byId)
        local cache = {}
        local function same(label)
            expect(oldNeighbor(a, b) == newNeighbor(a, b, cache), label)
        end
        same("首次邻接")
        same("普通表set复用")
        b[1], b[2], b[3] = 6, nil, nil; same("同对象删除/改值不可用旧set")
        b[2], b[3] = 4, 4; same("新增/重复省份")
        b = { 7, 8 }; same("领地表替换")
        byId[2].neighbors[1] = 7; same("原地邻省变更不缓存邻接结果")
        local reads = {}
        local function proxy()
            return setmetatable({}, { __index = function(_, k)
                reads[#reads + 1] = k
                return ({ 7, 9 })[k]
            end })
        end
        b = proxy(); reads = {}; local expected = oldNeighbor(a, b); local oldReads = copy(reads)
        b = proxy(); reads = {}; local actual = newNeighbor(a, b, cache)
        expect(expected == actual, "元表数组回退结果")
        compare(oldReads, reads, "元表数组完整访问原序")
    end)
end
local function perf(oldStateSource, newStateSource)
    -- helper闭包不持有世界；完整world每次重建，不常驻old/new两份几何图。
    local oldCopy = upvalue(module(oldStateSource, "perf-old-copy").init, "deepCopy")
    local newCopy = upvalue(module(newStateSource, "perf-new-copy").init, "deepCopy")
    local oldNeighbor = upvalue(module(oldStateSource, "perf-old-neighbor").init, "factionsAreNeighbors")
    local newNeighbor = upvalue(module(newStateSource, "perf-new-neighbor").init, "factionsAreNeighbors")
    local repeats = math.max(2, math.floor(tonumber(os.getenv("START_WEIGHT_REPEATS")) or 6))
    local function timed(fn)
        collectgarbage("collect")
        local cpu = os.clock(); fn(); return (os.clock() - cpu) * 1000
    end
    local Event = require("systems.EventSystem") -- timed外等量预热require及原reset入口。
    local function worldTimed(text, label)
        Preparation.stop(); Preparation.configure(6)
        ---@type table|nil
        local gs = module(text, label)
        -- 全局归属getter缓存两路均冷建；全新世界不存在旧人物/身份epoch键。
        -- init不调用Context.bind；不为“清绑定”改真实Context弱表或生产单例。
        Factions._provinceToFaction = nil
        Event.reset()
        math.randomseed(20261101)
        collectgarbage("collect")
        local heapBefore = collectgarbage("count")
        local cpu = os.clock(); gs.init(2)
        local elapsed = (os.clock() - cpu) * 1000
        local heapAfter = collectgarbage("count")
        gs = nil -- 返回前释放本次图，下一路full GC不保留另一份world。
        return elapsed, heapBefore, heapAfter
    end
    for round = 1, repeats do
        local newFirst = round % 2 == 0
        local function pair(a, b)
            local oldMs, newMs = 0, 0
            if newFirst then newMs, oldMs = timed(b), timed(a)
            else oldMs, newMs = timed(a), timed(b) end
            return oldMs, newMs
        end
        local oldCopyMs, newCopyMs = pair(
            function() for _, p in ipairs(Provinces.data) do oldCopy(p) end end,
            function() for _, p in ipairs(Provinces.data) do newCopy(p) end end)
        local oldNeighborMs, newNeighborMs = pair(function()
            for i = 1, #Factions.data do for j = i + 1, #Factions.data do
                oldNeighbor(Factions.data[i].provinces, Factions.data[j].provinces)
            end end
        end, function()
            local cache = {}
            for i = 1, #Factions.data do for j = i + 1, #Factions.data do
                newNeighbor(Factions.data[i].provinces, Factions.data[j].provinces, cache)
            end end
        end)
        local oldWorldMs, oldBefore, oldAfter, newWorldMs, newBefore, newAfter = 0, 0, 0, 0, 0, 0
        if newFirst then
            newWorldMs, newBefore, newAfter = worldTimed(newStateSource, "perf-world-new")
            oldWorldMs, oldBefore, oldAfter = worldTimed(oldStateSource, "perf-world-old")
        else
            oldWorldMs, oldBefore, oldAfter = worldTimed(oldStateSource, "perf-world-old")
            newWorldMs, newBefore, newAfter = worldTimed(newStateSource, "perf-world-new")
        end
        print(string.format("[StartWeightProbe] PERF round=%d order=%s copyOld=%.3f copyNew=%.3f neighborOld=%.3f neighborNew=%.3f worldOld=%.3f worldNew=%.3f oldHeapBeforeKB=%.1f oldHeapAfterKB=%.1f newHeapBeforeKB=%.1f newHeapAfterKB=%.1f naturalPairs=true owner=false freshWorld=true coldOwnerIndex=true neighborAllPairsMicroOnly=true notPhone=true",
            round, newFirst and "BA" or "AB", oldCopyMs, newCopyMs, oldNeighborMs, newNeighborMs,
            oldWorldMs, newWorldMs, oldBefore, oldAfter, newBefore, newAfter))
    end
    -- 分项量ensureInit，不改变人物注册次数或最终重建；包裹开销含在数字内。
    patched(function(field)
        local gs = module(newStateSource, "perf-character-world")
        math.randomseed(20261101); gs.init(2)
        local records, counts = {}, { register = 0, ensurePerson = 0 }
        local realRebuild, realRegister, realEnsure = Character.rebuildIndex, Family.register, Context.ensurePerson
        field(Family, "register", function(...)
            counts.register = counts.register + 1; return realRegister(...)
        end)
        field(Context, "ensurePerson", function(...)
            counts.ensurePerson = counts.ensurePerson + 1; return realEnsure(...)
        end)
        field(Character, "rebuildIndex", function(...)
            local started, beforeR, beforeE = os.clock(), counts.register, counts.ensurePerson
            local result = table.pack(realRebuild(...))
            records[#records + 1] = { cpuMs = (os.clock() - started) * 1000,
                register = counts.register - beforeR, ensurePerson = counts.ensurePerson - beforeE }
            return table.unpack(result, 1, result.n)
        end)
        local started = os.clock(); Character.ensureInit(gs, true)
        print("[StartWeightProbe] CHARACTER " .. cjson.encode({ totalCpuMs = (os.clock() - started) * 1000,
            rebuilds = records, calls = counts, unoptimized = true, notPhone = true }))
    end)
end
function Start()
    expect(not Preparation.isBusy(), "必须独立入口")
    expect(mode == "correctness" or mode == "perf", "非法MODE")
    local oldState = source("START_WEIGHT_OLD_STATE", 46353, 2318233394)
    local oldCharacter = source("START_WEIGHT_OLD_CHARACTER", 77429, 3347103080)
    local newState = currentSource("core/GameState.lua")
    local ok, err = xpcall(function()
        if mode == "perf" then
            perf(oldState, newState)
        else
            test("所有mod字段/动态几何/普通邻接set失效/元表回退", function() copyAndNeighbors(oldState, newState) end)
            test("实际世界old-sync/new-sync/new-sliced完整世界与getter/随机原序", function()
                actualWorld(oldState, oldCharacter, newState)
            end)
            print(string.format("[StartWeightProbe] ALL PASS groups=%d assertions=%d；局部oracle非全仓旧版/手机验收", groups, checks))
        end
    end, trace)
    Preparation.stop(); Preparation.configure(6)
    if not ok then error(err, 0) end
end
