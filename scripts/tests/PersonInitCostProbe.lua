-- 人物初始化局部成本专项；独立入口，不运行main，不读写玩家槽。
-- PERSON_INIT_OLD_FAMILY：git show fbffbc6:scripts/systems/FamilySystem.lua 全文。
-- PERSON_INIT_MODE=correctness(默认)/diagnostic/perf；性能轮不可并发其他runtime。
-- 性能轮不包装生产函数；诊断计数独立，不能据调用数推断CPU或手机收益。
local Preparation = require("core.StartPreparation")
local Context = require("core.PlayerContext")
local Save = require("save.SaveManager")
local mode = os.getenv("PERSON_INIT_MODE") or "correctness"
local rawPairs, rawRandom = pairs, math.random
local checks, groups = 0, 0
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, why)
    checks = checks + 1
    assert(ok, "[PersonInitCostProbe] #" .. checks .. " " .. tostring(why))
end
local function copy(v, memo)
    if type(v) ~= "table" then return v end
    memo = memo or {}
    if memo[v] then return memo[v] end
    local out = {}; memo[v] = out
    for k, x in rawPairs(v) do out[k] = copy(x, memo) end
    return out
end
local function equal(a, b, path, visited)
    path = path or "$"
    expect(type(a) == type(b), path .. " type")
    if type(a) ~= "table" then expect(a == b, path .. " value"); return end
    visited = visited or {}
    if visited[a] then expect(visited[a] == b, path .. " alias"); return end
    visited[a] = b
    for k, v in rawPairs(a) do equal(v, b[k], path .. "." .. tostring(k), visited) end
    for k in rawPairs(b) do expect(a[k] ~= nil, path .. " extra " .. tostring(k)) end
end
local function patched(fn)
    local undo = {}
    local function field(t, k, v)
        local old = t[k]; undo[#undo + 1] = function() t[k] = old end; t[k] = v
    end
    local result = table.pack(xpcall(function() return fn(field) end, trace))
    for i = #undo, 1, -1 do undo[i]() end
    if not result[1] then error(result[2], 0) end
    return table.unpack(result, 2, result.n)
end
local function source(path)
    local f = assert(cache:GetFile(path), "需要官方构建源文件 " .. path)
    local text = f:ReadString(); f:Dispose()
    return text
end
local function oldSource()
    local text = assert(os.getenv("PERSON_INIT_OLD_FAMILY"), "缺少fbffbc6 Family全文ENV"):gsub("\n+$", "")
    local h = 2166136261
    for i = 1, #text do h = ((h ~ text:byte(i)) * 16777619) & 0xffffffff end
    expect(#text == 35488 and h == 427155147, "旧Family并非fbffbc6完整源码")
    return text
end
local function module(text, name)
    return assert(load(text, "@PersonInitCostProbe/" .. name, "t", _G))()
end
local function upvalue(fn, key)
    for i = 1, 100 do
        local name, value = debug.getupvalue(fn, i)
        if not name then break end
        if name == key then return value end
    end
    error("缺少真实upvalue " .. key)
end
local function orderedPairs(t)
    if getmetatable(t) then return rawPairs(t) end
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
    return function() i = i + 1; local k = keys[i]; if k ~= nil then return k, t[k] end end
end
local function test(name, fn)
    groups = groups + 1; print("[PersonInitCostProbe] CASE " .. name)
    fn(); print("[PersonInitCostProbe] PASS " .. name)
end
local function snapshot(gs, cs, family)
    local out = {}
    for k, v in rawPairs(gs) do if type(v) ~= "function" then out[k] = v end end
    local getters = {}
    for id, c in rawPairs(gs._charIndex or {}) do
        getters[id] = { char = cs.getById(gs, id), family = family.find(gs, id),
            live = family.live(gs, id), context = Context.find(gs, id) }
        expect(cs.getById(gs, id) == c, "getById必须返回索引真实对象")
    end
    return copy({ world = out, getters = getters, nextId = cs._nextId })
end
local function fixture()
    local dead = { id = 40, name = "亡故父辈", age = 70, alive = false, factionId = 1 }
    local parent = { id = 20, name = "父亲", age = 45, alive = true, factionId = 1,
        personal = { gold = 0, history = false }, traits = { "勤勉" } }
    local child = { id = 10, name = "孩子", age = 10, alive = true, factionId = 1, parentId = 20 }
    local ruler = { id = 50, name = "在位", age = 40, alive = true, factionId = 2,
        isRuler = true, personal = { gold = 0, history = {}, provinceId = 2 } }
    return { factions = {
        [1] = { id = 1, capitalId = 1, characters = { child, parent }, consorts = {}, alive = true },
        [2] = { id = 2, capitalId = 2, characters = { ruler }, consorts = {}, leaderId = 50,
            leader = { name = "在位", age = 40, admin = 3, diplo = 3, military = 3 }, alive = true },
        [3] = { id = 3, capitalId = 3, characters = {}, consorts = {}, alive = true },
    }, provinces = { [1] = {}, [2] = {}, [3] = {} }, familyState = {
        deceased = { ["40"] = dead, ["50"] = { id = 50, alive = false, name = "旧亡故副本", factionId = 2 } },
    }, playerFactionId = 2, wanderers = {} }
end
local function lane(familyText, characterText, fn)
    return patched(function(field)
        local family = module(familyText, "Family")
        local cs = {}
        local realRequire = require
        -- 引擎require有独立缓存；仅写package.loaded不会改变依赖内require结果。
        -- 两路同用此显式路由；性能轮不计数、不包装register/ensure。
        field(_G, "require", function(name)
            if name == "systems.FamilySystem" then return family end
            if name == "systems.CharacterSystem" then return cs end
            if name == "core.PlayerContext" then return Context end
            return realRequire(name)
        end)
        cs = module(characterText, "Character")
        -- 两路同样预热规则，不把首次rule注册差异算作state优化。
        cs._modsReady, family._modsReady, cs._nextId = true, true, 1
        return fn(cs, family, field)
    end)
end
local function stateCases(oldText, newText)
    local function run(text)
        local family = module(text, "state-case")
        local state = upvalue(family.register, "state")
        local gs = {}; state(gs)
        local first = copy(gs); state(gs); equal(first, copy(gs), "state.idempotent")
        local backing, log = { tasks = false, nextTaskId = 0 }, {}
        local proxy = setmetatable({}, {
            __index = function(_, k) log[#log + 1] = { "get", k }; return backing[k] end,
            __newindex = function(_, k, v)
                log[#log + 1] = { "set", k, type(v), type(v) == "table" and "table" or v }
                backing[k] = v
            end,
        })
        state({ familyState = proxy }); state({ familyState = proxy })
        return copy({ plain = gs, backing = backing, log = log })
    end
    equal(run(oldText), run(newText), "state.complete-and-metatable-trace")
end
local function correctness(oldText, newText, characterText, worldText)
    test("Character真实路由命中各自Family/Context", function()
        for _, text in ipairs({ oldText, newText }) do
            lane(text, characterText, function(cs, family, field)
                expect(require("systems.FamilySystem") == family
                    and require("systems.CharacterSystem") == cs, "公开require必须返回本路模块")
                local hits, ensures = 0, 0
                local register, ensure = family.register, Context.ensurePerson
                field(family, "register", function(...)
                    hits = hits + 1; return register(...)
                end)
                field(Context, "ensurePerson", function(...)
                    ensures = ensures + 1; return ensure(...)
                end)
                local gs = fixture()
                cs._index(gs, gs.factions[1].characters[1])
                expect(hits == 1 and ensures == 2,
                    "真实_index必须调用本路Family.register一次及Context.ensurePerson两次")
            end)
        end
    end)
    test("state完整状态及元表读写原序", function() stateCases(oldText, newText) end)
    for _, case in ipairs({ "fixture", "wrapped-context", "wrapped-register", "replacement", "world" }) do
        test(case .. "完整世界/随机/公开调用", function()
            local function run(text)
                return lane(text, characterText, function(cs, family, field)
                    local calls, random = {}, {}
                    if case == "wrapped-context" then
                        local real = Context.ensurePerson
                        field(Context, "ensurePerson", function(gs, c)
                            calls[#calls + 1] = { "ensure", c.id, copy(c.personal) }
                            return real(gs, c)
                        end)
                    elseif case == "wrapped-register" then
                        local real = family.register
                        field(family, "register", function(gs, c, t)
                            calls[#calls + 1] = { "register", c.id, copy(c.personal) }
                            return real(gs, c, t)
                        end)
                    end
                    field(math, "random", function(...)
                        local result = table.pack(rawRandom(...))
                        random[#random + 1] = { args = table.pack(...), returns = result }
                        return table.unpack(result, 1, result.n)
                    end)
                    math.randomseed(20261101)
                    local gs = fixture()
                    if case == "world" then gs = module(worldText, "world"); gs.init(2) end
                    cs.ensureInit(gs, true, case ~= "world" and { [3] = true } or nil)
                    if case ~= "world" then
                        expect(#gs.factions[3].characters == 0, "明确空人物名单不可补人才")
                        expect(cs.getById(gs, 50) == gs.factions[2].characters[1], "同ID活人覆盖亡故副本")
                        expect(cs._nextId >= 51, "ID上界不可回退")
                    end
                    family.ensure(gs, { year = -770, month = 1 })
                    Context.restore(gs)
                    if case == "replacement" then
                        local c = copy(gs.factions[1].characters[1])
                        c.personal.history = false; c.personal.provinceId = nil
                        gs.factions[1].characters[1] = c
                        cs.rebuildIndex(gs); family.ensure(gs, { year = -770, month = 1 })
                        expect(cs.getById(gs, c.id) == c and family.find(gs, c.id) == c,
                            "同ID替换必须绑定新对象")
                    end
                    return { state = snapshot(gs, cs, family), random = random, calls = calls }
                end)
            end
            equal(run(oldText), run(newText), case)
        end)
    end
end
local function diagnostic(text, characterText, worldText)
    lane(text, characterText, function(cs, family, field)
        local gs = module(worldText, "diagnostic-world")
        math.randomseed(20261101); gs.init(2)
        local counts, rebuilds = { register = 0, ensurePerson = 0 }, {}
        local register, ensure, rebuild = family.register, Context.ensurePerson, cs.rebuildIndex
        field(family, "register", function(...)
            counts.register = counts.register + 1; return register(...)
        end)
        field(Context, "ensurePerson", function(...)
            counts.ensurePerson = counts.ensurePerson + 1; return ensure(...)
        end)
        field(cs, "rebuildIndex", function(...)
            local r, e = counts.register, counts.ensurePerson
            local result = table.pack(rebuild(...))
            rebuilds[#rebuilds + 1] = { register = counts.register - r, ensurePerson = counts.ensurePerson - e }
            return table.unpack(result, 1, result.n)
        end)
        cs.ensureInit(gs, true)
        expect(counts.register == 272 and counts.ensurePerson == 544,
            "固定seed真实世界应register272/ensure544；0登记表明oracle路由无效，不能报通过")
        expect(#rebuilds == 2 and rebuilds[1].register == 0 and rebuilds[1].ensurePerson == 0
            and rebuilds[2].register == 136 and rebuilds[2].ensurePerson == 272,
            "首扫空/末扫136人登记与双ensure计数必须命中本路实现")
        print("[PersonInitCostProbe] DIAGNOSTIC " .. require("cjson").encode({ calls = counts,
            rebuilds = rebuilds, wrapped = true, performanceEvidence = false }))
    end)
end
local function perf(oldText, newText, characterText, worldText)
    local repeats = math.max(2, math.floor(tonumber(os.getenv("PERSON_INIT_REPEATS")) or 6))
    local iterations = math.max(1, math.floor(tonumber(os.getenv("PERSON_INIT_STATE_ITERATIONS")) or 30000))
    local function stateTimed(text)
        local family = module(text, "perf-state")
        local state = upvalue(family.register, "state")
        local gs = {}; state(gs); collectgarbage("collect")
        local started = os.clock()
        for _ = 1, iterations do state(gs) end
        return (os.clock() - started) * 1000
    end
    local function characterTimed(text, warmRebuild)
        return lane(text, characterText, function(cs, family)
            local gs = module(worldText, "perf-world")
            math.randomseed(20261101); gs.init(2)
            if warmRebuild then
                cs.ensureInit(gs, true)
                family.ensure(gs, { year = -770, month = 1 })
            end
            collectgarbage("collect")
            local started = os.clock()
            if warmRebuild then cs.rebuildIndex(gs) else cs.ensureInit(gs, true) end
            return (os.clock() - started) * 1000
        end)
    end
    for round = 1, repeats do
        local newFirst = round % 2 == 0
        local function pair(fn)
            local a, b
            if newFirst then b = fn(newText); a = fn(oldText) else a = fn(oldText); b = fn(newText) end
            return { oldMs = a, newMs = b }
        end
        local state = pair(stateTimed)
        local ensure = pair(function(text) return characterTimed(text, false) end)
        local rebuild = pair(function(text) return characterTimed(text, true) end)
        print("[PersonInitCostProbe] PERF " .. require("cjson").encode({ round = round,
            order = newFirst and "BA" or "AB", stateIterations = iterations, state = state,
            ensureInit = ensure, warmRebuild = rebuild, wrapped = false, naturalPairs = true,
            owner = false, notPhone = true, fullStartup = false,
            note = "warmRebuild非ensureInit内final同阶段；state微测非整局收益" }))
    end
end
function Start()
    expect(not Preparation.isBusy(), "必须独立入口")
    expect(mode == "correctness" or mode == "diagnostic" or mode == "perf", "非法MODE")
    patched(function(field)
        -- 防御误接：File/槽入口即失败；cache:GetFile仅读取构建后的生产源码。
        field(_G, "File", function() error("PersonInitCostProbe禁止玩家文件API", 0) end)
        for _, key in ipairs({ "save", "saveToSlot", "load", "loadSlot", "deleteSlot", "setLastSlot" }) do
            field(Save, key, function() error("PersonInitCostProbe禁止玩家槽API " .. key, 0) end)
        end
        local oldText = oldSource()
        local newText = source("systems/FamilySystem.lua")
        local characterText = source("systems/CharacterSystem.lua")
        local worldText = source("core/GameState.lua")
        if mode == "perf" then perf(oldText, newText, characterText, worldText)
        elseif mode == "diagnostic" then diagnostic(newText, characterText, worldText)
        else
            field(_G, "pairs", orderedPairs)
            correctness(oldText, newText, characterText, worldText)
            print(string.format("[PersonInitCostProbe] ALL PASS groups=%d assertions=%d；局部Family对照非全仓旧包/手机验收", groups, checks))
        end
    end)
end
