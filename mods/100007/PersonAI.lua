-- 月度普通人物AI：共用FamilyActions事务，不授国政命令，不替玩家选择。
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local Config = require("data.FamilyConfig")
local MonthWork = require("core.MonthWork")
local Context = require("core.PlayerContext")
local PersonAI = {}

local function current(gs, c)
    if not c or c.alive == false then return false end
    local f = gs.factions and gs.factions[c.factionId]
    if not f then return false end
    for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
        for _, other in ipairs(list) do if other == c then return true end end
    end
    return false
end

---@class PersonAISnapshot
---@field people table[] 全量人物（婚配答复/索引/家庭储备用）
---@field active table[] 只做决策轮的人物（在野人才不在其中）
---@field byId table<number, table>
---@field provinces table<number, table[]>
---@field reserves table<string, number>
---@field costs table<string, number>

--- 这个人是否需要每月模拟。
---   2026-11-06（用户口径）：
---     · 无地者（在野人才）数量无限、只作为招贤候选存在 → 不模拟
---     · 官员**仍然模拟**（2026-11-06 用户："模拟吧，反正不影响什么"）：
---       他们会休息、关怀家人、资助子女、按职业行动 —— 这些是"作为人"的行为，
---       不是官职职责（税收加成等由 CommanderySystem/LocalFinance 独立计算）。
---     · 玩家本人、正在做工/学习/休养、外出历练的人必须逐月推进。
---   净效果：145 人里排除约 29 个在野人才，其余照常模拟。
---@param gs table
---@param c table
---@return boolean
local function needsSimulation(gs, c)
    if c.id == gs.playerCharacterId then return true end
    if c.isRuler == true then return true end
    if c.posts and next(c.posts) ~= nil then return true end   -- 官员：照常模拟
    if c.training_ then return true end
    if Family.task(gs, c) then return true end
    return false
end

PersonAI.needsSimulation = needsSimulation

local function snapshot(gs)
    local all = Family.people(gs)
    -- people：全量（婚配答复、索引、家庭储备都要看所有人）
    -- active：只做决策轮的那些（君主/官员/玩家/有任务/在历练）
    --   2026-11-06：在野人才不进 active —— 他们没有任何主动行为，
    --   每月为他们跑 plan/social/rest 是纯浪费（实测占 appendMonth 85%）。
    local active = {}
    for i = 1, #all do
        if needsSimulation(gs, all[i]) then active[#active + 1] = all[i] end
        MonthWork.checkpoint("person.filter")
    end
    ---@type PersonAISnapshot
    local index = { people = all, active = active, byId = {}, provinces = {}, reserves = {}, costs = {} }
    -- 按ID稳定遍历，每月每个人都覆盖；只对同省bucket找对象，不逐人扫描世界。
    for _, c in ipairs(index.people) do
        index.byId[c.id] = c
        local provinceId = c.personal.provinceId
        if provinceId then
            index.provinces[provinceId] = index.provinces[provinceId] or {}
            local bucket = index.provinces[provinceId]
            bucket[#bucket + 1] = c
        end
        local home = Family.household(gs, c)
        if home then
            index.reserves[home.id] = (index.reserves[home.id] or 0) + (c.personal.gold or 0)
            index.costs[home.id] = (index.costs[home.id] or 0)
                + ((c.age or 0) >= Config.adultAge and Config.adultCost or Config.childCost)
        end
        MonthWork.checkpoint("person.snapshot")
    end
    for id, reserve in pairs(index.reserves) do
        local home = gs.familyState.households[id]
        index.reserves[id] = reserve + (home and home.gold or 0)
        MonthWork.checkpoint("person.reserves")
    end
    return index
end

---@param gs table
---@param index PersonAISnapshot
local function refreshHouseholds(gs, index)
    index.reserves, index.costs = {}, {}
    for _, c in ipairs(index.people) do
        local home = Family.household(gs, c)
        if home then
            index.reserves[home.id] = (index.reserves[home.id] or home.gold or 0) + (c.personal.gold or 0)
            index.costs[home.id] = (index.costs[home.id] or 0)
                + ((c.age or 0) >= Config.adultAge and Config.adultCost or Config.childCost)
        end
        MonthWork.checkpoint("person.households")
    end
end

---@param c table
---@param key string
---@return number
local function personality(c, key)
    return math.max(0, math.min(100, c.personal.personality[key] or 50))
end

---@param gs table
---@param c table
---@return boolean
local function officeHolder(gs, c)
    local f = gs.factions and gs.factions[c.factionId]
    return c.isRuler == true or (f and f.leaderId == c.id) or (c.posts and next(c.posts) ~= nil) or false
end

---@param gs table
---@param c table
---@param text string
---@param score number
---@param t table
local function reason(gs, c, text, score, t)
    c.personal.aiScore = score
    Family.record(gs, c, string.format("个人AI：%s（评分 %.1f）", text, score), t)
end

---@param gs table
---@param index PersonAISnapshot
---@param ai table
---@param t table
---@param stats table
local function authorizeBudgets(gs, index, ai, t, stats)
    local quarter = math.floor((Family.month(t) - 1) / 3)
    ai.lastQuarter = ai.lastQuarter or {}
    for _, c in ipairs(index.people) do
        local f = gs.factions and gs.factions[c.factionId]
        local key = Family.key(c.factionId)
        -- 先排除本季度已处理/玩家国/非代理候选，再做真实权限查验。
        -- actualGovernor只可能返回leaderId或regentId；不缓存资格或绕过authorizeWork。
        if c.id ~= gs.playerCharacterId and f and f.id ~= gs.playerFactionId
            and ai.lastQuarter[key] ~= quarter
            and (c.id == f.leaderId or c.id == f.regentId)
            and Context.isGovernor(gs, c, f.id) then
            ai.lastQuarter[key] = quarter
            -- 向下取分，确保浮点误差也不会超过国库的2%；没钱不发布雇佣。
            local amount = math.floor(math.min(15, math.max(0, f.gold or 0) * 0.02) * 100) / 100
            if amount >= Config.wage * Config.contractMonths then
                local ok = Actions.authorizeWork(gs, c.id, amount, t)
                if ok then
                    stats.authorizations = stats.authorizations + 1
                    stats.authorizedGold = stats.authorizedGold + amount
                end
            end
        end
        MonthWork.checkpoint("person.authorize")
    end
end

---@param gs table
---@param c table
---@param index PersonAISnapshot
---@param t table
---@param stats table
local function answerProposal(gs, c, index, t, stats)
    local proposal = Actions.proposal(gs, c)
    if not proposal then return end
    local from = index.byId[proposal.fromId]
    local lawful, failure = Family.canMarry(gs, from, c)
    local mutual = from and (Family.opinion(gs, c.id, from.id) + Family.opinion(gs, from.id, c.id)) / 2 or -100
    local score = mutual + personality(c, "trust") * 0.35 + personality(c, "courage") * 0.1
        - personality(c, "grudge") * 0.15 - (c.personal.stress or 0) * 0.15
    local available = lawful and from and not c.training_ and not from.training_
    local expired = Family.month(t) - proposal.month > 3
    local accept = available and not expired and score >= 10
    local ok, err = Actions.respondMarriage(gs, c.id, accept, t)
    if ok then stats.answers = stats.answers + 1 end
    local why = not lawful and (failure or "不符合资格") or not available and "人物正在外出历练"
        or expired and "提议已过期" or score >= 10 and "双方关系与信任支持" or "关系/压力不足以同意"
    reason(gs, c, (accept and "同意" or "拒绝") .. "婚配提议：" .. why
        .. (not ok and ("；" .. (err or "答复未成功")) or ""), score, t)
end

---@param gs table
---@param c table
---@param nearby table[]
---@param t table
---@return table|nil, number
local function careTarget(gs, c, nearby, t)
    ---@type table|nil
    local best = nil
    local bestScore = -math.huge
    for _, other in ipairs(nearby) do
        if other.id ~= c.id and other.factionId == c.factionId and not other.training_ then
            local r = gs.familyState.relations[Family.key(other.id) .. ":" .. Family.key(c.id)] or {}
            if r.lastCare ~= Family.month(t) then
                local _, base = Family.kinship(gs, c.id, other.id)
                local mutual = Family.opinion(gs, c.id, other.id)
                local score = 8 + base * 0.5 + (other.personal.stress or 0) * 0.35
                    + personality(c, "responsibility") * 0.2 + personality(c, "trust") * 0.15
                    - personality(c, "grudge") * 0.15 + mutual * 0.1
                if score > bestScore then best, bestScore = other, score end
            end
        end
        MonthWork.checkpoint("person.care-candidate")
    end
    return best, bestScore
end

---@param gs table
---@param c table
---@param nearby table[]
---@param t table
---@param stats table
local function propose(gs, c, nearby, t, stats)
    if c.spouseId or c.pendingMarriageId or Actions.proposal(gs, c) or c.training_ then return end
    if c.personal.lastMarriageProposal and Family.month(t) - c.personal.lastMarriageProposal < 3 then return end
    ---@type table|nil
    local best = nil
    local bestScore = -math.huge
    for _, other in ipairs(nearby) do
        if other.id ~= c.id and other.factionId == c.factionId and (other.age or 0) >= Config.adultAge
            and not other.training_ and not Actions.proposal(gs, other) then
            if Family.canMarry(gs, c, other) then
                local score = (Family.opinion(gs, c.id, other.id) + Family.opinion(gs, other.id, c.id)) / 2
                    + personality(c, "trust") * 0.3 + personality(c, "responsibility") * 0.1
                    - personality(c, "grudge") * 0.15 - math.abs((c.age or 0) - (other.age or 0)) * 0.25
                    - (c.personal.stress or 0) * 0.15
                if score > bestScore then best, bestScore = other, score end
            end
        end
        MonthWork.checkpoint("person.marriage-candidate")
    end
    if best and bestScore >= 10 then
        local ok = Actions.proposeMarriage(gs, c.id, best.id, t)
        if ok then
            stats.proposals = stats.proposals + 1
            reason(gs, c, "向" .. (best.name or "?") .. "提议婚配，合法资格与关系支持；等待对象答复", bestScore, t)
        end
    end
end

---@param gs table
---@param c table
---@param index PersonAISnapshot
---@param t table
---@param stats table
local function familyDuty(gs, c, index, t, stats)
    local p, now = c.personal, Family.month(t)
    if p.lastFamilyDutyMonth == now or c.training_ then return end
    local home = Family.household(gs, c)
    if not home then return end
    local cost = index.costs[home.id] or Config.adultCost
    local reserve = index.reserves[home.id] or 0
    local nearby = p.provinceId and index.provinces[p.provinceId] or {}
    -- 只帮助有证据的子女/配偶，不向任意陌生人或所有同姓人物送钱。
    if personality(c, "responsibility") >= 60 and (p.gold or 0) > cost * Config.reserveMonths then
        for _, other in ipairs(nearby) do
            -- 亲子按双亲ID认定；婚后宗族不同不切断母亲对子女的责任。
            local child = other.parentId == c.id or other.motherId == c.id
            local spouse = c.spouseId == other.id and other.spouseId == c.id
            if other.id ~= c.id and other.factionId == c.factionId and not other.training_
                and (child or spouse) and (other.personal.living or 100) < 50 then
                local amount = math.min(0.5, math.max(0, p.gold - cost * Config.reserveMonths))
                if amount > 0 and Actions.support(gs, c.id, other.id, amount, t) then
                    p.lastFamilyDutyMonth = now
                    stats.support = stats.support + 1
                    local otherHome = Family.household(gs, other)
                    if otherHome and otherHome.id ~= home.id then
                        index.reserves[home.id] = reserve - amount
                        index.reserves[otherHome.id] = (index.reserves[otherHome.id] or 0) + amount
                    end
                    return
                end
            end
        end
    end
    if personality(c, "responsibility") >= 60 and reserve > cost * Config.reserveMonths and p.gold > cost then
        local amount = math.min(0.25, math.max(0, p.gold - Config.adultCost))
        if amount > 0 and Actions.deposit(gs, c.id, "household", amount, t) then
            p.lastFamilyDutyMonth = now
            stats.deposits = stats.deposits + 1
        end
    end
end

---@param gs table
---@param c table
---@param index PersonAISnapshot|nil 已有任务/历练的提前返回不建候选，可为 nil
---@param t table
---@param stats table
---@param lod? SimulationLOD
local function decide(gs, c, index, t, stats, lod, mode)
    local _tEnter = PersonAI.profiling and MonthWork.clock() or 0
    local p = c.personal
    local task = Family.task(gs, c)
    if PersonAI.profiling then
        PersonAI.profile.monthTaskMs = (PersonAI.profile.monthTaskMs or 0) + (MonthWork.clock() - _tEnter) * 1000
    end
    if task then
        -- 不重开、不刷新任务月份、不抢持续任务；结算由Actions已完成。
        stats.continued = stats.continued + 1
        p.aiScores = { continue = 100 }
        local _rT = PersonAI.profiling and MonthWork.clock() or 0
        reason(gs, c, "继续" .. tostring(task.kind) .. "任务 " .. tostring(task.progress or 0) .. "/" .. tostring(task.months or 0) .. "月，不抢新任务", 100, t)
        if PersonAI.profiling then
            PersonAI.profile.monthReasonMs = (PersonAI.profile.monthReasonMs or 0) + (MonthWork.clock() - _rT) * 1000
        end
        return
    end
    if c.training_ then
        p.aiScores = { continue = 100 }
        stats.continued = stats.continued + 1
        local _rT2 = PersonAI.profiling and MonthWork.clock() or 0
        reason(gs, c, "正在外出历练，个人任务不抢占时间", 100, t)
        if PersonAI.profiling then
            PersonAI.profile.monthReasonMs = (PersonAI.profile.monthReasonMs or 0) + (MonthWork.clock() - _rT2) * 1000
        end
        return
    end
    -- 到这里必然需要候选；调用方若跳过候选构建（如错峰提前返回路径漏判），补建一次。
    -- decisionIndex 在下方定义，必须经模块表取，不能直接引用前向 local。
    local _tIdx = PersonAI.profiling and MonthWork.clock() or 0
    if not index then index = PersonAI.decisionIndex(gs, c) end
    if PersonAI.profiling then
        PersonAI.profile.monthIndexMs = (PersonAI.profile.monthIndexMs or 0) + (MonthWork.clock() - _tIdx) * 1000
    end
    local _tHome = PersonAI.profiling and MonthWork.clock() or 0
    local home = Family.household(gs, c)
    local cost = home and index.costs[home.id] or Config.adultCost
    if PersonAI.profiling then
        PersonAI.profile.monthHomeMs = (PersonAI.profile.monthHomeMs or 0) + (MonthWork.clock() - _tHome) * 1000
    end
    local reserve = home and index.reserves[home.id] or p.gold or 0
    local needs = reserve < cost * Config.reserveMonths or (p.living or 0) < 75
    if (not mode or mode.request ~= false) and (p.living or 0) < 50 and (not p.lastRequestQuarter or p.lastRequestQuarter ~= math.floor((Family.month(t) - 1) / 3)) then
        local ok = Actions.requestSupport(gs, c.id, t)
        if ok then
            stats.requests = stats.requests + 1
            -- 家庭实际余额在行动后重新读取，不再使用本月建索引时的财产快照。
            if home then
                reserve = home.gold or 0
                for _, id in ipairs(home.members or {}) do
                    local member = index.byId[id]
                    if member then reserve = reserve + (member.personal.gold or 0) end
                end
                index.reserves[home.id] = reserve
            end
            needs = reserve < cost * Config.reserveMonths
        end
    end
    -- 仅挡昂贵的新候选搜索，困窘求助和休养保持每月；危机可绕过计划降频。
    local emergency = (p.living or 0) < 50 or (p.stress or 0) >= Config.stressCrisis
    if mode and mode.necessaryOnly and not emergency then return end
    local planDue = mode and mode.plan == true or not mode and (not lod or lod:shouldRun("person", c.id, "person.plan"))
    local socialDue = mode and mode.social == true or not mode and (not lod or lod:shouldRun("person", c.id, "person.social"))
    local planAllowed = planDue or emergency and (not mode or mode.emergency ~= false)
    stats.planChecks = (stats.planChecks or 0) + (planAllowed and 1 or 0)
    stats.socialChecks = (stats.socialChecks or 0) + (socialDue and 1 or 0)
    stats.planSkipped = (stats.planSkipped or 0) + (planAllowed and 0 or 1)
    stats.socialSkipped = (stats.socialSkipped or 0) + (socialDue and 0 or 1)
    stats.emergencyChecks = (stats.emergencyChecks or 0) + (emergency and not planDue and 1 or 0)
    local function finishChecks()
        if lod then
            if planDue then lod:markRun("person", c.id, "person.plan") end
            if socialDue then lod:markRun("person", c.id, "person.social") end
        end
    end
    local nearby = p.provinceId and index.provinces[p.provinceId] or {}
    ---@type table|nil
    local target = nil
    local careScore = -math.huge
    local tCare = MonthWork.clock()
    if socialDue then target, careScore = careTarget(gs, c, nearby, t) end
    if PersonAI.profiling then
        PersonAI.profile.careMs = PersonAI.profile.careMs + (MonthWork.clock() - tCare) * 1000
        PersonAI.profile.careCalls = PersonAI.profile.careCalls + 1
    end
    if mode and mode.revalidate and not current(gs, c) then error("错峰人物在候选回调中被替换/移除") end
    if target and mode and mode.revalidate and not current(gs, target) then target, careScore = nil, -math.huge end
    local office = officeHolder(gs, c)
    ---@type table<string, number>
    local score = {
        work = needs and 90 or 15,
        study = 12 + personality(c, "ambition") * 0.45 + (c.learning or 3) * 2,
        rest = 5 + (p.stress or 0) * 0.8 + (100 - personality(c, "responsibility")) * 0.15,
        care = target and careScore or -math.huge,
    }
    score.work = score.work + personality(c, "responsibility") * 0.2 + personality(c, "thrift") * 0.15
        + personality(c, "courage") * 0.05 - (p.stress or 0) * 0.1
    local tWork = MonthWork.clock()
    local hasWork = planAllowed and not office and Actions.hasWork(gs, c)
    if PersonAI.profiling then
        PersonAI.profile.hasWorkMs = PersonAI.profile.hasWorkMs + (MonthWork.clock() - tWork) * 1000
    end
    if not hasWork then score.work = -math.huge end
    if not planAllowed or office or reserve < cost * Config.reserveMonths or (c.learning or 3) >= 10 then score.study = -math.huge end
    if (p.stress or 0) >= Config.stressCrisis then score.rest = score.rest + 50 end
    -- 存档只写有限分数，不让cjson遇到inf；候选依然用-inf排除。
    p.aiScores = {}
    for key, value in pairs(score) do if value > -math.huge then p.aiScores[key] = value end end
    -- 职业使用同一空闲候选点；既有家庭关怀/婚配继续走，不另注册Month。
    local professionStarted = false
    if planAllowed and (p.stress or 0) < Config.stressCrisis then
        local tProf = MonthWork.clock()
        professionStarted = require("systems.ProfessionSystem").decide(gs, c, index, t)
        if PersonAI.profiling then
            PersonAI.profile.professionMs = PersonAI.profile.professionMs + (MonthWork.clock() - tProf) * 1000
        end
    end
    if professionStarted then
        if mode and mode.revalidate and not current(gs, c) then error("职业回调替换了错峰人物") end
        stats.profession = (stats.profession or 0) + 1
        if socialDue then propose(gs, c, nearby, t, stats) end
        finishChecks()
        if home then
            local actual = home.gold or 0
            for _, id in ipairs(home.members or {}) do
                local member = index.byId[id]
                if member then actual = actual + (member.personal.gold or 0) end
            end
            index.reserves[home.id] = actual
        end
        return
    end
    local candidates = {
        { kind = "work", score = score.work }, { kind = "study", score = score.study },
        { kind = "rest", score = score.rest }, { kind = "care", score = score.care },
    }
    table.sort(candidates, function(a, b) return a.score == b.score and a.kind < b.kind or a.score > b.score end)
    local actMs = 0
    for _, candidate in ipairs(candidates) do
        if mode and mode.revalidate and not current(gs, c) then error("错峰人物在公开回调后失效") end
        if target and mode and mode.revalidate and not current(gs, target) then target = nil end
        if candidate.score > -math.huge then
            local _aT = PersonAI.profiling and MonthWork.clock() or 0
            local ok, failure
            if candidate.kind == "work" then ok, failure = Actions.startWork(gs, c.id, t)
            elseif candidate.kind == "study" then ok, failure = Actions.startStudy(gs, c.id, t)
            elseif candidate.kind == "rest" then ok, failure = Actions.startRest(gs, c.id, t)
            elseif target then ok, failure = Actions.care(gs, c.id, target.id, t) end
            if ok then
                stats[candidate.kind] = stats[candidate.kind] + 1
                local why = candidate.kind == "work" and (needs and "生活储备不足，接受同省已授权雇佣" or "积累个人与家庭储备")
                    or candidate.kind == "study" and "生活储备充足，按志向积累学识"
                    or candidate.kind == "rest" and "按压力与责任性格安排休养"
                    or ("按责任/信任/亲属关系关怀" .. (target and target.name or ""))
                reason(gs, c, why, candidate.score, t)
                break
            elseif failure then p.aiScores[candidate.kind .. "Rejected"] = failure end
            if PersonAI.profiling then
                PersonAI.profile.monthActMs = (PersonAI.profile.monthActMs or 0) + (MonthWork.clock() - _aT) * 1000
            end
        end
    end
    -- 提婚不占主任务，但不能替玩家回答；新的提议统一到下个月再自主答复。
    if socialDue then
        local tPro = MonthWork.clock()
        propose(gs, c, nearby, t, stats)
        if PersonAI.profiling then
            PersonAI.profile.proposeMs = PersonAI.profile.proposeMs + (MonthWork.clock() - tPro) * 1000
            PersonAI.profile.proposeCalls = PersonAI.profile.proposeCalls + 1
        end
    end
    finishChecks()
    if home then
        local actual = home.gold or 0
        for _, id in ipairs(home.members or {}) do local member = index.byId[id]; if member then actual = actual + (member.personal.gold or 0) end end
        index.reserves[home.id] = actual
    end
end

---@param gs table
---@param t? table
---@param lod? SimulationLOD 月结共享运行时调度器；nil保持原路径，供专项对照/外部调用。
---@return table
function PersonAI.processMonth(gs, t, lod, staggered)
    t = t or require("core.TimeSystem").getState()
    -- 🔴 2026-11-18：月结路径的分段计时（原来 profile 只覆盖日错峰事务，
    --   月结里 20~76ms 花在哪完全看不到）。
    local profiling = PersonAI.profiling
    local function mark(field)
        if not profiling then return end
        local p = PersonAI.profile
        if not p then return end
        p[field] = (p[field] or 0) + (MonthWork.clock() - markT) * 1000
        markT = MonthWork.clock()
    end
    local markT = profiling and MonthWork.clock() or 0
    PersonAI._monthProfile = profiling and {} or nil
    local mp = PersonAI._monthProfile

    Family.ensure(gs, t)
    MonthWork.checkpoint("person.ensure")
    local s = gs.familyState
    s.ai = s.ai or { lastQuarter = {} }
    local ai, now = s.ai, Family.month(t)
    if ai.lastMonth == now then return { duplicate = true, month = now } end
    local index = snapshot(gs)
    if mp then mp.snapshot = (MonthWork.clock() - markT) * 1000; markT = MonthWork.clock() end
    local stats = { month = now, visited = 0, continued = 0, work = 0, study = 0, rest = 0, care = 0,
        proposals = 0, answers = 0, requests = 0, support = 0, deposits = 0, authorizations = 0, authorizedGold = 0 }
    authorizeBudgets(gs, index, ai, t, stats)
    stats.settlement = Actions.settle(gs, t)
    if mp then mp.settle = (MonthWork.clock() - markT) * 1000; markT = MonthWork.clock() end
    MonthWork.checkpoint("person.settlement")
    -- 工资、家庭消费与婚配都会改变储备/成员；只重算已有数组，不重新扫世界找人。
    refreshHouseholds(gs, index)
    if mp then mp.refresh1 = (MonthWork.clock() - markT) * 1000; markT = MonthWork.clock() end
    for _, c in ipairs(index.people) do
        if c.id ~= gs.playerCharacterId and c.alive ~= false and (c.age or 0) >= Config.adultAge then
            answerProposal(gs, c, index, t, stats)
        end
        MonthWork.checkpoint("person.answer")
    end
    if mp then mp.answer = (MonthWork.clock() - markT) * 1000; markT = MonthWork.clock() end
    refreshHouseholds(gs, index)
    if mp then mp.refresh2 = (MonthWork.clock() - markT) * 1000; markT = MonthWork.clock() end
    -- 婚配答复已改变家庭/关联，决策轮前刷新一次；不是每个人重建全世界。
    if lod then lod:beginMonth(t) end
    if mp then mp.lodBegin = (MonthWork.clock() - markT) * 1000; markT = MonthWork.clock() end
    local hero = require("core.PlayerContext").find(gs, gs.playerCharacterId)
    local dutyMs, lodRefreshMs, decideMs = 0, 0, 0
    for _, c in ipairs(index.active) do
        if c.id ~= gs.playerCharacterId and c.alive ~= false and (c.age or 0) >= Config.adultAge then
            stats.visited = stats.visited + 1
            local dT = mp and MonthWork.clock() or 0
            familyDuty(gs, c, index, t, stats)
            if mp then dutyMs = dutyMs + (MonthWork.clock() - dT) * 1000 end
            MonthWork.checkpoint("person.family-duty")
            local heroTask = hero and hero.personal and hero.personal.taskId
            local proposal = gs.familyState.proposals[Family.key(gs.playerCharacterId or 0)]
            local ddT = mp and MonthWork.clock() or 0
            if staggered then
                -- 必要求助/休养优先；非危机的新plan/social留给日桶，不假mark。
                local crisis = (c.personal.living or 0) < 50 or (c.personal.stress or 0) >= Config.stressCrisis
                decide(gs, c, index, t, stats, nil, { necessaryOnly = true })
                if crisis then staggered.noteEmergency(gs, "person", c.id, "person.plan", t) end
            else
                decide(gs, c, index, t, stats, lod)
            end
            if mp then decideMs = decideMs + (MonthWork.clock() - ddT) * 1000 end
            -- NPC可能为主角发起提议或课程；先完成自己的通道标记，再让后续人物看到新关联。
            if lod and ((hero and hero.personal and hero.personal.taskId ~= heroTask)
                or gs.familyState.proposals[Family.key(gs.playerCharacterId or 0)] ~= proposal) then
                local lT = MonthWork.clock()
                lod:beginMonth(t, true)   -- 主角任务/婚事变了 → 关联必须重算，不能走同月幂等
                if mp then lodRefreshMs = lodRefreshMs + (MonthWork.clock() - lT) * 1000 end
            end
        end
        MonthWork.checkpoint("person.decision")
    end
    if mp then
        mp.duty, mp.decide, mp.lodRefresh = dutyMs, decideMs, lodRefreshMs
        mp.activeCount = #index.active
        -- 逐人累加的分项归零，避免跨月累积（全局 profile 字段是累计值）。
        PersonAI.profile.monthActMs = 0
        PersonAI.profile.monthIndexMs = 0
        PersonAI.profile.monthReasonMs = 0
        PersonAI.profile.monthTaskMs = 0
        PersonAI.profile.monthHomeMs = 0
    end
    ai.lastMonth = now
    print(string.format("[PersonAI] 月序%s 覆盖%d人，持续%d，劳务%d/学习%d/休息%d/关怀%d，提婚%d/答复%d，资助%d/存家庭%d，授权%d笔%.2f金，工资%.2f/生活消费%.2f",
        tostring(now), stats.visited, stats.continued, stats.work, stats.study, stats.rest, stats.care,
        stats.proposals, stats.answers, stats.support, stats.deposits, stats.authorizations, stats.authorizedGold,
        stats.settlement.wages or 0, stats.settlement.consumed or 0))
    return stats
end

-- 单次事务重读全域同省候选与跨国家庭储备，不能把“同省”偷换成“同国”。
-- 该原子查询仍可能长，纳入StaggeredLongTask；不跨帧保留过期财产/人物快照。
local function decisionIndex(gs, c)
    ---@type PersonAISnapshot
    local index = { people = {}, byId = {}, provinces = {}, reserves = {}, costs = {} }
    local homeId, pid = c.householdId, c.personal.provinceId
    -- 默认普通数据只排序同省∪同家庭K人；公开回调/元表仍走完整people，聚合次序不变。
    for _, other in ipairs(Family.personDecisionPeople(gs, homeId, pid)) do
        if homeId ~= nil and other.householdId == homeId or pid ~= nil and other.personal and other.personal.provinceId == pid then
            index.byId[other.id] = other
            index.people[#index.people + 1] = other
            if pid ~= nil and other.personal and other.personal.provinceId == pid then
                index.provinces[pid] = index.provinces[pid] or {}
                local bucket = index.provinces[pid]; bucket[#bucket + 1] = other
            end
        end
        -- 家庭储备必须包括异地/异国成员；不调用ensure/settle或跨日缓存余额。
        if homeId ~= nil and other.householdId == homeId then
            local home = Family.household(gs, other)
            if home then
                index.reserves[home.id] = (index.reserves[home.id] or home.gold or 0) + (other.personal.gold or 0)
                index.costs[home.id] = (index.costs[home.id] or 0)
                    + ((other.age or 0) >= Config.adultAge and Config.adultCost or Config.childCost)
            end
        end
    end
    return index
end
-- decide 在前方定义、可能补建候选；经模块表调用，避免前向 local 引用。
PersonAI.decisionIndex = decisionIndex

--- 仅新决策事务，不调用ensure/settle/家庭职责/答婚/季度授权。
--- grants在执行前由错峰调度器按sourceMonth/LOD复验；单人同时到期plan/social合并为一次候选点。
function PersonAI.beginProfile()
    PersonAI.profiling = true
    PersonAI.profile = { calls = 0, indexed = 0, skipped = 0, continued = 0, totalMs = 0, indexMs = 0,
        careMs = 0, proposeMs = 0, professionMs = 0, hasWorkMs = 0, careCalls = 0, proposeCalls = 0 }
end

function PersonAI.endProfile()
    PersonAI.profiling = false
    return PersonAI.profile
end

function PersonAI.getProfile()
    return PersonAI.profile
end

function PersonAI.processStaggered(gs, id, t, grants)
    -- 错峰日事务不在月结批量范围内，而内部多次调用 Finance.available →
    -- 每次都会触发 reconcile 全表扫描（实测 396 次/月）。这里包一层批量：
    -- 批量期间 reconcile 跳过，事务结束统一跑一次，结果不变。
    local Finance = require("systems.LocalFinance")
    Finance.beginBatch(gs)
    local result, extra = PersonAI._processStaggered(gs, id, t, grants)
    -- 与月结同一约定：最外层结束时统一 reconcile 一次。
    if Finance.endBatch(gs) then Finance.reconcile(gs) end
    return result, extra
end

--- 错峰事务本体（由 processStaggered 在批量模式内调用）。
function PersonAI._processStaggered(gs, id, t, grants)
    local started = PersonAI.profiling and MonthWork.clock() or 0
    local c = Context.find(gs, id)
    if not current(gs, c) or id == gs.playerCharacterId or (c.age or 0) < Config.adultAge
        or not c.personal or not c.personal.personality or not gs.familyState then
        if PersonAI.profiling then
            PersonAI.profile.skipped = PersonAI.profile.skipped + 1
            PersonAI.profile.totalMs = PersonAI.profile.totalMs + (MonthWork.clock() - started) * 1000
        end
        return false
    end
    -- 已有任务/历练的提前返回不使用候选数据；先判，避免为一半以上事务白建候选。
    -- decide 内部仍会再判一次并返回，行为/统计与原来一致，只是不付候选构建成本。
    if Family.task(gs, c) or c.training_ then
        local stats = { month = Family.month(t), visited = 1, continued = 0, work = 0, study = 0, rest = 0,
            care = 0, proposals = 0, answers = 0, requests = 0, support = 0, deposits = 0 }
        decide(gs, c, nil, t, stats, nil, { plan = grants["person.plan"] == true,
            social = grants["person.social"] == true, request = false, emergency = false, revalidate = true })
        if PersonAI.profiling then
            local p = PersonAI.profile
            p.calls, p.continued = p.calls + 1, p.continued + (stats.continued or 0)
            p.totalMs = p.totalMs + (MonthWork.clock() - started) * 1000
        end
        return true, stats
    end
    local indexStarted = PersonAI.profiling and MonthWork.clock() or 0
    local index = decisionIndex(gs, c)
    if PersonAI.profiling then
        PersonAI.profile.indexMs = PersonAI.profile.indexMs + (MonthWork.clock() - indexStarted) * 1000
        PersonAI.profile.indexed = PersonAI.profile.indexed + 1
    end
    if not current(gs, c) then
        if PersonAI.profiling then
            PersonAI.profile.totalMs = PersonAI.profile.totalMs + (MonthWork.clock() - started) * 1000
        end
        return false
    end
    local stats = { month = Family.month(t), visited = 1, continued = 0, work = 0, study = 0, rest = 0,
        care = 0, proposals = 0, answers = 0, requests = 0, support = 0, deposits = 0 }
    decide(gs, c, index, t, stats, nil, { plan = grants["person.plan"] == true,
        social = grants["person.social"] == true, request = false, emergency = false, revalidate = true })
    if PersonAI.profiling then
        local p = PersonAI.profile
        p.calls, p.continued = p.calls + 1, p.continued + (stats.continued or 0)
        p.totalMs = p.totalMs + (MonthWork.clock() - started) * 1000
    end
    return true, stats
end

PersonAI.onNewMonth = PersonAI.processMonth

-- =========================================================================
-- 模组开关（2026-11-15）：人物AI**归属「人物与官制」**（模组 100007）
--
--   跟 Features.on("people")。关掉后没有任何人物决策（照顾/资助/求学/休养/
--   提亲/接活），月结返回空统计。
--   ⚠️ 之前没有空代理 → 关掉人物后 MonthlyTick 仍调 processMonth（已同时加开关）。
-- =========================================================================

---@return boolean
function PersonAI.isEnabled()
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
    for k, v in pairs(PersonAI) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 月度/错峰：空操作 + 空统计（形状与真 processMonth 一致）
    local emptyStats = function()
        return { duplicate = true, visited = 0, continued = 0, work = 0, study = 0, rest = 0,
                 care = 0, proposals = 0, answers = 0, requests = 0, support = 0,
                 deposits = 0, authorizations = 0, authorizedGold = 0 }
    end
    proxy.processMonth = emptyStats
    proxy.onNewMonth = emptyStats
    proxy.processStaggered = function() end
    proxy._processStaggered = function() end

    -- 性能剖析：给空结构
    proxy.beginProfile = function() end
    proxy.endProfile = function() return {} end
    proxy.getProfile = function() return nil end

    return proxy
end

if not PersonAI.isEnabled() then
    print("[PersonAI] 人物模组未启用 → 空代理模式（无人物决策）")
    return makeDisabled()
end

return PersonAI
