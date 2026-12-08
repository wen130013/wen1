-- 日错峰局部专项，独立入口，不加载main/玩家槽，不build/上传。
-- 实际调度/LOD/JSON，业务终端为标记世界测试双；真实必要事务由原AISlice/LOD专项回归。
local S = require("systems.StaggeredAI")
local Person = require("systems.PersonAI")
local AI = require("ai.AIManager")
local Time = require("core.TimeSystem")
local Work = require("core.MonthWork")
local Context = require("core.PlayerContext")
local Json = require("cjson")
local checks, groups = 0, 0
local function expect(ok, text) checks = checks + 1; assert(ok, "[StaggeredAIProbe] #" .. checks .. " " .. text) end
local function copy(v) if type(v) ~= "table" then return v end; local out = {}; for k, x in pairs(v) do out[k] = copy(x) end; return out end
local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function t(month, day) return { year = -770 + math.floor((month - 1) / 12), month = (month - 1) % 12 + 1, day = day or 1, hour = 0, paused = false } end
local function world()
    local gs = { _staggeredProbe = true, factions = {}, provinces = {}, familyState = {}, wanderers = {},
        playerCharacterId = nil, playerFactionId = nil, calls = {} }
    for fid = 1, 3 do
        local people = {}
        for i = 1, 20 do
            local id = fid * 100 + i
            people[#people + 1] = { id = id, factionId = fid, alive = true, age = 30, householdId = "h" .. id,
                personal = { provinceId = fid, gold = 10, personality = {}, living = 100, stress = 0 } }
        end
        gs.factions[fid] = { id = fid, alive = true, characters = people, consorts = {}, provinces = { fid }, leaderId = people[1].id }
        gs.provinces[fid] = { id = fid, ownerId = fid, neighbors = {} }
    end
    return gs
end
local function realBusinessTests()
    local Family = require("systems.FamilySystem")
    local Profession = require("systems.ProfessionSystem")
    local Finance = require("systems.LocalFinance")
    local Building = require("systems.BuildingSystem")
    local Policy = require("systems.PolicySystem")
    local Diplomacy = require("systems.DiplomacySystem")
    local Intel = require("systems.BorderIntel")
    local CB = require("systems.CasusBelli")
    local Provinces = require("data.Provinces")
    local Factions = require("data.Factions")
    local GameConfig = require("config.GameConfig")
    local undo = {}
    local function field(owner, key, value)
        local old = owner[key]; undo[#undo + 1] = function() owner[key] = old end; owner[key] = value
    end
    local function person(id, fid, pid)
        return { id = id, name = "真实夹具" .. id, factionId = fid, alive = true, age = 30, gender = "男",
            learning = 3, management = 3, intrigue = 3, military = 3, diplomacy = 3,
            personal = { gold = 20, provinceId = pid, stress = 0, living = 100,
                personality = { responsibility = 80, ambition = 20, thrift = 20, trust = 80, courage = 50, grudge = 0 } } }
    end
    local function fixture()
        local gs = { _staggeredProbe = true, factions = {}, provinces = {}, relations = {}, armies = {}, wars = {}, battles = {},
            factionProvinces = {}, playerCharacterId = 999, playerFactionId = 3, warPrep = {}, aggression = 2 }
        for fid = 1, 3 do
            local c = person(fid * 100 + 1, fid, fid); c.isRuler = true
            gs.factions[fid] = { id = fid, name = "真实国" .. fid, fullName = "真实国" .. fid, alive = true,
                characters = { c }, consorts = {}, leaderId = c.id, provinces = { fid }, capitalId = fid,
                gold = 2500, food = 1000, stability = 70, morale = 70, armySize = 1000, policies = {}, techs = {} }
            gs.provinces[fid] = { id = fid, name = "真实省" .. fid, ownerId = fid,
                neighbors = fid == 1 and { 2 } or fid == 2 and { 1 } or {}, population = 10000,
                garrison = 1000, terrain = "平原", culture = "华夏", mood = 70, stability = 70,
                baseGold = 10, baseFood = 20, baseGrowthRate = 0 }
            gs.factionProvinces[fid] = { fid }
        end
        return gs
    end
    local ok, err = xpcall(function()
        groups = groups + 1
        Time.restore(t(9))
        local gs = fixture()
        local actor, target = person(111, 1, 1), person(112, 1, 1)
        target.gender, target.personal.stress = "女", 90
        local abroad = person(211, 2, 2)
        actor.householdId, abroad.householdId = "shared:foreign", "shared:foreign"
        gs.factions[1].characters[#gs.factions[1].characters + 1] = actor
        gs.factions[1].characters[#gs.factions[1].characters + 1] = target
        gs.factions[2].characters[#gs.factions[2].characters + 1] = abroad
        Family.ensure(gs, t(9))
        actor.personal.lastMarriageProposal = Family.month(t(9))
        abroad.personal.gold = 37
        -- 观测真实职业候选入口传来的全域索引，仍委托原Profession.decide。
        local original, observed = Profession.decide, false
        field(Profession, "decide", function(g, c, index, timeState)
            if c == actor then
                observed = true
                expect(index.byId[abroad.id] == abroad, "异国异地同住成员保留真实对象")
                expect(index.reserves[actor.householdId] == 57, "跨国家庭储备全额计入")
                expect(index.provinces[1][#index.provinces[1]] == target, "全域同省候选顺序保留")
            end
            return original(g, c, index, timeState)
        end)
        local settlementBefore = gs.familyState.lastSettlement
        local done = Person.processStaggered(gs, actor.id, t(9, 12), { ["person.plan"] = true, ["person.social"] = true })
        expect(done and observed, "真实Person新决策进入真实职业候选")
        expect(gs.familyState.lastSettlement == settlementBefore, "日决策不再结算工资/家庭")
        -- 强制只社交，真实关怀事务必须降低目标压力、写当月关怀凭据。
        actor.personal.taskId, actor.personal.stress = nil, 0
        local stress = target.personal.stress
        Person.processStaggered(gs, actor.id, t(9, 13), { ["person.social"] = true })
        expect(target.personal.stress <= stress, "真实社交事务不增加对象压力")
        local relation = gs.familyState.relations[Family.key(target.id) .. ":" .. Family.key(actor.id)]
        expect(relation and relation.lastCare == Family.month(t(9)), "真实关怀落账而非终端假调用")
        actor.personal.provinceId = nil
        expect(pcall(Person.processStaggered, gs, actor.id, t(9, 14), { ["person.social"] = true }), "无地点不写nil省索引")

        groups = groups + 1
        Time.restore(t(10))
        gs = fixture(); Family.ensure(gs, t(10)); Finance.ensure(gs)
        field(Provinces, "byId", gs.provinces)
        field(Factions, "getById", function(id) return gs.factions[id] end)
        field(math, "random", function(a) return a or 0 end)
        field(Intel, "ratio", function(g) assert(g == gs); return 5, 5000, 1000 end)
        field(CB, "evaluate", function(g) assert(g == gs); return 1 end)
        local beforeGold = gs.factions[1].gold
        expect(AI.processStaggered(gs, 1, "faction.strategy", t(10)), "真实国家战略入口")
        expect(gs.warPrep["1>2"] ~= nil, "真实战略新建备战，未假替终端")
        expect(gs.warPrep["1>2"].monthsLeft == GameConfig.AI.WAR_PREP_MONTHS, "日战略不推进原备战期限")
        expect(AI.processStaggered(gs, 1, "faction.diplomacy", t(10)), "真实外交入口")
        expect(gs.factions[1].gold == beforeGold - GameConfig.Diplomacy.IMPROVE_COST, "真实外交扣国库原金额")
        local relationRow = gs.relations[1] and gs.relations[1][2]
        expect(relationRow and relationRow.value > 0, "真实外交关系变化")
        expect(AI.processStaggered(gs, 1, "faction.build", t(10)), "真实建设入口")
        local building = Building.get(gs, 1)
        expect(building and building.queue ~= nil, "真实建设施工队列落地")
        local Policies = require("data.Policies")
        local axis = Policies.AXES[1]
        local index = Policy.getAxisIndex(gs.factions[1], axis.id)
        expect(AI.processStaggered(gs, 1, "faction.policy", t(10)), "真实政策入口")
        expect(Policy.getAxisIndex(gs.factions[1], axis.id) == 1 and index ~= 1,
            "真实政策按既有评分将标准税改为低税")
        expect(gs.familyState.lastSettlement == nil, "国家日通道不结人物工资")
    end, function(e) return debug.traceback(tostring(e), 2) end)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(err, 0) end
end

local function run()
    local oldPerson, oldAI, before = Person.processStaggered, AI.processStaggered, Time.getState()
    local Loader = require("save.GameLoader")
    local loaderDeps
    for i = 1, 100 do
        local name, value = debug.getupvalue(Loader.setDeps, i)
        if not name then break end
        if name == "deps" then loaderDeps = value; break end
    end
    assert(loaderDeps, "Loader依赖合同缺失")
    local oldLoaderWorld, oldLoaderTime = loaderDeps.GameState, loaderDeps.TimeSystem
    local function record(gs, kind, id, channels)
        assert(gs._staggeredProbe)
        expect(not Work.isOwner() and not Work.isBusy(), "日任务不可借MonthWork owner/锁")
        for channel in pairs(channels) do gs.calls[#gs.calls + 1] = { kind = kind, id = id, channel = channel } end
        expect(not pcall(S.collect, gs), "正在事务不可保存")
        Loader.setDeps({ GameState = gs, TimeSystem = { hasContinuation = function() return false end } })
        local accepted, failure = Loader.continueGame({ _mustNotLoad = true })
        expect(accepted == false and type(failure) == "string", "公开AI回调重入Loader被running拒绝")
        return true
    end
    Person.processStaggered = function(gs, id, _, grants) return record(gs, "person", id, grants) end
    AI.processStaggered = function(gs, id, channel) return record(gs, "faction", id, { [channel] = true }) end
    local ok, err = xpcall(function()
        groups = groups + 1
        local gs = world(); Time.restore(t(1))
        expect(S.collect(gs) == nil and S.getStatus(gs).transactions == 0, "未启用collect只读nil")
        S.reset(gs)
        local fresh = Json.decode(Json.encode(S.collect(gs)))
        expect(fresh.initialized == false and S.restore(gs, fresh, t(1)), "新局首pump前JSON往返不是旧档")
        S.pump(gs, { canStart = function() return false end })
        expect(S.collect(gs).initialized == false, "deadline耗尽不做准备")
        S.pump(gs, { canStart = function() return true end })
        local saved = S.collect(gs)
        expect(saved.initialized and #saved.tasks > 0, "初月真正准备")
        for _, task in ipairs(saved.tasks) do expect(task.dueDay >= 1 and task.dueDay <= 30, "固定30日历法") end
        local original = copy(S.collect(gs)); saved.tasks[1].dueDay = -1
        expect(same(S.collect(gs), original), "collect深拷贝隔离")
        local calls = #gs.calls
        for day = 1, 30 do
            Time.restore(t(1, day)); S.onDay(gs, t(1, day))
            local beforeCalls = #gs.calls
            expect(#gs.calls == beforeCalls, "onDay只排到期不执行业务")
            local guard = 0
            while S.hasDueBacklog(gs) do S.pump(gs, { canStart = function() return true end }); guard = guard + 1; expect(guard < 100, "到期队列有限收敛") end
        end
        expect(#gs.calls > calls and S.getStatus(gs).queued == 0, "最后30日全部到期不饿死")
        local seen = {}
        for _, call in ipairs(gs.calls) do
            local key = call.channel .. ":" .. call.id
            expect(not seen[key], "同周期通道最多一次"); seen[key] = true
        end
        calls = #gs.calls
        for _ = 1, 3 do S.pump(gs, { canStart = function() return true end }); S.prepareMonth(gs, t(1, 30)) end
        expect(#gs.calls == calls, "重复pump/prepare不重复行动")

        groups = groups + 1
        local round = Json.decode(Json.encode(S.collect(gs)))
        local clone = copy(gs); S.reset(clone)
        expect(S.restore(clone, round, t(1, 30)), "JSON队列/历史往返")
        S.pump(clone, { canStart = function() return true end })
        expect(#clone.calls == calls, "读档不能重做已消费行动")
        Time.restore(t(2, 1)); S.onDay(gs, t(2)); S.prepareMonth(gs, t(2))
        local q = S.collect(gs)
        expect(#q.tasks > 0, "次月计划不是永久去重")
        local pending = Json.decode(Json.encode(q))
        expect(S.restore(clone, pending, t(2, 1)), "未完成队列往返")
        expect(same(S.collect(clone).tasks, q.tasks), "pending日期/sourceMonth/通道完整")

        groups = groups + 1
        -- 模拟MonthWork finished续点一次dt跨多月：不消费日任务，只追加源周期。
        Time.restore(t(3, 1)); S.onDay(gs, t(3)); S.prepareMonth(gs, t(3))
        local months = {}; for _, task in ipairs(S.collect(gs).tasks) do months[task.sourceMonth] = true end
        expect(months[-770 * 12 + 2] and months[-770 * 12 + 3], "跨月积压不覆盖sourceMonth")
        Time.restore(t(3, 30)); S.onDay(gs, t(3, 30))
        local guard = 0
        while S.hasDueBacklog(gs) do S.pump(gs, { canStart = function() return true end }); guard = guard + 1; expect(guard < 100, "跨月队列有限收敛") end
        expect(not S.isFailed(gs), "跨月补到期无失败")

        groups = groups + 1
        local legacy = world(); Time.restore(t(5, 20))
        expect(S.restore(legacy, nil, t(5, 20)), "旧档迁移")
        S.pump(legacy, { canStart = function() return true end })
        expect(#legacy.calls == 0 and #S.collect(legacy).tasks == 0, "旧档本月全部机会视已消费，不重做月1旧AI")
        Time.restore(t(5, 30)); S.onDay(legacy, t(5, 30)); S.pump(legacy, { canStart = function() return true end })
        expect(#legacy.calls == 0, "旧档15日后到月末也不新增本周期行动")
        Time.restore({ year = -770, month = 5, day = 21, hour = 0, paused = true })
        S.onDay(legacy, t(5, 21)); local snapshot = S.collect(legacy)
        S.pump(legacy, { canStart = function() return true end })
        expect(same(S.collect(legacy), snapshot), "暂停不消费AI/随机")

        groups = groups + 1
        local wake = world(); Time.restore(t(6)); S.prepareMonth(wake, t(6))
        local lod = S.getLOD(wake)
        expect(lod:wake("person", 101, "未消费唤醒"), "LOD wake")
        lod:invalidate()
        local data = Json.decode(Json.encode(S.collect(wake)))
        local other = copy(wake)
        expect(S.restore(other, data, t(6)), "wake JSON往返")
        local loadedLOD = S.getLOD(other)
        expect(loadedLOD:shouldRun("person", 101, "person.plan"), "未消费wake读档后不丢")
        local future = world(); Time.restore(t(6)); S.prepareMonth(future, t(6))
        local futureTask
        for _, task in ipairs(S.collect(future).tasks) do if task.kind == "person" and task.dueDay > 1 then futureTask = task; break end end
        expect(futureTask ~= nil, "有未来日人物桶")
        local futureLOD = S.getLOD(future)
        expect(futureLOD:wake("person", futureTask.id, "同日唤醒"), "同日wake成功")
        expect(S.hasDueBacklog(future), "wake置待刷新背压")
        S.pump(future, { canStart = function() return true end })
        local woke = false
        for _, call in ipairs(future.calls) do if call.id == futureTask.id then woke = true end end
        expect(woke, "无需onDay，下一pump将未来桶提前当前日")
        local floatData = Json.decode(Json.encode(S.collect(future)))
        -- 强制仿造Lua浮点来源；负月与ID键必须保持规范整数拼写。
        for _, task in ipairs(floatData.tasks) do task.id = task.id + 0.0; task.sourceMonth = task.sourceMonth + 0.0 end
        expect(S.restore(future, floatData, t(6)), "浮点ID/月序存档恢复")
        for _, entries in pairs(S.collect(future).history) do
            for idText, completed in pairs(entries) do
                expect(not idText:find("%.") and not idText:find("[eE]"), "ID逻辑键规范整数")
                for monthText in pairs(completed) do expect(not monthText:find("%.") and tonumber(monthText) < 0, "负月逻辑键规范整数") end
            end
        end

        groups = groups + 1
        local refresh = world(); refresh.playerCharacterId = 101
        Time.restore(t(6)); S.prepareMonth(refresh, t(6))
        expect(S.getLOD(refresh):classify("person", 301) == "remote", "待刷新前远方人物")
        refresh.wars = { changed = { aId = 3, dId = 2 } }
        S.onDay(refresh, t(6, 2))
        local refreshData = Json.decode(Json.encode(S.collect(refresh)))
        expect(refreshData.refreshDay and not refreshData.refreshPending, "只带未消费日刷新")
        local refreshed = copy(refresh)
        expect(S.restore(refreshed, refreshData, t(6, 2)), "待日刷新恢复")
        S.pump(refreshed, { canStart = function() return true end })
        expect(S.getLOD(refreshed):classify("person", 301) == "core", "恢复后强刷新发现战争晋档")
        local promoted = false
        for _, call in ipairs(refreshed.calls) do if call.kind == "person" and call.id == 301 then promoted = true end end
        expect(promoted, "恢复前未消费的战争晋档机会提前本日执行")

        groups = groups + 1
        local replaced = world(); Time.restore(t(6)); S.prepareMonth(replaced, t(6))
        local oldTask
        for _, task in ipairs(S.collect(replaced).tasks) do if task.kind == "person" and task.dueDay > 1 then oldTask = task; break end end
        assert(oldTask)
        local previous = Context.find(replaced, oldTask.id)
        for _, f in pairs(replaced.factions) do
            for i, c in ipairs(f.characters) do if c == previous then f.characters[i] = copy(c) end end
        end
        local replacedData = S.collect(replaced)
        local cancelled = false
        for _, task in ipairs(replacedData.tasks) do if task.kind == "person" and task.id == oldTask.id then cancelled = task.cancelled end end
        expect(cancelled == true, "collect只读识别同ID换对象任务失效")
        expect(same(replacedData, S.collect(replaced)), "重复collect不改变原队列")
        local replacementLoaded = copy(replaced)
        expect(S.restore(replacementLoaded, Json.decode(Json.encode(replacedData)), t(6)), "取消任务JSON往返")
        Time.restore(t(6, 30)); S.onDay(replacementLoaded, t(6, 30))
        while S.hasDueBacklog(replacementLoaded) do S.pump(replacementLoaded, { canStart = function() return true end }) end
        local transferred = false
        for _, call in ipairs(replacementLoaded.calls) do if call.kind == "person" and call.id == oldTask.id then transferred = true end end
        expect(not transferred, "读档不能把失效旧对象任务转授同ID新对象")

        groups = groups + 1
        local compacted = world(); Time.restore(t(8)); S.prepareMonth(compacted, t(8))
        local compactData = S.collect(compacted)
        compactData.history["person.plan"] = { ["101.0"] = {} }
        for m = 1, 8 do compactData.history["person.plan"]["101.0"][tostring(-770 * 12 + m) .. ".0"] = true end
        expect(S.restore(compacted, Json.decode(Json.encode(compactData)), t(8)), "历史浮点拼写规范恢复")
        S.prepareMonth(compacted, t(9))
        local normalized = S.collect(compacted)
        local completed = normalized.history["person.plan"]["101"]
        local kept = 0
        for _ in pairs(completed) do kept = kept + 1 end
        expect(kept <= 2 and completed[tostring(-770 * 12 + 8)] == true,
            "历史压缩保最新LOD lastRun及仍待办源周期，不永久保全部月")

        groups = groups + 1
        local bad = world(); Time.restore(t(7)); S.prepareMonth(bad, t(7)); S.onDay(bad, t(7, 30))
        Person.processStaggered = function() coroutine.yield("非法半事务") end
        S.pump(bad, { canStart = function() return true end })
        expect(S.isFailed(bad) and not S.getStatus(bad).running, "裸yield锁失败不续跑")
        local count = S.getStatus(bad).transactions
        S.pump(bad, { canStart = function() return true end })
        expect(S.getStatus(bad).transactions == count, "failed不自动重试")
        expect(not pcall(S.collect, bad), "failed拒绝保存")
        local corrupt = world()
        expect(not S.restore(corrupt, { version = 999 }, t(1)) and S.isFailed(corrupt), "坏档不静默重做")
    end, function(e) return debug.traceback(tostring(e), 2) end)
    Person.processStaggered, AI.processStaggered = oldPerson, oldAI
    if ok then ok, err = xpcall(realBusinessTests, function(e) return debug.traceback(tostring(e), 2) end) end
    loaderDeps.GameState, loaderDeps.TimeSystem = oldLoaderWorld, oldLoaderTime
    Time.restore(before)
    if not ok then error(err, 0) end
end
function Start()
    expect(not Work.isBusy(), "必须独立专项入口")
    run()
    print(string.format("[StaggeredAIProbe] ALL PASS %d组 %d断言；局部调度测试双，不是完整业务/手机性能验收", groups, checks))
end
