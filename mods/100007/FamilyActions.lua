-- 所有普通人物共用行动事务。查询不扣钱；托管工资与生活消费分别记账。
local Family = require("systems.FamilySystem")
local Config = require("data.FamilyConfig")
local MonthWork = require("core.MonthWork")
local Actions = {}

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function validMoney(amount)
    return type(amount) == "number" and amount == amount and amount > 0 and amount < math.huge
end

---@param gs table
---@param id number
---@return table|nil, string|nil
local function actor(gs, id)
    local c = Family.live(gs, id)
    if not c then return nil, "人物不存在或已亡故" end
    Family.register(gs, c)
    return c, nil
end

local function relationship(gs, fromId, toId)
    local key = Family.key(fromId) .. ":" .. Family.key(toId)
    local s = gs.familyState
    s.relations[key] = s.relations[key] or { affection = 0, care = 0 }
    return s.relations[key]
end

local function together(gs, aId, bId)
    local a, reason = actor(gs, aId)
    if not a then return nil, nil, reason end
    local b = Family.live(gs, bId)
    if not b or b.id == a.id then return nil, nil, "须选择另一位存活人物" end
    Family.register(gs, b)
    if not a.personal.provinceId or a.personal.provinceId ~= b.personal.provinceId then return nil, nil, "人物不在同一地点；旅行尚未开放" end
    if a.training_ or b.training_ then return nil, nil, "人物外出历练中，无法当面互动" end
    return a, b, nil
end

---@param gs table
---@param aId number
---@param bId number
---@param t? table
function Actions.care(gs, aId, bId, t)
    local a, b, reason = together(gs, aId, bId)
    if not a then return false, reason end
    local r = relationship(gs, b.id, a.id)
    local now = Family.month(t)
    if r.lastCare == now then return false, "本月已关怀此人" end
    r.lastCare = now
    r.care = math.min(Config.careCap, (r.care or 0) + Config.careBonus)
    b.personal.stress = clamp(b.personal.stress - 2, 0, 100)
    Family.record(gs, a, "关怀 " .. b.name .. "：日常好感累计上限12", t)
    Family.record(gs, b, a.name .. "前来关怀，压力-2", t)
    return true, "关怀完成"
end

---@param gs table
---@param aId number
---@param bId number
---@param amount number
---@param t? table
function Actions.support(gs, aId, bId, amount, t)
    local a, b, reason = together(gs, aId, bId)
    if not a then return false, reason end
    if not validMoney(amount) then return false, "资助金额须为有限正数" end
    if a.personal.gold < amount then return false, "个人钱财不足；不能动用国库" end
    a.personal.gold = a.personal.gold - amount
    b.personal.gold = b.personal.gold + amount
    local r = relationship(gs, b.id, a.id)
    if r.lastSupport ~= Family.month(t) then
        r.lastSupport = Family.month(t)
        r.affection = clamp((r.affection or 0) + Config.supportBonus, -100, 100)
    end
    Family.record(gs, a, string.format("资助%s %.2f金（同额转账）", b.name, amount), t)
    Family.record(gs, b, string.format("收到%s资助 %.2f金", a.name, amount), t)
    return true, "资助已转账；同对象每月只计一次好感"
end

---@param gs table
---@param aId number
---@param kind string
---@param amount number
---@param t? table
function Actions.deposit(gs, aId, kind, amount, t)
    local a, reason = actor(gs, aId)
    if not a then return false, reason end
    local account = kind == "household" and Family.household(gs, a) or kind == "house" and Family.house(gs, a) or nil
    if not account or not validMoney(amount) then return false, "账户或金额无效" end
    if a.personal.gold < amount then return false, "个人钱财不足" end
    a.personal.gold = a.personal.gold - amount
    account.gold = account.gold + amount
    Family.record(gs, a, string.format("自愿存入%s %.2f金", kind == "house" and "宗族公款" or "家庭共同金", amount), t)
    return true, "已存入，不复制个人资产"
end

---@param gs table
---@param aId number
---@param t? table
function Actions.requestSupport(gs, aId, t)
    local a, reason = actor(gs, aId)
    if not a then return false, reason end
    local h = Family.house(gs, a)
    local home = Family.household(gs, a)
    local now = Family.month(t)
    local quarter = math.floor((now - 1) / 3)
    if a.personal.lastRequestQuarter == quarter then return false, "本季度已求助" end
    a.personal.lastRequestQuarter = quarter
    if not h or not home then return false, "没有可求助家庭" end
    -- 🔴 2026-11-18：原来这里 `Family.people(gs)` —— **遍历全世界所有人物**只为算
    --   一个宗族的储备。生活水平跌破 50 的人一多，单月就会出现 50ms 级的不可让出
    --   单元（实测 person.decision 51.4ms、人物AI 77ms）。
    --   改用宗族索引：Family.houseMembers 一次建好，同月内复用。
    local reserve = 0
    for _, c in ipairs(Family.houseMembers(gs, h.id)) do
        if c.houseId == h.id then reserve = reserve + ((c.age or 0) >= 18 and Config.adultCost or Config.childCost) * Config.reserveMonths end
    end
    local available = math.max(0, h.gold - reserve)
    local amount = math.min(Family.cost(gs, home), available * 0.2)
    if amount <= 0 then
        Family.record(gs, a, "求助未获款：宗族公款不足三个月生活储备", t)
        return false, "宗族可支配公款不足，不透支、不强拿族人钱包"
    end
    h.gold = h.gold - amount
    a.personal.gold = a.personal.gold + amount
    Family.record(gs, a, string.format("宗族求助获 %.2f金（保留储备，每季度一次）", amount), t)
    return true, "宗族资助已转账"
end

---@param gs table
---@param c table
---@return table|nil
function Actions.workProgram(gs, c)
    if not gs.familyState or not c.personal or not c.factionId or not c.personal.provinceId then return nil end
    return gs.familyState.programs[Family.key(c.factionId) .. ":" .. Family.key(c.personal.provinceId)]
end

---@param gs table
---@param rulerId number
---@param amount number
---@param t? table
function Actions.authorizeWork(gs, rulerId, amount, t)
    local ruler, reason = actor(gs, rulerId)
    if not ruler then return false, reason end
    local f = gs.factions[ruler.factionId]
    if not f or not require("core.PlayerContext").isGovernor(gs, ruler, f.id) then return false, "只有真实成年国政代理可授权公共劳务预算" end
    if not ruler.personal.provinceId or not gs.provinces[ruler.personal.provinceId] then return false, "没有有效所在地" end
    local province = gs.provinces[ruler.personal.provinceId]
    if (province.occupiedBy or province.ownerId) ~= f.id then return false, "所在地不受本国控制，不能设公共雇佣" end
    if not validMoney(amount) or (f.gold or 0) < amount then return false, "国库预算不足或金额无效" end
    local key = Family.key(f.id) .. ":" .. Family.key(ruler.personal.provinceId)
    local s = gs.familyState
    s.programs[key] = s.programs[key] or { factionId = f.id, provinceId = ruler.personal.provinceId, balance = 0 }
    f.gold = f.gold - amount
    s.programs[key].balance = s.programs[key].balance + amount
    Family.record(gs, ruler, string.format("授权本地公共劳务 %.2f金：国库→预算账户，非新增收入", amount), t)
    print(string.format("[PersonBudget] 国家%s授权 %.2f金，托管余额 %.2f", Family.key(f.id), amount, s.programs[key].balance))
    return true, "预算已同额转入；工资只扣预算，不再扣国库"
end

local function householdReserve(gs, home)
    local reserve = home and home.gold or 0
    for _, id in ipairs(home and home.members or {}) do
        local c = Family.live(gs, id)
        if c and (c.age or 0) >= Config.adultAge then reserve = reserve + c.personal.gold end
    end
    return reserve
end

local function busy(gs, c)
    local task = c.personal.taskId and gs.familyState.tasks[c.personal.taskId]
    return c.training_ or (task and task.status == "active")
end

local function laborEligible(gs, c)
    if (c.age or 0) < Config.adultAge then return false, "未满18岁不能从事普通劳务" end
    if c.isRuler or (c.posts and next(c.posts)) then return false, "已有国政/官职任务，普通劳务不能占用同一人的时间" end
    if busy(gs, c) then return false, "已有持续任务或外出历练" end
    return true, nil
end

local function createTask(gs, c, kind, months, t)
    local s = gs.familyState
    local id = "task:" .. Family.key(s.nextTaskId)
    s.nextTaskId = s.nextTaskId + 1
    local task = { id = id, kind = kind, months = months, progress = 0, status = "active", workerId = c.id, lastMonth = Family.month(t) }
    s.tasks[id] = task
    c.personal.taskId = id
    return task
end

---@param gs table
---@param c table
---@return boolean
function Actions.hasWork(gs, c)
    if not laborEligible(gs, c) then return false end
    local program = Actions.workProgram(gs, c)
    local p = c.personal.provinceId and gs.provinces[c.personal.provinceId]
    return program ~= nil and p ~= nil and (p.occupiedBy or p.ownerId) == c.factionId and program.balance >= Config.wage * Config.contractMonths
end

---@param gs table
---@param id number
---@param t? table
function Actions.startWork(gs, id, t)
    local c, reason = actor(gs, id)
    if not c then return false, reason end
    local ok, err = laborEligible(gs, c)
    if not ok then return false, err end
    if not Actions.hasWork(gs, c) then return false, "同地雇主未提供足额三月工资预算（需4.5金），不能凭空发薪" end
    local program = Actions.workProgram(gs, c)
    local task = createTask(gs, c, "work", Config.contractMonths, t)
    task.wage, task.remaining = Config.wage, Config.wage * Config.contractMonths
    task.programKey = Family.key(c.factionId) .. ":" .. Family.key(c.personal.provinceId)
    task.provinceId, task.factionId = c.personal.provinceId, c.factionId
    program.balance = program.balance - task.remaining
    Family.record(gs, c, "接受三月本地劳务：每月1.5金，4.5金工资已托管", t)
    return true, "已接受雇佣，下月完成劳动才结算工资"
end

---@param gs table
---@param id number
---@param t? table
function Actions.startStudy(gs, id, t)
    local c, reason = actor(gs, id)
    if not c then return false, reason end
    if busy(gs, c) then return false, "已有持续任务" end
    local home = Family.household(gs, c)
    local reserve = householdReserve(gs, home)
    if reserve < Family.cost(gs, home) * Config.reserveMonths then return false, "须留足三月必要生活费才能选择长期自学" end
    if c.isRuler or (c.posts and next(c.posts)) then return false, "本版长期自学须先协调当前职位时间；未展开职业任务排程" end
    createTask(gs, c, "study", Config.learningMonths, t)
    Family.record(gs, c, "开始24个月自学：积累熟练度，完成才提升学识1点", t)
    return true, "已开始自学"
end

---@param gs table
---@param id number
---@param t? table
function Actions.startRest(gs, id, t)
    local c, reason = actor(gs, id)
    if not c then return false, reason end
    if busy(gs, c) then return false, "已有持续任务，不能同时休养" end
    createTask(gs, c, "rest", 1, t)
    Family.record(gs, c, "安排一个月休养（不产生工资）", t)
    return true, "已安排休养"
end

---@param gs table
---@param aId number
---@param bId number
---@param t? table
function Actions.mediate(gs, aId, bId, t)
    local a, b, reason = together(gs, aId, bId)
    if not a then return false, reason end
    if a.houseId ~= b.houseId then return false, "本版只处理同宗内部调解" end
    if busy(gs, a) then return false, "已有任务，无法主持持续调解" end
    local r = relationship(gs, b.id, a.id)
    if r.lastMediation and Family.month(t) - r.lastMediation < 3 then return false, "同对象调解间隔须三个月" end
    r.lastMediation = Family.month(t)
    local task = createTask(gs, a, "mediate", 3, t)
    task.targetId = b.id
    Family.record(gs, a, "开始三月调解 " .. b.name .. "：严重仇恨不会一次清零", t)
    return true, "已开始调解"
end

---@param gs table
---@param c table
---@return table|nil
function Actions.proposal(gs, c)
    return gs.familyState and gs.familyState.proposals[Family.key(c.id)] or nil
end

---@param gs table
---@param aId number
---@param bId number
---@param t? table
function Actions.proposeMarriage(gs, aId, bId, t)
    local a, b, reason = together(gs, aId, bId)
    if not a then return false, reason end
    local ok, err = Family.canMarry(gs, a, b)
    if not ok then return false, err end
    if Actions.proposal(gs, b) or Actions.proposal(gs, a) or a.pendingMarriageId or b.pendingMarriageId then return false, "已有待答复婚配提议" end
    local now = Family.month(t)
    if a.personal.lastMarriageProposal and now - a.personal.lastMarriageProposal < 3 then return false, "提议婚配后须等待三个月再提议" end
    a.personal.lastMarriageProposal = now
    gs.familyState.proposals[Family.key(b.id)] = { fromId = a.id, toId = b.id, month = now }
    a.pendingMarriageId = b.id
    Family.record(gs, a, "向" .. b.name .. "提议婚配，等待对方自主答复", t)
    Family.record(gs, b, a.name .. "提议婚配，可同意或拒绝", t)
    return true, "已提出，尚未结婚"
end

---@param gs table
---@param targetId number
---@param accept boolean
---@param t? table
function Actions.respondMarriage(gs, targetId, accept, t)
    local b, reason = actor(gs, targetId)
    if not b then return false, reason end
    local p = Actions.proposal(gs, b)
    if not p then return false, "没有待答复提议" end
    local a = Family.live(gs, p.fromId)
    gs.familyState.proposals[Family.key(b.id)] = nil
    if a then a.pendingMarriageId = nil end
    if not accept then Family.record(gs, b, "拒绝婚配提议", t); return true, "已拒绝" end
    if Family.month(t) - p.month > 3 then return false, "提议已过期" end
    local ok, err = Family.canMarry(gs, a, b)
    if not ok then return false, err end
    a.spouseId, b.spouseId = b.id, a.id
    a.familyHomeDerived, b.familyHomeDerived = false, false
    local homeA, homeB = Family.household(gs, a), Family.household(gs, b)
    if homeA.id ~= homeB.id then
        -- 家庭合并只搬共同金，个人钱包仍各自拥有；宗族身份不随结婚改姓。
        homeA.gold = homeA.gold + homeB.gold
        homeB.gold = 0
        for _, id in ipairs(homeB.members) do
            local member = Family.live(gs, id)
            if member then member.householdId = homeA.id; homeA.members[#homeA.members + 1] = id end
        end
        homeB.members = {}
    end
    Family.record(gs, a, "双方同意，与" .. b.name .. "成立家庭", t)
    Family.record(gs, b, "双方同意，与" .. a.name .. "成立家庭", t)
    return true, "婚配成立，个人钱财未合并"
end

local function refund(gs, task, t)
    if (task.remaining or 0) <= 0 then return true end
    local ok = require("systems.ProfessionSystem").refund(gs,
        { kind = "program", programKey = task.programKey }, task.remaining, task.id .. ":cancel", t)
    if ok then task.remaining = 0 end
    return ok
end

-- 内部也供死亡取消使用：只认task真实worker，余额回原program而不是个人遗产。
---@param gs table
---@param actorId number
---@param taskId string
---@param t? table
---@param why? string
---@return boolean, string
function Actions.cancelTask(gs, actorId, taskId, t, why)
    local task = gs.familyState and gs.familyState.tasks[taskId]
    if not task or task.workerId ~= actorId or task.professionTask or task.status ~= "active" then
        return false, "没有该人物的普通active任务"
    end
    task.status, task.endedMonth, task.endReason = "cancelled", Family.month(t), why or "本人停止任务"
    refund(gs, task, t)
    local c = Family.find(gs, actorId)
    if c and c.personal and c.personal.taskId == task.id then c.personal.taskId = nil end
    if c then Family.record(gs, c, task.endReason .. "；剩余工资退原雇主托管，不成为个人遗产", t) end
    return true, "普通任务已停止，余额退原付款预算"
end

---@param gs table
---@param t table
---@return table
function Actions.settle(gs, t)
    Family.ensure(gs, t)
    local s, now = gs.familyState, Family.month(t)
    if s.lastSettlement == now then return { wages = 0, consumed = 0, duplicate = true } end
    s.lastSettlement = now
    local Prof = require("systems.ProfessionSystem")
    local occupation = Prof.settle(gs, t)
    local stats = { wages = occupation.wages or 0, consumed = 0, completed = occupation.completed or 0,
        professions = occupation, tradeIncome = occupation.tradeIncome or 0, grainConsumed = 0 }
    local tasks = {}
    for _, task in pairs(s.tasks) do tasks[#tasks + 1] = task end
    -- 已赚劳动工资先到账，再判断学习的生活危机；JSON哈希迭代次序不影响家庭资格。
    table.sort(tasks, function(a, b)
        local ap, bp = a.kind == "work" and 0 or 1, b.kind == "work" and 0 or 1
        return ap == bp and a.id < b.id or ap < bp
    end)
    for _, task in ipairs(tasks) do
        if not task.professionTask and task.status == "cancelled" then refund(gs, task, t) end
        if not task.professionTask and task.status == "active" and (task.lastMonth or now) < now then
            task.lastMonth = now
            local c = Family.live(gs, task.workerId)
            local location = task.provinceId and gs.provinces[task.provinceId]
            local home = c and Family.household(gs, c)
            local studyCrisis = c and task.kind == "study" and home and householdReserve(gs, home) < Family.cost(gs, home)
            local unavailable = not c or c.training_ or c.personal.taskId ~= task.id or studyCrisis or (task.kind == "study" and (c.isRuler or (c.posts and next(c.posts)))) or (task.kind == "work" and (c.isRuler or (c.posts and next(c.posts)) or c.factionId ~= task.factionId or c.personal.provinceId ~= task.provinceId or not location or (location.occupiedBy or location.ownerId) ~= task.factionId))
            if unavailable then
                Actions.cancelTask(gs, task.workerId, task.id, t, "原任务因资格/地点或主任务变化取消")
            else
                task.progress = task.progress + 1
                if task.kind == "work" then
                    local paid = math.min(task.wage, task.remaining)
                    task.remaining = task.remaining - paid
                    c.personal.gold = c.personal.gold + paid
                    stats.wages = stats.wages + paid
                    c.personal.stress = clamp(c.personal.stress + 1, 0, 100)
                    Family.record(gs, c, string.format("完成本月劳务，托管工资到账 %.2f金（%d/%d月）", paid, task.progress, task.months), t)
                elseif task.kind == "rest" then
                    c.personal.stress = clamp(c.personal.stress - 8, 0, 100)
                    Family.record(gs, c, "完成休养，压力-8", t)
                elseif task.kind == "study" then
                    c.personal.practice = c.personal.practice + 1
                    if task.progress >= task.months then
                        c.learning = math.min(10, (c.learning or 3) + 1)
                        Family.record(gs, c, "完成24个月自学，学识+1（上限10）", t)
                    end
                elseif task.kind == "mediate" then
                    local b = Family.live(gs, task.targetId)
                    if b and b.personal.provinceId == c.personal.provinceId then
                        local r = relationship(gs, b.id, c.id)
                        r.affection = clamp((r.affection or 0) + 2, -100, 100)
                        b.personal.stress = clamp(b.personal.stress - 1, 0, 100)
                    end
                end
                if task.progress >= task.months then
                    task.status = "complete"
                    if c.personal.taskId == task.id then c.personal.taskId = nil end
                    stats.completed = stats.completed + 1
                end
            end
        end
        MonthWork.checkpoint("person.task-settle")
    end
    -- 家庭月度必需支出：共同金→成人自愿承担家庭责任的钱包；消费进入明确地方结算账。
    for id, home in pairs(s.households) do
        if home.lastMonth ~= now then
            home.lastMonth = now
            local originalDue = Family.cost(gs, home)
            local grainValue = 0
            for _, mid in ipairs(home.members or {}) do
                local c = Family.live(gs, mid)
                if c then grainValue = grainValue + Prof.consumeMeal(gs, c, t) end
            end
            local due = math.max(0, originalDue - grainValue)
            stats.grainConsumed = stats.grainConsumed + grainValue
            local paid = math.min(home.gold, due)
            home.gold = home.gold - paid
            local remaining = due - paid
            for _, mid in ipairs(home.members) do
                local c = Family.live(gs, mid)
                if c and (c.age or 0) >= Config.adultAge and remaining > 0 then
                    local part = math.min(c.personal.gold, remaining)
                    c.personal.gold = c.personal.gold - part
                    paid, remaining = paid + part, remaining - part
                end
            end
            home.lastExpense, home.lastShortfall = paid, remaining
            stats.consumed = stats.consumed + paid
            local key = Family.key(now) .. ":" .. id
            local resident = home.members[1] and Family.live(gs, home.members[1])
            s.consumption[key] = { householdId = id, provinceId = resident and resident.personal.provinceId,
                month = now, amount = paid, shortfall = remaining, grainLivingValue = grainValue, originalDue = originalDue }
            for _, mid in ipairs(home.members) do
                local c = Family.live(gs, mid)
                if c then
                    c.personal.living = due > 0 and math.floor(paid / due * 100) or 100
                    if remaining > 0 then c.personal.stress = clamp(c.personal.stress + 4, 0, 100) end
                end
            end
        end
        MonthWork.checkpoint("person.household-settle")
    end
    return stats
end

-- =========================================================================
-- 模组开关（2026-11-15）：人物动作**归属「人物与官制」**（模组 100007）
--
--   跟 Features.on("people")。关掉后没有"照顾/资助/存钱/请求接济/做工/
--   求学/休养/做媒/提亲/订婚"这些人物行为，月结也不结算家计。
--   ⚠️ 之前没有空代理 → 关掉人物后这里照常跑真实代码（只是数据为空）。
-- =========================================================================

---@return boolean
function Actions.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "people")
    if not okOn then return true end
    return on == true
end

local function makeDisabled()
    local proxy = {}
    for k, v in pairs(Actions) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 判定/查询：明确 false / 空
    proxy.hasWork = function() return false end
    proxy.proposal = function() return nil end
    proxy.workProgram = function() return nil end

    -- 动作：全部失败（调用方判 ok）
    local function refuse() return false, "人物模块未启用" end
    proxy.care = refuse
    proxy.support = refuse
    proxy.deposit = refuse
    proxy.requestSupport = refuse
    proxy.authorizeWork = refuse
    proxy.startWork = refuse
    proxy.startStudy = refuse
    proxy.startRest = refuse
    proxy.mediate = refuse
    proxy.proposeMarriage = refuse
    proxy.respondMarriage = refuse
    proxy.cancelTask = refuse

    -- 月结：不结算家计，返回空统计（形状与真 settle 一致）
    proxy.settle = function()
        return { wages = 0, consumed = 0, completed = 0, duplicate = true,
                 professions = nil, tradeIncome = 0, grainConsumed = 0 }
    end

    return proxy
end

if not Actions.isEnabled() then
    print("[FamilyActions] 人物模组未启用 → 空代理模式（无人物动作、不结算家计）")
    return makeDisabled()
end

return Actions
