-- 建筑专项：真实公款/施工/维护/经济月结/科技推进/战斗收尾；不读写玩家存档。
-- 按 FamilyValidation 的内存 fixture + assert + pcall/Exit 风格；每组独立失败，ALL PASS 才算通过。
-- 只透传观察真实规则，不替代经济/科技/战斗返回值；JSON 仅编码内存 fixture。
local Buildings = require("systems.BuildingSystem")
local Catalog = require("data.Buildings")
local Context = require("core.PlayerContext")
local Economy = require("systems.EconomySystem")
local Tech = require("systems.TechSystem")
local Techs = require("data.Techs")
local Military = require("systems.MilitarySystem")
local Rules = require("systems.CombatRules")
local Units = require("data.Units")
local Modifiers = require("systems.Modifiers")
local Hooks = require("systems.Hooks")
local Time = require("core.TimeSystem")

local function close(a, b, message)
    assert(type(a) == "number" and type(b) == "number" and math.abs(a - b) < 1e-6,
        (message or "金额/效果不符") .. ": " .. tostring(a) .. " ~= " .. tostring(b))
end
local function stamp(m)
    return { year = -770 + math.floor((m - 1) / 12), month = (m - 1) % 12 + 1 }
end
local function fixture(count, gold)
    Time.init()
    local people = {
        { id = 1, name = "甲君", gender = "男", age = 35, factionId = 1, alive = true,
            isRuler = true, admin = 3, military = 3, diplo = 3, ancestryKnown = true, personal = { gold = 37 } },
        { id = 2, name = "普通官员", gender = "男", age = 28, factionId = 1, alive = true,
            posts = { minister = true }, isRuler = true, ancestryKnown = true, personal = { gold = 19 } },
        { id = 3, name = "乙君", gender = "女", age = 32, factionId = 2, alive = true,
            isRuler = true, admin = 3, military = 3, diplo = 3, ancestryKnown = true, personal = { gold = 23 } },
    }
    local gs = { playerFactionId = 1, playerCharacterId = 1, playerContextVersion = 1,
        factions = {
            [1] = { id = 1, name = "甲", alive = true, leaderId = 1, gold = gold or 1000, food = 1000,
                capitalId = 1, provinces = {}, characters = { people[1], people[2] }, armySize = 0,
                prestige = 0, morale = 100, mainUnitId = "light_inf", policies = {}, techs = {} },
            [2] = { id = 2, name = "乙", alive = true, leaderId = 3, gold = 1000, food = 1000,
                capitalId = 99, provinces = { 99 }, characters = { people[3] }, armySize = 0,
                prestige = 0, morale = 100, mainUnitId = "light_inf", policies = {}, techs = {} },
        }, provinces = {}, armies = {}, battles = {}, wars = {}, relations = {}, manpower = {} }
    for pid = 1, count or 1 do
        gs.provinces[pid] = { id = pid, name = "本省" .. pid, ownerId = 1, terrain = "平原",
            culture = "华夏", baseGold = 10, baseFood = 20, population = 0, baseGrowthRate = 0,
            garrison = 0, morale = 100, neighbors = {} }
        gs.factions[1].provinces[#gs.factions[1].provinces + 1] = pid
    end
    gs.provinces[99] = { id = 99, name = "外省", ownerId = 2, terrain = "平原", culture = "华夏",
        baseGold = 10, baseFood = 20, population = 0, garrison = 0, morale = 100, neighbors = {} }
    return gs, people
end
local function put(gs, pid, id, condition, active)
    local state = Buildings.get(gs, pid)
    state.buildings[id] = { level = 1, condition = condition or 100, active = active ~= false }
    return state.buildings[id]
end
local function ledger(gs, fid)
    local state = gs.buildingState
    return state and state.accounts[tostring(fid)] or { construction = 0, repairs = 0, upkeep = 0 }
end
local function total(gs)
    local amount = 0
    for _, f in pairs(gs.factions) do
        amount = amount + f.gold
        for _, c in ipairs(f.characters) do amount = amount + c.personal.gold end
    end
    for _, a in pairs(gs.buildingState and gs.buildingState.accounts or {}) do
        amount = amount + a.construction + a.repairs + a.upkeep
    end
    return amount
end
local function restored(gs)
    local copy = cjson.decode(cjson.encode(gs))
    -- JSON 只恢复声明为实体 map 的国家/省键，建筑状态字符串键原样保留。
    local factions, provinces = {}, {}
    for id, f in pairs(copy.factions) do factions[assert(tonumber(id))] = f end
    for id, p in pairs(copy.provinces) do provinces[assert(tonumber(id))] = p end
    copy.factions, copy.provinces = factions, provinces
    Buildings.ensure(copy)
    return copy
end

local function baseline()
    local gs = fixture()
    assert(gs.buildingState == nil)
    local before = total(gs)
    local e = Buildings.effects(gs, 1)
    for _, field in ipairs({ "gold", "food", "defense", "research", "upkeep" }) do close(e[field], 0) end
    close(Buildings.defenseMultiplier(gs, 1), 1)
    close(Buildings.researchBonus(gs, 1), 0)
    assert(gs.buildingState == nil, "纯查询创建了施工/账本")
    for _, season in ipairs({ 1, 2, 3, 4, "春", "夏", "秋", "冬" }) do
        local g, f = Economy.getProvinceIncome(gs.provinces[1], season)
        local actualG, actualF = Economy.getProvinceIncome(gs.provinces[1], season, gs)
        close(actualG, g, "无建筑改变原金收入")
        close(actualF, f, "无建筑改变原粮收入")
    end
    Buildings.processMonth(gs, stamp(1))
    close(total(gs), before)
    assert(not Buildings.get(gs, 1).queue, "空省自动产生施工")
    close(Buildings.get(gs, 1).reserve, Catalog.reserve)
    close(Buildings.get(gs, 1).maintenanceLimit, Catalog.maintenanceLimit)
    assert(Catalog.reserve == 100, "本批保留公款储备100")
    local f = gs.factions[1]
    assert(Tech.startTech(gs, f, "barter"))
    local cost, months = Techs.get("barter").cost, Techs.get("barter").months
    close(f.gold, 1000 - cost)
    gs.factions[2].alive = false
    Tech.monthlyTick(gs)
    assert(f.research.monthsLeft == months - Tech.MONTHS_PER_TICK, "无建筑改变原研究推进")
    close(f.research.fractionProgress, 0)
end

local function permissions()
    local cases = {
        { name = "无人物", actor = 404 },
        { name = "旁观", actor = false },
        { name = "普通官职/假isRuler", actor = 2 },
        { name = "foreign", actor = 3 },
        { name = "死者", actor = 1, change = function(gs, people) people[1].alive = false end },
        { name = "离任", actor = 1, change = function(gs) gs.factions[1].leaderId = 2 end },
        { name = "亡国", actor = 1, change = function(gs) gs.factions[1].alive = false end },
        { name = "foreign省", actor = 1, pid = 99 },
        { name = "occupied", actor = 1, change = function(gs) gs.provinces[1].occupiedBy = 2 end },
        { name = "battle", actor = 1, change = function(gs) gs.battles[1] = { fixture = true } end },
        { name = "废土", actor = 1, change = function(gs) gs.provinces[1].isWasteland = true end },
        { name = "无主", actor = 1, change = function(gs) gs.provinces[1].ownerId = nil end },
    }
    for _, case in ipairs(cases) do
        local gs, people = fixture()
        local pid = case.pid or 1
        put(gs, pid, "walls", 40)
        if case.change then case.change(gs, people) end
        local actor = case.actor or nil
        local amount = total(gs)
        assert(not Buildings.canManage(gs, actor, pid), case.name .. "取得管理权")
        assert(not Buildings.build(gs, actor, pid, "market"), case.name .. "可建设")
        assert(not Buildings.repair(gs, actor, pid, "walls"), case.name .. "可修复")
        assert(not Buildings.setMaintenance(gs, actor, pid, true), case.name .. "可授权维护")
        assert(not Buildings.get(gs, pid).queue and not Buildings.get(gs, pid).autoMaintain, case.name .. "拒绝仍改状态")
        close(total(gs), amount, case.name .. "拒绝仍扣钱")
    end
    local gs, people = fixture(6)
    assert(Buildings.canManage(gs, 1, 1), "真实国君无管理权")
    gs.playerCharacterId, gs.playerFactionId = 2, nil
    gs.viewFactionId = 1
    assert(Context.controlledFactionId(gs) == nil)
    assert(Buildings.batchBuild(gs, 2, "market").started == 0, "普通人批量取公款")
    assert(not Buildings.batchMaintenance(gs, 2, true), "普通人批量授权")
    people[1].alive = false
    assert(Buildings.batchBuild(gs, 1, "market").started == 0, "死者批量施工")
    -- 单省均拒绝时，批量维护亦必须报告拒绝，而非虚报成功。
    assert(not Buildings.batchMaintenance(gs, 1, true), "死者批量维护返回成功")
    local deadFaction = fixture(6)
    deadFaction.factions[1].alive = false
    assert(Buildings.batchBuild(deadFaction, 1, "market").started == 0, "亡国仍批量施工")
    assert(not Buildings.batchMaintenance(deadFaction, 1, true), "亡国批量维护返回成功")
end

local function batchBudget()
    for _, gold in ipairs({ 1000, 250, 100, 99 }) do
        local gs = fixture(10, gold)
        local before = total(gs)
        local def = Catalog.get("market")
        local expected = math.min(10, math.floor(math.min(300, math.max(0, gold - 100)) / def.cost))
        local stats = Buildings.batchBuild(gs, 1, "market")
        assert(stats.started == expected and stats.skipped == 10 - expected, "批量未按300/留100筛选")
        close(stats.cost, expected * def.cost)
        assert(stats.cost <= 300 and (gold < 100 or gs.factions[1].gold >= 100), "批量超预算或耗储备")
        close(gs.factions[1].gold, gold - stats.cost)
        close(ledger(gs, 1).construction, stats.cost)
        close(total(gs), before, "建设预付不守恒")
        for pid = 1, 10 do
            local q = Buildings.get(gs, pid).queue
            assert((q ~= nil) == (pid <= expected), "批量顺序或施工位不稳定")
            if q then assert(q.progress == 0 and q.cost == def.cost and q.payerId == 1) end
        end
    end
    local gs = fixture(8)
    gs.provinces[2].occupiedBy = 2
    gs.battles[3] = { fixture = true }
    put(gs, 4, "market")
    assert(Buildings.build(gs, 1, 5, "granary"))
    local before = total(gs)
    local stats = Buildings.batchBuild(gs, 1, "market")
    assert(stats.started == 4 and stats.skipped == 4, "批量未跳过占领/战斗/重复/忙碌")
    close(total(gs), before)
    local poor, people = fixture(1, 59)
    people[1].personal.gold = 10000
    assert(not Buildings.build(poor, 1, 1, "market"), "公款不足私库代付")
    close(people[1].personal.gold, 10000)
    assert(not Buildings.build(gs, 1, 1, "not-a-building"), "未知建筑获得施工位")
end

local function queuesAndJSON()
    local gs = fixture()
    local before = total(gs)
    assert(Buildings.build(gs, 1, 1, "market"))
    local state = Buildings.get(gs, 1)
    assert(not state.buildings.market and state.queue.progress == 0, "预付即免费建成")
    assert(not Buildings.build(gs, 1, 1, "granary"), "单省重复施工位")
    Buildings.processMonth(gs, stamp(1))
    assert(state.queue.progress == 0, "下单同月施工")
    assert(Buildings.processMonth(gs, stamp(1)).duplicate, "同月未幂等")
    Buildings.processMonth(gs, stamp(2))
    assert(state.queue.progress == 1 and not state.buildings.market, "跨月队列不持续")
    local copied = restored(gs)
    local copyState = Buildings.get(copied, 1)
    assert(copyState.queue.progress == 1 and copyState.queue.payerId == 1
        and copyState.queue.buildingId == "market", "JSON丢施工队列")
    local amount = total(copied)
    assert(Buildings.processMonth(copied, stamp(2)).duplicate, "JSON丢本月幂等标记")
    close(total(copied), amount)
    Buildings.processMonth(copied, stamp(3))
    assert(copyState.queue.progress == 2)
    Buildings.processMonth(copied, stamp(4))
    assert(not copyState.queue and copyState.buildings.market.condition == 100
        and copyState.buildings.market.active, "真实工期后未竣工")
    close(ledger(copied, 1).construction, Catalog.get("market").cost)
    close(ledger(copied, 1).upkeep, Catalog.get("market").upkeep, "完工月维护非一次实扣")
    close(total(copied), before, "持续施工/完工维护不守恒")
    assert(not Buildings.build(copied, 1, 1, "market"), "重复建筑")
    local cancelled = fixture()
    assert(Buildings.build(cancelled, 1, 1, "market"))
    Buildings.processMonth(cancelled, stamp(2))
    cancelled.provinces[1].occupiedBy = 2
    Buildings.processMonth(cancelled, stamp(3))
    assert(Buildings.get(cancelled, 1).queue.progress == 1, "敌占仍替原国施工")
    cancelled.provinces[1].occupiedBy = nil
    cancelled.battles[1] = { fixture = true }
    Buildings.processMonth(cancelled, stamp(4))
    assert(Buildings.get(cancelled, 1).queue.progress == 1, "战斗中仍施工")
    cancelled.battles[1] = nil
    cancelled.provinces[1].ownerId = 2
    local paid = Catalog.get("market").cost
    local refund = paid * 2 / 3
    local goldBefore = cancelled.factions[1].gold
    local stats = Buildings.processMonth(cancelled, stamp(5))
    assert(stats.cancelled == 1 and not Buildings.get(cancelled, 1).queue, "正式控制转让未取消")
    close(cancelled.factions[1].gold, goldBefore + refund, "未施工部分未退原付款账户")
    close(ledger(cancelled, 1).construction, paid - refund, "已施工款被全退")
    assert(not Buildings.get(cancelled, 1).buildings.market, "转让取消仍赠新主建筑")
    close(total(cancelled), before)
    assert(Buildings.processMonth(cancelled, stamp(5)).duplicate, "转让取消重复退款")
end

local function upkeepAndRepair()
    local gs = fixture(1, 20)
    local market, walls = put(gs, 1, "market"), put(gs, 1, "walls")
    local cost = Catalog.get("market").upkeep + Catalog.get("walls").upkeep
    local before = total(gs)
    local stats = Buildings.processMonth(gs, stamp(1))
    close(stats.upkeep, cost)
    close(gs.factions[1].gold, 20 - cost, "正常维护没实扣")
    close(ledger(gs, 1).upkeep, cost)
    local queriesGold = gs.factions[1].gold
    for _ = 1, 4 do
        Buildings.effects(gs, 1); Buildings.economicBonus(gs, gs.provinces[1]); Buildings.defenseMultiplier(gs, 1)
        Economy.getProvinceIncome(gs.provinces[1], "春", gs)
        Economy.getFactionSummary(gs, 1)
    end
    close(gs.factions[1].gold, queriesGold, "查询重复扣维护")
    assert(Buildings.processMonth(gs, stamp(1)).duplicate)
    close(total(gs), before)
    gs.factions[1].gold = 0.6
    local poorBefore = total(gs)
    Buildings.processMonth(gs, stamp(2))
    close(gs.factions[1].gold, 0.1)
    assert(market.active and walls.active == false and walls.condition == 99, "欠维护仍享城墙收益")
    close(Buildings.defenseMultiplier(gs, 1), 1)
    close(total(gs), poorBefore)
    Buildings.processMonth(gs, stamp(3))
    assert(gs.factions[1].gold >= 0 and not market.active and market.condition == 99, "没钱维护透支/没失修")
    close(Buildings.effects(gs, 1).gold, 0, "停用仍产金")
    local destroyed = fixture()
    local b = put(destroyed, 1, "market", 0, false)
    local initial = total(destroyed)
    assert(Buildings.repair(destroyed, 1, 1, "market"))
    local q = Buildings.get(destroyed, 1).queue
    assert(q.kind == "repair" and q.amount > 0 and q.cost > 0 and q.months >= 1)
    assert(not Buildings.repair(destroyed, 1, 1, "market"), "重复修复扣款")
    local duration = q.months
    for m = 2, duration + 1 do Buildings.processMonth(destroyed, stamp(m)) end
    assert(b.condition == 100 and b.active and not Buildings.get(destroyed, 1).queue, "修复后未恢复运转")
    close(Buildings.effects(destroyed, 1).gold, Catalog.get("market").gold)
    close(total(destroyed), initial)
    local transfer = fixture()
    put(transfer, 1, "walls", 0, false)
    local transferTotal = total(transfer)
    assert(Buildings.repair(transfer, 1, 1, "walls"))
    Buildings.processMonth(transfer, stamp(2))
    local queued = Buildings.get(transfer, 1).queue
    local paidCost, worked, months = queued.cost, queued.progress, queued.months
    local beforeGold = transfer.factions[1].gold
    transfer.provinces[1].ownerId = 2
    Buildings.processMonth(transfer, stamp(3))
    assert(not Buildings.get(transfer, 1).queue)
    close(transfer.factions[1].gold, beforeGold + paidCost * (months - worked) / months, "修复未施工款退款错误")
    close(total(transfer), transferTotal)
    -- 0.25维护不能被金额取整/明细过滤吞掉；查询只读，不第二次扣款。
    local quarter = fixture(1, 100)
    quarter.factions[2].alive = false
    put(quarter, 1, "granary")
    Buildings.processMonth(quarter, stamp(1))
    close(Buildings.maintenanceCost(quarter, 1), 0.25)
    local paidGold = quarter.factions[1].gold
    local summary, breakdown = Economy.getFactionSummary(quarter, 1), Economy.getBreakdown(quarter, 1)
    close(summary.buildingUpkeep, 0.25)
    close(summary.netGold, summary.income - summary.armyUpkeepGold - 0.25)
    close(breakdown.netGold, summary.netGold)
    local found = 0
    for _, item in ipairs(breakdown.expenseItems) do
        if item.label == "建筑维护" then found = found + 1; close(item.gold, 0.25) end
    end
    assert(found == 1, "0.25维护明细缺失/重复")
    close(quarter.factions[1].gold, paidGold, "维护明细查询再次扣款")
    Economy.processMonth(quarter)
    close(quarter.factions[1].gold, paidGold + summary.income, "真实Economy把已付0.25维护再扣一次")
end

local function automaticRepairs()
    local gs = fixture(10, 5000)
    for pid = 1, 10 do
        put(gs, pid, "walls", pid == 1 and 0 or 10, pid ~= 1)
        assert(Buildings.setMaintenance(gs, 1, pid, true))
        close(Buildings.get(gs, pid).reserve, Catalog.reserve, "测试不得绕过默认储备")
    end
    local initial = total(gs)
    local stats = Buildings.processMonth(gs, stamp(1))
    assert(stats.repairs > 0, "auto低condition因整修报价超10而永久不修")
    assert(stats.repairs <= 50, "全国自动修复超过50")
    local prepaid = 0
    for pid = 1, 10 do
        local state = Buildings.get(gs, pid)
        if state.queue then
            assert(state.queue.kind == "repair" and state.queue.cost > 0 and state.queue.cost <= state.maintenanceLimit,
                "自动部分修复超每省预算")
            assert(state.queue.amount > 0 and state.queue.amount <= 100 - state.buildings.walls.condition,
                "自动部分修复凭空完整度")
            prepaid = prepaid + state.queue.cost
        end
    end
    close(prepaid, stats.repairs)
    assert(Buildings.get(gs, 1).queue, "0完整度未能开始预算内部分修复")
    for m = 2, 40 do
        local result = Buildings.processMonth(gs, stamp(m))
        assert(result.repairs <= 50 and gs.factions[1].gold >= Catalog.reserve, "持续auto透支/全国超限")
        close(total(gs), initial, "自动修复和维护不守恒")
    end
    for pid = 1, 10 do
        local b = Buildings.get(gs, pid).buildings.walls
        assert(b.condition == 100 and b.active, "严重损坏不能经持续部分修复恢复")
    end
    local reserve = fixture(1, Catalog.reserve)
    put(reserve, 1, "walls", 0, false)
    assert(Buildings.setMaintenance(reserve, 1, 1, true))
    Buildings.processMonth(reserve, stamp(1))
    assert(not Buildings.get(reserve, 1).queue and reserve.factions[1].gold == Catalog.reserve, "auto动用储备")
    local fractional = fixture(1, 101.35)
    put(fractional, 1, "walls", 99)
    assert(Buildings.setMaintenance(fractional, 1, 1, true))
    Buildings.processMonth(fractional, stamp(1))
    close(fractional.factions[1].gold, 100.6, "0.6修复预算被ceil成1透支储备")
    assert(not Buildings.get(fractional, 1).queue, "不足1金整数修复预算仍开工")
    local transferred = fixture()
    put(transferred, 1, "walls", 10)
    assert(Buildings.setMaintenance(transferred, 1, 1, true))
    transferred.provinces[1].ownerId = 2
    Buildings.processMonth(transferred, stamp(1))
    assert(not Buildings.get(transferred, 1).autoMaintain and not Buildings.get(transferred, 1).queue,
        "正式转让遗留auto授权代新主开工")
    -- 每国所有正常维护先结，再可选修复；不能先花第一省修复预算再被后省费侵蚀100。
    for _, gold in ipairs({ 101, 105, 110 }) do
        local many = fixture(10, gold)
        for pid = 1, 10 do
            put(many, pid, "walls", 99)
            assert(Buildings.setMaintenance(many, 1, pid, true))
        end
        local amount = total(many)
        local result = Buildings.processMonth(many, stamp(1))
        local optional = math.max(0, gold - result.upkeep - Catalog.reserve)
        assert(result.repairs <= optional + 1e-6, "先修第一省导致后续正常维护侵蚀储备")
        close(many.factions[1].gold, gold - result.upkeep - result.repairs)
        if gold - result.upkeep >= Catalog.reserve then assert(many.factions[1].gold >= Catalog.reserve) end
        close(total(many), amount)
    end
    for _, blocked in ipairs({ "occupied", "battle" }) do
        local held = fixture()
        put(held, 1, "walls", 10)
        assert(Buildings.setMaintenance(held, 1, 1, true))
        if blocked == "occupied" then held.provinces[1].occupiedBy = 2 else held.battles[1] = { fixture = true } end
        Buildings.processMonth(held, stamp(1))
        assert(not Buildings.get(held, 1).queue, blocked .. "中auto施工")
        assert(Buildings.summary(held, 1):find("暂停原因", 1, true), "当前阻塞未显示暂停说明")
        local stateBefore = cjson.encode(held.buildingState)
        if blocked == "occupied" then held.provinces[1].occupiedBy = nil else held.battles[1] = nil end
        assert(not Buildings.summary(held, 1):find("暂停原因", 1, true), "解除占领/战斗后summary残留旧暂停")
        assert(cjson.encode(held.buildingState) == stateBefore, "summary查询改变旧暂停/施工状态")
    end
end

local function research()
    local gs = fixture(7)
    for pid = 1, 7 do put(gs, pid, "school") end
    put(gs, 99, "school")
    close(Buildings.researchBonus(gs, 1), Catalog.researchCap)
    gs.provinces[2].occupiedBy = 2
    gs.provinces[3].isWasteland = true
    Buildings.get(gs, 4).buildings.school.active = false
    close(Buildings.researchBonus(gs, 1), 0.4, "科研未按实控/废土/停用筛选")
    close(Buildings.researchBonus(gs, 2), 0.2, "占领科研没有转实控方")
    local slow, fast = fixture(1), fixture(1)
    put(fast, 1, "school")
    slow.factions[2].alive, fast.factions[2].alive = false, false
    -- 真实研究启动/前置/扣款；fixture已完成前置，不绕过Tech推进。
    local id = "wuzhu"
    local previous = Tech.prereqOf(Techs.get(id))
    while previous do
        slow.factions[1].techs[previous.id], fast.factions[1].techs[previous.id] = true, true
        previous = Tech.prereqOf(previous)
    end
    assert(Tech.startTech(slow, slow.factions[1], id) and Tech.startTech(fast, fast.factions[1], id))
    local months = Techs.get(id).months
    for tick = 1, months do
        Tech.monthlyTick(slow); Tech.monthlyTick(fast)
        if tick == 10 then
            assert(slow.factions[1].research and slow.factions[1].research.monthsLeft == months - 10,
                "真实无建筑推进不等于10月")
            assert(not fast.factions[1].research and Tech.isDone(fast.factions[1], id),
                "真实学舍未比无建筑提前完成11月科技")
        end
        for _, world in ipairs({ slow, fast }) do
            local r = world.factions[1].research
            if r then assert(r.monthsLeft == math.floor(r.monthsLeft) and r.fractionProgress >= 0 and r.fractionProgress < 1,
                "真实Tech将monthsLeft写成小数") end
        end
    end
    assert(Tech.isDone(slow.factions[1], id) and Tech.isDone(fast.factions[1], id))
    -- 0.1连续十月应累计成额外整数月（避免浮点0.999999抹掉加速）。
    fast.factions[1].research = { id = "wuzhu", monthsLeft = 20, total = 20, fractionProgress = 0 }
    for _ = 1, 10 do Tech.monthlyTick(fast) end
    assert(fast.factions[1].research.monthsLeft == 9, "10%研究连加十月没有实际多推进一月")
    close(fast.factions[1].research.fractionProgress, 0)
    local cap = fixture(7)
    for pid = 1, 7 do put(cap, pid, "school") end
    cap.factions[2].alive = false
    cap.factions[1].research = { id = "wuzhu", monthsLeft = 20, total = 20, fractionProgress = 0 }
    Tech.monthlyTick(cap)
    assert(cap.factions[1].research.monthsLeft == 19)
    local copy = restored(cap)
    Tech.monthlyTick(copy)
    assert(copy.factions[1].research.monthsLeft == 17, "cap/JSON fractional未在真实Tech转为整数月")
    close(copy.factions[1].research.fractionProgress, 0)
end

local function economicMonth()
    local Monthly = require("systems.MonthlyTick")
    local Policy = require("systems.PolicySystem")
    local Diplomacy = require("systems.DiplomacySystem")
    local AI = require("ai.AIManager")
    local gs, people = fixture()
    gs.factions[2].alive = false
    table.remove(gs.factions[1].characters, 2)
    people[1].personal.gold = 0
    put(gs, 1, "market"); put(gs, 1, "irrigation")
    gs.getPlayerFaction = function() return gs.factions[1] end
    -- 走真实MonthlyTick和真实系统，只有无关的整局胜负判定是空回调。
    Monthly.setDeps({ GameState = gs, TimeSystem = Time, EconomySystem = Economy, DiplomacySystem = Diplomacy,
        AIManager = AI, PolicySystem = Policy, checkGameOver = function() end })
    local calls, order = 0, {}
    local rawEconomy, rawBuildings = Economy.processMonth, Buildings.processMonth
    Economy.processMonth = function(world)
        calls = calls + 1; order[#order + 1] = "economy"
        return rawEconomy(world)
    end
    Buildings.processMonth = function(world, t)
        order[#order + 1] = "buildings"
        return rawBuildings(world, t)
    end
    local ok, err = pcall(function()
        local beforeGold, beforeFood = gs.factions[1].gold, gs.factions[1].food
        local upkeep = Catalog.get("market").upkeep + Catalog.get("irrigation").upkeep
        -- 保留真实君主/政策/管道倍率，期望值来自原省产出 + 一份建筑增量。
        local baseGold, baseFood = Economy.getProvinceIncome(gs.provinces[1], "春")
        local ctx = { gameState = gs, faction = gs.factions[1] }
        local incomeGold = Modifiers.applyFloat(baseGold + Catalog.get("market").gold, "faction", "goldIncome", ctx)
        local _, extraFood = Economy.getProvinceIncome({ baseGold = 0, baseFood = Catalog.get("irrigation").food,
            terrain = gs.provinces[1].terrain }, "春")
        local incomeFood = Modifiers.applyFloat(baseFood + extraFood, "faction", "foodIncome", ctx)
        Time.onNamed("month", "building.validation", Monthly.onNewMonth)
        Time.restore({ year = -770, month = 1, day = 30, hour = 23, speedIndex = 1, paused = false })
        Time.update(1)
        assert(calls == 1 and order[1] == "buildings" and order[2] == "economy", "真实月监听重复经济或维护顺序错")
        close(gs.factions[1].gold, beforeGold - upkeep + incomeGold, "真实经济非单份建筑收益/维护")
        close(gs.factions[1].food, beforeFood + incomeFood, "真实经济粮食增量重复或未套季节地形")
        close(ledger(gs, 1).upkeep, upkeep)
        close(Buildings.maintenanceCost(gs, 1), upkeep, "当前月维护纯查询未读真实实付")
        local summary, breakdown = Economy.getFactionSummary(gs, 1), Economy.getBreakdown(gs, 1)
        close(summary.buildingUpkeep, upkeep)
        close(summary.netGold, incomeGold - upkeep, "收支净额遗漏或重复建筑维护")
        close(breakdown.buildingUpkeep, upkeep)
        close(breakdown.totalUpkeepGold, upkeep)
        close(breakdown.netGold, summary.netGold, "收支摘要和明细不同账")
        local gold, food = gs.factions[1].gold, gs.factions[1].food
        for _ = 1, 3 do Economy.getFactionSummary(gs, 1); Economy.getBreakdown(gs, 1) end
        close(gs.factions[1].gold, gold); close(gs.factions[1].food, food)
        assert(rawBuildings(gs, stamp(2)).duplicate, "已月结再次维护重复收费")
        close(gs.factions[1].gold, gold)
    end)
    Economy.processMonth, Buildings.processMonth = rawEconomy, rawBuildings
    Time.init()
    assert(ok, err)
end

local function battleFixture(condition, attSize, defSize, attMorale, defMorale)
    local gs = fixture(2)
    gs.provinces[2].ownerId = 2
    gs.provinces[1].neighbors, gs.provinces[2].neighbors, gs.provinces[99].neighbors = { 2 }, { 1, 99 }, { 2 }
    gs.factions[1].provinces, gs.factions[2].provinces = { 1 }, { 2, 99 }
    gs.factions[1].armySize, gs.factions[2].armySize = attSize, defSize
    gs.relations = { [1] = { [2] = { atWar = true } }, [2] = { [1] = { atWar = true } } }
    gs.battles[2] = { att = { factionId = 1, size = attSize, morale = attMorale, unitMix = { light_inf = 1 } },
        def = { factionId = 2, size = defSize, morale = defMorale, unitMix = { light_inf = 1 } }, accHours = 0, progress = 0 }
    if condition ~= false then put(gs, 2, "walls", condition) end
    return gs
end
local function realBattles()
    local rawRound, rawDamage = Rules.resolveRound, Buildings.damage
    local traces, damageCalls = {}, {}
    Rules.resolveRound = function(att, def, atkPower, defPower, config)
        local result = rawRound(att, def, atkPower, defPower, config)
        traces[#traces + 1] = { atk = atkPower, def = defPower, result = result }
        return result
    end
    Buildings.damage = function(gs, pid, amount, reason)
        damageCalls[#damageCalls + 1] = { gs = gs, pid = pid, amount = amount, reason = reason }
        return rawDamage(gs, pid, amount, reason)
    end
    local hooks = {}
    local hookId = Hooks.on("battle_end", function(p) hooks[#hooks + 1] = p end)
    local ok, err = pcall(function()
        -- 第一真实轮只观察计算；本省完整/半损墙倍率是局部，不给攻方或邻省共享。
        local plain, full, half = battleFixture(false, 1000, 1000, 100, 100),
            battleFixture(100, 1000, 1000, 100, 100), battleFixture(50, 1000, 1000, 100, 100)
        put(plain, 1, "walls"); put(plain, 99, "walls")
        Military.processBattles(plain, 24); Military.processBattles(full, 24); Military.processBattles(half, 24)
        assert(#traces == 3 and #damageCalls == 0, "首轮未结束战斗先损坏")
        close(traces[2].def / traces[1].def, 1 + Catalog.get("walls").defense, "真实Military未读local墙倍率")
        close(traces[3].def / traces[1].def, 1 + Catalog.get("walls").defense * 0.5)
        close(traces[2].atk, traces[1].atk, "墙错误增加攻方/全国战力")
        assert(traces[2].result.defLoss <= traces[1].result.defLoss, "墙未实际减少守方伤亡")
        local cases = {
            { name = "att", a = 1000, d = 50, am = 100, dm = 21, condition = 100, damage = 1, outcome = "att" },
            { name = "def", a = 50, d = 1000, am = 21, dm = 100, condition = 100, damage = 1, outcome = "def" },
            { name = "draw", a = 1000, d = 1000, am = 21, dm = 21, condition = 0, damage = 1, outcome = "draw" },
            { name = "empty攻", a = 0, d = 1000, am = 100, dm = 100, condition = 100, damage = 0, reason = "empty" },
            { name = "empty守", a = 1000, d = 0, am = 100, dm = 100, condition = 100, damage = 0, reason = "empty" },
            { name = "no_power", a = 1000, d = 1000, am = 0, dm = 0, condition = 100, damage = 0, reason = "no_power" },
        }
        for _, case in ipairs(cases) do
            local gs = battleFixture(case.condition, case.a, case.d, case.am, case.dm)
            put(gs, 2, "market", 100)
            local initialCalls, initialHooks, initialTrace = #damageCalls, #hooks, #traces
            Military.processBattles(gs, 24 * 24)
            assert(not gs.battles[2], case.name .. "真实战斗没结束")
            assert(#hooks == initialHooks + 1, case.name .. "未走真实战后hook")
            assert(#damageCalls == initialCalls + case.damage, case.name .. "战损调用次数错")
            local result = traces[#traces].result
            assert(#traces > initialTrace and result.outcome, case.name .. "未走真实resolveRound")
            if case.outcome then assert(result.outcome == case.outcome, case.name .. "受控战斗未产生预期结果") end
            if case.reason then assert(result.reason == case.reason, case.name .. "未走指定无交战路径") end
            if case.name == "draw" then assert(hooks[#hooks].draw, "平局未走finishDraw") end
            if case.damage == 1 then
                local call = damageCalls[#damageCalls]
                assert(call.gs == gs and call.pid == 2 and call.reason ~= "empty" and call.reason ~= "no_power")
                close(Buildings.get(gs, 2).buildings.market.condition, 100 - call.amount, "真实战斗结束未损坏实体")
            else close(Buildings.get(gs, 2).buildings.market.condition, 100, "无真实交战仍破坏建筑") end
            local condition = Buildings.get(gs, 2).buildings.market.condition
            Military.processBattles(gs, 24 * 24)
            assert(#damageCalls == initialCalls + case.damage, case.name .. "结束后重复damage")
            close(Buildings.get(gs, 2).buildings.market.condition, condition)
        end
    end)
    Rules.resolveRound, Buildings.damage = rawRound, rawDamage
    Hooks.off(hookId)
    assert(ok, err)
end

local function run()
    local groups = {
        { "无建筑原效果", baseline }, { "权限/死者/普通/foreign/occupied/battle", permissions },
        { "预算守恒/批量300留100", batchBudget }, { "持续队列/同月幂等/JSON/转让退款", queuesAndJSON },
        { "维护实扣/停用失修/修复恢复", upkeepAndRepair }, { "auto低完整度渐进/每省10全国50储备", automaticRepairs },
        { "科研cap/真实Tech整数推进/JSON", research }, { "真实经济月监听一次", economicMonth },
        { "真实Military局部墙/结束damage一次/draw/排empty-no_power", realBattles },
    }
    local failures = 0
    for _, group in ipairs(groups) do
        Time.init()
        local ok, err = pcall(group[2])
        if ok then print("[BuildingValidation] PASS " .. group[1])
        else failures = failures + 1; print("[BuildingValidation] FAIL " .. group[1] .. "：" .. tostring(err)) end
    end
    assert(failures == 0, string.format("%d/%d groups failed; exit0不是通过", failures, #groups))
    print("[BuildingValidation] ALL PASS：9组真实断言，未覆盖玩家存档/未写日志或产物")
end
function Start()
    local ok, err = pcall(run)
    if not ok then print("[BuildingValidation] FAIL SUMMARY：" .. tostring(err)) end
    engine:Exit()
end
