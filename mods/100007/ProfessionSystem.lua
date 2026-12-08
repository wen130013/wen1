-- 持续职业事务。职务标签不赠属性/权限；一人一个主task，课程与金粮均真实守恒。
-- 参考FreeCol v1.2.0的持续mission/师生互锁原则，自写Lua，不移植GPL源码。
local Family = require("systems.FamilySystem")
local Rules = require("data.Professions")
local Living = require("data.FamilyConfig")
local Finance = require("systems.LocalFinance")
-- 2026-11-16：建筑已拆成独立模组 100009 —— 不能顶层 require（模组可能不存在）。
--   改成懒加载；建筑模块不在时返回 nil，调用方按"没有建筑"退化。
local Buildings_
local function Buildings()
    if Buildings_ == nil then
        local ok, mod = pcall(require, "systems.BuildingSystem")
        Buildings_ = (ok and type(mod) == "table" and mod.isEnabled and mod.isEnabled()) and mod or false
    end
    return Buildings_ or nil
end
local Catalog = require("data.Buildings")
local Context = require("core.PlayerContext")
local MonthWork = require("core.MonthWork")
-- 任务循环里逐条调用；EconomySystem/MilitarySystem 都反向依赖本模块，只能惰性解析。
local modCache_ = {}
local function lazyModule(name)
    local m = modCache_[name]
    if m then return m end
    local m2 = require(name)
    modCache_[name] = m2
    return m2
end
local Prof = {}

local function finite(v) return type(v) == "number" and v == v and v > -math.huge and v < math.huge end
local function amount(v) return finite(v) and math.max(0, v) or 0 end
local function entity(v)
    local n = tonumber(type(v) == "table" and v.id or v)
    return n and finite(n) and n > 0 and n == math.floor(n) and n or nil
end
local function key(v) return Family.key(v) end
local function national(fid) return "national:" .. key(fid) end
local function month(t) return Family.month(t) end
local function state(gs)
    return gs.familyState and gs.familyState.professions
end

---@param gs table
---@return table
function Prof.ensure(gs)
    if not gs.familyState then Family.ensure(gs) end
    local f = gs.familyState
    f.tasks, f.nextTaskId = f.tasks or {}, f.nextTaskId or 1
    f.professions = f.professions or {}
    local s = f.professions
    s.version = 1
    for _, name in ipairs({ "courses", "offers", "duties", "audits", "refunds", "transactions", "consumption", "commandReceipts" }) do
        s[name] = s[name] or {}
    end
    s.nextCourseId = s.nextCourseId or 1
    return s
end

local function live(gs, id)
    return Family.live(gs, entity(id))
end
local function person(gs, id)
    local c = live(gs, id)
    if c then Family.register(gs, c) end
    return c
end
local function ruler(gs, c)
    local f = c and gs.factions and gs.factions[c.factionId]
    return c and not c.training_ and f and Context.isGovernor(gs, c, f.id) and f or nil
end
local function official(c) return c and c.posts and next(c.posts) ~= nil and not c.training_ end
local function location(gs, c, pid)
    local p = pid and gs.provinces and gs.provinces[pid]
    local f = c and gs.factions and gs.factions[c.factionId]
    return c and c.alive ~= false and f and f.alive ~= false and p and not p.isOcean and not p.isWasteland
        and p.ownerId == f.id and (p.occupiedBy or p.ownerId) == f.id
        and c.personal and c.personal.provinceId == pid and p or nil
end
local function idle(gs, c) return c and not c.training_ and not Family.task(gs, c) end
local function scholar(c)
    return c and c.personal and c.personal.profession == "scholar" and (c.learning or 0) >= Rules.scholarLearning
        and (c.age or 0) >= Rules.teacherAge and not c.training_
end
local function commander(gs, c, pid)
    local f = c and gs.factions and gs.factions[c.factionId]
    return f and f.provinceCommanders and f.provinceCommanders[pid] == c.id and location(gs, c, pid) ~= nil
        and not c.training_ and (c.age or 0) >= Living.adultAge
end
local function record(gs, c, text, t)
    if c then Family.record(gs, c, "职业：" .. text, t) end
end
local function householdReserve(gs, c)
    local home = Family.household(gs, c)
    if not home then return amount(c.personal.gold), Living.adultCost end
    local reserve = amount(home.gold)
    for _, id in ipairs(home.members or {}) do
        local member = live(gs, id)
        if member and (member.age or 0) >= Living.adultAge then reserve = reserve + amount(member.personal.gold) end
    end
    return reserve, Family.cost(gs, home)
end
local function makeTask(gs, c, kind, spec, t)
    Prof.ensure(gs)
    local f = gs.familyState
    local id = "task:" .. key(f.nextTaskId)
    f.nextTaskId = f.nextTaskId + 1
    local task = { id = id, kind = kind, professionTask = true, workerId = c.id, actorId = c.id,
        factionId = c.factionId, provinceId = spec.provinceId or c.personal.provinceId,
        accountId = spec.accountId, targetProvinceId = spec.targetProvinceId,
        months = Rules.months, progress = 0, status = "active", lastMonth = month(t), startedMonth = month(t),
        expiresMonth = month(t) + Rules.months }
    f.tasks[id] = task
    c.personal.taskId = id
    return task
end
local function finishTask(gs, task, status, t, why)
    task.status, task.endedMonth, task.endReason = status, month(t), why
    local c = Family.find(gs, task.workerId)
    if c and c.personal and c.personal.taskId == task.id then c.personal.taskId = nil end
    if c then record(gs, c, why, t) end
end

---@param kind string
---@return string
function Prof.taskName(kind) return Rules.taskNames[kind] or tostring(kind) end

---@param gs table
---@param actorId number
---@return string[]
function Prof.roles(gs, actorId)
    local c = live(gs, actorId)
    if not c then return {} end
    local out = {}
    if ruler(gs, c) then out[#out + 1] = "国君" end
    if official(c) then out[#out + 1] = "中央官员" end
    local fs = gs.localFinanceState
    for _, ap in pairs(fs and fs.appointments or {}) do
        if ap.active ~= false and ap.actorId == c.id and location(gs, c, ap.provinceId) then
            out[#out + 1] = "县令"; break
        end
    end
    local f = gs.factions[c.factionId]
    for pid in pairs(f and f.provinceCommanders or {}) do
        if commander(gs, c, pid) then out[#out + 1] = "将军"; break end
    end
    local p = c.personal or {}
    if scholar(c) then
        out[#out + 1] = (c.learning or 0) >= Rules.masterLearning and (p.teachingMonths or 0) >= Rules.masterTeachingMonths and "大儒" or "儒生"
    elseif p.profession == "merchant" then out[#out + 1] = "商人"
    else out[#out + 1] = "普通人" end
    return out
end

---@param gs table
---@param actorId number
---@param role string
---@return boolean, string
function Prof.choose(gs, actorId, role)
    Prof.ensure(gs)
    local c = person(gs, actorId)
    if not c then return false, "人物不存在或已亡故" end
    if role == "common" then role = "ordinary" end
    if not Rules.roles[role] then return false, "职业须为普通人、儒生或商人" end
    if not idle(gs, c) then return false, "已有主任务或历练；先停止当前任务" end
    if (c.age or 0) < Living.adultAge then return false, "成年后方可自主选择职业" end
    if role == "scholar" and (c.learning or 0) < Rules.scholarLearning then return false, "儒生须学识至少5，不因识字自动取得身份" end
    c.personal.profession = role
    local offer = state(gs).offers[key(c.id)]
    if offer and role ~= "scholar" then offer.active = false end
    record(gs, c, "本人选择" .. Rules.roles[role] .. "，职务兼任不复制月时间", nil)
    return true, "已选择" .. Rules.roles[role]
end

-- 退款永远回真实原付款源。失败保留原托管；已付receipt使重复取消/迟退款幂等。
---@param gs table
---@param payerSpec table
---@param value number
---@param receiptKey string
---@param t? table
---@return boolean, number
function Prof.refund(gs, payerSpec, value, receiptKey, t)
    local s = Prof.ensure(gs)
    if not finite(value) or value < 0 or type(receiptKey) ~= "string" or type(payerSpec) ~= "table" then return false, 0 end
    if s.refunds[receiptKey] and s.refunds[receiptKey].status == "paid" then return true, 0 end
    local paid = false
    local payerId = entity(payerSpec.payerId or payerSpec.actorId)
    if payerSpec.kind == "personal" then
        local deceased = gs.familyState.deceased and payerId and gs.familyState.deceased[key(payerId)]
        local c = payerId and (live(gs, payerId) or deceased)
        if c and c.personal and finite(c.personal.gold) and finite(c.personal.gold + value) then
            c.personal.gold = c.personal.gold + value
            paid = true
        end
    elseif payerSpec.kind == "public" then
        paid = Finance.credit(gs, payerSpec.accountId, value, "职业未付工资退原公库")
    elseif payerSpec.kind == "program" then
        local program = gs.familyState.programs and gs.familyState.programs[payerSpec.programKey]
        if program and finite(program.balance) and finite(program.balance + value) then program.balance = program.balance + value; paid = true end
    end
    if not paid then return false, 0 end
    s.refunds[receiptKey] = { payerId = payerSpec.kind == "personal" and payerId or nil,
        payerKind = payerSpec.kind, accountId = payerSpec.accountId, programKey = payerSpec.programKey,
        amount = value, status = "paid", month = month(t) }
    return true, value
end

local function dutyId(actorId, pid) return "duty:" .. key(actorId) .. ":" .. key(pid) end
local function validDuty(gs, duty, t)
    if not duty or duty.active == false or month(t) > (duty.expiresMonth or -math.huge) then return false end
    local c, authority = live(gs, duty.actorId), live(gs, duty.authorityId)
    local f = ruler(gs, authority)
    local p = gs.provinces and gs.provinces[duty.provinceId]
    return c and c.alive ~= false and (c.age or 0) >= Living.adultAge and official(c) and f
        and c.factionId == duty.factionId and f.id == duty.factionId and p and not p.isWasteland and not p.isOcean
        and p.ownerId == duty.factionId and (p.occupiedBy or p.ownerId) == duty.factionId and true or false
end

---@param gs table
---@param authorityId number
---@param actorId number
---@param pid number
---@return boolean, string, table|nil
function Prof.authorizeDuty(gs, authorityId, actorId, pid)
    local s = Prof.ensure(gs)
    local authority, c = person(gs, authorityId), person(gs, actorId)
    local f = ruler(gs, authority)
    pid = entity(pid)
    local p = pid and gs.provinces[pid]
    if not f then return false, "只有真实在位国君可授权财政巡查", nil end
    if not c or c.factionId ~= f.id or (c.age or 0) < Living.adultAge or not official(c) then return false, "须成年同国有中央官职且未历练的人物", nil end
    if not p or p.ownerId ~= f.id or (p.occupiedBy or p.ownerId) ~= f.id or p.isWasteland or p.isOcean then return false, "须本国正式拥有且实际控制的省", nil end
    local now = month()
    local id = dutyId(c.id, pid)
    local previous = s.duties[id]
    local current = Family.task(gs, c)
    if current and current.kind == "inspect" and current.authorizationId == id then return false, "该巡查已在执行，不刷新任期", previous end
    local duty = { id = id, actorId = c.id, authorityId = authority.id, provinceId = pid, factionId = f.id,
        active = true, createdMonth = now, expiresMonth = now + Rules.months + Rules.auditMonths,
        generation = previous and (previous.generation or 1) + 1 or 1 }
    s.duties[id] = duty
    -- 巡查授权影响该省收入加成 → 只失效这一省。
    require("systems.EconomySystem").dropProvince(gs, pid)
    record(gs, authority, "授权" .. (c.name or key(c.id)) .. "三月巡查" .. (p.name or key(pid)) .. "；本人接受才预留6金工资", nil)
    return true, "已授权三月巡查；不代官员接受，不立即扣款", duty
end

-- 高频经济查询纯读单省map；不ensure、不造账户、不扫描全省，不叠加第二份收益。
---@param gs table
---@param pid number|table
---@param t? table
---@return number
function Prof.auditBonus(gs, pid, t)
    pid = entity(pid)
    local s = state(gs)
    local audit = pid and s and s.audits and s.audits[key(pid)]
    -- 绝大多数省份没有巡查记录；先短路，避免每次都算当前月序。
    if not audit then return 0 end
    if month(t) >= (audit.expiresMonth or -math.huge) then return 0 end
    local duty = s.duties and s.duties[audit.authorizationId]
    if not validDuty(gs, duty, t) or duty.generation ~= audit.authorizationGeneration then return 0 end
    if audit.actorId ~= duty.actorId or audit.provinceId ~= pid then return 0 end
    return math.min(Rules.auditBonus, amount(audit.bonus))
end

local function teacherCourse(gs, teacherId)
    local c = live(gs, teacherId)
    local task = c and Family.task(gs, c)
    local s = state(gs)
    local course = task and task.kind == "teach" and s and s.courses[task.courseId]
    return course and course.status == "active" and course or nil
end
local function offered(gs, teacher, pid)
    local s = state(gs)
    local offer = s and s.offers[key(teacher.id)]
    return offer and offer.active and offer.provinceId == pid and offer.factionId == teacher.factionId
        and scholar(teacher) and location(gs, teacher, pid) and (idle(gs, teacher) or teacherCourse(gs, teacher.id)) and true or false
end
local function countStudents(course)
    local n = 0
    for _, student in pairs(course and course.students or {}) do if student.status == "active" then n = n + 1 end end
    return n
end
local function studentEligibility(gs, actor, spec)
    local student = live(gs, spec.studentId or actor.id)
    local teacher = live(gs, spec.teacherId)
    if not student or not teacher or student.id == teacher.id then return false, "须选择另一位存活先生", nil end
    local pid = student.personal and student.personal.provinceId
    if (student.age or 0) < Rules.studentAge then return false, "学生须至少6岁", nil end
    if not scholar(teacher) or (teacher.learning or 0) <= (student.learning or 0) or (student.learning or 0) >= Rules.learningCap then return false, "先生须成年儒生且学识至少5并高于学生", nil end
    if teacher.factionId ~= student.factionId or actor.factionId ~= student.factionId
        or not location(gs, student, pid) or not location(gs, teacher, pid) or not location(gs, actor, pid) then return false, "师生与付款人须同国同省且本国实控", nil end
    if student.id ~= actor.id then
        if (student.age or 0) >= Living.adultAge or (student.parentId ~= actor.id and student.motherId ~= actor.id) or (actor.age or 0) < Living.adultAge then return false, "仅成年亲生父母可替同地未成年明确报名", nil end
    elseif (student.age or 0) < Living.adultAge then return false, "未成年报名须由同地亲生父母实际同意付款", nil end
    if entity(spec.payerId or actor.id) ~= actor.id then return false, "只能扣明确发起本人的私库，不能代扣别人", nil end
    if not idle(gs, student) or actor.training_ then return false, "学生已有主任务或付款人外出历练", nil end
    if not offered(gs, teacher, pid) then return false, "先生须先主动发布有效授业邀请；不自动替玩家教师接任务", nil end
    local course = teacherCourse(gs, teacher.id)
    local existing = course and course.students[key(student.id)]
    if existing and amount(existing.remaining) > 0 then return false, "原课程仍有未退托管，请先完成原付款源退款", nil end
    if countStudents(course) >= Rules.students then return false, "先生最多同时教授3位学生", nil end
    local reserve, cost = householdReserve(gs, actor)
    if amount(actor.personal.gold) < Rules.tuition or reserve - Rules.tuition < cost * Living.reserveMonths then return false, "付款人私库须足额6金，且全家留足三月生活费", nil end
    return true, "可报名", { student = student, teacher = teacher, payer = actor, course = course, provinceId = pid }
end
local function safeRallyPath(gs, c, fromId, toId)
    if fromId == toId then return nil end
    local p = gs.provinces and gs.provinces[toId]
    if not p or p.ownerId ~= c.factionId or (p.occupiedBy or p.ownerId) ~= c.factionId or p.isOcean or p.isWasteland or (gs.battles and gs.battles[toId]) then return nil end
    local path = require("systems.MilitarySystem").findPath(gs, fromId, toId, c.factionId)
    for _, pid in ipairs(path or {}) do
        local province = gs.provinces[pid]
        if not province or province.ownerId ~= c.factionId or (province.occupiedBy or province.ownerId) ~= c.factionId or (gs.battles and gs.battles[pid]) then return nil end
    end
    return path
end

---@param gs table
---@param actorId number
---@param kind string
---@param spec? table
---@return boolean, string
function Prof.canStart(gs, actorId, kind, spec)
    spec = spec or {}
    local c = live(gs, actorId)
    if not c or not c.personal then return false, "人物不存在或已亡故" end
    if spec.provinceId ~= nil and not entity(spec.provinceId) then return false, "省份ID无效" end
    local pid = entity(spec.provinceId) or c.personal.provinceId
    if kind == "teach" and spec.offerOnly and spec.withdraw then return true, "可撤本人邀请；不取消已有课程" end
    if kind == "student" then local ok, why = studentEligibility(gs, c, spec); return ok, why end
    if not idle(gs, c) then return false, "已有一个主任务或正在历练，兼任不复制时间" end
    if (c.age or 0) < Living.adultAge and not (kind == "budget" and ruler(gs, c)) then return false, "此项活动须成年人物" end
    if kind == "teach" then
        if not spec.offerOnly then return false, "先发布授业邀请，学生或真实父母明确付款报名才开课" end
        if not scholar(c) or not location(gs, c, pid) then return false, "须成年儒生、学识至少5且本省本国实控" end
        return true, "可发布本人授业邀请"
    elseif kind == "govern" then
        if not location(gs, c, pid) then return false, "治理人须本人在授权辖区且实控" end
        local ok, why, a = Finance.authorize(gs, c.id, pid, spec.accountId)
        if not ok then return false, why or "地方公库授权失效" end
        if a.kind ~= "local" then return false, "地方治理必须明确地方公库，不能全国取款" end
        if amount(a.gold) < Rules.publicReserve + Rules.wage * Rules.months then return false, "地方公库须留100金并足额预留三月6金工资" end
        return true, "可接受三月治理"
    elseif kind == "inspect" then
        local s = state(gs)
        local id = spec.authorizationId or dutyId(c.id, pid)
        local duty = s and s.duties[id]
        if not validDuty(gs, duty) or duty.actorId ~= c.id or duty.provinceId ~= pid then return false, "没有该省有效国君巡查授权" end
        if duty.taskId then return false, "本次三月巡查授权已经接受，重新执行须国君再次授权" end
        if not location(gs, c, pid) or (gs.battles and gs.battles[pid]) then return false, "巡查人须在该本国安全辖区；不瞬间跨省履职" end
        local a = Finance.resolve(gs, national(c.factionId))
        if not a or amount(a.gold) < Rules.publicReserve + Rules.wage * Rules.months then return false, "国库须留100金并预留6金巡查工资" end
        return true, "可接受已授权三月巡查"
    elseif kind == "trade" then
        if c.personal.profession ~= "merchant" or not location(gs, c, pid) then return false, "须本人选择商人且在本国实际控制省" end
        local f = gs.factions[c.factionId]
        if not ruler(gs, Context.actualGovernor(gs, f.id)) then return false, "国家无存活在位国君，不能无主售粮" end
        if amount(f.food) <= Rules.foodReserve then return false, "国家须保留100粮，不能免费供货" end
        local reserve, cost = householdReserve(gs, c)
        if amount(c.personal.gold) < Rules.buyPrice or reserve < cost * Living.reserveMonths + Rules.buyPrice then return false, "私库须有真实资本且全家留三月必要生活费" end
        return true, "可本地真实经营"
    elseif kind == "guard" or kind == "rally" then
        if not commander(gs, c, pid) or (gs.battles and gs.battles[pid]) then return false, "须存活同国实控、本人同省的真实驻省统帅且未接战" end
        if kind == "rally" then
            if not safeRallyPath(gs, c, pid, entity(spec.targetProvinceId)) then return false, "须另一己方安全省及全程己方安全路径" end
            if math.floor(amount(gs.provinces[pid].garrison) * Rules.rallyRatio) < 1 then return false, "没有可真实抽调的驻军" end
        end
        return true, "可接受有限驻省军令任务"
    elseif kind == "budget" then
        local f = ruler(gs, c)
        if not f then return false, "只有真实在位国君可安排国政预算" end
        local a = Finance.resolve(gs, spec.accountId or national(f.id))
        if not a or a.kind ~= "national" or a.factionId ~= f.id then return false, "国政预算只用本人真实国库" end
        if spec.provinceId then
            local target = gs.provinces[pid]
            local payment = target and Finance.payment(gs, pid)
            if not target or target.ownerId ~= f.id or (target.occupiedBy or target.ownerId) ~= f.id or not payment or payment.kind ~= "local" then return false, "拨款对象须现存且本国实控的地方公库，不自动设县" end
        end
        if amount(a.gold) <= Rules.publicReserve then return false, "国库无100金储备以外预算" end
        return true, "可接受有限国政预算目标"
    end
    return false, "未知职业任务"
end

---@param gs table
---@param actorId number
---@param kind string
---@param spec? table
---@param t? table
---@return boolean, string
function Prof.start(gs, actorId, kind, spec, t)
    local s = Prof.ensure(gs)
    spec = spec or {}
    local c = person(gs, actorId)
    local ok, why = Prof.canStart(gs, actorId, kind, spec)
    if not ok then return false, why end
    if kind == "teach" and spec.offerOnly then
        local offer = s.offers[key(c.id)]
        if spec.withdraw then
            if offer then offer.active, offer.endedMonth = false, month(t) end
            record(gs, c, "本人撤回授业邀请；已有课程仍需另行停止主任务", t)
            return true, "已撤回本人授业邀请"
        end
        s.offers[key(c.id)] = { actorId = c.id, factionId = c.factionId, provinceId = entity(spec.provinceId) or c.personal.provinceId,
            active = true, month = month(t) }
        record(gs, c, "主动发布授业邀请：不占主任务、不计教学月份；每生本人或父母明确付款后开课", t)
        return true, "已发布邀请，尚未开课或扣学生钱"
    end
    if kind == "student" then
        local valid, reason, data = studentEligibility(gs, c, spec)
        if not valid then return false, reason end
        local course = data.course
        if not course then
            local id = "course:" .. key(s.nextCourseId)
            s.nextCourseId = s.nextCourseId + 1
            local teacherTask = makeTask(gs, data.teacher, "teach", { provinceId = data.provinceId }, t)
            teacherTask.months, teacherTask.courseId = Rules.courseMonths, id
            course = { id = id, teacherId = data.teacher.id, teacherTaskId = teacherTask.id, provinceId = data.provinceId,
                factionId = data.teacher.factionId, students = {}, status = "active", lastMonth = month(t), progress = 0 }
            s.courses[id] = course
        end
        -- 唯一学生托管余额存course.students；师/生task不各存一份钱。
        c.personal.gold = c.personal.gold - Rules.tuition
        local task = makeTask(gs, data.student, "student", { provinceId = data.provinceId }, t)
        task.actorId, task.courseId, task.teacherId, task.months = c.id, course.id, data.teacher.id, Rules.courseMonths
        course.students[key(data.student.id)] = { studentId = data.student.id, taskId = task.id,
            payer = { kind = "personal", payerId = c.id }, remaining = Rules.tuition, progress = 0,
            status = "active", lastMonth = month(t), startedMonth = month(t) }
        local teacherTask = gs.familyState.tasks[course.teacherTaskId]
        teacherTask.months = math.max(teacherTask.months, teacherTask.progress + Rules.courseMonths)
        record(gs, data.student, "接受" .. (data.teacher.name or key(data.teacher.id)) .. "六个月授业，真实原付款人预付6金", t)
        record(gs, c, "本人私库6金转入" .. (data.student.name or key(data.student.id)) .. "课程托管，每有效月1金转先生", t)
        return true, "学生与先生主任务已建立；付款人不额外占一个月任务"
    end
    local normalized = { provinceId = entity(spec.provinceId) or c.personal.provinceId,
        accountId = spec.accountId, targetProvinceId = entity(spec.targetProvinceId) }
    if kind == "govern" or kind == "inspect" then
        local payer, authorizationId, generation
        if kind == "govern" then
            local _, _, a = Finance.authorize(gs, c.id, normalized.provinceId, spec.accountId)
            payer = a
            local ap = Finance.appointment(gs, normalized.provinceId)
            authorizationId = ap and ap.id
        else
            authorizationId = spec.authorizationId or dutyId(c.id, normalized.provinceId)
            local duty = s.duties[authorizationId]
            generation = duty.generation
            payer = Finance.resolve(gs, national(c.factionId))
        end
        local total = Rules.wage * Rules.months
        if not payer or not Finance.debit(gs, payer.id, total, "三月" .. Prof.taskName(kind) .. "工资托管") then return false, "原公库工资预留失败" end
        normalized.accountId = payer.id
        local task = makeTask(gs, c, kind, normalized, t)
        task.remaining, task.wage = total, Rules.wage
        task.payer = { kind = "public", accountId = payer.id }
        task.authorizationId, task.authorizationGeneration = authorizationId, generation
        if kind == "inspect" then s.duties[authorizationId].taskId = task.id end
        record(gs, c, "接受三月" .. Prof.taskName(kind) .. "；6金由真实公库托管，下月履职才付2金", t)
        return true, "已接受三月履职，工资真实预留"
    end
    if kind == "budget" then normalized.accountId = spec.accountId or national(c.factionId) end
    local task = makeTask(gs, c, kind, normalized, t)
    if kind == "trade" then c.personal.goods = c.personal.goods or {}; c.personal.goods.grain = amount(c.personal.goods.grain) end
    record(gs, c, "开始三月" .. Prof.taskName(task.kind) .. "；每月仅一份本人时间，资源另按真实行动支付", t)
    return true, "已开始" .. Prof.taskName(kind)
end

local function refundTask(gs, task, t)
    if amount(task.remaining) == 0 then return true end
    local paid = Prof.refund(gs, task.payer, task.remaining, task.id .. ":cancel", t)
    if paid then task.remaining = 0 end
    return paid
end
local function refundStudent(gs, course, enrollment, t)
    if amount(enrollment.remaining) == 0 then return true end
    local paid = Prof.refund(gs, enrollment.payer, enrollment.remaining, course.id .. ":" .. key(enrollment.studentId) .. ":" .. enrollment.taskId .. ":cancel", t)
    if paid then enrollment.remaining = 0 end
    return paid
end
local function closeEmptyCourse(gs, course, t)
    if countStudents(course) > 0 or course.status ~= "active" then return end
    course.status, course.endedMonth = "complete", month(t)
    local task = gs.familyState.tasks[course.teacherTaskId]
    if task and task.status == "active" then finishTask(gs, task, "complete", t, "本期学生已结课或退出，授业主任务结束") end
end
local function cancelStudent(gs, course, enrollment, t, why)
    enrollment.status, enrollment.endedMonth = "cancelled", month(t)
    refundStudent(gs, course, enrollment, t)
    local task = gs.familyState.tasks[enrollment.taskId]
    if task and task.status == "active" then finishTask(gs, task, "cancelled", t, why .. "；余费退原付款人") end
    closeEmptyCourse(gs, course, t)
end
local function cancelTask(gs, task, t, why)
    if task.kind == "teach" then
        local course = state(gs).courses[task.courseId]
        if course then
            -- 先标结束，避免逐个学生退出把教师误记作完成。
            course.status, course.endedMonth = "cancelled", month(t)
            for _, enrollment in pairs(course.students) do
                if enrollment.status == "active" then cancelStudent(gs, course, enrollment, t, why) end
            end
        end
    elseif task.kind == "student" then
        local course = state(gs).courses[task.courseId]
        local enrollment = course and course.students[key(task.workerId)]
        if enrollment and enrollment.taskId == task.id then cancelStudent(gs, course, enrollment, t, why) end
    end
    refundTask(gs, task, t)
    if task.status == "active" then finishTask(gs, task, "cancelled", t, why) end
end

---@param gs table
---@param actorId number
---@param t? table
---@return boolean, string
function Prof.cancel(gs, actorId, t)
    Prof.ensure(gs)
    local c = person(gs, actorId)
    local task = c and Family.task(gs, c)
    if not c or not task or task.workerId ~= c.id then return false, "没有本人正在执行的主任务" end
    if task.professionTask then cancelTask(gs, task, t, "本人停止" .. Prof.taskName(task.kind))
    else return require("systems.FamilyActions").cancelTask(gs, c.id, task.id, t, "本人停止原任务") end
    return true, "已停止本人任务，未付托管退真实原付款人"
end

---@param gs table
---@param actorId number
---@param t? table
---@param why? string
---@return boolean, string
function Prof.cancelPerson(gs, actorId, t, why)
    local s = Prof.ensure(gs)
    actorId = entity(actorId)
    if not actorId then return false, "人物ID无效" end
    why = why or "死亡或资格失效取消主任务"
    local changed = false
    -- 包括孤立旧task，只按真实worker归属处理，不读取remaining作为遗产。
    for _, task in pairs(gs.familyState.tasks) do
        if task.workerId == actorId and task.status == "active" then
            if task.professionTask then cancelTask(gs, task, t, why)
            else lazyModule("systems.FamilyActions").cancelTask(gs, actorId, task.id, t, why) end
            changed = true
        end
    end
    for _, course in pairs(s.courses) do
        for _, enrollment in pairs(course.students) do
            if enrollment.status == "active" and enrollment.payer.payerId == actorId then cancelStudent(gs, course, enrollment, t, why); changed = true end
        end
    end
    local offer = s.offers[key(actorId)]
    if offer then offer.active = false end
    for _, duty in pairs(s.duties) do
        if duty.actorId == actorId or duty.authorityId == actorId then duty.active = false end
    end
    return changed, changed and "已取消本人任务并退原付款源" or "无本人active任务"
end

---@param gs table
---@param fid number
---@param pid number
---@return boolean
function Prof.isReservedProvince(gs, fid, pid)
    local f = gs.factions and gs.factions[fid]
    local cid = f and f.provinceCommanders and f.provinceCommanders[pid]
    local c = cid and live(gs, cid)
    if not c or not commander(gs, c, pid) or (gs.battles and gs.battles[pid]) then return false end
    local s = state(gs)
    local receipt = s and s.commandReceipts and s.commandReceipts[key(fid) .. ":" .. key(pid)]
    if receipt and receipt.month == month() and receipt.actorId == cid
        and receipt.factionId == fid and receipt.provinceId == pid then return true end
    local task = Family.task(gs, c)
    if not task or not task.professionTask or (task.kind ~= "guard" and task.kind ~= "rally")
        or task.provinceId ~= pid or task.factionId ~= fid then return false end
    if task.kind == "rally" and not safeRallyPath(gs, c, pid, task.targetProvinceId) then return false end
    if month() > (task.expiresMonth or math.huge) then return false end
    return true
end

local function buildingPoint(gs, c, task, t)
    local Buildings = Buildings()
    if not Buildings then return false, "建筑模组未启用" end
    local pid, accountId = task.provinceId, task.accountId
    local b = Buildings.get(gs, pid)
    if b.queue then return true, "核验真实在建工程进度，不另复制施工" end
    local payer = Finance.resolve(gs, accountId)
    if not payer then return false, "原公库失效" end
    local available = math.max(0, amount(payer.gold) - Rules.publicReserve)
    for _, def in ipairs(Catalog.list) do
        local existing = b.buildings[def.id]
        if existing and existing.condition < 100 then
            local cost = math.ceil(def.cost * (100 - existing.condition) / 200)
            if cost <= available then
                local ok, why = Buildings.repair(gs, c.id, pid, def.id, accountId)
                if ok then return true, "真实公库付" .. cost .. "金修复" .. def.name end
                return false, why
            end
        end
    end
    -- 每期一个真实动作；启动既有有限自动维护不是复制维护/收益。
    if next(b.buildings) and not b.autoMaintain then
        local ok, why = Buildings.setMaintenance(gs, c.id, pid, true, accountId)
        return ok, ok and "授权本省既有有限自动维护，正常费仍由建筑月结唯一支付" or why
    end
    for _, def in ipairs(Catalog.list) do
        if not b.buildings[def.id] and def.cost <= available then
            local ok, why = Buildings.build(gs, c.id, pid, def.id, accountId)
            return ok, ok and "真实公库付" .. def.cost .. "金建设" .. def.name or why
        end
    end
    return true, "完成辖区预算/维护巡核，储备外不足建设资金，不免费建设"
end
local function buyGrain(gs, c, task, now, t, stats)
    local s = state(gs)
    local receipt = task.id .. ":buy:" .. key(now)
    if s.transactions[receipt] then return end
    local f = gs.factions[c.factionId]
    if not f or not ruler(gs, Context.actualGovernor(gs, f.id)) then return end
    local goods = c.personal.goods
    local reserve, livingCost = householdReserve(gs, c)
    local capital = math.min(amount(c.personal.gold), math.max(0, reserve - livingCost * Living.reserveMonths))
    local quantity = math.floor(math.min(Rules.buyLimit, math.max(0, amount(f.food) - Rules.foodReserve), capital / Rules.buyPrice))
    if quantity <= 0 then return end
    local cost = quantity * Rules.buyPrice
    if c.personal.gold < cost then return end
    if not Finance.credit(gs, national(f.id), cost, "商人真实购买国家粮食") then return end
    c.personal.gold, f.food = c.personal.gold - cost, f.food - quantity
    goods.grain = amount(goods.grain) + quantity
    s.transactions[receipt] = { kind = "purchase", actorId = c.id, factionId = f.id, provinceId = task.provinceId,
        month = now, amount = cost, grain = quantity, accountId = national(f.id) }
    stats.purchases = stats.purchases + quantity
    record(gs, c, string.format("私库%.2f金买国家%d粮，国库同额入账，国家保留100粮", cost, quantity), t)
end
local function sellGrain(gs, c, task, bucket, now, t, stats)
    local s = state(gs)
    for _, buyer in ipairs(bucket or {}) do
        local goods = buyer.personal and buyer.personal.goods
        local reserve, livingCost = householdReserve(gs, buyer)
        local budget = math.min(amount(buyer.personal and buyer.personal.gold), math.max(0, reserve - livingCost * Living.reserveMonths))
        local quantity = math.floor(math.min(Rules.sellLimit, amount(c.personal.goods.grain), budget / Rules.sellPrice))
        local cost = quantity * Rules.sellPrice
        local receipt = task.id .. ":sale:" .. key(buyer.id) .. ":" .. key(now)
        local willing = buyer.personal and (buyer.personal.living or 50) < 100
        if quantity > 0 and not s.transactions[receipt] and buyer.id ~= c.id and buyer.id ~= gs.playerCharacterId
            and buyer.householdId ~= c.householdId and buyer.factionId == c.factionId
            and (buyer.age or 0) >= Living.adultAge and not buyer.training_ and location(gs, buyer, task.provinceId)
            and willing and amount(goods and goods.grain) < Rules.sellLimit
            and amount(buyer.personal.gold) >= cost and reserve - cost >= livingCost * Living.reserveMonths then
            buyer.personal.goods = buyer.personal.goods or {}
            buyer.personal.gold = buyer.personal.gold - cost
            c.personal.gold = c.personal.gold + cost
            c.personal.goods.grain = c.personal.goods.grain - quantity
            buyer.personal.goods.grain = amount(buyer.personal.goods.grain) + quantity
            s.transactions[receipt] = { kind = "sale", actorId = c.id, buyerId = buyer.id,
                provinceId = task.provinceId, month = now, amount = cost, grain = quantity }
            stats.sales, stats.tradeIncome = stats.sales + quantity, stats.tradeIncome + cost
            record(gs, buyer, string.format("本人生活需要，自愿付%.2f金买%d粮，非玩家代扣", cost, quantity), t)
        end
    end
end
local function validTask(gs, c, task, t)
    if not c or c.training_ or not c.personal or c.personal.taskId ~= task.id or c.id ~= task.workerId
        or c.factionId ~= task.factionId or ((c.age or 0) < Living.adultAge and not (task.kind == "budget" and ruler(gs, c))) then return false, "本人/主任务/所属或历练状态失效" end
    if month(t) > (task.expiresMonth or (task.startedMonth or task.lastMonth or month(t)) + task.months) then
        return false, "三月任期到期，未赚工资退原公库，不无限延长任务"
    end
    if task.wage and amount(task.remaining) < task.wage then return false, "原工资托管不足，取消且退真实剩余，不空发工资" end
    if task.kind ~= "budget" and not location(gs, c, task.provinceId) then return false, "本人离开任务地点或辖区不再本国实控" end
    if task.kind == "govern" then
        local ok, why, payer = Finance.authorize(gs, c.id, task.provinceId, task.accountId)
        if not ok or not payer or payer.kind ~= "local" then return false, why or "地方授权失效" end
        local ap = Finance.appointment(gs, task.provinceId)
        if task.authorizationId and (not ap or ap.id ~= task.authorizationId) then return false, "原县令任期变化，不能延续旧托管授权" end
    elseif task.kind == "inspect" then
        local duty = state(gs).duties[task.authorizationId]
        if not validDuty(gs, duty, t) or duty.actorId ~= c.id or duty.generation ~= task.authorizationGeneration then return false, "原国君巡查授权失效" end
        if gs.battles and gs.battles[task.provinceId] then return false, "辖区接战，停止巡查" end
    elseif task.kind == "guard" or task.kind == "rally" then
        if not commander(gs, c, task.provinceId) or (gs.battles and gs.battles[task.provinceId]) then return false, "驻省统帅任免或源省接战" end
        if task.kind == "rally" and not safeRallyPath(gs, c, task.provinceId, task.targetProvinceId) then return false, "目标或安全路径变化" end
    elseif task.kind == "trade" then
        if c.personal.profession ~= "merchant" or not ruler(gs, Context.actualGovernor(gs, c.factionId)) then return false, "商人身份或供货国家无有效在位国君" end
    elseif task.kind == "budget" then
        if not ruler(gs, c) then return false, "在位国君授权失效" end
    end
    if task.kind == "budget" then
        local payer = Finance.resolve(gs, task.accountId)
        if not payer or payer.kind ~= "national" or payer.factionId ~= c.factionId then return false, "锁定原国库不再有效" end
    end
    return true, "有效"
end
local function settleCourse(gs, course, now, t, stats)
    local teacher = live(gs, course.teacherId)
    local teacherTask = gs.familyState.tasks[course.teacherTaskId]
    if course.status ~= "active" then
        for _, enrollment in pairs(course.students) do if enrollment.status == "cancelled" then refundStudent(gs, course, enrollment, t) end end
        return
    end
    local courseDue = course.lastMonth ~= now
    course.lastMonth = now
    local teacherValid = teacher and scholar(teacher) and location(gs, teacher, course.provinceId)
        and teacherTask and teacherTask.status == "active" and teacher.personal.taskId == teacherTask.id
    if not teacherValid then
        if teacherTask then cancelTask(gs, teacherTask, t, "先生死亡/外出/换职/离地或任务失效")
        else
            course.status, course.endedMonth = "cancelled", now
            for _, enrollment in pairs(course.students) do
                if enrollment.status == "active" then cancelStudent(gs, course, enrollment, t, "先生主任务不存在") end
            end
        end
        return
    end
    local taught = false
    local students = {}
    for _, enrollment in pairs(course.students) do students[#students + 1] = enrollment end
    table.sort(students, function(a, b) return a.studentId < b.studentId end)
    for _, enrollment in ipairs(students) do
        if enrollment.status == "active" then
            local student = live(gs, enrollment.studentId)
            local studentTask = gs.familyState.tasks[enrollment.taskId]
            local payer = live(gs, enrollment.payer.payerId)
            local valid = student and not student.training_ and location(gs, student, course.provinceId)
                and student.factionId == course.factionId and studentTask and studentTask.status == "active"
                and student.personal.taskId == studentTask.id and (student.age or 0) >= Rules.studentAge
                and (teacher.learning or 0) > (student.learning or 0) and payer and not payer.training_
                and location(gs, payer, course.provinceId)
            if not valid then cancelStudent(gs, course, enrollment, t, "学生/付款人死亡、外出、同地失控或主任务变化")
            elseif courseDue and (enrollment.lastMonth or now) < now then
                enrollment.lastMonth = now
                local fee = math.min(Rules.tuition / Rules.courseMonths, amount(enrollment.remaining))
                if fee < Rules.tuition / Rules.courseMonths then cancelStudent(gs, course, enrollment, t, "原托管课费不足，不凭空给先生工资")
                else
                    enrollment.remaining = enrollment.remaining - fee
                    teacher.personal.gold = teacher.personal.gold + fee
                    enrollment.progress = enrollment.progress + 1
                    studentTask.progress, studentTask.lastMonth = enrollment.progress, now
                    student.personal.practice = amount(student.personal.practice) + 1
                    taught, stats.wages = true, stats.wages + fee
                    record(gs, student, string.format("本月受业%d/%d月；原托管1金转先生", enrollment.progress, Rules.courseMonths), t)
                    if enrollment.progress >= Rules.courseMonths then
                        student.learning = math.min(Rules.learningCap, (student.learning or 3) + 1)
                        enrollment.status, enrollment.endedMonth = "complete", now
                        finishTask(gs, studentTask, "complete", t, "六个月真实受业完成，学识+1；不自动成为儒生")
                        stats.completed = stats.completed + 1
                    end
                end
            end
        elseif enrollment.status == "cancelled" then refundStudent(gs, course, enrollment, t) end
    end
    if taught then
        course.progress = course.progress + 1
        teacherTask.progress, teacherTask.lastMonth = course.progress, now
        teacher.personal.teachingMonths = amount(teacher.personal.teachingMonths) + 1
        record(gs, teacher, "完成本月实际授业；一至三生仍只累计一个有效教学月", t)
    end
    closeEmptyCourse(gs, course, t)
end

---@param gs table
---@param t table
---@return table
function Prof.settle(gs, t)
    local s, now = Prof.ensure(gs), month(t)
    if s.lastSettlement == now then
        -- 同月不再赚钱/推进，但真实失效仍立即释放主任务并退原托管。
        for _, task in pairs(gs.familyState.tasks) do
            if task.professionTask and task.status == "active" and task.kind ~= "teach" and task.kind ~= "student" then
                local valid, why = validTask(gs, live(gs, task.workerId), task, t)
                if not valid then cancelTask(gs, task, t, why) end
            elseif task.professionTask and task.status == "cancelled" then refundTask(gs, task, t) end
        end
        local reconciliation = { wages = 0, completed = 0 }
        for _, course in pairs(s.courses) do settleCourse(gs, course, now, t, reconciliation) end
        return { duplicate = true, wages = 0, completed = 0, tradeIncome = 0, purchases = 0, sales = 0 }
    end
    local stats = { wages = 0, completed = 0, cancelled = 0, tradeIncome = 0, purchases = 0, sales = 0, month = now }
    local tasks, buckets = {}, {}
    for _, c in ipairs(Family.people(gs)) do
        local pid = c.personal and c.personal.provinceId
        if pid then buckets[pid] = buckets[pid] or {}; local bucket = buckets[pid]; bucket[#bucket + 1] = c end
        MonthWork.checkpoint("profession.bucket")
    end
    for _, task in pairs(gs.familyState.tasks) do if task.professionTask and task.kind ~= "student" and task.kind ~= "teach" then tasks[#tasks + 1] = task end end
    table.sort(tasks, function(a, b) return a.id < b.id end)
    for _, task in ipairs(tasks) do
        if task.status == "cancelled" then refundTask(gs, task, t)
        elseif task.status == "active" then
            local c = live(gs, task.workerId)
            local valid, why = validTask(gs, c, task, t)
            if not valid then cancelTask(gs, task, t, why); stats.cancelled = stats.cancelled + 1
            elseif (task.lastMonth or now) < now then
                task.lastMonth = now
                local success, result = true, ""
                if task.kind == "govern" then success, result = buildingPoint(gs, c, task, t)
                elseif task.kind == "inspect" then result = "完成本月真实辖区账目巡查；第三月形成唯一有效审计成果"
                elseif task.kind == "trade" then
                    c.personal.goods = c.personal.goods or {}; c.personal.goods.grain = amount(c.personal.goods.grain)
                    buyGrain(gs, c, task, now, t, stats)
                    sellGrain(gs, c, task, buckets[task.provinceId], now, t, stats)
                    result = "按真实库存/双方意愿交易，不造资本或免费货物"
                elseif task.kind == "guard" then
                    local p = gs.provinces[task.provinceId]
                    if amount(p.garrison) > 0 then
                        p.morale = math.min(Rules.moraleCap, amount(p.morale) + Rules.guardMorale)
                        s.commandReceipts[key(c.factionId) .. ":" .. key(p.id)] = { actorId = c.id, factionId = c.factionId,
                            provinceId = p.id, taskId = task.id, kind = "guard", month = now }
                    end
                    result = "维持真实驻军守备，士气最多+2，不增兵"
                elseif task.kind == "rally" then
                    local p = gs.provinces[task.provinceId]
                    local size = math.floor(amount(p.garrison) * Rules.rallyRatio)
                    if size > 0 then
                        local ok, order = lazyModule("systems.MilitarySystem").orderMove(gs, c.factionId, p.id, task.targetProvinceId, size)
                        success = ok
                        if ok then
                            s.commandReceipts[key(c.factionId) .. ":" .. key(p.id)] = { actorId = c.id, factionId = c.factionId,
                                provinceId = p.id, taskId = task.id, kind = "rally", month = now }
                        end
                        result = ok and ("真实军令抽调" .. size .. "兵向己方安全省集结；本人留源省，不瞬移") or tostring(order)
                    else result = "源省无可抽调兵，维持守备，不造兵" end
                elseif task.kind == "budget" then
                    local a = Finance.resolve(gs, task.accountId)
                    local budget = a and math.min(Rules.budgetLimit, math.max(0, amount(a.gold) - Rules.publicReserve)) or 0
                    local p = task.provinceId and gs.provinces[task.provinceId]
                    local target = p and Finance.payment(gs, p.id)
                    if target and target.kind == "local" and p.ownerId == c.factionId and (p.occupiedBy or p.ownerId) == c.factionId and budget > 0 then
                        success, result = Finance.transfer(gs, c.id, p.id, budget)
                        if success then result = string.format("本人国库同额拨%.2f金至现地方公库，保留100，不赠钱/设县", budget) end
                    else result = "核验有限国政预算；无合法地方目标或储备外预算，不自动拨款" end
                end
                if success then
                    task.progress = task.progress + 1
                    if task.wage then
                        local paid = math.min(task.wage, amount(task.remaining))
                        task.remaining = task.remaining - paid
                        c.personal.gold = c.personal.gold + paid
                        stats.wages = stats.wages + paid
                    end
                    record(gs, c, tostring(result) .. "（" .. task.progress .. "/" .. task.months .. "月）", t)
                    if task.progress >= task.months then
                        if task.kind == "inspect" then
                            s.audits[key(task.provinceId)] = { actorId = c.id, provinceId = task.provinceId,
                                authorizationId = task.authorizationId, authorizationGeneration = task.authorizationGeneration,
                                expiresMonth = now + Rules.auditMonths, bonus = Rules.auditBonus }
                            -- 巡查生效 → 只失效该省。
                            lazyModule("systems.EconomySystem").dropProvince(gs, task.provinceId)
                            -- 考课接线（2026-10-20）：巡查期满 → 该省进入「被巡查」状态，
                            --   ① 提高考课时查出贪腐的暴露率（AssessmentSystem.exposeChance +0.40）
                            --   ② 当场查账：若该省县令有累计私吞，立即标记「已被查出」
                            --      （考课时「守」格直接不过，不必再掷暴露率）
                            do
                                local prov = gs.provinces[task.provinceId]
                                if prov then
                                    prov.inspected = true
                                    local ap = Finance.appointment(gs, task.provinceId)
                                    local gov = ap and Context.find(gs, ap.actorId)
                                    if gov and (prov.taxSiphonTotal or 0) > 0 then
                                        prov.corruptionExposed = true
                                        print(string.format("[Profession] 巡查查出省%s县令%s私吞 %.1f 金",
                                            tostring(task.provinceId), tostring(gov.name), prov.taxSiphonTotal))
                                    end
                                end
                            end
                        end
                        finishTask(gs, task, "complete", t, Prof.taskName(task.kind) .. "期满完成，真实成果按对应系统生效")
                        stats.completed = stats.completed + 1
                    end
                else record(gs, c, "本月履职未执行：" .. tostring(result) .. "，不付未赚工资", t) end
            end
        end
        MonthWork.checkpoint("profession.task")
    end
    local courses = {}
    for _, course in pairs(s.courses) do courses[#courses + 1] = course end
    table.sort(courses, function(a, b) return a.id < b.id end)
    for _, course in ipairs(courses) do
        settleCourse(gs, course, now, t, stats)
        MonthWork.checkpoint("profession.course")
    end
    s.lastSettlement = now
    return stats
end

-- 家庭原0.5成人支出中仅替代本人一份0.1，真实消耗1粮；不算收入，不免全户费用。
---@param gs table
---@param c table
---@param t? table
---@return number
function Prof.consumeMeal(gs, c, t)
    local s, now = Prof.ensure(gs), month(t)
    if not c or c.alive == false or (c.age or 0) < Living.adultAge or not c.personal then return 0 end
    local goods = c.personal.goods
    local receipt = key(c.id) .. ":" .. key(now)
    if s.consumption[receipt] then return 0 end
    if amount(goods and goods.grain) < Rules.grainMeal then return 0 end
    goods.grain = goods.grain - Rules.grainMeal
    local value = math.min(Living.adultCost, Rules.grainMealValue)
    s.consumption[receipt] = { actorId = c.id, provinceId = c.personal.provinceId, month = now,
        grain = Rules.grainMeal, livingValue = value, kind = "grain_meal" }
    return value
end

-- 在既有PersonAI空闲候选段调用；不另注册月监听，不接管玩家或打断家庭/持续任务。
---@param gs table
---@param c table
---@param index table
---@param t table
---@return boolean
function Prof.decide(gs, c, index, t)
    local s = Prof.ensure(gs)
    if not c or c.id == gs.playerCharacterId or not idle(gs, c) or (c.age or 0) < Living.adultAge then return false end
    local p, pid = c.personal, c.personal.provinceId
    if not pid then return false end
    local candidates = {}
    local function candidate(kind, spec, score)
        if Prof.canStart(gs, c.id, kind, spec) then candidates[#candidates + 1] = { kind = kind, spec = spec, score = score } end
    end
    -- 明确NPC自行选择身份，只对少量满足志向/资金者；不批量把所有识字人设为儒生。
    if not p.profession or p.profession == "ordinary" then
        local personality = p.personality or {}
        if (c.learning or 0) >= Rules.scholarLearning and ((personality.ambition or 50) >= 65 or c.id % 11 == 0) then Prof.choose(gs, c.id, "scholar")
        elseif not official(c) and not ruler(gs, c) and amount(p.gold) >= Living.adultCost * Living.reserveMonths + 2
            and ((personality.thrift or 50) >= 65 or c.id % 13 == 0) then Prof.choose(gs, c.id, "merchant") end
    end
    -- 同一人物的可用账户集合在这次决策里不变；ruler 分支和下面的 governor 分支
    -- 原本各调一次 Finance.available → 每次都做一次 reconcile + 全表账户扫描。
    -- 合并成一次查询，顺序/内容完全一致。
    local accounts = nil
    local function myAccounts()
        if not accounts then accounts = Finance.available(gs, c.id) end
        return accounts
    end
    if ruler(gs, c) then
        local target
        for _, a in ipairs(myAccounts()) do if a.kind == "local" then target = a.provinceId; break end end
        candidate("budget", { accountId = national(c.factionId), provinceId = target }, 70)
        -- 国君可授权真实同地中央官员，不能替官员接受；玩家官员不自动授新主任务。
        for _, other in ipairs(index.provinces and index.provinces[pid] or {}) do
            if other.id ~= c.id and other.id ~= gs.playerCharacterId and official(other) and (other.age or 0) >= Living.adultAge and other.factionId == c.factionId then
                local id = dutyId(other.id, pid)
                local duty = s.duties[id]
                local assigned = duty and duty.taskId and gs.familyState.tasks[duty.taskId]
                local audit = s.audits[key(pid)]
                local expiredResult = not audit or month(t) >= (audit.expiresMonth or -math.huge)
                if not validDuty(gs, duty, t) or (assigned and assigned.status ~= "active" and expiredResult) then
                    Prof.authorizeDuty(gs, c.id, other.id, pid)
                end
                break
            end
        end
    end
    for _, a in ipairs(myAccounts()) do
        if a.kind == "local" and a.provinceId == pid then candidate("govern", { provinceId = pid, accountId = a.id }, 85) end
    end
    if official(c) then candidate("inspect", { provinceId = pid }, 80) end
    if commander(gs, c, pid) then
        local target
        -- 🔴 2026-11-18：**先比兵力，再寻路**。
        --   原来是 `safeRallyPath(...) and 兵力比较` —— Lua 从左到右求值，
        --   于是每个邻省都先跑一次完整 BFS 检查可达性，才比兵力。
        --   将军越多、兵力优势越少，BFS 次数越多 → 实测单月 86.7ms 尖峰。
        --   兵力比较是两次表读取，放前面能把绝大多数候选挡在寻路之前。
        local myGarrison = amount(gs.provinces[pid].garrison)
        for _, nid in ipairs(gs.provinces[pid].neighbors or {}) do
            local np = gs.provinces[nid]
            if np and myGarrison > amount(np.garrison) * 2 and safeRallyPath(gs, c, pid, nid) then
                target = nid
                break
            end
        end
        if target then candidate("rally", { provinceId = pid, targetProvinceId = target }, 75) end
        candidate("guard", { provinceId = pid }, 65)
    end
    if p.profession == "merchant" then candidate("trade", { provinceId = pid }, 78) end
    if scholar(c) and not offered(gs, c, pid) then Prof.start(gs, c.id, "teach", { offerOnly = true }, t) end
    -- 空闲儒生有合法自愿NPC学生时即真实开课，不被随后自学任务永久盖掉邀请。
    if #candidates == 0 and scholar(c) and offered(gs, c, pid) then
        for _, student in ipairs(index.provinces and index.provinces[pid] or {}) do
            if student.id ~= c.id and student.id ~= gs.playerCharacterId and (student.age or 0) >= Living.adultAge
                and idle(gs, student) and (student.personal.personality and student.personal.personality.ambition or 50) >= 50 then
                local spec = { teacherId = c.id, studentId = student.id, payerId = student.id }
                if Prof.canStart(gs, student.id, "student", spec) and Prof.start(gs, student.id, "student", spec, t) then
                    p.aiScores = { profession = 60 }; p.aiScore = 60
                    return true
                end
            end
        end
    end
    -- 自愿报名仅NPC本人；不替玩家家族幼童报名，父母可通过UI明确选择。
    local reserve, cost = householdReserve(gs, c)
    if reserve >= cost * Living.reserveMonths + Rules.tuition then
        for _, teacher in ipairs(index.provinces and index.provinces[pid] or {}) do
            if teacher.id ~= c.id and offered(gs, teacher, pid) then
                candidate("student", { teacherId = teacher.id, studentId = c.id, payerId = c.id }, 60)
            end
        end
    end
    table.sort(candidates, function(a, b) return a.score == b.score and a.kind < b.kind or a.score > b.score end)
    for _, chosen in ipairs(candidates) do
        if Prof.start(gs, c.id, chosen.kind, chosen.spec, t) then
            p.aiScores = { profession = chosen.score }
            p.aiScore = chosen.score
            return true
        end
    end
    return false
end

-- =========================================================================
-- 模组开关（2026-11-15）：职业系统**归属「人物与官制」**（模组 100007）
--
--   职业（士农工商）、巡查审计、授业、治理都是"人物在做的事"，
--   没有人物就没有职业。跟 Features.on("people")。
--
--   ⚠️ **不能整体返回 nil** —— EconomySystem 有 3 处这么用：
--         local auditGold = (province.baseGold or 0) * Prof.auditBonus(gs, pid)
--      auditBonus 返回 nil 会让税收计算直接崩（数 × nil）。
--      所以 auditBonus 必须返回 **0**（它是加法项，0 = 无加成）。
--
--   关掉后：
--     · auditBonus → 0（税收少一份巡查加成，但照常结算）
--     · roles/canStart/isReservedProvince → 空/false
--     · start/cancel/choose → 明确失败
--     · settle/decide → 空统计（形状与真实现一致）
--   存档里的职业状态保留，重新启用后自动恢复。
-- =========================================================================

---@return boolean
function Prof.isEnabled()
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
    for k, v in pairs(Prof) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 🔴 税收加成：必须给数字 0（加法项），给 nil 会让 EconomySystem 崩
    proxy.auditBonus = function() return 0 end
    -- 退款/结算：给形状正确的空值
    proxy.refund = function() return false end
    proxy.settle = function()
        return { wages = 0, consumed = 0, completed = 0, tradeIncome = 0, grainConsumed = 0 }
    end
    -- 查询：空集合 / false / 中性值
    proxy.roles = function() return {} end
    proxy.canStart = function() return false, "人物模块未启用" end
    proxy.isReservedProvince = function() return false end
    proxy.taskName = function(kind) return tostring(kind) end
    -- 动作：明确失败
    local function refuse() return false, "人物模块未启用" end
    proxy.choose = refuse
    proxy.start = refuse
    proxy.cancel = refuse
    proxy.cancelPerson = function() end
    proxy.authorizeDuty = refuse
    proxy.consumeMeal = function() return nil end
    proxy.decide = function() return false end
    -- 初始化：不建任何职业状态
    proxy.ensure = function() end

    return proxy
end

if not Prof.isEnabled() then
    print("[ProfessionSystem] 人物模组未启用 → 空代理模式（无职业，税收不加巡查加成）")
    return makeDisabled()
end

return Prof
