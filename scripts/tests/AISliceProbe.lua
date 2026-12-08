-- 人物/国家AI细切片专项；沿用制作清单0.11 timeslicing/Unciv一致输入研究。
-- 独立Start，不加载main、不写槽。必须由启动器注入17aa38a的真实源码全文：
-- AI_SLICE_OLD_PERSON="$(git show 17aa38a:scripts/systems/PersonAI.lua)"
-- AI_SLICE_OLD_AI="$(git show 17aa38a:scripts/ai/AIManager.lua)"
-- 不是整个17aa38a世界：两旧模块/当前同步/当前maxUnits=1共用当前真实依赖。
-- 固定pairs仅控制测试输入顺序，不排序输出数组；只排除函数、返回诊断的CPU时间。
-- 人物事务/职业候选、国家任命/建设/政策/外交选择/BFS均真实执行。
-- 国家仅将昂贵感知/CB机会与宣战/军令终端替为明确的小测试双，不冒称全世界战争。
-- 失败锁由既有月结栅栏专项负责；本专项不shutdown解锁失败后继续，也不测手机性能。
local Person = require("systems.PersonAI")
local AI = require("ai.AIManager")
local Work = require("core.MonthWork")
local Time = require("core.TimeSystem")
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local Profession = require("systems.ProfessionSystem")
local Config = require("data.FamilyConfig")
local Character = require("systems.CharacterSystem")
local Finance = require("systems.LocalFinance")
local Commandery = require("systems.CommanderySystem")
local Building = require("systems.BuildingSystem")
local Policy = require("systems.PolicySystem")
local Diplomacy = require("systems.DiplomacySystem")
local War = require("systems.WarSystem")
local Intel = require("systems.BorderIntel")
local CB = require("systems.CasusBelli")
local Provinces = require("data.Provinces")
local Factions = require("data.Factions")
-- MilitaryLogistics.install动态导出的字段保持真实表，局部收窄，不关闭诊断。
local Military = require("systems.MilitarySystem") --[[@as table]]
local checks, groups = 0, 0
local group = "bootstrap"
local marker = "AISliceProbe:local-only"
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, text)
    checks = checks + 1
    assert(ok, "[AISliceProbe] " .. group .. " #" .. checks .. " " .. text)
end
local function copy(v, memo)
    if type(v) == "function" then return nil end
    if type(v) ~= "table" then return v end
    memo = memo or {}
    if memo[v] then return memo[v] end
    local out = {}; memo[v] = out
    for k, value in pairs(v) do
        if type(k) ~= "function" and type(value) ~= "function" then out[copy(k, memo)] = copy(value, memo) end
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
        local d = difference(v, b[k], path .. "[" .. tostring(k) .. "]", seen, reverse)
        if d then return d end
    end
    for k in pairs(b) do if a[k] == nil then return path .. " extra[" .. tostring(k) .. "]" end end
    return nil
end
local function equal(a, b, text)
    local d = difference(a, b)
    expect(not d, text .. (d and (" " .. d) or ""))
end
local function localWorld(gs) assert(gs._aiSliceProbe == marker, "测试双拒绝非专项世界") end
local function slot(fn, name)
    assert(debug and debug.getupvalue and debug.setupvalue, "需要真实debug upvalue，禁止手摘决策函数")
    for i = 1, 200 do
        local key, value = debug.getupvalue(fn, i)
        if not key then break end
        if key == name then return i, value end
    end
    error("真实闭包缺少 " .. name .. "；检查构建是否剥离名称", 0)
end
local function child(fn, name) local _, value = slot(fn, name); return value end
-- 正常/断言异常均逆序恢复；失败的MonthWork不被偷偷清锁继续。
local function patched(body)
    local undo = {}
    local function field(owner, key, value)
        local old = owner[key]
        undo[#undo + 1] = function() owner[key] = old; assert(owner[key] == old, "字段恢复失败") end
        owner[key] = value
    end
    local function closure(fn, key, value)
        local i, old = slot(fn, key)
        undo[#undo + 1] = function()
            debug.setupvalue(fn, i, old)
            local _, actual = debug.getupvalue(fn, i)
            assert(actual == old, "闭包恢复失败 " .. key)
        end
        assert(debug.setupvalue(fn, i, value) == key)
    end
    local ok, result = xpcall(function() return body(field, closure) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(result, 0) end
    return result
end
local function baseline(variable, bytes, fingerprint, key, current)
    local source = os.getenv(variable)
    expect(type(source) == "string" and #source > 1000, "必须提供17aa38a真实旧源码全文 " .. variable)
    -- shell $(git show ...)会去掉末尾换行；其余字节必须完全一致，不能传当前源码凑绿。
    source = assert(source):gsub("\n+$", "")
    local hash = 2166136261
    for i = 1, #source do hash = ((hash ~ source:byte(i)) * 16777619) & 0xffffffff end
    expect(#source == bytes and hash == fingerprint, "源码不是17aa38a完整文件 " .. variable)
    local chunk, err = load(source, "@17aa38a/" .. variable, "t", _G)
    expect(chunk ~= nil, "旧源码编译失败 " .. tostring(err))
    local module = assert(chunk)()
    expect(type(module) == "table" and type(module[key]) == "function" and module[key] ~= current[key], "旧/新闭包不独立")
    return module
end
local function orderedPairs(raw)
    return function(t)
        local mt = getmetatable(t)
        if type(mt) == "table" and mt.__pairs then return raw(t) end
        local keys = {}
        for k in raw(t) do
            if type(k) ~= "number" and type(k) ~= "string" then return raw(t) end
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
-- 仅调度接口测试双；真实LOD算法已有SimulationLODProbe/Integration负责。
-- 保留shouldRun/mark/begin/refresh的完整次序，三路执行完全同一机会表。
local function scheduler(gs, mode)
    local s = { calls = {} }
    function s:beginMonth(t) localWorld(gs); self.calls[#self.calls + 1] = { "begin", copy(t) } end
    function s:refreshActivity(t) localWorld(gs); self.calls[#self.calls + 1] = { "refresh", copy(t) } end
    function s:shouldRun(kind, id, channel)
        localWorld(gs)
        local due = mode == "open" or mode == "plan" and channel == "person.plan"
            or mode == "social" and channel == "person.social"
        self.calls[#self.calls + 1] = { "should", kind, id, channel, due }
        return due
    end
    function s:markRun(kind, id, channel)
        localWorld(gs); self.calls[#self.calls + 1] = { "mark", kind, id, channel }
        return true
    end
    return s
end
local function stamp(month) return { year = -770, month = month } end
local function person(id, fid, pid, gender)
    return { id = id, name = "人物" .. id, factionId = fid, gender = gender or "男", alive = true,
        age = 25 + id % 7, ancestryKnown = true, learning = 3, management = 3, intrigue = 3,
        military = 3, diplomacy = 3, admin = 3, diplo = 3,
        personal = { gold = 20, provinceId = pid, living = 100, stress = 0,
            personality = { responsibility = 40, ambition = 40, thrift = 40, trust = 70, courage = 50, grudge = 0 } } }
end
local function faction(id, ids, people)
    return { id = id, name = "夹具国" .. id, fullName = "夹具国" .. id, alive = true,
        capitalId = ids[1], provinces = ids, characters = people, consorts = {},
        leaderId = people[1] and people[1].id, gold = 2500, food = 1000, armySize = 1000,
        stability = 70, morale = 70, prestige = 0, policies = {}, techs = {}, provinceCommanders = {},
        mainUnitId = "light_inf", aiPersonality = "守成" }
end
local function province(id, fid, neighbors, troops)
    return { id = id, name = "夹具省" .. id, ownerId = fid, neighbors = neighbors,
        garrison = troops or 0, terrain = "平原", culture = "华夏", population = 10000,
        baseGold = 10, baseFood = 20, baseGrowthRate = 0, morale = 70, mood = 70 }
end
local function personFixture()
    local people = {
        person(1, 1, 1), person(2, 1, 1), person(3, 1, 2, "女"), person(4, 1, 2),
        person(5, 1, 3, "女"), person(6, 1, 3, "女"), person(7, 1, 4),
        person(8, 1, 5, "女"), person(9, 1, 5), person(10, 1, 5, "女"),
        person(11, 1, 6, "女"), person(12, 1, 6),
    }
    people[1].isRuler = true
    local npcRuler = person(201, 2, 7)
    npcRuler.isRuler = true
    local gs = { _aiSliceProbe = marker, playerCharacterId = 1, playerFactionId = 1,
        factions = { [1] = faction(1, { 1, 2, 3, 4, 5, 6 }, people), [2] = faction(2, { 7 }, { npcRuler }) }, provinces = {},
        factionProvinces = { [1] = { 1, 2, 3, 4, 5, 6 }, [2] = { 7 } }, relations = {}, wars = {}, armies = {}, battles = {} }
    for pid = 1, 7 do gs.provinces[pid] = province(pid, pid == 7 and 2 or 1, {}) end
    Family.ensure(gs, stamp(1))
    for _, c in ipairs(people) do c.personal.lastMarriageProposal = Family.month(stamp(1)) end
    people[2].personal.gold = 0
    expect(Actions.authorizeWork(gs, 1, 15, stamp(1)), "真实预授权失败")
    expect(Actions.startWork(gs, 2, stamp(1)), "真实既有劳动合同失败")
    people[4].personal.lastMarriageProposal = nil
    expect(Actions.proposeMarriage(gs, 4, 3, stamp(1)), "真实既有待答婚提议失败")
    -- 有职位只能排除劳务/自学，不stub候选；无巡查授权，不会伪造职业任务。
    people[5].posts, people[6].posts, people[7].posts = { minister = true }, { censor = true }, { tutor = true }
    people[6].personal.stress = 80
    people[6].personal.living = 0
    people[6].personal.gold = 0
    people[6].motherId = people[5].id
    people[5].personal.personality.responsibility = 80
    people[4].personal.personality.responsibility = 80
    people[7].personal.gold = 0
    Family.house(gs, people[7]).gold = 100
    people[8].learning, people[8].personal.personality.ambition = 8, 80
    people[9].personal.personality.ambition = 70
    -- 独立同省新对象不被8号先生先招为学生；高压力仍保留社交通道，真实提交提婚。
    people[12].personal.lastMarriageProposal = nil
    people[12].personal.stress = Config.stressCrisis
    people[10].training_ = { active = true }
    Profession.ensure(gs)
    return gs
end
local function nationFixture(reverse, urgent)
    local people = {}
    for id = 11, 24 do
        local c = person(id, 1, 1)
        c.management, c.intrigue, c.military, c.diplomacy = 3 + id % 7, 3 + id % 5, 3 + id % 6, 3 + id % 4
        people[#people + 1] = c
    end
    people[1].isRuler = true
    local enemy, neutral, target = person(201, 2, 6), person(301, 3, 8), person(401, 4, 9)
    enemy.isRuler, neutral.isRuler, target.isRuler = true, true, true
    local gs = { _aiSliceProbe = marker, playerCharacterId = 201, playerFactionId = 2, aggression = 2,
        factions = { [1] = faction(1, { 1, 2, 3, 4, 5 }, people), [2] = faction(2, { 6, 7 }, { enemy }),
            [3] = faction(3, { 8 }, { neutral }), [4] = faction(4, { 9 }, { target }) },
        factionProvinces = { [1] = { 1, 2, 3, 4, 5 }, [2] = { 6, 7 }, [3] = { 8 }, [4] = { 9 } },
        provinces = {}, relations = {}, armies = {}, battles = {}, wars = {}, manpower = {},
        warPrep = { ["1>4"] = { attackerId = 1, targetId = 4, monthsLeft = 2, ratioAtStart = 4 } },
        _warScores = { [2] = 40 }, _declared = {} }
    local rules = require("config.GameConfig").AI
    local high = math.ceil(math.max(rules.SUPPLY_THRESHOLD + rules.SUPPLY_MOVE + 50,
        rules.ATTACK_MIN_GARRISON + 50))
    gs.provinces = { [1] = province(1, 1, reverse and { 3, 2, 8, 9 } or { 2, 3, 8, 9 }, high),
        [2] = province(2, 1, { 1, 4 }), [3] = province(3, 1, { 1, 5 }),
        [4] = province(4, 1, { 2, 6, 10 }), [5] = province(5, 1, { 3, 7 }),
        [6] = province(6, 2, { 4 }, 20), [7] = province(7, 2, { 5 }, 10),
        [8] = province(8, 3, { 1 }, 10), [9] = province(9, 4, { 1 }, 10), [10] = province(10, nil, { 4 }) }
    if urgent then gs.factions[1].food = 1; gs.provinces[2].mood = 10 end
    local rel = { atWar = true, value = -50, ally = false, peaceCooldown = 0 }
    gs.relations[1], gs.relations[2] = { [2] = rel }, { [1] = rel }
    Family.ensure(gs, stamp(1)); Profession.ensure(gs); Finance.ensure(gs); Character.rebuildIndex(gs)
    return gs
end
-- 返回值只排CPU诊断；世界字段不设白名单，不忽略流水/军令/任务/家庭/索引别名。
local function businessResult(value)
    local out = copy(value)
    if out and out.channels then for _, channel in pairs(out.channels) do channel.cpuMs = nil end end
    if out then out.necessary = nil end -- 新增必要步骤CPU诊断，不属于业务返回或世界字段。
    return out
end
local function semantic(value, gs)
    if value == gs then return "world" end
    if type(value) == "table" and value.id then return { id = value.id } end
    if type(value) == "table" and value.gameState == gs then return "month-index" end
    return copy(value)
end
local function observeFunction(original, name, gs, calls)
    return function(...)
        local args, values = table.pack(...), {}
        for i = 1, args.n do values[i] = semantic(args[i], gs) end
        calls[#calls + 1] = { name = name, args = values, n = args.n }
        local result = table.pack(original(...))
        local returned = {}
        for i = 1, result.n do returned[i] = semantic(result[i], gs) end
        calls[#calls + 1] = { name = name .. ":return", values = returned, n = result.n }
        return table.unpack(result, 1, result.n)
    end
end
local function observe(field, owner, key, label, gs, calls)
    field(owner, key, observeFunction(assert(owner[key], "缺函数 " .. key), label .. "." .. key, gs, calls))
end
local function observed(calls, name, predicate)
    for _, entry in ipairs(calls) do
        if entry.name == name and (not predicate or predicate(entry)) then return true end
    end
    return false
end
local function workRun(fn, prefix)
    Work.configure(6, 1)
    local finished, stages = 0, {}
    Work.start(group, function() fn(); finished = finished + 1 end)
    local pumps, previous = 0, 0
    while Work.getStatus().status == "running" do
        Work.pump(); pumps = pumps + 1
        local status = Work.getStatus()
        expect(status.status ~= "failed", tostring(status.error))
        expect(status.units - previous <= 1, "maxUnits=1跨越多个安全单元")
        previous = status.units
        if status.status == "running" then stages[status.stage] = true end
        expect(pumps < 30000, "切片不收敛")
    end
    local status = Work.getStatus()
    expect(status.status == "finished" and finished == 1 and status.slices > 1, "未真实跨pump完成一次")
    local matched = false
    for stage in pairs(stages) do
        if stage:sub(1, #prefix) == prefix and stage ~= "faction.complete" then matched = true end
    end
    expect(matched, "未在内部" .. prefix .. "安全点真正running/yield；外围complete不算")
    return stages
end
local function execute(module, kind, mode, sliced, reverse, urgent)
    return patched(function(field, closure)
        field(Character, "_nextId", Character._nextId)
        local gs = kind == "person" and personFixture() or nationFixture(reverse, urgent)
        local calls, messages, randoms, months = {}, {}, {}, {}
        local lod = scheduler(gs, mode)
        gs.addMessage = function(...) messages[#messages + 1] = copy(table.pack(...)) end
        field(Provinces, "byId", gs.provinces)
        field(Factions, "getById", function(id) return gs.factions[id] end)
        local rng = math.random
        math.randomseed(20261101)
        field(math, "random", function(...)
            local args, values = table.pack(...), table.pack(rng(...))
            -- 国家夹具的可控机会流：让外交/战略机会真实进入，不改决策公式。
            -- 无参仍消费一次真实RNG；返回压到[0,.01)，整数参数仍原样返回。
            if kind == "faction" and args.n == 0 then values[1] = values[1] * 0.01 end
            randoms[#randoms + 1] = { args = args, values = copy(values) }
            return table.unpack(values, 1, values.n)
        end)
        local specs
        if kind == "person" then
            specs = { { Actions, "Actions", { "authorizeWork", "settle", "requestSupport", "respondMarriage", "care", "support", "deposit",
                "hasWork", "startWork", "startStudy", "startRest", "proposeMarriage" } },
                { Profession, "Profession", { "decide", "canStart", "choose", "start" } } }
            local decide = child(module.processMonth, "decide")
            for _, name in ipairs({ "careTarget", "propose" }) do
                closure(decide, name, observeFunction(child(decide, name), "person." .. name, gs, calls))
            end
            for _, name in ipairs({ "answerProposal", "familyDuty" }) do
                closure(module.processMonth, name, observeFunction(child(module.processMonth, name), "person." .. name, gs, calls))
            end
        else
            -- 终端测试双只接受本夹具；选择逻辑/BFS/后续读取仍是真实AI闭包。
            field(Intel, "ratio", function(g) localWorld(g); return 4, 400, 100 end)
            field(CB, "evaluate", function(g) localWorld(g); return 1 end)
            field(War, "findWar", function(g, _, targetId)
                localWorld(g); return g._warScores[targetId] and { target = targetId } or nil
            end)
            field(War, "getScore", function(g, war) localWorld(g); return g._warScores[war.target] or 0 end)
            field(Diplomacy, "declareWar", function(g, fid, targetId)
                localWorld(g)
                local row = g.relations[fid] or {}; g.relations[fid] = row
                local reverseRow = g.relations[targetId] or {}; g.relations[targetId] = reverseRow
                local r = row[targetId] or { value = -50, ally = false }
                row[targetId], reverseRow[fid], r.atWar = r, r, true
                g._warScores[targetId] = 40
                g._declared[#g._declared + 1] = { from = fid, target = targetId }
                g.addMessage("夹具宣战终端 " .. fid .. ">" .. targetId, "probe")
                return true
            end)
            field(Military, "moveArmy", function(g, fid, from, to, size)
                localWorld(g)
                local p = assert(g.provinces[from])
                assert(size > 0 and p.garrison >= size, "军令重复/超额扣兵")
                p.garrison = p.garrison - size
                g.armies[#g.armies + 1] = { factionId = fid, from = from, to = to, size = size }
                return true
            end)
            specs = { { Diplomacy, "Diplomacy", { "canDeclareWar", "declareWar", "isAtWar", "isAlly", "getRelationValue", "improveRelation" } },
                { Intel, "Intel", { "ratio" } }, { CB, "CB", { "evaluate" } },
                { Character, "Character", { "candidatesFor", "getHolder", "appoint" } },
                { Finance, "Finance", { "current", "appointment", "appoint" } },
                { Commandery, "Commandery", { "stats", "holderOf", "setHolder" } },
                { Building, "Building", { "listProvinces", "get", "build" } },
                { Policy, "Policy", { "getAxisIndex", "setAxis" } },
                { Military, "Military", { "controlledProvinces", "moveArmy" } },
                { Profession, "Profession", { "isReservedProvince" } } }
            for _, name in ipairs({ "aiHandleWars", "aiAdvanceWarPrep", "aiEvaluateWar", "aiImproveRelations", "aiBuild", "aiPolicy",
                "aiAppoint", "aiAppointLocal", "aiConductWar" }) do
                closure(module.processAI, name, observeFunction(child(module.processAI, name), "faction." .. name, gs, calls))
            end
        end
        for _, spec in ipairs(specs) do
            for _, key in ipairs(spec[3]) do observe(field, spec[1], key, spec[2], gs, calls) end
        end
        for month = 2, 3 do
            Time.restore({ year = -770, month = month, day = 1, hour = 0, paused = true })
            local result = {}
            local function business()
                if kind == "person" then result = module.processMonth(gs, stamp(month), lod)
                else result = module.processAI(gs, 1, nil, lod, stamp(month)) end
            end
            if sliced then
                local stages = workRun(business, kind .. ".")
                if kind == "person" and month == 2 and (mode == "open" or mode == "social") then
                    expect(stages["person.marriage-candidate"], "提婚候选安全点未真实yield")
                    expect(stages["person.care-candidate"], "关怀候选安全点未真实yield")
                elseif kind == "faction" and month == 2 then
                    expect(stages["faction.war-bfs-expand"], "BFS出队扩展安全点未真实yield")
                    expect(stages["faction.war-bfs-backtrack"], "BFS回溯安全点未真实yield")
                end
                local before = copy({ gs = gs, calls = calls, messages = messages, randoms = randoms,
                    result = businessResult(result), lod = lod, status = Work.getStatus() })
                for _ = 1, 3 do Work.pump() end
                equal(copy({ gs = gs, calls = calls, messages = messages, randoms = randoms,
                    result = businessResult(result), lod = lod, status = Work.getStatus() }), before, "完成后重复pump重做事务/随机/消息")
                Work.release(); Work.configure(6, 256)
            else business() end
            if kind == "person" then
                expect(result.settlement.wages >= Config.wage, "真实工资未进入结算")
                local task = Family.task(gs, Family.live(gs, 2))
                expect(task and task.progress == month - 1, "既有任务进度/身份被续点重置")
                if month == 2 then
                    expect(Family.live(gs, 3).spouseId == 4 and Family.live(gs, 4).spouseId == 3, "未真实答婚")
                    expect(result.authorizations > 0, "NPC季度授权未在作业内真实提交")
                    expect(result.support > 0 and result.deposits > 0, "家庭职责未真实转账/存入家庭金")
                    expect(result.requests > 0 and observed(calls, "Actions.requestSupport:return", function(e) return e.values[1] == true end), "未真实求助")
                    if mode == "open" or mode == "social" then
                        expect(result.care > 0, "社交通道未真实关怀")
                        expect(result.proposals > 0 and observed(calls, "Actions.proposeMarriage:return", function(e) return e.values[1] == true end), "未真实扫描新提婚候选并提交提议")
                    end
                    if mode == "open" or mode == "plan" then
                        expect(observed(calls, "Profession.canStart") and observed(calls, "Profession.start:return", function(e) return e.values[1] == true end), "未真实评估/启动职业候选")
                    end
                end
                local duplicateBefore = copy({ gs = gs, messages = messages, randoms = randoms, calls = calls, lod = lod })
                expect(module.processMonth(gs, stamp(month), lod).duplicate, "同月入口未去重")
                equal(copy({ gs = gs, messages = messages, randoms = randoms, calls = calls, lod = lod }), duplicateBefore, "同月重复入口重结工资/候选")
            else
                expect(observed(calls, "Character.appoint:return", function(e) return e.values[1] == true end), "未执行真实中央任命")
                expect(observed(calls, "Finance.appoint:return", function(e) return e.values[1] == true end), "未执行真实地方任命")
                if mode == "open" or urgent then
                    expect(observed(calls, "Building.build:return", function(e) return e.values[1] == true end), "未执行真实建设事务")
                end
                if mode == "open" then
                    expect(observed(calls, "Diplomacy.improveRelation:return", function(e) return e.values[1] == true end), "未进入真实外交扣费/消息")
                end
                if month == 2 then
                    expect(gs.warPrep["1>4"].monthsLeft == 1, "备战未真实推进")
                    expect(#gs.armies == 1 and gs.armies[1].from == 1 and gs.armies[1].to == (reverse and 3 or 2), "真实BFS未保留等距邻接优先序")
                else expect(#gs._declared == 1 and gs._declared[1].target == 4, "必要备战期满未进入宣战终端") end
            end
            months[#months + 1] = copy({ world = gs, calls = calls, messages = messages, randoms = randoms,
                result = businessResult(result), lod = lod })
        end
        if kind == "faction" and mode == "open" then expect(#randoms > 0 and #messages > 0, "随机/消息轨迹空跑") end
        return months
    end)
end
local function run()
    expect(not Work.isBusy(), "只能在独立入口运行，不能借用正在运行的玩家局")
    patched(function(field)
        field(_G, "pairs", orderedPairs(pairs))
        local oldPerson = baseline("AI_SLICE_OLD_PERSON", 20332, 1336031846, "processMonth", Person)
        local oldAI = baseline("AI_SLICE_OLD_AI", 57763, 2854928821, "processAI", AI)
        local function compare(module, old, kind, mode, reverse, urgent)
            groups = groups + 1
            group = kind .. "/" .. mode .. (reverse and "/reverse" or "") .. (urgent and "/urgent" or "")
            print("[AISliceProbe] GROUP " .. group)
            local legacy = execute(old, kind, mode, false, reverse, urgent)
            local synchronous = execute(module, kind, mode, false, reverse, urgent)
            local sliced = execute(module, kind, mode, true, reverse, urgent)
            equal(synchronous, legacy, "当前同步≠17aa38a（完整夹具世界/消息/随机/调用原序/LOD）")
            equal(sliced, synchronous, "maxUnits=1≠同步（完整夹具世界/消息/随机/调用原序/LOD）")
            print("[AISliceProbe] PASS " .. group)
        end
        for _, mode in ipairs({ "open", "closed", "plan", "social" }) do compare(Person, oldPerson, "person", mode) end
        compare(AI, oldAI, "faction", "open")
        compare(AI, oldAI, "faction", "open", true)
        compare(AI, oldAI, "faction", "closed")
        compare(AI, oldAI, "faction", "closed", false, true)
    end)
end
function Start()
    local savedTime = Time.getState()
    local ok, err = xpcall(run, trace)
    if not Work.isBusy() then Time.restore(savedTime); Work.configure(6, 256) end
    if not ok then print("[AISliceProbe] FAIL " .. group .. " " .. tostring(err)); error(err, 0) end
    print(string.format("[AISliceProbe] ALL PASS %d组 %d断言；局部真实调用对照，非全世界/手机性能验收", groups, checks))
    engine:Exit()
end
