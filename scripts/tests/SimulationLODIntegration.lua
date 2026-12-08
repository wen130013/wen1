-- LOD正式接线专项：真实入口/真实闭包，局部世界；不加载main、不写槽、不访问网络。
-- 官方统一构建后运行 tests/SimulationLODIntegration.lua。
-- 可选 LOD_OLD_PERSON / LOD_OLD_AI = 改前模块源码全文（不是路径）；未提供明确SKIP。
-- 沿用MonthOptimizationProbe的debug.getupvalue/xpcall/finally模式，不复制决策函数。
local Person = require("systems.PersonAI")
local AI = require("ai.AIManager")
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local Profession = require("systems.ProfessionSystem")
local Config = require("data.FamilyConfig")
local LOD = require("systems.SimulationLOD")
local Intel = require("systems.BorderIntel")
local Diplomacy = require("systems.DiplomacySystem")
local Warning = require("systems.WarWarning")
local token, checks, groups, failures = {}, 0, 0, 0
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, message) assert(ok, message); checks = checks + 1 end
local function near(a, b, message) expect(math.abs(a - b) < 0.0000001, message) end
local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function test(name, fn)
    groups = groups + 1
    local ok, err = xpcall(fn, trace)
    if ok then print("[SimulationLODIntegration] PASS " .. name)
    else failures = failures + 1; print("[SimulationLODIntegration] FAIL " .. name .. " " .. tostring(err)) end
end
---@param gs table
local function localWorld(gs) assert(gs._lodIntegration == token, "stub拒绝非专项世界") end
---@param fn function
---@param name string
---@return integer, any
local function slot(fn, name)
    assert(debug and debug.getupvalue and debug.setupvalue, "需真实闭包debug API，禁止手摘函数冒充")
    for i = 1, 200 do
        local key, value = debug.getupvalue(fn, i)
        if not key then break end
        if key == name then return i, value end
    end
    error("找不到真实闭包 " .. name .. "，请确认构建未剥离名称", 0)
end
local function child(fn, name) local _, value = slot(fn, name); return value end
-- 同一upvalue可能被嵌套替换，逆序逐个还原；任何断言/业务异常也走finally。
local function patched(body)
    ---@type function[]
    local undo = {}
    local function field(owner, key, value)
        local old = owner[key]
        undo[#undo + 1] = function() owner[key] = old; assert(owner[key] == old, "字段恢复失败") end
        owner[key] = value
    end
    local function closure(fn, name, value)
        local i, old = slot(fn, name)
        undo[#undo + 1] = function()
            debug.setupvalue(fn, i, old)
            local _, restored = debug.getupvalue(fn, i)
            assert(restored == old, "闭包恢复失败 " .. name)
        end
        assert(debug.setupvalue(fn, i, value) == name, "闭包替换失败 " .. name)
    end
    local ok, result = xpcall(function() return body(field, closure) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(result, 0) end
    return result
end
local function fixture()
    ---@type table[]
    local people = {
        { id = 1, name = "主角", gender = "男", age = 35, factionId = 1, alive = true, isRuler = true, ancestryKnown = true },
        { id = 2, name = "甲", gender = "男", age = 28, factionId = 1, alive = true, ancestryKnown = true },
        { id = 3, name = "乙", gender = "女", age = 26, factionId = 1, alive = true, ancestryKnown = true },
    }
    local gs = { _lodIntegration = token, playerCharacterId = 1, playerFactionId = 1,
        factions = { [1] = { id = 1, name = "甲国", alive = true, leaderId = 1, gold = 500, food = 1000, stability = 70, capitalId = 7,
            provinces = { 7 }, characters = people, aiPersonality = "守成" },
            [2] = { id = 2, name = "乙国", alive = true, gold = 500, food = 1000, stability = 70, provinces = { 8 }, characters = {} } },
        provinces = { [7] = { id = 7, ownerId = 1, name = "都城", neighbors = {} },
            [8] = { id = 8, ownerId = 2, name = "远城", neighbors = {} } },
        factionProvinces = { [1] = { 7 }, [2] = { 8 } }, wars = {}, warPrep = {}, relations = {}, armies = {} }
    Family.ensure(gs, { year = -770, month = 1 })
    for _, c in ipairs(people) do c.personal.gold = 10; c.personal.living = 100; c.personal.stress = 0 end
    return gs, people
end
-- stub只控制机会，不代替LOD独立算法；记录真实入口是否查/mark正确通道。
---@return any 测试双明确只实现调度接口，不伪装完整生产控制器字段。
local function scheduler(gs, enabled)
    local s = { queries = {}, marks = {}, begins = 0 }
    function s:beginMonth(_) localWorld(gs); self.begins = self.begins + 1 end
    function s:refreshActivity(t) self:beginMonth(t) end
    function s:invalidate() localWorld(gs) end
    function s:shouldRun(kind, id, channel)
        localWorld(gs)
        expect(channel:sub(1, #kind) == kind, "通道实体类型混用")
        local key = tostring(id) .. ":" .. channel
        self.queries[key] = (self.queries[key] or 0) + 1
        return enabled[channel] == true
    end
    function s:markRun(_, id, channel)
        localWorld(gs)
        expect(enabled[channel] == true, "未到期/应急绕过伪mark " .. channel)
        local key = tostring(id) .. ":" .. channel
        self.marks[key] = (self.marks[key] or 0) + 1
        return true
    end
    return s
end
local function stats()
    return { continued = 0, work = 0, study = 0, rest = 0, care = 0, proposals = 0,
        requests = 0, support = 0, deposits = 0, answers = 0 }
end
-- 使用真实snapshot+decide；只替换昂贵子候选/事务以记录是否进入，stub逐一验世界。
local function personCase(options, body, module)
    module = module or Person
    local gs, people = fixture()
    local c, calls = assert(people[2]), { plan = 0, social = 0, propose = 0, rest = 0, request = 0, work = 0 }
    if options.setup then options.setup(gs, c) end
    local decide = child(module.processMonth, "decide")
    local index = child(module.processMonth, "snapshot")(gs)
    local s = scheduler(gs, { ["person.plan"] = options.plan, ["person.social"] = options.social })
    return patched(function(field, closure)
        closure(decide, "careTarget", function(g) localWorld(g); calls.social = calls.social + 1; return nil, -math.huge end)
        closure(decide, "propose", function(g) localWorld(g); calls.propose = calls.propose + 1 end)
        field(Profession, "decide", function(g) localWorld(g); calls.plan = calls.plan + 1; return options.profession == true end)
        field(Actions, "hasWork", function(g) localWorld(g); calls.work = calls.work + 1; return false end)
        field(Actions, "startStudy", function(g) localWorld(g); return false end)
        field(Actions, "startRest", function(g) localWorld(g); calls.rest = calls.rest + 1; return true end)
        field(Actions, "requestSupport", function(g) localWorld(g); calls.request = calls.request + 1; return false end)
        local result = stats()
        local controller = s
        if options.noLOD then controller = nil end
        decide(gs, c, index, { year = -770, month = 2 }, result, controller)
        body(gs, c, calls, s, result)
        return { calls = calls, scores = c.personal.aiScores, result = result }
    end)
end
local stages = { "aiHandleWars", "aiAdvanceWarPrep", "aiEvaluateWar", "aiImproveRelations", "aiBuild",
    "aiPolicy", "aiAppoint", "aiAppointLocal", "aiConductWar" }
local channels = { "faction.strategy", "faction.diplomacy", "faction.build", "faction.policy" }
local optional = { aiEvaluateWar = "faction.strategy", aiImproveRelations = "faction.diplomacy",
    aiBuild = "faction.build", aiPolicy = "faction.policy" }
-- 不替换processAI；真实入口自己的条件/顺序/mark全部保留。
local function nationCase(module, body, hooks)
    return patched(function(_, closure)
        local calls = {}
        for _, name in ipairs(stages) do
            if not (hooks and hooks.keep == name) then
                closure(module.processAI, name, function(g, fid, arg)
                    localWorld(g)
                    calls[#calls + 1] = { name = name, fid = fid, index = name == "aiConductWar" and arg or nil }
                    if hooks and hooks[name] then hooks[name](g, fid) end
                end)
            end
        end
        return body(calls)
    end)
end
local function names(calls, fid)
    local out = {}
    for _, call in ipairs(calls) do if not fid or call.fid == fid then out[#out + 1] = call.name end end
    return out
end
local function baseline(variable)
    local source = os.getenv(variable)
    if not source or source == "" then print("[SimulationLODIntegration] SKIP " .. variable .. " 未提供源码，不运行旧版本对照"); return nil end
    local chunk, err = load(source, "@" .. variable, "t", _G)
    assert(chunk, tostring(err))
    local module = chunk(); assert(type(module) == "table", "旧模块未返回table")
    return module
end
local function run()
    test("finally在断言异常后恢复字段与真实子闭包", function()
        local fn = child(Person.processMonth, "decide")
        local oldChild, oldAction = child(fn, "propose"), Actions.startRest
        local ok = pcall(function() patched(function(field, closure)
            field(Actions, "startRest", function() error("不应调用") end)
            closure(fn, "propose", function() end)
            error("预期故障")
        end) end)
        expect(not ok and Actions.startRest == oldAction and child(fn, "propose") == oldChild, "异常泄漏stub")
    end)
    test("人物双通道四组合/空候选也mark/两个提婚出口", function()
        for _, profession in ipairs({ false, true }) do
            for _, plan in ipairs({ false, true }) do for _, social in ipairs({ false, true }) do
                personCase({ plan = plan, social = social, profession = profession }, function(_, c, calls, s)
                    expect(calls.plan == (plan and 1 or 0), "职业计划未独立门控")
                    expect(calls.social == (social and 1 or 0), "关怀扫描未独立门控")
                    expect(calls.propose == (social and 1 or 0), "普通/职业早退提婚绕过social")
                    expect((s.marks[c.id .. ":person.plan"] or 0) == (plan and 1 or 0), "plan空候选未mark")
                    expect((s.marks[c.id .. ":person.social"] or 0) == (social and 1 or 0), "social空候选未mark")
                    expect(s.queries[c.id .. ":person.plan"] == 1 and s.queries[c.id .. ":person.social"] == 1, "双通道没有独立shouldRun")
                    if not plan and not social then expect(calls.rest == 1, "关闭搜索错误跳过每月休养") end
                end)
            end end
        end
    end)
    test("busy任务/历练早退不查询不mark", function()
        for _, training in ipairs({ false, true }) do
            personCase({ plan = true, social = true, setup = function(gs, c)
                if training then c.training_ = { active = true }
                else c.personal.taskId = "busy"; gs.familyState.tasks.busy = { id = "busy", kind = "work", status = "active", workerId = c.id } end
            end }, function(_, _, calls, s, result)
                expect(result.continued == 1 and next(s.marks) == nil and next(s.queries) == nil, "busy消费LOD机会")
                expect(calls.plan == 0 and calls.social == 0 and calls.rest == 0, "busy抢新任务")
            end)
        end
    end)
    test("生活<50/压力>=危机应急绕过但不伪mark", function()
        for _, living in ipairs({ true, false }) do
            personCase({ plan = false, social = false, setup = function(_, c)
                c.personal.living = living and 49 or 100
                c.personal.stress = living and 0 or Config.stressCrisis
            end }, function(_, _, calls, s, result)
                expect(calls.work == 1, "危机未允许原工作资格检查")
                expect(calls.plan == (living and 1 or 0), "压力危机错误进入职业搜索")
                expect(calls.request == (living and 1 or 0), "困窘求助被plan挡住")
                expect(result.emergencyChecks == 1 and next(s.marks) == nil, "应急伪mark")
                expect(calls.rest == 1 and calls.social == 0 and calls.propose == 0, "危机跳过休养或绕过社交")
            end)
        end
        personCase({ plan = false, social = false, setup = function(_, c)
            c.personal.living = 50; c.personal.stress = Config.stressCrisis - 1
        end }, function(_, _, calls, _, result)
            expect(calls.plan == 0 and calls.work == 0 and result.emergencyChecks == 0, "危机边界扩大")
        end)
    end)
    test("真实Family.ensure/settle工资消费任务+每月必要人物步骤", function()
        local gs, people = fixture()
        local c, hero, t = assert(people[2]), assert(people[1]), { year = -770, month = 1 }
        c.personal.gold = 0
        expect(Actions.authorizeWork(gs, 1, 15, t), "真实预算失败")
        expect(Actions.startWork(gs, c.id, t), "真实接工失败")
        assert(people[3]).training_ = { active = true }
        local taskId, before = c.personal.taskId, hero.personal.gold
        local s, order = scheduler(gs, {}), {}
        patched(function(field, closure)
            local settle = Actions.settle
            field(Actions, "settle", function(g, time) localWorld(g); order[#order + 1] = "settle"; return settle(g, time) end)
            for _, name in ipairs({ "answerProposal", "familyDuty" }) do
                local original = child(Person.processMonth, name)
                closure(Person.processMonth, name, function(g, who, ...)
                    localWorld(g); order[#order + 1] = name .. who.id; return original(g, who, ...)
                end)
            end
            for month = 2, 3 do
                local result = Person.processMonth(gs, { year = -770, month = month }, s)
                near(result.settlement.wages, Config.wage, "关闭LOD漏发工资")
                local task = Family.task(gs, c)
                expect(task and task.id == taskId and task.progress == month - 1, "持续任务未逐月推进")
                near(c.personal.gold, (month - 1) * (Config.wage - Config.adultCost), "真实工资/消费金额错误")
                expect(result.continued == 2 and next(s.marks) == nil, "busy/training仍被mark")
                expect(same(order, { "settle", "answerProposal2", "answerProposal3", "familyDuty2", "familyDuty3" }), "必要步骤顺序错误")
                order = {}
                expect(Person.processMonth(gs, { year = -770, month = month }, s).duplicate, "同月重复入口未去重")
                near(c.personal.gold, (month - 1) * (Config.wage - Config.adultCost), "重复发薪")
            end
        end)
        near(hero.personal.gold, before - Config.adultCost * 2, "主角家庭消费被跳过")
    end)
    test("国家四通道逐个开关/必要步骤原序/空对象不mark", function()
        for mask = 0, 15 do
            local gs, enabled = fixture(), {}
            for i, channel in ipairs(channels) do enabled[channel] = (mask & (1 << (i - 1))) ~= 0 end
            local s = scheduler(gs, enabled)
            ---@type any 只检查入口透传身份，真实战争子闭包在此场景已替换。
            local ledger = {}
            nationCase(AI, function(calls)
                AI.processAI(gs, 2, ledger, s, { year = -770, month = 2 })
                local expected = {}
                for _, name in ipairs(stages) do if not optional[name] or enabled[optional[name]] then expected[#expected + 1] = name end end
                expect(same(names(calls), expected), "国家必要/可选阶段顺序错误mask=" .. mask)
                expect(calls[#calls].index == ledger, "军事索引未传到必要战争执行")
                for _, channel in ipairs(channels) do
                    expect(s.queries["2:" .. channel] == 1, "国家通道未独立查询 " .. channel)
                    expect((s.marks["2:" .. channel] or 0) == (enabled[channel] and 1 or 0), "国家mark不符 " .. channel)
                end
                local n = #calls
                AI.processAI(gs, 999, ledger, s, { year = -770, month = 2 })
                expect(#calls == n and s.marks["999:faction.build"] == nil, "不存在国家被执行/mark")
                gs.factions[2].alive = false
                AI.processAI(gs, 2, ledger, s, { year = -770, month = 2 })
                expect(#calls == n, "死亡国家被执行")
            end)
        end
    end)
    test("国家危机绕过建设政策但不伪mark", function()
        local gs = fixture()
        gs.factions[2].food = 299
        local s = scheduler(gs, {})
        nationCase(AI, function(calls)
            local result = AI.processAI(gs, 2, nil, s, { year = -770, month = 2 })
            expect(same(names(calls), { "aiHandleWars", "aiAdvanceWarPrep", "aiBuild", "aiPolicy",
                "aiAppoint", "aiAppointLocal", "aiConductWar" }), "国家危机绕过了错误通道")
            expect(next(s.marks) == nil and result and result.emergency == 2, "国家危机伪mark或未记应急")
        end)
    end)
    test("关闭策略后真实备战仍在下月推进/期满宣战", function()
        local gs = fixture()
        gs.warPrep.test = { attackerId = 2, targetId = 1, monthsLeft = 2 }
        local s, declared = scheduler(gs, {}), 0
        patched(function(field)
            field(Intel, "ratio", function(g) localWorld(g); return nil end)
            for _, name in ipairs({ "isAtWar", "isAlly" }) do field(Diplomacy, name, function(g) localWorld(g); return false end) end
            field(Diplomacy, "canDeclareWar", function(g) localWorld(g); return true end)
            field(Diplomacy, "declareWar", function(g) localWorld(g); declared = declared + 1 end)
            field(Warning, "notifyProgress", function(g) localWorld(g) end)
            nationCase(AI, function()
                AI.processAI(gs, 2, nil, s, { year = -770, month = 2 })
                expect(gs.warPrep.test.monthsLeft == 1 and declared == 0, "备战未逐月减计时")
                AI.processAI(gs, 2, nil, s, { year = -770, month = 3 })
                expect(gs.warPrep.test == nil and declared == 1, "下月期满宣战被strategy挡住")
            end, { keep = "aiAdvanceWarPrep" })
        end)
    end)
    test("同月A新备战影响B/真实LOD刷新后B立即进入决策", function()
        local gs = fixture()
        local lod = LOD.new(gs)
        lod:beginMonth({ year = -770, month = 1 })
        expect(lod:wake("faction", 2, "预置上月检查"), "预置国家唤醒失败")
        for _, channel in ipairs(channels) do expect(lod:markRun("faction", 2, channel), "预置上月mark失败") end
        local t = { year = -770, month = 2 }
        lod:beginMonth(t)
        expect(lod:classify("faction", 2) == LOD.REMOTE, "B本来不远方")
        nationCase(AI, function(calls)
            AI.processAI(gs, 1, nil, lod, t)
            AI.processAI(gs, 2, nil, lod, t)
            expect(lod:classify("faction", 2) == LOD.CORE, "A备战后B同月关联未刷新")
            expect(same(names(calls, 2), stages), "B升核心后可选阶段未执行")
        end, { aiEvaluateWar = function(g, fid)
            if fid == 1 then g.warPrep.new = { attackerId = 1, targetId = 2, monthsLeft = 3 } end
        end })
    end)
    test("同月人物A创建主角任务关联/B刷新后进入计划", function()
        local gs, people = fixture()
        local a, b, hero = assert(people[2]), assert(people[3]), assert(people[1])
        gs.factions[1].characters = { hero }
        gs.factions[2].characters = { a, b }
        a.factionId, b.factionId = 2, 2
        a.personal.provinceId, b.personal.provinceId = 8, 8
        Family.ensure(gs, { year = -770, month = 1 })
        local lod, bPlans = LOD.new(gs), 0
        lod:beginMonth({ year = -770, month = 1 })
        expect(lod:wake("person", b.id, "预置上月检查"), "预置人物唤醒失败")
        expect(lod:markRun("person", b.id, "person.plan"), "B上月预置失败")
        lod:beginMonth({ year = -770, month = 2 })
        expect(lod:classify("person", b.id) == LOD.REMOTE, "B本来不是远方")
        lod:wake("person", a.id, "测试A先产生真实主角关联")
        patched(function(field, closure)
            field(Profession, "decide", function(g, c)
                localWorld(g)
                if c.id == a.id then
                    hero.personal.taskId = "hero-link"
                    g.familyState.tasks["hero-link"] = { id = "hero-link", status = "active", kind = "study",
                        workerId = hero.id, teacherId = b.id, factionId = 1 }
                    return true
                end
                if c.id == b.id then bPlans = bPlans + 1 end
                return false
            end)
            local decide = child(Person.processMonth, "decide")
            closure(decide, "careTarget", function(g) localWorld(g); return nil, -math.huge end)
            closure(decide, "propose", function(g) localWorld(g) end)
            field(Actions, "hasWork", function(g) localWorld(g); return false end)
            field(Actions, "startStudy", function(g) localWorld(g); return false end)
            field(Actions, "startRest", function(g) localWorld(g); return true end)
            Person.processMonth(gs, { year = -770, month = 2 }, lod)
        end)
        expect(lod:classify("person", b.id) == LOD.CORE and bPlans == 1, "A改变主角任务后B未同月刷新")
    end)
    test("可选旧源码全开人物对照/国家调用序对照", function()
        local oldPerson, oldAI = baseline("LOD_OLD_PERSON"), baseline("LOD_OLD_AI")
        if oldPerson then
            -- 同一真实decide输入，忽略新诊断计数，只比动作、候选有限分与旧业务计数。
            for _, profession in ipairs({ false, true }) do
                local old = personCase({ noLOD = true, profession = profession }, function() end, oldPerson)
                local new = personCase({ plan = true, social = true, profession = profession }, function() end)
                expect(same(old.calls, new.calls) and same(old.scores, new.scores), "全开人物动作/候选与旧版不同")
                for _, key in ipairs({ "continued", "work", "study", "rest", "care", "proposals", "requests" }) do
                    expect(old.result[key] == new.result[key], "全开人物业务计数与旧版不同 " .. key)
                end
            end
        end
        if oldAI then
            local gs, oldNames = fixture(), {}
            nationCase(oldAI, function(calls) oldAI.processAI(gs, 2, nil); oldNames = names(calls) end)
            local enabled = {}; for _, channel in ipairs(channels) do enabled[channel] = true end
            nationCase(AI, function(calls)
                AI.processAI(gs, 2, nil, scheduler(gs, enabled), { year = -770, month = 2 })
                expect(same(names(calls), oldNames), "全开国家调用顺序与旧版不同")
            end)
        end
    end)
end
function Start()
    local ok, err = xpcall(run, trace)
    if not ok then failures = failures + 1; print("[SimulationLODIntegration] FATAL " .. tostring(err)) end
    print(string.format("[SimulationLODIntegration] %s %d组 %d断言 %d失败；非手机性能验收",
        failures == 0 and "ALL PASS" or "FAILED", groups, checks, failures))
    assert(failures == 0, "SimulationLODIntegration失败，见分组日志")
    engine:Exit()
end
