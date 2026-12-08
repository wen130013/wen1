-- 地方财政专项：真实LocalFinance/BuildingSystem/经济月结，内存fixture，不读写玩家存档。
-- 沿BuildingValidation/FamilyValidation的独立pcall组 + Start/Exit；退出0不等于ALL PASS。
-- 不替换生产结果、不放宽权限/金额断言；转账流水不是资产，建筑支出只计一份sink。
local Finance = require("systems.LocalFinance")
local Buildings = require("systems.BuildingSystem")
local Catalog = require("data.Buildings")
local Context = require("core.PlayerContext")
local Economy = require("systems.EconomySystem")
local Time = require("core.TimeSystem")

local function close(a, b, message)
    assert(type(a) == "number" and type(b) == "number" and math.abs(a - b) < 1e-6,
        (message or "金额不符") .. ": " .. tostring(a) .. " ~= " .. tostring(b))
end
local function stamp(m)
    return { year = -770 + math.floor((m - 1) / 12), month = (m - 1) % 12 + 1 }
end
local function localId(pid, fid)
    return string.format("local:%.0f:%.0f", fid or 1, pid)
end
local function fixture(count, gold)
    Time.init()
    local people = {
        { id = 1, name = "甲君", gender = "男", age = 35, factionId = 1, alive = true,
            isRuler = true, admin = 3, military = 3, diplo = 3, ancestryKnown = true,
            personal = { gold = 37, provinceId = 1 } },
        { id = 2, name = "县令", gender = "男", age = 28, factionId = 1, alive = true,
            titleFrom = "县令", posts = { minister = true, chancellor = true }, isRuler = true,
            ancestryKnown = true, personal = { gold = 19, provinceId = 1 } },
        { id = 3, name = "县令", gender = "女", age = 26, factionId = 1, alive = true,
            titleFrom = "县令", posts = { generalissimo = true }, ancestryKnown = true,
            personal = { gold = 23, provinceId = 2 } },
        { id = 4, name = "未成年", gender = "男", age = 17, factionId = 1, alive = true,
            ancestryKnown = true, personal = { gold = 11, provinceId = 1 } },
        { id = 5, name = "乙君", gender = "男", age = 38, factionId = 2, alive = true,
            isRuler = true, admin = 3, military = 3, diplo = 3, ancestryKnown = true,
            personal = { gold = 29, provinceId = 99 } },
        { id = 6, name = "外籍官员", gender = "女", age = 25, factionId = 2, alive = true,
            ancestryKnown = true, personal = { gold = 13, provinceId = 99 } },
    }
    local gs = { playerFactionId = 1, playerCharacterId = 1, playerContextVersion = 1,
        factions = {
            [1] = { id = 1, name = "甲", alive = true, leaderId = 1, gold = gold or 1000, food = 1000,
                capitalId = 1, provinces = {}, characters = { people[1], people[2], people[3], people[4] },
                armySize = 0, prestige = 0, morale = 100, mainUnitId = "light_inf", policies = {}, techs = {} },
            [2] = { id = 2, name = "乙", alive = true, leaderId = 5, gold = 1000, food = 1000,
                capitalId = 99, provinces = { 99 }, characters = { people[5], people[6] },
                armySize = 0, prestige = 0, morale = 100, mainUnitId = "light_inf", policies = {}, techs = {} },
        }, provinces = {}, armies = {}, battles = {}, wars = {}, relations = {}, manpower = {} }
    for pid = 1, count or 3 do
        gs.provinces[pid] = { id = pid, name = "本省" .. pid, ownerId = 1, terrain = "平原", culture = "华夏",
            baseGold = 10, baseFood = 20, population = 0, baseGrowthRate = 0, garrison = 0,
            morale = 100, neighbors = {} }
        gs.factions[1].provinces[#gs.factions[1].provinces + 1] = pid
    end
    gs.provinces[99] = { id = 99, name = "外省", ownerId = 2, terrain = "平原", culture = "华夏",
        baseGold = 10, baseFood = 20, population = 0, baseGrowthRate = 0, garrison = 0, morale = 100, neighbors = {} }
    return gs, people
end
local function put(gs, pid, id, condition, active)
    local state = Buildings.get(gs, pid)
    state.buildings[id] = { level = 1, condition = condition or 100, active = active ~= false }
    return state.buildings[id]
end
local function account(gs, id)
    return assert(Finance.resolve(gs, id), "缺公共账户 " .. tostring(id))
end
local function localGold(gs, pid, fid)
    return account(gs, localId(pid, fid)).gold
end
local function buildingSpent(gs)
    local sum = 0
    for _, item in pairs(gs.buildingState and gs.buildingState.accounts or {}) do
        sum = sum + item.construction + item.repairs + item.upkeep
    end
    return sum
end
local function total(gs)
    local sum = buildingSpent(gs)
    for _, f in pairs(gs.factions) do
        sum = sum + f.gold
        for _, c in ipairs(f.characters or {}) do sum = sum + c.personal.gold end
        for _, c in ipairs(f.consorts or {}) do sum = sum + c.personal.gold end
    end
    -- 各省机构存量只计local，关闭托管也不能吞钱；national视图/转账历史不作资产。
    for _, a in pairs(gs.localFinanceState and gs.localFinanceState.accounts or {}) do
        assert(a.kind == "local", "国库出现第二份持久余额")
        sum = sum + a.gold
    end
    local family = gs.familyState
    if family then
        for _, h in pairs(family.households or {}) do sum = sum + h.gold end
        for _, h in pairs(family.houses or {}) do sum = sum + h.gold end
        for _, p in pairs(family.programs or {}) do sum = sum + p.balance end
        for _, task in pairs(family.tasks or {}) do sum = sum + (task.remaining or 0) end
        for _, entry in pairs(family.consumption or {}) do sum = sum + entry.amount end
    end
    return sum
end
local function pureData(value, seen)
    local kind = type(value)
    assert(kind == "table" or kind == "string" or kind == "number" or kind == "boolean" or kind == "nil",
        "持久财政根含运行时对象/函数：" .. kind)
    if kind == "number" then assert(value == value and value ~= math.huge and value ~= -math.huge, "存档根含非有限数") end
    if kind ~= "table" then return end
    seen = seen or {}
    assert(not seen[value], "持久财政根循环引用")
    assert(getmetatable(value) == nil, "持久财政根含metatable")
    seen[value] = true
    for k, v in pairs(value) do pureData(k, seen); pureData(v, seen) end
    seen[value] = nil
end
local function restored(gs)
    local copy = cjson.decode(cjson.encode(gs))
    local factions, provinces = {}, {}
    for id, f in pairs(copy.factions) do factions[assert(tonumber(id))] = f end
    for id, p in pairs(copy.provinces) do provinces[assert(tonumber(id))] = p end
    copy.factions, copy.provinces = factions, provinces
    Finance.ensure(copy)
    Buildings.ensure(copy)
    return copy
end
local function scopeIds(gs, actor)
    local ids = {}
    for _, p in ipairs(Finance.scope(gs, actor)) do
        assert(gs.provinces[p.id] == p, "scope不是当前真实省对象")
        assert(not ids[p.id], "scope重复省")
        ids[p.id] = true
    end
    return ids
end

local function defaultAndLabels()
    local gs, people = fixture()
    local original = gs.factions[1].gold
    Finance.ensure(gs)
    assert(gs.localFinanceState, "ensure未初始化纯数据财政根")
    pureData(gs.localFinanceState)
    close(gs.factions[1].gold, original, "ensure暗拨国库")
    local nation = Finance.current(gs, 1)
    assert(nation and nation.id == "national:1" and nation.kind == "national" and nation.factionId == 1)
    close(nation.gold, gs.factions[1].gold)
    for _, actor in ipairs({ 2, 3, 4, 404 }) do
        assert(#Finance.available(gs, actor) == 0 and not Finance.current(gs, actor), "称谓/中央posts/失效ID授公共账户")
        assert(not Finance.authorize(gs, actor, 1), "未任命人物取地方/全国公款")
    end
    assert(#Finance.available(gs, nil) == 0 and not Finance.current(gs, nil), "旁观取得公共账户")
    assert(not Finance.appointment(gs, 1) and not Finance.resolve(gs, localId(1)), "空新局自动任命/产生地方资金")
    local oldWallet = people[2].personal.gold
    assert(not Finance.transfer(gs, 2, 1, 10), "普通称谓可代国君拨款")
    close(people[2].personal.gold, oldWallet)
    close(gs.factions[1].gold, original)
    Finance.ensure(gs)
    close(gs.factions[1].gold, original, "重复ensure拨款")
end

local function appointmentEligibility()
    local cases = {
        { name = "无权任命者", authority = 2 }, { name = "旁观任命者", authority = false },
        { name = "外国君主任命本土", authority = 5 }, { name = "失效人物", actor = 404 },
        { name = "外国被任者", actor = 6 }, { name = "未成年被任者", actor = 4 },
        { name = "死者被任者", change = function(gs, people) people[2].alive = false end },
        { name = "历练中", change = function(gs, people) people[2].training_ = 3 end },
        { name = "当前表已移除", change = function(gs, people)
            gs.playerCharacterRecord = people[2]; table.remove(gs.factions[1].characters, 2)
        end },
        { name = "死者国君", change = function(gs, people) people[1].alive = false end },
        { name = "离任国君", change = function(gs) gs.factions[1].leaderId = 3 end },
        { name = "亡国", change = function(gs) gs.factions[1].alive = false end },
        { name = "外国省", pid = 99 }, { name = "不存在省", pid = 404 },
        { name = "废土", change = function(gs) gs.provinces[1].isWasteland = true end },
        { name = "无主", change = function(gs) gs.provinces[1].ownerId = nil end },
        { name = "敵占", change = function(gs) gs.provinces[1].occupiedBy = 2 end },
        { name = "战斗", change = function(gs) gs.battles[1] = { fixture = true } end },
    }
    for _, case in ipairs(cases) do
        local gs, people = fixture()
        Finance.ensure(gs)
        if case.change then case.change(gs, people) end
        local before = total(gs)
        local authority = case.authority or 1
        if case.authority == false then authority = nil end
        assert(not Finance.appoint(gs, authority, case.actor or 2, case.pid or 1), case.name .. "任命成功")
        assert(not Finance.appointment(gs, case.pid or 1), case.name .. "拒绝仍生成任命")
        close(total(gs), before, case.name .. "拒绝仍改变资产")
    end
    local gs, people = fixture()
    local before = total(gs)
    assert(Finance.appoint(gs, 1, 2, 1), "已兼中央职活成人不能任县令")
    assert(people[2].posts.minister and people[2].posts.chancellor, "县令覆盖其他兼任posts")
    assert(Finance.appoint(gs, 1, 2, 2), "同人不能兼职两省")
    assert(Finance.appoint(gs, 1, 1, 3), "真实国君不能任命本人")
    close(localGold(gs, 1), 0); close(localGold(gs, 2), 0); close(localGold(gs, 3), 0)
    close(total(gs), before, "任命暗复制国库/钱包")
    assert(Finance.appointment(gs, 1) and Finance.appointment(gs, 2) and Finance.appointment(gs, 3))
    assert(Finance.select(gs, 2, localId(1)))
    assert(Finance.authorize(gs, 2, 1) and not Finance.authorize(gs, 3, 1), "同名县令混同授权")
    assert(Finance.appoint(gs, 1, 3, 1), "替换同省单席失败")
    assert(Finance.select(gs, 3, localId(1)))
    assert(Finance.authorize(gs, 3, 1) and not Finance.authorize(gs, 2, 1), "同省出现两份有效appointment")
    close(total(gs), before)
end

local function selectedScopes()
    local gs = fixture(4)
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.appoint(gs, 1, 2, 2))
    assert(Finance.appoint(gs, 1, 3, 3))
    local choices = Finance.available(gs, 2)
    assert(#choices == 2, "多任命没有两个独立local账户/误授national")
    local allowed = {}
    for _, a in ipairs(choices) do
        assert(a.kind == "local" and a.factionId == 1 and a.provinceId and a.name and type(a.gold) == "number")
        allowed[a.id] = true
    end
    assert(allowed[localId(1)] and allowed[localId(2)] and not allowed["national:1"])
    assert(Context.bind(gs, 2))
    assert(Context.controlledFactionId(gs) == nil and gs.playerFactionId == nil, "地方县令阻止本国国家AI/获得全国控制")
    assert(Finance.select(gs, 2, localId(1)))
    assert(gs.playerPublicAccountId == localId(1), "selection没有持久到玩家公库字段")
    assert(Finance.current(gs, 2).id == localId(1))
    local ids = scopeIds(gs, 2)
    assert(ids[1] and not ids[2] and not ids[3] and not ids[4] and not ids[99], "local批量范围跨省")
    local ok, _, payer = Finance.authorize(gs, 2, 1)
    assert(ok and payer.id == localId(1) and payer.kind == "local")
    assert(not Finance.authorize(gs, 2, 2), "selected另一账户可代非当前辖区操作")
    assert(not Finance.select(gs, 2, localId(3)) and not Finance.select(gs, 2, "national:1"), "选取别人的local/全国账户")
    assert(not Finance.select(gs, 2, "national:2") and not Finance.select(gs, 2, "not-an-account"))
    assert(Finance.current(gs, 2).id == localId(1), "拒绝选账破坏旧selection")
    assert(Finance.select(gs, 2, localId(2)))
    ids = scopeIds(gs, 2)
    assert(ids[2] and not ids[1] and Finance.authorize(gs, 2, 2) and not Finance.authorize(gs, 2, 1))
    assert(Context.bind(gs, 1) and Finance.select(gs, 1, "national:1"))
    ids = scopeIds(gs, 1)
    assert(ids[4] and not ids[1] and not ids[2] and not ids[3], "national范围包含已分local机构省")
    assert(Finance.authorize(gs, 1, 4) and not Finance.authorize(gs, 1, 1), "national向local省借错账户")
    assert(Finance.select(gs, 1, localId(1)), "国君不能选管理本国地方公库")
    assert(Finance.authorize(gs, 1, 1) and not Finance.authorize(gs, 1, 4))
    gs.playerPublicAccountId = "national:2" -- 模拟旧界面/坏存档selection，不能靠选账跨国授权。
    assert(not Finance.authorize(gs, 2, 99), "伪造selection跨国越权")
    assert(Context.controlledFactionId(gs) == 1, "公库选择改变真实国政控制")
end

local function transfersAndAmounts()
    local gs, people = fixture()
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.appoint(gs, 1, 3, 2))
    local before = total(gs)
    local wallets = { people[1].personal.gold, people[2].personal.gold, people[3].personal.gold }
    assert(Finance.transfer(gs, 1, 1, 123.75))
    close(gs.factions[1].gold, 876.25); close(localGold(gs, 1), 123.75); close(localGold(gs, 2), 0)
    close(total(gs), before, "正拨款不等额")
    assert(Finance.transfer(gs, 1, 1, -23.25))
    close(gs.factions[1].gold, 899.5); close(localGold(gs, 1), 100.5)
    close(total(gs), before, "负上缴不等额")
    local debits, credits, transfers = 0, 0, 0
    for _, entry in ipairs(gs.localFinanceState.history) do
        if entry.kind == "debit" then debits = debits + entry.amount end
        if entry.kind == "credit" then credits = credits + entry.amount end
        if entry.kind == "transfer" then transfers = transfers + entry.amount end
    end
    close(debits, 147); close(credits, 147); close(transfers, 147, "真实拨款上缴流水遗漏/双记")
    for _, amount in ipairs({ 0, 0 / 0, math.huge, -math.huge, 100000, -100000 }) do
        local gold, localBefore = gs.factions[1].gold, localGold(gs, 1)
        assert(not Finance.transfer(gs, 1, 1, amount), "非法/不足金额转账成功：" .. tostring(amount))
        close(gs.factions[1].gold, gold); close(localGold(gs, 1), localBefore)
        close(total(gs), before)
    end
    for _, actor in ipairs({ 2, 3, 5, 6, 404 }) do
        assert(not Finance.transfer(gs, actor, 1, 1) and not Finance.transfer(gs, actor, 1, -1), "非本国君主拨款/上缴")
        close(total(gs), before)
    end
    assert(not Finance.transfer(gs, 1, 3, 1), "无local机构省被暗创建/拨款")
    for _, amount in ipairs({ -1, 0 / 0, math.huge, -math.huge }) do
        assert(not Finance.debit(gs, localId(1), amount, "validation.invalid"), "非法debit")
        assert(not Finance.credit(gs, localId(1), amount, "validation.invalid"), "非法credit")
        close(total(gs), before)
    end
    assert(not Finance.debit(gs, localId(1), 101, "validation.insufficient"), "地方余额不足透支")
    assert(not Finance.debit(gs, "not-an-account", 1, "validation.invalid"))
    assert(not Finance.credit(gs, "not-an-account", 1, "validation.invalid"))
    assert(Finance.debit(gs, localId(1), 0.25, "validation.paired"))
    close(localGold(gs, 1), 100.25)
    assert(Finance.credit(gs, localId(1), 0.25, "validation.paired"))
    close(total(gs), before)
    for i = 1, 3 do close(people[i].personal.gold, wallets[i], "公款转账串私库") end
    pureData(gs.localFinanceState)
end

local function currentWorldObjects()
    local gs, people = fixture()
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.transfer(gs, 1, 1, 100))
    assert(Context.bind(gs, 2) and Finance.select(gs, 2, localId(1)))
    local copied = restored(gs)
    local oldLocal = localGold(gs, 1)
    assert(Finance.debit(copied, localId(1), 0.25, "validation.world"))
    close(Finance.current(copied, 2).gold, oldLocal - 0.25, "JSON后current闭包旧local余额")
    close(localGold(gs, 1), oldLocal, "JSON新世界扣旧世界资金")
    assert(Finance.credit(copied, localId(1), 0.25, "validation.world"))
    local person = Context.find(copied, 2)
    assert(person and person ~= people[2], "JSON人物没换当前对象")
    person.alive = false
    assert(not Finance.current(copied, 2) and not Finance.authorize(copied, 2, 1), "新世界死者仍由旧活表授权")
    assert(Finance.authorize(gs, 2, 1), "新世界死亡污染旧世界")
    local oldFaction = gs.factions[1]
    local newFaction = cjson.decode(cjson.encode(oldFaction))
    gs.factions[1] = newFaction
    newFaction.gold = 321.25
    assert(Context.bind(gs, 1) and Finance.select(gs, 1, "national:1"))
    close(Finance.current(gs, 1).gold, 321.25, "national闭包/复制旧f.gold")
    assert(Finance.debit(gs, "national:1", 0.25, "validation.world"))
    close(newFaction.gold, 321); close(oldFaction.gold, 900)
    assert(Finance.credit(gs, "national:1", 0.25, "validation.world"))
    table.remove(newFaction.characters, 2)
    gs.playerCharacterRecord = people[2]
    assert(not Finance.current(gs, 2) and not Finance.authorize(gs, 2, 1), "离开当前活表的备份人物授地方权")
end

local function localConstructionAndRepair()
    local gs, people = fixture()
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.appoint(gs, 1, 3, 2))
    assert(Finance.transfer(gs, 1, 1, 200) and Finance.transfer(gs, 1, 2, 200))
    local before = total(gs)
    local national = gs.factions[1].gold
    local wallet = people[2].personal.gold
    assert(Context.bind(gs, 2) and Finance.select(gs, 2, localId(1)))
    assert(Buildings.build(gs, 2, 1, "granary"), "县令获拨款后不能真实建设")
    local state, def = Buildings.get(gs, 1), Catalog.get("granary")
    assert(state.queue.payerAccountId == localId(1) and state.queue.cost == def.cost
        and state.queue.progress == 0 and not state.buildings.granary, "地方建设payer不稳定/瞬间竣工")
    close(localGold(gs, 1), 200 - def.cost)
    close(localGold(gs, 2), 200); close(gs.factions[1].gold, national); close(people[2].personal.gold, wallet)
    close(total(gs), before, "当地预付/建筑sink非一份守恒")
    assert(not Buildings.build(gs, 2, 2, "market") and not Buildings.build(gs, 2, 3, "market"), "县令真实Building跨区")
    assert(not Buildings.build(gs, 2, 1, "market"), "重复占施工位仍扣地方资金")
    Buildings.processMonth(gs, stamp(1))
    assert(state.queue.progress == 0)
    Buildings.processMonth(gs, stamp(2))
    assert(state.queue.progress == 1 and not state.buildings.granary)
    -- UI切到他人的地方公库，已预付队列仍由机构承担，不读当前player selection改payer。
    assert(Context.bind(gs, 3) and Finance.select(gs, 3, localId(2)))
    Buildings.processMonth(gs, stamp(3))
    assert(not state.queue and state.buildings.granary and state.buildings.granary.active)
    close(localGold(gs, 1), 200 - def.cost - 0.25, "0.25维护没有由原地方机构实扣")
    close(localGold(gs, 2), 200); close(gs.factions[1].gold, national)
    close(total(gs), before)
    local paid = localGold(gs, 1)
    assert(Buildings.processMonth(gs, stamp(3)).duplicate, "地方维护同月重复")
    close(localGold(gs, 1), paid)
    assert(Context.bind(gs, 2) and Finance.select(gs, 2, localId(1)))
    put(gs, 1, "walls", 40)
    assert(Buildings.repair(gs, 2, 1, "walls"), "县令不能真实修复")
    local queue = state.queue
    assert(queue.kind == "repair" and queue.payerAccountId == localId(1) and queue.cost > 0)
    close(queue.cost, math.ceil(Catalog.get("walls").cost * 60 / 200))
    local duration = queue.months
    for m = 4, 3 + duration do Buildings.processMonth(gs, stamp(m)) end
    assert(not state.queue and state.buildings.walls.condition == 100 and state.buildings.walls.active,
        "地方真实修复工期后未恢复建筑")
    close(total(gs), before)
    close(gs.factions[1].gold, national); close(localGold(gs, 2), 200); close(people[2].personal.gold, wallet)
    local poor, pp = fixture()
    assert(Finance.appoint(poor, 1, 2, 1))
    pp[2].personal.gold = 10000
    assert(Context.bind(poor, 2) and Finance.select(poor, 2, localId(1)))
    assert(not Buildings.build(poor, 2, 1, "granary"), "无地方余额借全国/私库代付")
    put(poor, 1, "walls", 40)
    assert(not Buildings.repair(poor, 2, 1, "walls"), "地方不足借全国/私庫修复")
    close(poor.factions[1].gold, 1000); close(pp[2].personal.gold, 10000); close(localGold(poor, 1), 0)
    assert(not Buildings.get(poor, 1).queue)
end

local function localBatchBudget()
    for _, gold in ipairs({ 200, 159.75, 100, 0 }) do
        local gs = fixture(8)
        assert(Finance.appoint(gs, 1, 2, 1) and Finance.appoint(gs, 1, 2, 2))
        if gold > 0 then assert(Finance.transfer(gs, 1, 1, gold)) end
        assert(Finance.transfer(gs, 1, 2, 200))
        assert(Context.bind(gs, 2) and Finance.select(gs, 2, localId(1)))
        local before = total(gs)
        local national = gs.factions[1].gold
        local result = Buildings.batchBuild(gs, 2, "market")
        local expected = gold >= 160 and 1 or 0
        assert(result.started == expected, "地方批量越省/跳过储备参数")
        close(result.cost, expected * Catalog.get("market").cost)
        close(localGold(gs, 1), gold - result.cost)
        close(localGold(gs, 2), 200); close(gs.factions[1].gold, national)
        assert(not Buildings.get(gs, 2).queue and not Buildings.get(gs, 3).queue, "local批量动其他省")
        close(total(gs), before)
    end
    local national = fixture(12, 2000)
    assert(Finance.appoint(national, 1, 2, 1) and Finance.transfer(national, 1, 1, 200))
    assert(Finance.select(national, 1, "national:1"))
    local before = total(national)
    local result = Buildings.batchBuild(national, 1, "market")
    assert(result.started == 5 and result.cost == 300 and not Buildings.get(national, 1).queue,
        "nation批量改原300参数或包含地方机构")
    close(localGold(national, 1), 200); close(total(national), before)
    assert(Context.bind(national, 2) and Finance.select(national, 2, localId(1)))
    assert(Buildings.batchMaintenance(national, 2, true))
    assert(Buildings.get(national, 1).autoMaintain and not Buildings.get(national, 2).autoMaintain,
        "县令batchMaintenance授权全国")
end

local function maintenanceAccountsAndCap()
    local gs = fixture()
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.appoint(gs, 1, 3, 2))
    assert(Finance.transfer(gs, 1, 1, 5) and Finance.transfer(gs, 1, 2, 5))
    for pid = 1, 3 do put(gs, pid, "granary") end
    local before, national = total(gs), gs.factions[1].gold
    local result = Buildings.processMonth(gs, stamp(1))
    close(result.upkeep, 0.75)
    close(localGold(gs, 1), 4.75); close(localGold(gs, 2), 4.75)
    close(gs.factions[1].gold, national - 0.25, "national重复代扣local正常维护")
    close(total(gs), before)
    local poor = fixture()
    assert(Finance.appoint(poor, 1, 2, 1))
    put(poor, 1, "granary")
    local central = poor.factions[1].gold
    Buildings.processMonth(poor, stamp(1))
    assert(not Buildings.get(poor, 1).buildings.granary.active and Buildings.get(poor, 1).buildings.granary.condition == 99,
        "local无钱仍从national维持运转")
    close(localGold(poor, 1), 0); close(poor.factions[1].gold, central)
    local many = fixture(10, 10000)
    assert(Finance.appoint(many, 1, 2, 1) and Finance.appoint(many, 1, 2, 2))
    assert(Finance.transfer(many, 1, 1, 500) and Finance.transfer(many, 1, 2, 500))
    for pid = 1, 10 do
        put(many, pid, "walls", 10)
        assert(Finance.select(many, 1, pid <= 2 and localId(pid) or "national:1"))
        assert(Buildings.setMaintenance(many, 1, pid, true))
    end
    local initial = total(many)
    local rawDebit, traces = Finance.debit, {}
    Finance.debit = function(world, id, amount, reason)
        local ok, why = rawDebit(world, id, amount, reason)
        if world == many and ok then traces[#traces + 1] = { id = id, amount = amount, reason = reason } end
        return ok, why
    end
    local ok, err = pcall(function()
        local stats = Buildings.processMonth(many, stamp(1))
        close(stats.upkeep, 7.5, "多账户正常维护非单份")
        close(stats.repairs, 50, "auto预算按每个local账户复制全国50或未真实开工")
        assert(#traces >= 15, "Building未走真实Finance支付")
        for i = 1, 10 do close(traces[i].amount, Catalog.get("walls").upkeep, "auto抢在后省正常维护之前") end
        local paid = 0
        for pid = 1, 10 do
            local state = Buildings.get(many, pid)
            if state.queue then
                assert(state.queue.kind == "repair" and state.queue.cost <= Catalog.maintenanceLimit and state.queue.cost > 0)
                local expected = pid <= 2 and localId(pid) or "national:1"
                assert(state.queue.payerAccountId == expected, "auto付错所属机构")
                paid = paid + state.queue.cost
            end
        end
        close(paid, 50); close(total(many), initial)
        close(localGold(many, 1), 489.25); close(localGold(many, 2), 489.25)
    end)
    Finance.debit = rawDebit
    assert(ok, err)
    local fractional = fixture()
    assert(Finance.appoint(fractional, 1, 2, 1) and Finance.transfer(fractional, 1, 1, 101.35))
    put(fractional, 1, "walls", 99)
    assert(Context.bind(fractional, 2) and Finance.select(fractional, 2, localId(1)))
    assert(Buildings.setMaintenance(fractional, 2, 1, true))
    local amount = total(fractional)
    Buildings.processMonth(fractional, stamp(1))
    close(localGold(fractional, 1), 100.6, "local自动预算ceil导致侵蚀100储备")
    assert(not Buildings.get(fractional, 1).queue)
    close(total(fractional), amount)
end

local function revokedTermsAndPaidInstitutions()
    for _, change in ipairs({
        { name = "离任", run = function(gs, people) assert(Finance.dismiss(gs, 1, 1)) end },
        { name = "死亡", run = function(gs, people) people[2].alive = false end },
        { name = "历练", run = function(gs, people) people[2].training_ = 3 end },
    }) do
        local gs, people = fixture()
        assert(Finance.appoint(gs, 1, 2, 1) and Finance.transfer(gs, 1, 1, 300))
        assert(Context.bind(gs, 2) and Finance.select(gs, 2, localId(1)))
        put(gs, 1, "walls", 10)
        assert(Buildings.setMaintenance(gs, 2, 1, true) and Buildings.build(gs, 2, 1, "granary"))
        local state = Buildings.get(gs, 1)
        local before, wallet, national = total(gs), people[2].personal.gold, gs.factions[1].gold
        change.run(gs, people)
        assert(not Finance.current(gs, 2) and not Finance.authorize(gs, 2, 1), change.name .. "保留公库管理权")
        assert(not Buildings.repair(gs, 2, 1, "walls") and not Buildings.build(gs, 2, 1, "market"), change.name .. "真实Building仍授操作")
        Finance.reconcile(gs)
        Buildings.processMonth(gs, stamp(2)); Buildings.processMonth(gs, stamp(3))
        assert(state.buildings.granary and state.buildings.granary.active, change.name .. "误取消已paid机构施工")
        assert(not state.queue and not state.autoMaintain, change.name .. "旧任期auto继续开新修复")
        close(gs.factions[1].gold, national); close(people[2].personal.gold, wallet, change.name .. "公款随人离任/死亡/历练")
        close(total(gs), before)
    end
    local gs = fixture()
    assert(Finance.appoint(gs, 1, 2, 1))
    assert(not Finance.dismiss(gs, 2, 1) and not Finance.dismiss(gs, 5, 1), "非本国国君卸任县令")
    assert(Finance.appointment(gs, 1), "非法dismiss清任命")
    assert(Finance.dismiss(gs, 1, 1))
    assert(not Finance.appointment(gs, 1), "dismiss未撤任命")
end

local function occupationAndCession()
    local gs = fixture()
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.transfer(gs, 1, 1, 200))
    assert(Context.bind(gs, 2) and Finance.select(gs, 2, localId(1)))
    assert(Buildings.build(gs, 2, 1, "market"))
    put(gs, 1, "granary")
    local initial, national, enemy, localBefore = total(gs), gs.factions[1].gold, gs.factions[2].gold, localGold(gs, 1)
    gs.provinces[1].occupiedBy = 2
    assert(not Finance.current(gs, 2) and not Finance.authorize(gs, 2, 1), "敌占仍允许旧local管理")
    assert(not Finance.transfer(gs, 1, 1, 1) and not Finance.transfer(gs, 1, 1, -1), "敌占仍允许旧local拨/上缴")
    assert(Finance.payment(gs, 1).id == "national:2", "敌占正常维护借旧主local支付")
    Buildings.processMonth(gs, stamp(2))
    assert(Buildings.get(gs, 1).queue.progress == 0, "敌占仍推进旧paid施工")
    close(localGold(gs, 1), localBefore); close(gs.factions[1].gold, national)
    close(gs.factions[2].gold, enemy - 0.25, "敌占0.25正常维护未只扣实际控制方一次")
    close(total(gs), initial)
    gs.provinces[1].occupiedBy = nil
    assert(Finance.current(gs, 2).id == localId(1), "解除敌占仍缓存拒绝权限")
    gs.battles[1] = { fixture = true }
    assert(Finance.current(gs, 2).id == localId(1), "战斗导致机构余额不能查看")
    assert(not Finance.authorize(gs, 2, 1) and not Buildings.repair(gs, 2, 1, "granary"), "战斗中仍授建设/修复权限")
    Buildings.processMonth(gs, stamp(3))
    assert(Buildings.get(gs, 1).queue.progress == 0, "战斗仍推进paid施工")
    gs.battles[1] = nil
    assert(Finance.authorize(gs, 2, 1), "解除战斗仍缓存拒绝权限")
    Buildings.processMonth(gs, stamp(4))
    local state = Buildings.get(gs, 1)
    assert(state.queue.progress == 1)
    local q, localBeforeCession = state.queue, localGold(gs, 1)
    local refund = q.cost * (q.months - q.progress) / q.months
    local oldNational, foreignGold, amount = gs.factions[1].gold, gs.factions[2].gold, total(gs)
    gs.provinces[1].ownerId = 2
    local result = Finance.reconcile(gs)
    assert(result.cancelled == 1 and not state.queue and not Finance.appointment(gs, 1), "正式割让未撤任命/取消paid队列")
    assert(not Finance.current(gs, 2) and not Finance.resolve(gs, localId(1)), "割让后旧local仍有效")
    assert(gs.localFinanceState.accounts[localId(1)].closed)
    close(gs.localFinanceState.accounts[localId(1)].gold, 0, "割让关闭库余额未归原国")
    close(gs.factions[1].gold, oldNational + localBeforeCession + refund, "割让余额+未施工退款去向不是原国家")
    close(gs.factions[2].gold, foreignGold, "割让把旧地方公款/退款赠新主")
    close(total(gs), amount, "割让余额/paid未施工退款不守恒")
    local settled = gs.factions[1].gold
    assert(Finance.reconcile(gs).cancelled == 0)
    close(gs.factions[1].gold, settled, "重复reconcile双退款")
    assert(Finance.appoint(gs, 5, 6, 1), "新正式owner不能任本国县令")
    close(localGold(gs, 1, 2), 0, "新主继承旧local余额")
    assert(Finance.payment(gs, 1).id == localId(1, 2))
    assert(Finance.reconcile(gs).cancelled == 0)
    close(gs.factions[1].gold, settled); close(total(gs), amount)
    -- 历史national预付随后设local，不改原固定payer；割让只退原国库，不误退新local。
    local old = fixture()
    assert(Buildings.build(old, 1, 1, "market"))
    local oldQueue = Buildings.get(old, 1).queue
    assert(oldQueue.payerAccountId == "national:1")
    assert(Finance.appoint(old, 1, 2, 1) and Finance.transfer(old, 1, 1, 100))
    Buildings.processMonth(old, stamp(2))
    assert(oldQueue.progress == 1 and oldQueue.payerAccountId == "national:1", "设local改旧national paid payer")
    local beforeGold, beforeTotal = old.factions[1].gold, total(old)
    old.provinces[1].ownerId = 2
    Finance.reconcile(old)
    close(old.factions[1].gold, beforeGold + 100 + 40)
    close(total(old), beforeTotal)
    Finance.reconcile(old)
    close(total(old), beforeTotal)
end

local function JSONKeysAndOldMissing()
    local gs = fixture()
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.appoint(gs, 1, 2, 2))
    assert(Finance.transfer(gs, 1, 1, 200) and Finance.transfer(gs, 1, 2, 200))
    assert(Context.bind(gs, 2) and Finance.select(gs, 2, localId(2)))
    assert(Buildings.build(gs, 2, 2, "granary"))
    Buildings.processMonth(gs, stamp(2))
    local amount = total(gs)
    local copy = restored(gs)
    assert(copy.playerPublicAccountId == localId(2) and Finance.current(copy, 2).id == localId(2))
    local q = Buildings.get(copy, 2).queue
    assert(q.payerAccountId == localId(2) and q.progress == 1)
    assert(Buildings.processMonth(copy, stamp(2)).duplicate, "JSON月标记丢失重复维护/施工")
    close(total(copy), amount)
    local raw = cjson.decode(cjson.encode(gs))
    local localState = raw.localFinanceState
    localState.accounts["local:1.0:2.0"] = localState.accounts[localId(2)]
    localState.accounts[localId(2)] = nil
    localState.accounts["local:1.0:2.0"].id = "local:1.0:2.0"
    localState.appointments["2.0"] = localState.appointments["2"]
    localState.appointments["2"] = nil
    localState.appointments["2.0"].provinceId = "2.0"
    localState.appointments["2.0"].actorId = "2.0"
    localState.appointments["2.0"].factionId = "1.0"
    localState.selections["2"] = "local:1.0:2.0"
    raw.playerPublicAccountId = "local:1.0:2.0"
    raw.buildingState.provinces["2"].queue.payerAccountId = "local:1.0:2.0"
    raw.factions = { [1] = raw.factions["1"] or raw.factions[1], [2] = raw.factions["2"] or raw.factions[2] }
    local numericProvinces = {}
    for pid, p in pairs(raw.provinces) do numericProvinces[assert(tonumber(pid))] = p end
    raw.provinces = numericProvinces
    Finance.ensure(raw)
    assert(raw.playerPublicAccountId == localId(2) and raw.localFinanceState.accounts[localId(2)]
        and not raw.localFinanceState.accounts["local:1.0:2.0"] and raw.localFinanceState.appointments["2"]
        and not raw.localFinanceState.appointments["2.0"], "JSON字符串2.0未规范/产生双份账户")
    assert(Finance.current(raw, 2).id == localId(2) and Finance.authorize(raw, 2, 2))
    assert(Buildings.get(raw, 2).queue.payerAccountId == localId(2))
    close(total(raw), amount)
    Buildings.processMonth(raw, stamp(3))
    assert(not Buildings.get(raw, 2).queue and Buildings.get(raw, 2).buildings.granary.active)
    close(localGold(raw, 2), 149.75)
    close(total(raw), amount)
    pureData(raw.localFinanceState)
    -- 模拟读到缺根的旧档：复用当前world但明确清掉旧根，ensure不得沿模块闭包恢复前局权限。
    copy.localFinanceState, copy.playerPublicAccountId = nil, nil
    Finance.ensure(copy)
    assert(#Finance.available(copy, 2) == 0 and not Finance.current(copy, 2), "旧档缺根沿前局local权限")
    assert(not Finance.appointment(copy, 1) and not Finance.appointment(copy, 2))
    assert(not Finance.resolve(copy, localId(1)) and not Finance.resolve(copy, localId(2)))
    local fresh = fixture()
    Finance.ensure(fresh)
    assert(not fresh.playerPublicAccountId and #Finance.available(fresh, 2) == 0, "新局沿前局selection/权限")
    -- 旧国库队列缺payerAccountId：用JSON新buildingState根模拟真实Loader迁移。
    assert(Buildings.build(fresh, 1, 1, "market"))
    local originalTotal = total(fresh)
    Buildings.get(fresh, 1).queue.payerAccountId = nil
    fresh.buildingState = cjson.decode(cjson.encode(fresh.buildingState))
    Finance.ensure(fresh)
    assert(Buildings.get(fresh, 1).queue.payerAccountId == "national:1")
    assert(not Finance.resolve(fresh, localId(1)))
    close(total(fresh), originalTotal, "旧队列JSON迁移改变已付款资产/支出账")
end

local function uniqueTaxAndMonthlyListener()
    local gs = fixture()
    local baseline = fixture()
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.appoint(gs, 1, 3, 2))
    assert(Finance.transfer(gs, 1, 1, 200) and Finance.transfer(gs, 1, 2, 200))
    local before, national = total(gs), gs.factions[1].gold
    local summaries = {}
    local baseBefore = baseline.factions[1].gold
    for fid = 1, 2 do summaries[fid] = Economy.getFactionSummary(gs, fid) end
    Economy.processMonth(gs); Economy.processMonth(baseline)
    close(gs.factions[1].gold - national, baseline.factions[1].gold - baseBefore, "设local导致国库重复/减少同份省税")
    close(gs.factions[1].gold - national, summaries[1].income - summaries[1].armyUpkeepGold,
        "真实经济float/軍費规则未按原口径")
    close(localGold(gs, 1), 200); close(localGold(gs, 2), 200)
    close(total(gs), before + summaries[1].income + summaries[2].income, "国库+local双份税/新财政凭空产金")
    -- 真实时钟具名月监听；只结建筑和经济，不把国家AI/家庭另项支出捏成财政公式。
    -- 完整MonthlyTick/main/连续ContinueGame由主/集成测试另验；此处不冒充整局验证。
    local monthly = fixture()
    assert(Finance.appoint(monthly, 1, 2, 1) and Finance.appoint(monthly, 1, 3, 2))
    assert(Finance.transfer(monthly, 1, 1, 200) and Finance.transfer(monthly, 1, 2, 200))
    for pid = 1, 3 do put(monthly, pid, "granary") end
    local start, central, local1, local2 = total(monthly), monthly.factions[1].gold, localGold(monthly, 1), localGold(monthly, 2)
    local nationIncome = Economy.getFactionSummary(monthly, 1).income
    local otherIncome = Economy.getFactionSummary(monthly, 2).income
    local calls, orders = 0, {}
    Time.onNamed("month", "local.finance.validation", function(t)
        calls = calls + 1
        orders[#orders + 1] = "building"
        Buildings.processMonth(monthly, t)
        orders[#orders + 1] = "economy"
        Economy.processMonth(monthly)
    end)
    Time.restore({ year = -770, month = 1, day = 30, hour = 23, speedIndex = 1, paused = false })
    Time.update(1)
    assert(calls == 1 and orders[1] == "building" and orders[2] == "economy", "真实月监听不止一次/顺序错")
    close(localGold(monthly, 1), local1 - 0.25); close(localGold(monthly, 2), local2 - 0.25)
    close(monthly.factions[1].gold, central - 0.25 + nationIncome)
    close(total(monthly), start + nationIncome + otherIncome)
    local paid = total(monthly)
    assert(Buildings.processMonth(monthly, stamp(2)).duplicate)
    Finance.reconcile(monthly); Finance.reconcile(monthly)
    for _ = 1, 3 do Finance.current(monthly, 1); Economy.getFactionSummary(monthly, 1); Economy.getBreakdown(monthly, 1) end
    close(total(monthly), paid, "同月/查询重复税或维护")
end

local function publicPrivateAndEscrowBudget()
    local Family = require("systems.FamilySystem")
    local Actions = require("systems.FamilyActions")
    local gs, people = fixture()
    -- 明确普通劳动者与同地雇主，不把官员工资/军费凭空置为某个期望公式。
    people[1].personal.provinceId, people[3].personal.provinceId = 3, 3
    people[3].posts, people[3].isRuler = {}, false
    Family.ensure(gs, stamp(1))
    assert(Finance.appoint(gs, 1, 2, 1) and Finance.transfer(gs, 1, 1, 100))
    local before, national = total(gs), gs.factions[1].gold
    local localBefore, privateBefore = localGold(gs, 1), people[2].personal.gold
    assert(Actions.authorizeWork(gs, 1, 4.5, stamp(1)))
    local program = Actions.workProgram(gs, people[3])
    assert(program)
    close(program.balance, 4.5); close(gs.factions[1].gold, national - 4.5)
    close(localGold(gs, 1), localBefore); close(people[2].personal.gold, privateBefore)
    close(total(gs), before, "公共预算转托管非同额/Finance流水双计资产")
    assert(Actions.startWork(gs, 3, stamp(1)))
    local task = Family.task(gs, people[3])
    assert(task and task.status == "active")
    close(task.remaining, 4.5); close(program.balance, 0); close(total(gs), before)
    assert(Context.bind(gs, 2) and Finance.select(gs, 2, localId(1)))
    assert(Buildings.build(gs, 2, 1, "granary"))
    close(localGold(gs, 1), 50); close(total(gs), before, "建筑预付重复消费家庭预算")
    Actions.settle(gs, stamp(2)); Buildings.processMonth(gs, stamp(2))
    close(gs.factions[1].gold, national - 4.5, "合同工资又从national扣第二次")
    close(localGold(gs, 1), 50, "工资从县令公库代扣")
    close(people[2].personal.gold, privateBefore - 0.5, "普通生活以外额外从县令私库代付公款")
    close(total(gs), before, "公共/地方/私人/预算/工资/消费账不守恒")
    local paid = total(gs)
    Actions.settle(gs, stamp(2))
    assert(Buildings.processMonth(gs, stamp(2)).duplicate)
    close(total(gs), paid, "同月重复工资/建筑支出")
end

local function run()
    local groups = {
        { "空新旧局/称谓posts不授权", defaultAndLabels },
        { "任命真实资格/本人兼任/同人多省/同省单席", appointmentEligibility },
        { "两个地方公库/选账范围/普通县令无全国控制", selectedScopes },
        { "等额拨款上缴/非法金额/公私资金隔离", transfersAndAmounts },
        { "JSON换当前对象/national实读f.gold/不闭包旧世界", currentWorldObjects },
        { "地方真实建设/工期修复/0.25维护/公私不代付", localConstructionAndRepair },
        { "local批量仅当前省/national仍300留100", localBatchBudget },
        { "机构正常维护/全结先auto/全国50不复制/小数储备", maintenanceAccountsAndCap },
        { "离任死亡历练撤权/任期auto停止/paid机构续建", revokedTermsAndPaidInstitutions },
        { "敌占不借旧local/战斗可看不可管/割让固定退款一次", occupationAndCession },
        { "JSON队列选账/字符串2.0规范/旧档缺项清前局", JSONKeysAndOldMissing },
        { "national唯一税/local不重税/真实月监听一次", uniqueTaxAndMonthlyListener },
        { "公共地方私人/劳务预算托管/工资消费账守恒", publicPrivateAndEscrowBudget },
    }
    local failures = 0
    for _, group in ipairs(groups) do
        Time.init()
        local ok, err = pcall(group[2])
        if ok then print("[LocalFinanceValidation] PASS " .. group[1])
        else failures = failures + 1; print("[LocalFinanceValidation] FAIL " .. group[1] .. "：" .. tostring(err)) end
    end
    Time.init()
    assert(failures == 0, string.format("%d/%d groups failed; exit0不是通过", failures, #groups))
    print(string.format("[LocalFinanceValidation] ALL PASS：%d组真实断言，未覆盖玩家存档/未写日志或产物", #groups))
end
function Start()
    local ok, err = pcall(run)
    if not ok then print("[LocalFinanceValidation] FAIL SUMMARY：" .. tostring(err)) end
    engine:Exit()
end
