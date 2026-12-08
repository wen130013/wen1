-- 职业规则专项：内存fixture调用真实生产API，不写玩家槽、不替换规则结果。
-- 第二批项目默认测试值，不是历史制度或参考游戏原参数。
-- Start/pcall/真实assert；只有最终ALL PASS才表示通过，进程exit0不是通过。
local Prof = require("systems.ProfessionSystem")
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local PersonAI = require("systems.PersonAI")
local Finance = require("systems.LocalFinance")
local Buildings = require("systems.BuildingSystem")
local Catalog = require("data.Buildings")
local Context = require("core.PlayerContext")
local CS = require("systems.CharacterSystem")
local Military = require("systems.MilitarySystem")
local Economy = require("systems.EconomySystem")
local Time = require("core.TimeSystem")

local function close(actual, expected, message)
    assert(type(actual) == "number" and type(expected) == "number" and math.abs(actual - expected) < 1e-6,
        (message or "金额/效果不符") .. "; actual=" .. tostring(actual) .. " expected=" .. tostring(expected))
end
local function stamp(m)
    return { year = -770 + math.floor((m - 1) / 12), month = (m - 1) % 12 + 1 }
end
local function key(id) return string.format("%.0f", id) end
local function localId(pid, fid) return "local:" .. key(fid or 1) .. ":" .. key(pid) end
local function copy(value) return cjson.decode(cjson.encode(value)) end
local function hasRole(gs, actorId, text)
    for _, role in ipairs(Prof.roles(gs, actorId)) do if role == text then return true end end
    return false
end
local function fixture()
    Time.init()
    local people = {
        { id = 1, name = "甲君", age = 35, gender = "男", isRuler = true },
        { id = 2, name = "先生", age = 32, gender = "女", learning = 8 },
        { id = 3, name = "学生甲", age = 22, gender = "男", learning = 3 },
        { id = 4, name = "学生乙", age = 25, gender = "女", learning = 9 },
        { id = 5, name = "学生丙", age = 28, gender = "男", learning = 3 },
        { id = 6, name = "幼童", age = 12, gender = "女", learning = 3 },
        { id = 7, name = "地方官", age = 30, gender = "男", posts = { minister = true } },
        { id = 8, name = "将军", age = 30, gender = "女", posts = { generalissimo = true } },
        { id = 9, name = "商人", age = 25, gender = "男" },
        { id = 10, name = "买方", age = 26, gender = "女" },
        { id = 11, name = "外君", age = 40, gender = "男", isRuler = true, factionId = 2 },
        { id = 12, name = "外人", age = 28, gender = "女", factionId = 2 },
    }
    for _, c in ipairs(people) do
        c.factionId = c.factionId or 1
        c.alive, c.ancestryKnown = true, true
        c.management, c.admin, c.diplomacy, c.diplo, c.military = 3, 3, 3, 3, 3
        c.learning = c.learning or 3
        c.personal = { gold = 0, provinceId = c.factionId == 1 and 1 or 99 }
    end
    local gs = { playerCharacterId = 1, playerFactionId = 1, playerContextVersion = 1,
        factions = {
            [1] = { id = 1, name = "甲", alive = true, leaderId = 1, capitalId = 1,
                leader = { name = "甲君", age = 35, admin = 3, diplo = 3, military = 3 },
                gold = 2000, food = 1000, provinces = { 1, 2, 3 }, characters = {}, consorts = {},
                armySize = 0, morale = 100, prestige = 0, stability = 60,
                mainUnitId = "light_inf", policies = {}, techs = {}, provinceCommanders = {} },
            [2] = { id = 2, name = "乙", alive = true, leaderId = 11, capitalId = 99,
                leader = { name = "外君", age = 40, admin = 3, diplo = 3, military = 3 },
                gold = 1000, food = 1000, provinces = { 99 }, characters = {}, consorts = {},
                armySize = 0, morale = 100, prestige = 0, stability = 60,
                mainUnitId = "light_inf", policies = {}, techs = {}, provinceCommanders = {} },
        }, provinces = {}, relations = {}, armies = {}, battles = {}, wars = {}, manpower = {} }
    for _, c in ipairs(people) do
        local list = gs.factions[c.factionId].characters
        list[#list + 1] = c
    end
    for _, pid in ipairs({ 1, 2, 3, 99 }) do
        gs.provinces[pid] = { id = pid, name = "省" .. pid, ownerId = pid == 99 and 2 or 1,
            terrain = "平原", culture = "华夏", baseGold = 10, baseFood = 20,
            population = 0, baseGrowthRate = 0, garrison = 0, morale = 90, stability = 60,
            neighbors = pid == 1 and { 2, 99 } or pid == 2 and { 1, 3 } or pid == 3 and { 2 } or { 1 } }
    end
    Family.ensure(gs, stamp(1)); Prof.ensure(gs); Finance.ensure(gs); CS.rebuildIndex(gs)
    return gs, people
end
local function task(gs, id)
    local c = assert(Family.find(gs, id), "人物不存在")
    return Family.task(gs, c)
end
local function activeCount(gs, id)
    local count = 0
    for _, item in pairs(gs.familyState.tasks) do
        if item.workerId == id and item.status == "active" then count = count + 1 end
    end
    return count
end
local function restored(gs)
    local saved = copy(gs)
    local factions, provinces = {}, {}
    for id, f in pairs(saved.factions) do factions[assert(tonumber(id))] = f end
    for id, p in pairs(saved.provinces) do provinces[assert(tonumber(id))] = p end
    saved.factions, saved.provinces = factions, provinces
    local relations = {}
    for fid, row in pairs(saved.relations or {}) do
        local converted = {}
        for other, record in pairs(row) do converted[assert(tonumber(other))] = record end
        relations[assert(tonumber(fid))] = converted
    end
    saved.relations = relations
    -- 只恢复真实实体/外交数值map；纯数据持久根/账户/任务/课程的字符串键不盲改。
    Family.ensure(saved); Finance.ensure(saved); Buildings.ensure(saved); Prof.ensure(saved); CS.rebuildIndex(saved)
    return saved
end
local function pureData(value, visiting)
    local kind = type(value)
    assert(kind == "table" or kind == "string" or kind == "number" or kind == "boolean" or kind == "nil",
        "持久状态含运行时对象/函数：" .. kind)
    if kind == "number" then assert(value == value and value ~= math.huge and value ~= -math.huge, "持久数值非有限") end
    if kind ~= "table" then return end
    assert(getmetatable(value) == nil, "持久状态含metatable")
    visiting = visiting or {}
    assert(not visiting[value], "持久状态循环")
    visiting[value] = true
    for k, v in pairs(value) do pureData(k, visiting); pureData(v, visiting) end
    visiting[value] = nil
end
local function equal(actual, expected, path)
    path = path or "state"
    if type(expected) ~= "table" then
        if type(expected) == "number" then close(actual, expected, path)
        else assert(actual == expected, path .. "字段不符") end
        return
    end
    assert(type(actual) == "table", path .. "不是表")
    for k, v in pairs(expected) do equal(actual[k], v, path .. "." .. tostring(k)) end
    for k in pairs(actual) do assert(expected[k] ~= nil, path .. "多字段" .. tostring(k)) end
end
local function goldTotal(gs)
    local total = 0
    for _, f in pairs(gs.factions) do total = total + (f.gold or 0) end
    for _, c in ipairs(Family.people(gs, true)) do total = total + c.personal.gold end
    for _, a in pairs(gs.localFinanceState and gs.localFinanceState.accounts or {}) do
        assert(a.kind == "local", "国库proxy出现第二持久余额")
        total = total + a.gold
    end
    local s = gs.familyState
    for _, home in pairs(s.households) do total = total + home.gold end
    for _, house in pairs(s.houses) do total = total + house.gold end
    for _, program in pairs(s.programs) do total = total + program.balance end
    for _, item in pairs(s.tasks) do total = total + (item.remaining or 0) end
    for _, course in pairs(s.professions and s.professions.courses or {}) do
        local teacher = s.tasks[course.teacherTaskId]
        assert(not teacher or not teacher.remaining or teacher.remaining == 0, "teacher task复制学生escrow")
        for _, enrollment in pairs(course.students) do
            local student = s.tasks[enrollment.taskId]
            assert(not student or not student.remaining or student.remaining == 0, "student task复制course escrow")
            total = total + (enrollment.remaining or 0)
        end
    end
    for _, entry in pairs(s.consumption) do total = total + entry.amount end
    -- 工程/维护费用进入唯一消费sink；财政history/退款receipt/销售流水不再当资产。
    for _, ledger in pairs(gs.buildingState and gs.buildingState.accounts or {}) do
        total = total + ledger.construction + ledger.repairs + ledger.upkeep
    end
    return total
end
local function settle(gs, m)
    -- 家庭统一入口：职业工资/交易 + 原劳务工资/学习 + 生活消费，只结一次。
    local before = goldTotal(gs)
    local t = stamp(m)
    Time.restore({ year = t.year, month = t.month, day = 1, hour = 0, speedIndex = 1, paused = true })
    local result = Actions.settle(gs, t)
    close(goldTotal(gs), before, "工资/退款/消费/公款与施工sink不守恒")
    return result
end
local function appoint(gs, actorId, pid, amount)
    assert(Finance.appoint(gs, 1, actorId, pid))
    if amount and amount > 0 then assert(Finance.transfer(gs, 1, pid, amount)) end
    return assert(Finance.resolve(gs, localId(pid)))
end
local function teaching(gs, people, studentIds, gold)
    people[2].personal.gold, people[2].learning = 100, 10
    assert(Prof.choose(gs, 2, "scholar"))
    assert(Prof.start(gs, 2, "teach", { offerOnly = true }, stamp(1)))
    for _, id in ipairs(studentIds) do
        people[id].personal.gold = gold or 100
        assert(Prof.start(gs, id, "student", { teacherId = 2, studentId = id, payerId = id }, stamp(1)))
    end
end

local function defaultRoles()
    local gs, p = fixture()
    for _, c in ipairs(p) do close(c.personal.gold, 0, "初始化赠资本") end
    close(gs.factions[1].gold, 2000, "职业初始化改国库")
    assert(not hasRole(gs, 2, "儒生") and not hasRole(gs, 2, "大儒"), "识字/高学识自动变儒生")
    p[3].learning = 4
    assert(not Prof.choose(gs, 3, "scholar"), "学识未达5仍能明确选择儒生")
    p[3].learning = 5
    assert(Prof.choose(gs, 3, "scholar") and hasRole(gs, 3, "儒生"), "明确选择学识5未成为儒生")
    assert(Prof.choose(gs, 3, "ordinary"), "普通身份主键不是ordinary")
    assert(not hasRole(gs, 3, "儒生"), "普通志向未撤儒生")
    assert(Prof.choose(gs, 9, "merchant") and hasRole(gs, 9, "商人"))
    assert(not Prof.start(gs, 9, "trade", { provinceId = 1 }, stamp(1)), "原初0资本仍能开商粮订单")
    assert(not Prof.choose(gs, 3, "invalid"), "未知志向被接受")
    assert(not Prof.choose(gs, 404, "scholar"), "不存在人物取得职业")
    p[3].alive = false
    assert(not Prof.choose(gs, 3, "merchant") and not Prof.start(gs, 3, "trade", { provinceId = 1 }), "死者开始职业")
    pureData(gs.familyState)
    local before = copy(gs.familyState)
    local restoredGs = restored(gs)
    close(restoredGs.factions[1].gold, gs.factions[1].gold)
    close(Family.find(restoredGs, 9).personal.gold, 0)
    equal(before.professions, copy(restoredGs.familyState).professions, "JSON.professions")
end
local function sharedTime()
    for _, kind in ipairs({ "rest", "work", "training" }) do
        local gs, p = fixture()
        p[3].personal.gold = 100
        teaching(gs, p, {}, 100)
        if kind == "rest" then assert(Actions.startRest(gs, 3, stamp(1)))
        elseif kind == "work" then assert(Actions.authorizeWork(gs, 1, 4.5)); assert(Actions.startWork(gs, 3, stamp(1)))
        else p[3].training_ = 3 end
        local oldTask = p[3].personal.taskId
        assert(not Prof.start(gs, 3, "student", { teacherId = 2, studentId = 3, payerId = 3 }, stamp(1)), kind .. "并行报名")
        assert(p[3].personal.taskId == oldTask and activeCount(gs, 3) <= 1, "职业覆盖旧主任务")
        close(p[3].personal.gold, 100, "busy报名拒绝仍扣钱")
    end
    local gs, p = fixture()
    teaching(gs, p, { 3 })
    local studentTask = p[3].personal.taskId
    assert(activeCount(gs, 2) == 1 and activeCount(gs, 3) == 1, "双向课程未统一为各一主任务")
    assert(not Actions.startRest(gs, 3) and not Actions.startStudy(gs, 3) and not Actions.startWork(gs, 3), "职业学生并行旧家庭任务")
    assert(not Prof.start(gs, 3, "student", { teacherId = 2, studentId = 3, payerId = 3 }), "重复报名重复托管")
    assert(p[3].personal.taskId == studentTask and activeCount(gs, 3) == 1)
    assert(not Prof.start(gs, 2, "trade", { provinceId = 1 }), "教师同时开商粮主任务")
    close(p[3].personal.gold, 94, "重复操作再扣学费")
end
local function invitationsAndConsent()
    local gs, p = fixture()
    p[2].personal.gold, p[3].personal.gold = 100, 100
    assert(Prof.choose(gs, 2, "scholar"))
    assert(Prof.start(gs, 2, "teach", { offerOnly = true }, stamp(1)))
    assert(not p[2].personal.taskId and activeCount(gs, 2) == 0, "空邀请占主任务")
    local beforeLearning = p[2].learning
    for m = 2, 27 do Prof.settle(gs, stamp(m)) end
    close(p[2].personal.gold, 100, "空邀请产生工资/扣学费")
    close(p[2].learning, beforeLearning, "空邀请产生学识")
    assert(not hasRole(gs, 2, "大儒"), "空邀请累计教学有效月")
    -- NPC不能替当前玩家学生报名/付6金，也不能替未邀请玩家先生开主任务。
    local np, people = fixture()
    people[2].personal.gold, people[3].personal.gold = 100, 100
    assert(Prof.choose(np, 2, "scholar"))
    np.playerCharacterId, np.playerFactionId = 2, nil
    local before = people[2].personal.gold
    PersonAI.processMonth(np, stamp(1))
    assert(not task(np, 2), "NPC替未邀请玩家先生开教学任务")
    close(people[2].personal.gold, before - 0.5, "玩家先生仅应承担一次正常生活费")
    np, people = fixture()
    teaching(np, people, {})
    people[3].personal.gold = 100
    np.playerCharacterId, np.playerFactionId = 3, nil
    PersonAI.processMonth(np, stamp(1))
    assert(not people[3].personal.taskId, "NPC替玩家学生报名")
    close(people[3].personal.gold, 99.5, "NPC扣玩家学费或生活重复")
end
local function courseProgressAndSlots()
    local gs, p = fixture()
    teaching(gs, p, { 3, 4, 5 })
    p[10].personal.gold = 100
    assert(not Prof.start(gs, 10, "student", { teacherId = 2, studentId = 10, payerId = 10 }, stamp(1)), "一先生超过3slot")
    close(p[10].personal.gold, 100, "名额失败仍扣学费")
    local oldTeacher, oldStudent = p[2].personal.taskId, p[3].personal.taskId
    assert(task(gs, 2).kind == "teach" and task(gs, 3).kind == "student", "真实双向task kind错误")
    close(p[2].personal.teachingMonths or 0, 0, "初课偷赠有效授业月")
    local course = gs.familyState.professions.courses[task(gs, 2).courseId]
    assert(course.teacherId == 2 and course.teacherTaskId == oldTeacher, "课程没实际双向teacher引用")
    for _, id in ipairs({ 3, 4, 5 }) do
        local enrollment = course.students[key(id)]
        assert(enrollment.studentId == id and enrollment.taskId == p[id].personal.taskId and enrollment.payer.payerId == id,
            "学生/主task/原payer双向错误")
        close(enrollment.remaining, 6, "unique学生escrow不是6")
        assert(task(gs, id).remaining == nil and task(gs, 2).remaining == nil, "师生task重复存余额")
    end
    close(p[3].personal.gold, 94); close(p[4].personal.gold, 94); close(p[5].personal.gold, 94)
    settle(gs, 1)
    close(p[2].personal.gold, 99.5, "报名同月不应发授业工资")
    assert(task(gs, 3).progress == 0, "下单同月提前课程")
    for m = 2, 6 do
        local teacherBefore = p[2].personal.gold
        settle(gs, m)
        close(p[2].personal.gold, teacherBefore + 3 - 0.5, "3学生本月每生1金且先生只消费一次")
        assert(p[2].personal.taskId == oldTeacher and p[3].personal.taskId == oldStudent, "持续课程换主task")
        close(p[3].learning, 3, "不足6月提前学生学识+1")
        close(p[4].learning, 9); close(p[5].learning, 3)
        local after = p[2].personal.gold
        assert(Actions.settle(gs, stamp(m)).duplicate, "共同家庭同月未幂等")
        Prof.settle(gs, stamp(m))
        close(p[2].personal.gold, after, "同月重复先生工资")
    end
    settle(gs, 7)
    close(p[3].learning, 4); close(p[4].learning, 10); close(p[5].learning, 4)
    assert(not hasRole(gs, 3, "儒生"), "学生完成自动变儒生")
    assert(not p[3].personal.taskId and gs.familyState.tasks[oldStudent].status == "complete", "6月学生task未完成")
    assert(not hasRole(gs, 2, "大儒"), "3slot把6月乘3误升大儒")
    close(p[2].personal.teachingMonths, 6, "3slot有效6月被乘3")
    assert(not Prof.start(gs, 4, "student", { teacherId = 2, studentId = 4, payerId = 4 }, stamp(7)), "学识10仍报名刷cap")
    local earned, learned = p[2].personal.gold, p[3].learning
    Prof.settle(gs, stamp(8)); Prof.settle(gs, stamp(8))
    close(p[2].personal.gold, earned, "已结束课程重复发工资")
    close(p[3].learning, learned, "已结束课程重复学识")
end
local function parentsAndRefunds()
    local gs, p = fixture()
    teaching(gs, p, {})
    p[6].parentId, p[6].motherId = 3, 4
    Family.ensure(gs, stamp(1))
    p[3].personal.gold = 20
    assert(Prof.start(gs, 3, "student", { teacherId = 2, studentId = 6, payerId = 3 }, stamp(1)), "亲生幼童明确报名失败")
    close(p[3].personal.gold, 14)
    assert(not p[3].personal.taskId and task(gs, 6).kind == "student", "家长付款占家长时间而非幼童")
    assert(not Prof.start(gs, 10, "student", { teacherId = 2, studentId = 6, payerId = 10 }, stamp(1)), "无关系NPC替他人幼童报名")
    settle(gs, 2)
    local payerBefore, teacherBefore = p[3].personal.gold, p[2].personal.gold
    assert(Prof.cancel(gs, 6, stamp(2)))
    close(p[3].personal.gold, payerBefore + 5, "剩余学费未退原家长")
    close(p[2].personal.gold, teacherBefore, "取消回收已赚先生工资")
    local after = p[3].personal.gold
    Prof.cancelPerson(gs, 6, stamp(2), "重复取消")
    close(p[3].personal.gold, after, "重复cancel造钱")
    gs, p = fixture()
    teaching(gs, p, { 3 })
    settle(gs, 2)
    local paid = p[3].personal.gold
    Family.archive(gs, p[3], stamp(2))
    Prof.cancelPerson(gs, 3, stamp(2), "亡故学生")
    local dead = assert(Family.find(gs, 3))
    close(dead.personal.gold, paid + 5, "死者原payer退款丢失或错付国库")
    local gold = dead.personal.gold
    Prof.cancelPerson(gs, 3, stamp(2), "重复死亡清算")
    close(dead.personal.gold, gold, "死者退款重复")
    local saved = restored(gs)
    Prof.cancelPerson(saved, 3, stamp(3), "JSON后重复清算")
    close(Family.find(saved, 3).personal.gold, gold, "JSON丢退款receipt重复发钱")
end
local function localDuty()
    local gs, p = fixture()
    p[7].personal.gold = 20
    local a = appoint(gs, 7, 1, 500)
    assert(Finance.select(gs, 1, "national:1"))
    local selected, nation, private = gs.playerPublicAccountId, gs.factions[1].gold, p[7].personal.gold
    assert(Prof.start(gs, 7, "govern", { provinceId = 1, accountId = a.id }, stamp(1)))
    close(a.gold, 494, "地方6金工资未真预付")
    close(gs.factions[1].gold, nation, "地方govern借全国钱")
    close(p[7].personal.gold, private, "预付工资直接送到本人")
    assert(gs.playerPublicAccountId == selected, "NPC显式account改玩家UI选账")
    assert(task(gs, 7).remaining == 6 and task(gs, 7).accountId == a.id, "govern工资没唯一task escrow/account锁")
    for m = 2, 4 do
        local before = p[7].personal.gold
        local total = goldTotal(gs)
        Buildings.processMonth(gs, stamp(m))
        close(goldTotal(gs), total, "真实地方维护/施工费用sink不守恒")
        settle(gs, m)
        if m == 2 then
            local queue = Buildings.get(gs, 1).queue
            assert(queue and queue.payerAccountId == a.id and queue.cost > 0, "govern未执行真实有限地方建设")
            close(a.gold, 494 - queue.cost, "地方govern建设款没实扣原local")
        end
        close(p[7].personal.gold, before + 2 - 0.5, "地方履职工资/生活非一次")
        assert(a.gold >= 100, "地方履职耗储备")
        assert(gs.playerPublicAccountId == selected, "持续govern改玩家选账")
        for _, state in pairs(gs.buildingState and gs.buildingState.provinces or {}) do
            if state.queue then assert(state.queue.payerAccountId == a.id, "地方施工借国库") end
        end
    end
    assert(not p[7].personal.taskId, "3月地方履职未完成")
    local before = p[7].personal.gold
    Prof.settle(gs, stamp(5)); close(p[7].personal.gold, before, "完成govern继续发工资")
    local denied, q = fixture()
    local poor = appoint(denied, 7, 1, 105)
    assert(not Prof.start(denied, 7, "govern", { provinceId = 1, accountId = poor.id }, stamp(1)), "105地方预付6跨100储备")
    close(poor.gold, 105)
    q[7].personal.gold = 1000
    assert(not Prof.start(denied, 7, "govern", { provinceId = 1, accountId = "national:1" }, stamp(1)), "地方官假指定全国账户")
    assert(not Prof.start(denied, 7, "govern", { provinceId = 2, accountId = poor.id }, stamp(1)), "跨辖区履职")
    gs, p = fixture(); a = appoint(gs, 7, 1, 500)
    assert(Prof.start(gs, 7, "govern", { provinceId = 1, accountId = a.id }, stamp(1)))
    assert(Finance.dismiss(gs, 1, 1))
    Prof.settle(gs, stamp(2))
    close(a.gold, 500, "撤权未付工资没返原local")
    close(p[7].personal.gold, 0, "撤权仍领工资")
    assert(not p[7].personal.taskId, "撤权仍锁govern主任务")
end
local function authorizedInspection()
    local gs, p = fixture()
    p[7].personal.gold = 20
    assert(not Prof.start(gs, 7, "inspect", { provinceId = 1 }, stamp(1)), "有posts无明确授权仍巡查")
    assert(not Prof.authorizeDuty(gs, 7, 7, 1), "普通官员自授中央权限")
    assert(not Prof.authorizeDuty(gs, 1, 12, 1), "授权外籍官员")
    assert(Prof.authorizeDuty(gs, 1, 7, 1))
    local nation = gs.factions[1].gold
    assert(Prof.start(gs, 7, "inspect", { provinceId = 1 }, stamp(1)))
    close(gs.factions[1].gold, nation - 6, "巡查工资国库6未预付")
    assert(task(gs, 7).remaining == 6)
    for m = 2, 3 do
        settle(gs, m); close(Prof.auditBonus(gs, 1, stamp(m)), 0, "不足3月提前audit")
    end
    settle(gs, 4)
    close(Prof.auditBonus(gs, 1, stamp(4)), 0.05)
    close(Prof.auditBonus(gs, 2, stamp(4)), 0, "audit扩全国")
    local baseline, food = Economy.getProvinceIncome(gs.provinces[1], "春")
    local auditIncome, auditFood = Economy.getProvinceIncome(gs.provinces[1], "春", gs, stamp(4))
    close(auditIncome - baseline, gs.provinces[1].baseGold * 0.05, "实际经济未读一份本省rawgold5%")
    close(auditFood, food, "审计篡改粮产")
    local gold = gs.factions[1].gold
    for _ = 1, 3 do Prof.auditBonus(gs, 1, stamp(4)); Economy.getProvinceIncome(gs.provinces[1], "春", gs) end
    close(gs.factions[1].gold, gold, "audit查询第二次入收入")
    close(Prof.auditBonus(gs, 1, stamp(10)), 0, "audit超过6月仍有效")
    gs.provinces[1].occupiedBy = 2
    close(Prof.auditBonus(gs, 1, stamp(5)), 0, "敌占audit仍收益")
    gs.provinces[1].occupiedBy = nil
    p[7].posts = nil
    close(Prof.auditBonus(gs, 1, stamp(5)), 0, "离任audit仍收益")
    local poor = fixture(); poor.factions[1].gold = 105
    assert(Prof.authorizeDuty(poor, 1, 7, 1))
    assert(not Prof.start(poor, 7, "inspect", { provinceId = 1 }, stamp(1)), "中央预付6跨100储备")
    close(poor.factions[1].gold, 105)
end
local function nationalBudget()
    local gs, p = fixture()
    local a = appoint(gs, 7, 1, 0)
    local national, private = gs.factions[1].gold, p[1].personal.gold
    assert(not Prof.start(gs, 7, "budget", { accountId = "national:1", provinceId = 1 }, stamp(1)), "普通官员全国预算")
    assert(Prof.start(gs, 1, "budget", { accountId = "national:1", provinceId = 1 }, stamp(1)))
    local localBefore, nationBefore = a.gold, national
    for m = 2, 4 do
        Prof.settle(gs, stamp(m))
        local moved = a.gold - localBefore
        assert(moved >= 0 and moved <= 50, "每期budget超过50或扣地方")
        close(gs.factions[1].gold, nationBefore - moved, "budget两公款不闭合")
        close(p[1].personal.gold, private, "budget公款进私库")
        assert(gs.factions[1].gold >= 100, "budget耗国庫储备")
        nationBefore, localBefore = gs.factions[1].gold, a.gold
    end
    assert(not p[1].personal.taskId, "3月budget未完成")
    local empty = fixture()
    local count = 0
    for _ in pairs(empty.localFinanceState.accounts) do count = count + 1 end
    if Prof.start(empty, 1, "budget", { accountId = "national:1", provinceId = 1 }, stamp(1)) then
        for m = 2, 4 do Prof.settle(empty, stamp(m)) end
    end
    local after = 0
    for _ in pairs(empty.localFinanceState.accounts) do after = after + 1 end
    assert(after == count, "budget自动设县/赠local")
    close(empty.factions[1].gold, 2000, "没有existing local仍拨款消失")
end
local function tradeAndConsumption()
    local gs, p = fixture()
    assert(Prof.choose(gs, 9, "merchant"))
    p[9].personal.gold = 30
    p[10].personal.gold = 10
    local originalFood, originalGold = gs.factions[1].food, gs.factions[1].gold
    assert(Prof.start(gs, 9, "trade", { provinceId = 1 }, stamp(1)))
    for m = 2, 4 do
        local foodBefore, nationBefore = gs.factions[1].food, gs.factions[1].gold
        local privateBefore = p[9].personal.gold + p[10].personal.gold
        Prof.settle(gs, stamp(m))
        local purchased = foodBefore - gs.factions[1].food
        assert(purchased >= 0 and purchased <= 20, "商粮每月实际订单超过20/国家凭空产粮")
        close(gs.factions[1].gold - nationBefore, purchased * 0.1, "买国粮不是价0.1真入国库")
        close(p[9].personal.gold + p[10].personal.gold, privateBefore - purchased * 0.1, "人物买卖钱不闭合")
        assert(gs.factions[1].food >= 100, "商业取国家100保粮")
        local merchantGoods = p[9].personal.goods and p[9].personal.goods.grain or 0
        local buyerGoods = p[10].personal.goods and p[10].personal.goods.grain or 0
        assert(merchantGoods >= 0 and buyerGoods >= 0 and buyerGoods <= 2 * (m - 1), "库存凭空/同月买方>2")
        if m == 2 then close(buyerGoods, 2, "有需求足钱买方未买真实2grain"); close(p[10].personal.gold, 9.7, "买方2粮价.15不符") end
        close(merchantGoods + buyerGoods, originalFood - gs.factions[1].food, "买卖库存未真实双方转移")
        local snapshot = copy({ merchant = p[9].personal, buyer = p[10].personal,
            gold = gs.factions[1].gold, food = gs.factions[1].food })
        Prof.settle(gs, stamp(m))
        local again = { merchant = p[9].personal, buyer = p[10].personal,
            gold = gs.factions[1].gold, food = gs.factions[1].food }
        close(again.gold, snapshot.gold); close(again.food, snapshot.food)
        close(again.merchant.gold, snapshot.merchant.gold); close(again.buyer.gold, snapshot.buyer.gold)
    end
    assert(not p[9].personal.taskId, "3月trade未完成")
    assert(gs.factions[1].gold > originalGold, "真实国家卖粮没有收钱")
    local grain, noGrain = fixture(), fixture()
    local with = Family.live(grain, 10); local without = Family.live(noGrain, 10)
    with.personal.gold, without.personal.gold = 10, 10
    with.personal.goods = { grain = 3 }
    settle(grain, 1); settle(noGrain, 1)
    close(with.personal.gold, 9.6, "成人1grain仅抵0.1，不免全部0.5生活")
    close(without.personal.gold, 9.5)
    close(with.personal.goods.grain, 2, "成人本月grain未真消费1")
    local before = with.personal.gold
    settle(grain, 1); Prof.settle(grain, stamp(1))
    close(with.personal.gold, before, "重复粮费消费造成第二income/费用")
    close(with.personal.goods.grain, 2, "同月重复grain消费")
    local poor, people = fixture()
    assert(Prof.choose(poor, 9, "merchant")); people[9].personal.gold = 1.49
    assert(not Prof.start(poor, 9, "trade", { provinceId = 1 }, stamp(1)), "不足person三月生活仍start贸易")
    close(poor.factions[1].food, 1000)
end
local function garrisonTasks()
    local gs, p = fixture()
    gs.provinces[1].garrison, gs.factions[1].armySize = 1000, 1000
    p[8].personal.gold = 20
    assert(not Prof.start(gs, 8, "guard", { provinceId = 1 }, stamp(1)), "大将军标签未经真实统帅任命守备")
    gs.factions[1].provinceCommanders[1] = 8
    assert(Prof.start(gs, 8, "guard", { provinceId = 1 }, stamp(1)))
    assert(Prof.isReservedProvince(gs, 1, 1) and not Prof.isReservedProvince(gs, 2, 1), "reserved所属国错误")
    local garrison = gs.provinces[1].garrison
    for m = 2, 4 do
        local before = gs.provinces[1].morale
        local t = stamp(m)
        Time.restore({ year = t.year, month = t.month, day = 1, hour = 0, speedIndex = 1, paused = true })
        Prof.settle(gs, t)
        close(gs.provinces[1].morale, math.min(100, before + 2), "guard士气非+2cap100")
        close(gs.provinces[1].garrison, garrison, "守备凭空增兵")
    end
    assert(not p[8].personal.taskId, "3月守备未完成")
    assert(Prof.isReservedProvince(gs, 1, 1), "末月已实际guard但完成清task后receipt未保source")
    Time.restore({ year = stamp(5).year, month = stamp(5).month, day = 1, hour = 0, speedIndex = 1, paused = true })
    assert(not Prof.isReservedProvince(gs, 1, 1), "完成任务下一月仍reserved源")
    gs, p = fixture()
    gs.provinces[1].garrison, gs.factions[1].armySize, gs.factions[1].provinceCommanders[1] = 1000, 1000, 8
    p[8].personal.gold = 20
    assert(not Prof.start(gs, 8, "rally", { provinceId = 1, targetProvinceId = 99 }, stamp(1)), "集结许可敌/非己安全目标")
    assert(Prof.start(gs, 8, "rally", { provinceId = 1, targetProvinceId = 2 }, stamp(1)))
    local destination = gs.provinces[2].garrison
    Prof.settle(gs, stamp(2))
    assert(#gs.armies == 1, "rally没真实创建军令或同月二令")
    assert(gs.armies[1].size <= 500 and gs.armies[1].size > 0, "rally超过半驻军")
    close(gs.provinces[1].garrison + gs.armies[1].size, 1000, "rally兵力不守恒")
    close(gs.provinces[2].garrison, destination, "集结瞬移到目标")
    Prof.settle(gs, stamp(2)); assert(#gs.armies == 1, "同月rally二令")
    -- reserved只限制国家自动源省，真实手动军令仍可动剩余驻军。
    assert(Military.orderMove(gs, 1, 1, 2, 100), "reserved误禁止玩家manual军令")
    assert(#gs.armies == 2)
    p[8].personal.provinceId = 2
    assert(not Prof.isReservedProvince(gs, 1, 1), "将军离开source仍reserved")
    Prof.settle(gs, stamp(3))
    assert(not p[8].personal.taskId, "源将军迁地未取消任务")
    assert(#gs.armies == 2, "取消职业吞在途军令")
end
local function masterTeaching()
    local gs, p = fixture()
    teaching(gs, p, {})
    p[3].personal.gold, p[5].personal.gold, p[10].personal.gold = 150, 150, 150
    local before = goldTotal(gs)
    local currentMonth = 1
    for courseIndex = 1, 4 do
        for _, id in ipairs({ 3, 5, 10 }) do
            assert(Prof.start(gs, id, "student", { teacherId = 2, studentId = id, payerId = id }, stamp(currentMonth)))
        end
        close(goldTotal(gs), before, "3生18金托管不守恒")
        for step = 1, 6 do
            currentMonth = currentMonth + 1
            settle(gs, currentMonth)
            local actual = (courseIndex - 1) * 6 + step
            close(p[2].personal.teachingMonths, actual, "3slot有效月不应乘3")
            assert(hasRole(gs, 2, "大儒") == (actual >= 24), "大儒不按真实有效24月")
            close(goldTotal(gs), before, "连续24月教学资金不守恒")
        end
        assert(not p[2].personal.taskId, "全班结课先生任务未腾时间")
    end
    p[2].learning = 7
    assert(not hasRole(gs, 2, "大儒"), "学识7仅24月便大儒")
    p[2].learning = 8
    assert(hasRole(gs, 2, "大儒"), "学识8+真实24月不大儒")
    local saved = restored(gs)
    close(Family.live(saved, 2).personal.teachingMonths, 24, "JSON丢教学月")
    assert(hasRole(saved, 2, "大儒"))
end
local function wageBeforeStudy()
    local gs, p = fixture()
    local a = appoint(gs, 7, 1, 500)
    p[7].personal.gold, p[3].personal.gold = 20, 20
    -- 只在fixture显式合住，共同生活费=两成人1；不改生产家庭规则。
    local source, home = Family.household(gs, p[3]), Family.household(gs, p[7])
    source.members, source.gold = {}, 0
    p[3].householdId = home.id
    home.members[#home.members + 1] = 3
    assert(Prof.start(gs, 7, "govern", { provinceId = 1, accountId = a.id }, stamp(1)))
    assert(Actions.startStudy(gs, 3, stamp(1)))
    p[7].personal.gold, p[3].personal.gold = 0, 0
    local studyId = p[3].personal.taskId
    settle(gs, 2)
    assert(p[3].personal.taskId == studyId and task(gs, 3).progress == 1,
        "职业工资尚未到账就因同户生活危机取消旧自学")
    close(p[7].personal.gold + p[3].personal.gold, 1, "2职业工资-一户两成人1费不符")
    local consumption = gs.familyState.consumption[key(Family.month(stamp(2))) .. ":" .. home.id]
    close(consumption.amount, 1, "同户工资生活重复/没有真实消费账")
end
local function refundFailureAndLegacy()
    local gs, p = fixture()
    teaching(gs, p, { 3 })
    local course = gs.familyState.professions.courses[task(gs, 3).courseId]
    local enrollment = course.students["3"]
    local payerGold = p[3].personal.gold
    -- 原payer暂缺：退款必须保留唯一escrow，不能把失败当已付/清空。
    local originalFactions = gs.factions
    local remainingPeople = {}
    for _, c in ipairs(originalFactions[1].characters) do if c.id ~= 3 then remainingPeople[#remainingPeople + 1] = c end end
    originalFactions[1].characters = remainingPeople
    Family.ensure(gs, stamp(2)); CS.rebuildIndex(gs)
    Prof.cancelPerson(gs, 2, stamp(2), "先生离任，原payer暂缺")
    close(enrollment.remaining, 6, "退款失败清空escrow丢款")
    local foundReceipt = false
    for _, r in pairs(gs.familyState.professions.refunds) do if r.payerId == 3 and r.status == "paid" then foundReceipt = true end end
    assert(not foundReceipt, "原payer不在世界仍记已付receipt")
    originalFactions[1].characters[#remainingPeople + 1] = p[3]
    Family.ensure(gs, stamp(3)); CS.rebuildIndex(gs)
    Prof.settle(gs, stamp(3))
    close(p[3].personal.gold, payerGold + 6, "原payer恢复后迟退托管丢失")
    close(enrollment.remaining, 0)
    local after = p[3].personal.gold
    Prof.settle(gs, stamp(3)); Prof.settle(gs, stamp(4))
    close(p[3].personal.gold, after, "迟退receipt重复送钱")
    local old, people = fixture()
    assert(Actions.authorizeWork(old, 1, 4.5)); assert(Actions.startWork(old, 3, stamp(1)))
    local oldId = people[3].personal.taskId
    Prof.cancelPerson(old, 3, stamp(2), "旧劳务死亡清理")
    close(old.familyState.programs["1:1"].balance, 4.5, "旧劳务remaining不退原program")
    close(old.familyState.tasks[oldId].remaining, 0)
    close(people[3].personal.gold, 0, "旧劳务托管被当成私产")
    Prof.cancelPerson(old, 3, stamp(2), "重复旧task取消")
    close(old.familyState.programs["1:1"].balance, 4.5)
end
local function tradingBoundaries()
    for _, constraint in ipairs({ "player", "sameHome", "noNeed", "poor", "foreign", "away", "training" }) do
        local gs, p = fixture()
        assert(Prof.choose(gs, 9, "merchant")); p[9].personal.gold, p[10].personal.gold = 30, 10
        if constraint == "player" then gs.playerCharacterId, gs.playerFactionId = 10, nil
        elseif constraint == "sameHome" then p[10].householdId = p[9].householdId
        elseif constraint == "noNeed" then p[10].personal.living = 100
        elseif constraint == "poor" then p[10].personal.gold = 0.1
        elseif constraint == "foreign" then p[10].factionId = 2
        elseif constraint == "away" then p[10].personal.provinceId = 2
        else p[10].training_ = 3 end
        local wallet = p[10].personal.gold
        assert(Prof.start(gs, 9, "trade", { provinceId = 1 }, stamp(1)))
        Prof.settle(gs, stamp(2))
        close(p[10].personal.gold, wallet, constraint .. "非法/无需求买方仍扣钱")
        close(p[10].personal.goods and p[10].personal.goods.grain or 0, 0, constraint .. "非法买方获粮")
    end
    local gs, p = fixture()
    assert(Prof.choose(gs, 9, "merchant")); p[9].personal.gold, p[10].personal.gold = 30, 10
    p[10].houseId = p[9].houseId -- 同宗不同住家应能合法真实买卖，不因同姓禁。
    gs.factions[1].food = 101
    assert(Prof.start(gs, 9, "trade", { provinceId = 1 }, stamp(1)))
    Prof.settle(gs, stamp(2))
    close(gs.factions[1].food, 100, "国家粮101订单耗储备")
    close(gs.factions[1].gold, 2000.1, "国家余1粮实收.1")
    close(p[10].personal.goods.grain, 1, "同宗不同住家错误拒售或复制粮")
    close(p[10].personal.gold, 9.85, "余1粮价.15")
    close(p[9].personal.gold, 30.05, "商人真实利润.05")
end
local function tradeHouseholdReserve()
    local gs, p = fixture()
    assert(Prof.choose(gs, 9, "merchant")); p[9].personal.gold = 3.15
    local old, home = Family.household(gs, p[3]), Family.household(gs, p[9])
    old.members, old.gold = {}, 0
    p[3].householdId = home.id; home.members[#home.members + 1] = 3
    assert(Family.cost(gs, home) == 1, "商人两成人家庭fixture未成立")
    assert(Prof.start(gs, 9, "trade", { provinceId = 1 }, stamp(1)))
    local beforeGold, beforeFood = gs.factions[1].gold, gs.factions[1].food
    Prof.settle(gs, stamp(2))
    close(gs.factions[1].food, beforeFood - 1, "两成人3金reserve仅.15预算应买1grain")
    close(gs.factions[1].gold, beforeGold + 0.1)
    close(p[9].personal.gold, 3.05, "多成人家庭未来三月储备被透支")
    gs, p = fixture()
    assert(Prof.choose(gs, 9, "merchant")); p[9].personal.gold, p[10].personal.gold = 30, 1.75
    Prof.start(gs, 9, "trade", { provinceId = 1 }, stamp(1))
    Prof.settle(gs, stamp(2))
    close(p[10].personal.goods.grain, 1, ".25买方储备外预算应压至1grain不是2")
    close(p[10].personal.gold, 1.6, "买方小数预算扣款.15不符")
    gs, p = fixture()
    assert(Prof.choose(gs, 9, "merchant")); p[9].personal.gold, p[10].personal.gold = 30, 3.25
    old, home = Family.household(gs, p[3]), Family.household(gs, p[10])
    old.members, old.gold = {}, 0
    p[3].householdId = home.id; home.members[#home.members + 1] = 3
    assert(Prof.start(gs, 9, "trade", { provinceId = 1 }, stamp(1)))
    Prof.settle(gs, stamp(2))
    close(p[10].personal.goods.grain, 1, "两成人买方保3月3金，.25预算只能1grain")
    close(p[10].personal.gold, 3.1)
end
local function twoNationalAIReservations()
    local AI = require("ai.AIManager")
    local gs, p = fixture()
    gs.provinces[1].garrison, gs.factions[1].armySize = 2000, 2000
    gs.factions[1].provinceCommanders[1] = 8
    gs.factions[1].gold = 0 -- 禁无关征兵预算，不替换国家AI或军事结果。
    gs.relations = { [1] = { [2] = { atWar = true, value = 0 } }, [2] = { [1] = { atWar = true, value = 0 } } }
    assert(Prof.start(gs, 8, "rally", { provinceId = 1, targetProvinceId = 2 }, stamp(1)))
    Prof.settle(gs, stamp(2))
    assert(#gs.armies == 1 and gs.armies[1].from == 1, "职业真实rally首令未成立")
    local rawMove, rawOrder = Military.moveArmy, Military.orderMove
    local sourceAttempts = 0
    Military.moveArmy = function(g, fid, from, target, size, destination)
        if g == gs and fid == 1 and from == 1 then sourceAttempts = sourceAttempts + 1 end
        return rawMove(g, fid, from, target, size, destination)
    end
    Military.orderMove = function(g, fid, from, target, size)
        if g == gs and fid == 1 and from == 1 then sourceAttempts = sourceAttempts + 1 end
        return rawOrder(g, fid, from, target, size)
    end
    local ok, err = xpcall(function()
        local garrison, count = gs.provinces[1].garrison, #gs.armies
        AI.processAI(gs, 1)
        Military.launchOffensive(gs, 1)
        assert(sourceAttempts == 0 and #gs.armies == count, "两国家AI对职业reserved source重复发令")
        close(gs.provinces[1].garrison, garrison, "reserved源被全国AI抽调")
        assert(Military.orderMove(gs, 1, 1, 2, 100), "reserved禁止manual")
        assert(sourceAttempts > 0 and #gs.armies == count + 1)
        local armies = #gs.armies
        Military.updateArmies(gs, 24)
        assert(#gs.armies == armies, "reserved错误删除正常在途军令")
        gs.factions[1].provinceCommanders[1] = nil
        assert(not Prof.isReservedProvince(gs, 1, 1), "统帅离任仍reserved")
        local prior = sourceAttempts
        Military.launchOffensive(gs, 1)
        assert(sourceAttempts > prior, "离任后全国正常自动源仍被永久排除")
    end, debug.traceback)
    Military.moveArmy, Military.orderMove = rawMove, rawOrder
    assert(ok, err)
end
local function terminalMonthReservation()
    local AI = require("ai.AIManager")
    local gs, p = fixture()
    gs.provinces[1].garrison, gs.provinces[99].garrison = 4000, 1
    gs.factions[1].armySize, gs.factions[1].gold, gs.factions[1].provinceCommanders[1] = 4000, 0, 8
    gs.playerCharacterId, gs.playerFactionId = 8, nil
    gs.relations = { [1] = { [2] = { atWar = true, value = 0 } }, [2] = { [1] = { atWar = true, value = 0 } } }
    assert(Prof.start(gs, 8, "rally", { provinceId = 1, targetProvinceId = 2 }, stamp(1)))
    for m = 2, 4 do
        Time.restore({ year = stamp(m).year, month = stamp(m).month, day = 1, hour = 0, speedIndex = 1, paused = true })
        Prof.settle(gs, stamp(m))
    end
    close(gs.provinces[1].garrison, 500, "三有效月半驻军4000→500")
    assert(#gs.armies == 3 and not p[8].personal.taskId, "末月rally未完成三真令/仍占主task")
    assert(Prof.isReservedProvince(gs, 1, 1), "完成末月清active导致source本月无reservation")
    local saved = restored(gs)
    assert(require("systems.DiplomacySystem").isAtWar(saved, 1, 2), "JSON fixture未恢复真实外交交战前提")
    assert(Prof.isReservedProvince(saved, 1, 1), "JSON丢完成末月source receipt")
    local receipt = saved.familyState.professions.commandReceipts["1:1"]
    assert(receipt and receipt.month == Family.month(stamp(4)) and receipt.actorId == 8 and receipt.kind == "rally",
        "末月command receipt不是真实source/actor/month")
    local rawMove, attempts = Military.moveArmy, 0
    Military.moveArmy = function(g, fid, from, destination, size, target)
        if g == saved and fid == 1 and from == 1 then attempts = attempts + 1 end
        return rawMove(g, fid, from, destination, size, target)
    end
    local ok, err = xpcall(function()
        local count = #saved.armies
        AI.processAI(saved, 1); Military.launchOffensive(saved, 1)
        assert(attempts == 0 and #saved.armies == count, "末月两全国AI从职业同source新增二令")
        close(saved.provinces[1].garrison, 500)
        assert(Military.orderMove(saved, 1, 1, 2, 100), "末月receipt禁止manual")
        assert(#saved.armies == count + 1)
        Time.restore({ year = stamp(5).year, month = stamp(5).month, day = 1, hour = 0, speedIndex = 1, paused = true })
        assert(not Prof.isReservedProvince(saved, 1, 1), "下一月source receipt未解除")
        local before = attempts
        Military.launchOffensive(saved, 1)
        assert(attempts > before, "下一月全国自动仍被永久拦截")
    end, debug.traceback)
    Military.moveArmy = rawMove
    assert(ok, err)
end
local function jsonAndIdempotence()
    local gs, p = fixture()
    teaching(gs, p, { 3 })
    settle(gs, 2)
    local id, learning, gold = p[3].personal.taskId, p[3].learning, p[2].personal.gold
    local saved = restored(gs)
    local teacher, student = Family.live(saved, 2), Family.live(saved, 3)
    assert(student.personal.taskId == id and task(saved, 3).progress == 1, "JSON丢持续student任务")
    pureData(saved.familyState.professions)
    settle(saved, 2); Prof.settle(saved, stamp(2))
    close(teacher.personal.gold, gold, "JSON同月重复授业工资")
    close(student.learning, learning, "JSON同月重复学识")
    settle(saved, 3)
    assert(task(saved, 3).progress == 2, "JSON后下一月课程未持续一次")
    close(teacher.personal.gold, gold + 1 - 0.5)
    local loadedAgain = restored(saved)
    settle(loadedAgain, 3)
    close(Family.live(loadedAgain, 2).personal.gold, teacher.personal.gold, "第二JSON同月又发工资")
end

local function run()
    local groups = {
        { "默认零私产/明确职业与学识门槛", defaultRoles },
        { "家庭/职业/训练共用一主任务", sharedTime },
        { "空授业邀请与玩家明确同意", invitationsAndConsent },
        { "3slot/6月学生学识/工资消费一次", courseProgressAndSlots },
        { "3slot连续24真实教学月/学识8大儒与JSON", masterTeaching },
        { "职业工资先到账再旧同户自学资格与单消费", wageBeforeStudy },
        { "退款失败保escrow/原payer恢复/旧work退program", refundFailureAndLegacy },
        { "幼童父母付款/取消退款/死payer迟返去重", parentsAndRefunds },
        { "地方6金托管/真实local建筑/离任退款", localDuty },
        { "中央明确授权/3月audit/6月失效", authorizedInspection },
        { "君主3月拨existinglocal每期50储备闭合", nationalBudget },
        { "商粮真国库双方库存/生活粮抵0.1/重复幂等", tradeAndConsumption },
        { "商粮玩家/同户/需求/钱不足/迁地与同宗合法", tradingBoundaries },
        { "商人买方多成人三月储备/小数预算压数量", tradeHouseholdReserve },
        { "两全国AI排真实reserved源/manual在途正常", twoNationalAIReservations },
        { "末月4000到500/source月receipt/JSON/manual与次月解除", terminalMonthReservation },
        { "真实统帅guard+2/rally半驻军/手令与在途", garrisonTasks },
        { "纯数据JSON/两次恢复/同月不重复收益", jsonAndIdempotence },
    }
    local failures = 0
    for _, group in ipairs(groups) do
        local ok, err = xpcall(group[2], debug.traceback)
        if ok then print("[ProfessionValidation] PASS " .. group[1])
        else failures = failures + 1; print("[ProfessionValidation] FAIL " .. group[1] .. "：" .. tostring(err)) end
    end
    assert(failures == 0, string.format("%d/%d groups failed；exit0不是通过", failures, #groups))
    print("[ProfessionValidation] ALL PASS：真实规则；未运行手机/完整长局，未读写玩家存档")
end
function Start()
    local ok, err = xpcall(run, debug.traceback)
    if not ok then print("[ProfessionValidation] FAIL SUMMARY：" .. tostring(err)) end
    engine:Exit()
end
