-- 模拟细节分级：只调度“寻找新行动”，不调度财务、期限、已有任务和战争推进。
-- 沿用制作清单0.11的Significance Manager/CDDA研究，仅借设计，不复制第三方代码。
-- MonthlyTick复用运行时控制器；每个稳定决策阶段先beginMonth，中途重要变化需刷新关联。
-- 用法：local lod = require("systems.SimulationLOD").new(gs)
-- lod:beginMonth(t)
-- if lod:shouldRun("person", id, "person.social") then
--     -- 在此才做昂贵候选搜索；原业务仍负责年龄、权限、金额及对象有效性复验。
--     lod:markRun("person", id, "person.social") -- 成功完成一次检查后标记，无行动也应标记。
-- end
-- 修改世界后：lod:invalidate(); lod:beginMonth(t); lod:wake("person", id, "任务变化")。
-- 不在升档时重放漏掉的月份；不使用math.random，不改变行动成功率。
local Context = require("core.PlayerContext")
local MonthWork = require("core.MonthWork")
local MonthPhase = require("core.MonthPhase")
local M = {}
-- 只读诊断开关：由基准显式开启，生产恒为 false。
local Profiling = false
M.profile = {}
function M.setProfiling(on)
    Profiling = on == true
    if Profiling then M.profile = {} end
end
function M.getProfile() return M.profile end
M.CORE, M.RELATED, M.REMOTE = "core", "related", "remote"
local RANK = { core = 1, related = 2, remote = 3 }
-- 白名单故意不包含settle/war/期限/任务兑现，不能将shouldRun套在完整AI入口外。
local CHANNELS = {
    ["person.social"] = "person", ["person.plan"] = "person",
    ["faction.build"] = "faction", ["faction.policy"] = "faction",
    ["faction.diplomacy"] = "faction", ["faction.strategy"] = "faction",
    -- 🔴 2026-11-18：把月结里最贵的两项也纳入降频（实测 appoint-local 33ms + appoint 6ms）。
    --   它们原来"每月全量"，是月结峰值的最大来源；现在按核心/关联/远方分层，
    --   并复用 MonthPhase 相位错开（否则远方国会在同一月集体到期，峰值一点不降）。
    --   ⚠️ 玩家自己 + 交战国仍在 core 层（每月），手感不变。
    ["faction.appoint"] = "faction", ["faction.appoint-local"] = "faction",
    -- 🔴 2026-11-18 第二批（实测 peace 9ms + conduct-war 6.7ms）：
    --   peace = 求和判断，晚几个月判断完全没有玩法影响。
    --   conduct-war = 占地/进攻/后方补给。它不负责开战（aiEvaluateWar）、
    --     也不负责战争分数结算（WarSystem）——那些仍在 core 层每月跑。
    --     降频只让远方国家的推兵慢几个月，交战国本身在 core 层每月照常。
    ["faction.peace"] = "faction", ["faction.conduct-war"] = "faction",
}

---@class SimulationLODEntity
---@field object table
---@field tier string
---@field reason string
---@field firstSeen number
---@field promotedMonth number|nil
---@field demoteMonth number|nil
---@field wakeVersion number
---@field wakeReason string|nil

---@class SimulationLODRecord
---@field object table
---@field lastRun number
---@field wakeVersion number

---@class SimulationLOD
---@field gs table
---@field intervals table<string, number>
---@field demotionMonths number
---@field logging boolean
---@field month number|nil
---@field dirty boolean
---@field factions table|nil
---@field provinces table|nil
---@field wanderers table|nil
---@field player table|nil
---@field playerId number|nil
---@field epoch number
---@field entities table<string, table<number, SimulationLODEntity>>
---@field records table<string, table<number, SimulationLODRecord>>
---@field counters table<string, number>
---@field activity { wars: table<table, table>, preps: table<table, table> }
---@field worldVersion any
---@field heroProvince any
local Controller = {}
Controller.__index = Controller

---@param value any
---@return boolean
local function finiteInteger(value)
    return type(value) == "number" and value == value and value > -math.huge
        and value < math.huge and value == math.floor(value)
end

---@param value any
---@return boolean
local function validId(value)
    return finiteInteger(value) and value > 0
end

---@param t table
---@return number
local function monthIndex(t)
    assert(type(t) == "table" and finiteInteger(t.year) and finiteInteger(t.month)
        and t.month >= 1 and t.month <= 12, "SimulationLOD需要整数年份及1～12月")
    return t.year * 12 + t.month
end

---@param gs table
---@param options? table
---@return SimulationLOD
function M.new(gs, options)
    local instance = setmetatable({}, Controller)
    instance:init(gs, options or {})
    return instance
end

---@param gs table
---@param options table
function Controller:init(gs, options)
    assert(type(gs) == "table", "SimulationLOD需要世界表")
    local periods = options.intervals or {}
    -- 显式指定周期（测试/专项）时固定不变；否则跟随设备实测档位。
    self.fixedIntervals_ = options.intervals ~= nil
    -- 未显式指定时，按设备实测档位决定可选通道周期（弱机拉长，强机保持原值）。
    -- 必要事务不受影响，仍每月执行。
    if not options.intervals then
        local okDT, DT = pcall(require, "core.DeviceTier")
        if okDT and DT and DT.intervals then
            local okI, iv = pcall(DT.intervals)
            if okI and type(iv) == "table" then periods = iv end
        end
    end
    self.intervals = { core = periods.core or 1, related = periods.related or 3, remote = periods.remote or 6 }
    for _, tier in ipairs({ "core", "related", "remote" }) do
        assert(finiteInteger(self.intervals[tier]) and self.intervals[tier] >= 1,
            "SimulationLOD检查周期必须为正整数")
    end
    -- 关联圈周期不得短于核心圈，也不得长于远方圈；核心圈允许 >1（弱机降频）。
    assert(self.intervals.related >= self.intervals.core and self.intervals.related <= self.intervals.remote,
        "SimulationLOD关联圈周期须介于核心圈与远方圈之间")
    self.demotionMonths = options.demotionMonths or 2
    assert(finiteInteger(self.demotionMonths) and self.demotionMonths >= 0, "SimulationLOD降档缓冲必须为非负整数")
    self.gs, self.logging = gs, options.logging == true
    self:reset()
end

--- 显式丢弃运行时调度状态；读档/换局可调用，绝不清理业务表。
function Controller:reset()
    self.month, self.player, self.playerId = nil, nil, nil
    self.factions, self.provinces, self.wanderers = nil, nil, nil
    self.epoch, self.dirty = -1, true
    self.entities = { person = {}, faction = {} }
    self.records, self.counters = {}, {}
    self.activity = { wars = {}, preps = {} }
    self.worldVersion, self.heroProvince = nil, nil
end

--- 仅使快照失效；下一次beginMonth才能继续领取可选决策，避免旧关联继续运行。
function Controller:invalidate()
    self.dirty = true
end

---@param list table
---@param byId table<number, table>
local function addPeople(list, byId)
    for _, c in ipairs(list) do
        if validId(c.id) and not byId[c.id] then byId[c.id] = c end
    end
end

---@param gs table
---@return table<number, table>
local function peopleIndex(gs)
    local t0 = Profiling and MonthWork.clock() or 0
    ---@type table<number, table>
    local byId = {}
    for _, f in pairs(gs.factions or {}) do
        addPeople(f.characters or {}, byId)
        addPeople(f.consorts or {}, byId)
    end
    addPeople(gs.wanderers or {}, byId)
    if Profiling then M.profile.peopleIndexMs = (M.profile.peopleIndexMs or 0) + (MonthWork.clock() - t0) * 1000 end
    return byId
end

---@param tiers table<number, table>
---@param id any
---@param tier string
---@param reason string
local function promote(tiers, id, tier, reason)
    if not validId(id) then return end
    local old = tiers[id]
    if not old or RANK[tier] < RANK[old.tier] then tiers[id] = { tier = tier, reason = reason } end
end

---@param gs table
---@param hero table
---@param byId table<number, table>
---@param persons table<number, table>
---@param factions table<number, table>
local function taskLinks(gs, hero, byId, persons, factions)
    local t0 = Profiling and MonthWork.clock() or 0
    local family = gs.familyState or {}
    -- ⚠️ 任务表只增不减（实测峰值 1306 条），绝大多数早已结束。
    --    这里反向遍历“仍挂着活跃任务的人物”，只查它们指向的那条任务，
    --    不再扫全部历史任务。判定条件与原来完全一致（status/存活/挂靠）。
    for _, worker in pairs(byId) do
        if worker.alive ~= false and worker.personal and worker.personal.taskId then
            local task = (family.tasks or {})[worker.personal.taskId]
            if task and task.status == "active" and task.workerId == worker.id then
            local targetId = task.kind == "mediate" and task.targetId or nil
            if task.workerId == hero.id or task.actorId == hero.id or targetId == hero.id
                or task.teacherId == hero.id then
                for _, key in ipairs({ "workerId", "actorId", "teacherId" }) do
                    promote(persons, task[key], M.CORE, "主角任务")
                end
                promote(persons, targetId, M.CORE, "主角任务对象")
                promote(factions, task.factionId, M.CORE, "主角任务国家")
            end
            end
        end
    end
    for _, proposal in pairs(family.proposals or {}) do
        if proposal.fromId == hero.id or proposal.toId == hero.id then
            promote(persons, proposal.fromId, M.CORE, "主角婚配待办")
            promote(persons, proposal.toId, M.CORE, "主角婚配待办")
        end
    end
    -- 课程付款人不等于学生；只将真实活动课程中的关联人物升级，不改变任务状态。
    for _, course in pairs((family.professions or {}).courses or {}) do
        if course.status == "active" then
            local linked = course.teacherId == hero.id
            for _, student in pairs(course.students or {}) do
                if student.status == "active" and (student.studentId == hero.id
                    or (student.payer and student.payer.payerId == hero.id)) then linked = true end
            end
            if linked then
                promote(persons, course.teacherId, M.CORE, "主角课程")
                for _, student in pairs(course.students or {}) do
                    if student.status == "active" then promote(persons, student.studentId, M.CORE, "主角课程") end
                end
            end
        end
    end
    if Profiling then
        M.profile.taskMs = (M.profile.taskMs or 0) + (MonthWork.clock() - t0) * 1000
        local nt, np = 0, 0
        for _ in pairs(family.tasks or {}) do nt = nt + 1 end
        for _ in pairs(family.proposals or {}) do np = np + 1 end
        M.profile.taskCount = math.max(M.profile.taskCount or 0, nt)
        M.profile.propCount = math.max(M.profile.propCount or 0, np)
    end
end

---@param gs table
---@param hero table
---@param byId table<number, table>
---@return table<number, table>, table<number, table>
local function associations(gs, hero, byId)
    ---@type table<number, table>
    local persons, factions = {}, {}
    local heroFid = hero.factionId
    local heroPid = hero.personal and hero.personal.provinceId
    promote(factions, heroFid, M.CORE, "主角所属国")
    promote(factions, Context.controlledFactionId(gs), M.CORE, "主角实际控制国")
    promote(persons, hero.spouseId, M.CORE, "主角配偶")
    promote(persons, hero.parentId, M.CORE, "主角双亲")
    promote(persons, hero.motherId, M.CORE, "主角双亲")
    for _, id in ipairs(hero.childIds or {}) do promote(persons, id, M.CORE, "主角子女") end
    for id, c in pairs(byId) do
        if c.householdId and c.householdId == hero.householdId then promote(persons, id, M.CORE, "同住家庭") end
        if c.houseId and c.houseId == hero.houseId then promote(persons, id, M.RELATED, "同宗族") end
        if c.parentId == hero.id or c.motherId == hero.id then promote(persons, id, M.CORE, "主角子女") end
        local pid = c.personal and c.personal.provinceId
        if validId(heroPid) and gs.provinces and gs.provinces[heroPid] and pid == heroPid then
            promote(persons, id, M.CORE, "与主角同地")
        end
        if validId(heroFid) and c.factionId == heroFid then promote(persons, id, M.RELATED, "主角同国") end
        MonthWork.checkpoint("lod.assoc-people")
    end
    -- 边境关联：只遍历主角所属国自己的省 + 主角所在地，不再扫全部省份。
    -- 原实现每月重建时 pairs 遍历 2457 省（实测占重建耗时 74%）。
    -- roster 是该国现有省列表，已含实控省，顺序不影响 promote 的“取最高档”语义。
    local roster = validId(heroFid) and (gs.factionProvinces or {})[heroFid] or nil
    local function borderOf(p)
        if not p then return end
        promote(factions, p.occupiedBy or p.ownerId, M.RELATED, "主角所在或实控省")
        for _, nid in ipairs(p.neighbors or {}) do
            local neighbor = gs.provinces[nid]
            if neighbor then
                promote(factions, neighbor.ownerId, M.RELATED, "邻国")
                promote(factions, neighbor.occupiedBy, M.RELATED, "实控边境")
            end
        end
    end
    if roster and #roster > 0 then
        -- ① 本国正式领土
        for _, pid in ipairs(roster) do
            borderOf(gs.provinces[pid])
            MonthWork.checkpoint("lod.assoc-border")
        end
        -- ② 本国在别国领土上的占领省（占领不进 factionProvinces，必须单独找）。
        --    只在“被占国的省名单”里查，避免扫全图。
        for otherFid, otherList in pairs(gs.factionProvinces or {}) do
            if otherFid ~= heroFid then
                for _, pid in ipairs(otherList) do
                    local p = gs.provinces[pid]
                    if p and p.occupiedBy == heroFid then borderOf(p) end
                    MonthWork.checkpoint("lod.assoc-occupied")
                end
            end
        end
        -- ③ 主角可能站在别国领土上（出使/被俘），那一省也算边境关系。
        local hp = heroPid and gs.provinces[heroPid]
        if hp and (hp.occupiedBy or hp.ownerId) ~= heroFid then borderOf(hp) end
    else
        -- 旧档/无名单时退回全表扫描，保持与原实现一致。
        for pid, p in pairs(gs.provinces or {}) do
            if (validId(heroFid) and (p.ownerId == heroFid or p.occupiedBy == heroFid)) or pid == heroPid then
                borderOf(p)
            end
        end
    end
    for fid in pairs(gs.factions or {}) do
        if validId(heroFid) and validId(fid) and fid ~= heroFid then
            local row = (gs.relations or {})[math.min(heroFid, fid)]
            local rel = row and row[math.max(heroFid, fid)]
            if rel and rel.ally == true then promote(factions, fid, M.RELATED, "主角盟友") end
        end
    end
    -- 所有活动战争/备战的国家保守升档，不因其离主角远而拖延战时决策。
    for _, war in pairs(gs.wars or {}) do
        promote(factions, war.aId, M.CORE, "活动战争")
        promote(factions, war.dId, M.CORE, "活动战争")
    end
    for _, prep in pairs(gs.warPrep or {}) do
        promote(factions, prep.attackerId, M.CORE, "活动备战")
        promote(factions, prep.targetId, M.CORE, "活动备战")
    end
    taskLinks(gs, hero, byId, persons, factions)
    return persons, factions
end

---@param object table
---@param desired table
---@param old SimulationLODEntity|nil
---@param now number
---@param hold number
---@return SimulationLODEntity
local function entity(object, desired, old, now, hold)
    if not old or old.object ~= object then
        return { object = object, tier = desired.tier, reason = desired.reason, firstSeen = now, wakeVersion = 0 }
    end
    if RANK[desired.tier] < RANK[old.tier] then
        old.tier, old.reason, old.promotedMonth, old.demoteMonth = desired.tier, desired.reason, now, nil
    elseif RANK[desired.tier] > RANK[old.tier] then
        old.demoteMonth = old.demoteMonth or now
        if now - old.demoteMonth >= hold then
            old.tier, old.reason, old.demoteMonth = desired.tier, desired.reason, nil
        end
    else
        old.reason, old.demoteMonth = desired.reason, nil
    end
    return old
end

--- 每个稳定阶段重建一次只读索引。同月可重建但保留已完成标记；跨年支持负年份。
--- 同表原地改变人物/任务/战争时必须再次调用本方法，或先invalidate拒绝旧快照。
---@param t table
---@param t table
---@param force? boolean true = 即使同月也重建（关联可能已变，如主角换了任务）
function Controller:beginMonth(t, force)
    local tAll = Profiling and MonthWork.clock() or 0
    local now, gs = monthIndex(t), self.gs
    -- 🔴 2026-11-18：同月幂等。
    --
    --   月结里 beginMonth 会被调用 3 次（MonthlyTick / PersonAI 决策轮前 /
    --   StaggeredAI.appendMonth），每次都是 O(势力+人物+边境省) 全量重建。
    --   实测稳定月 3 次 = 4.5ms 纯浪费；宣战/占领多的月份重建次数还会更多。
    --
    --   ⚠️ 只在"同月 + 世界容器没换 + 档位没被改"时跳过：
    --      容器换引用（读档/换局）、未到月（时间回退）都必须真重建。
    --   ⚠️ refreshActivity 的定向升档不经过这里，所以战争带来的档位变化不会被挡掉。
    if not force and self.month == now and not self.dirty
        and self.factions == gs.factions and self.provinces == gs.provinces
        and self.wanderers == gs.wanderers and self.playerId == gs.playerCharacterId
        and self.epoch == Context.getBindingEpoch(gs) then
        -- 档位周期可能在两次调用之间调整过，走一次轻量重读，不重建实体。
        if Profiling then M.profile.beginSkipped = (M.profile.beginSkipped or 0) + 1 end
        return
    end
    -- 设备自适应间隔每月可能变化（连续推算，无固定档位）。
    -- 这里按需重读一次；只在真的变化时才改，不每帧算。
    if not self.fixedIntervals_ then
        local okDT, DT = pcall(require, "core.DeviceTier")
        if okDT and DT and DT.intervals then
            local okI, iv = pcall(DT.intervals)
            local want = self.intervals
            if okI and type(iv) == "table" then
                want = { core = iv.core or 1, related = iv.related or self.intervals.related,
                    remote = iv.remote or self.intervals.remote }
            end
            if self.intervals.related ~= want.related or self.intervals.remote ~= want.remote
                or self.intervals.core ~= want.core then
                local shrank = want.related < self.intervals.related or want.remote < self.intervals.remote
                    or want.core < self.intervals.core
                self.intervals = want
                -- 周期变短：清掉调度相位，让新周期立即生效（否则旧的 lastRun 会拖住）。
                -- 加长周期不需要清：下次自然按新周期等。
                if shrank then
                    for _, records in pairs(self.records) do
                        for id in pairs(records) do records[id] = nil end
                    end
                end
                print(string.format("[SimulationLOD] 可选通道周期调整为 %d/%d/%d 月（连续自适应%s）",
                    want.core, want.related, want.remote, shrank and "，已复位调度" or ""))
            end
        end
    end
    local tIdx = Profiling and MonthWork.clock() or 0
    local byId = peopleIndex(gs)
    if Profiling then M.profile.indexMs = (M.profile.indexMs or 0) + (MonthWork.clock() - tIdx) * 1000 end
    local hero = byId[gs.playerCharacterId]
    if hero and hero.alive == false then hero = nil end
    local epoch = Context.getBindingEpoch(gs)
    if self.factions ~= gs.factions or self.provinces ~= gs.provinces or self.wanderers ~= gs.wanderers
        or self.player ~= hero or self.playerId ~= gs.playerCharacterId or self.epoch ~= epoch
        or (self.month and now < self.month) then
        self.entities, self.records = { person = {}, faction = {} }, {}
    end
    self.factions, self.provinces, self.wanderers = gs.factions, gs.provinces, gs.wanderers
    self.player, self.playerId, self.epoch, self.month = hero, gs.playerCharacterId, epoch, now
    ---@type table<number, table>
    local peopleTiers, factionTiers = {}, {}
    local tAssoc = Profiling and MonthWork.clock() or 0
    if hero then peopleTiers, factionTiers = associations(gs, hero, byId) end
    if Profiling then M.profile.assocMs = (M.profile.assocMs or 0) + (MonthWork.clock() - tAssoc) * 1000 end
    ---@type table<string, table<number, SimulationLODEntity>>
    local fresh = { person = {}, faction = {} }
    for id, f in pairs(gs.factions or {}) do
        if validId(id) and f.alive ~= false then
            local desired = not hero and { tier = M.CORE, reason = "无有效主角，不降频" }
                or factionTiers[id] or { tier = M.REMOTE, reason = "无直接关联" }
            fresh.faction[id] = entity(f, desired, self.entities.faction[id], now, self.demotionMonths)
        end
        MonthWork.checkpoint("staggered.lod-faction")
    end
    for id, c in pairs(byId) do
        if c.alive ~= false then
            local desired = peopleTiers[id] or { tier = M.REMOTE, reason = "无直接关联" }
            local national = fresh.faction[c.factionId]
            if national and RANK[national.tier] <= RANK[M.RELATED] then
                local f = gs.factions[c.factionId]
                local tier = national.tier == M.CORE and (f.leaderId == id or f.regentId == id) and M.CORE or M.RELATED
                if RANK[tier] < RANK[desired.tier] then desired = { tier = tier, reason = "关联国家人物" } end
            end
            if not hero or id == hero.id then desired = { tier = M.CORE, reason = "主角或旁观，不降频" } end
            fresh.person[id] = entity(c, desired, self.entities.person[id], now, self.demotionMonths)
        end
        MonthWork.checkpoint("staggered.lod-person")
    end
    self.entities, self.dirty = fresh, false
    self.activity = self:activitySnapshot()
    self.worldVersion = gs.version
    self.heroProvince = hero and hero.personal and hero.personal.provinceId
    -- 移除死亡/消失或同ID换对象的调度记录，内存不随历史人物无限增长。
    for channel, records in pairs(self.records) do
        local kind = CHANNELS[channel]
        for id, record in pairs(records) do
            local current = fresh[kind][id]
            if not current or current.object ~= record.object then records[id] = nil end
            MonthWork.checkpoint("lod.records-prune")
        end
    end
    self.counters = { core = 0, related = 0, remote = 0, checked = 0, eligible = 0, skipped = 0, committed = 0 }
    for _, bucket in pairs(fresh) do
        for _, e in pairs(bucket) do self.counters[e.tier] = self.counters[e.tier] + 1 end
    end
    if Profiling then
        M.profile.beginMs = (M.profile.beginMs or 0) + (MonthWork.clock() - tAll) * 1000
        M.profile.beginByMonth = M.profile.beginByMonth or {}
        M.profile.beginByMonth[now] = (M.profile.beginByMonth[now] or 0) + 1
    end
    if self.logging then
        print(string.format("[SimulationLOD] 月序%s 核心%d 关联%d 远方%d；仅可选新决策",
            tostring(now), self.counters.core, self.counters.related, self.counters.remote))
    end
end

-- 国家循环只检查活动战争/备战的小表，真实增删后才重建全图关联；不每国扫全世界。
--
-- 🔴 2026-11-18：改为**不再拼字符串键**。
--   原实现每次调用都建 `"war:"..tostring(key)` 字符串 + 每项一个 3 字段子表。
--   多数月份要调用 69 次 × 十几场战事 = 上千次分配，实测偶发 91ms 的
--   不可让出单元（GC 停顿被计入），落在 lod.activity-snapshot。
--   现在按数值键分两张表，比较是纯读。
---@return { wars: table<table, table>, preps: table<table, table> }
function Controller:activitySnapshot()
    local snapshot = { wars = {}, preps = {} }
    if Profiling then
        local nw, np = 0, 0
        for _ in pairs(self.gs.wars or {}) do nw = nw + 1 end
        for _ in pairs(self.gs.warPrep or {}) do np = np + 1 end
        M.profile.maxWars = math.max(M.profile.maxWars or 0, nw)
        M.profile.maxPreps = math.max(M.profile.maxPreps or 0, np)
    end
    for key, war in pairs(self.gs.wars or {}) do
        snapshot.wars[key] = { object = war, a = war.aId, b = war.dId }
    end
    for key, prep in pairs(self.gs.warPrep or {}) do
        snapshot.preps[key] = { object = prep, a = prep.attackerId, b = prep.targetId }
    end
    return snapshot
end

---@param t table
function Controller:refreshActivity(t)
    local t0 = Profiling and MonthWork.clock() or 0
    local why = {}
    local cur = not self:isCurrent()
    if cur then why[#why+1] = "notCurrent" end
    if self.worldVersion ~= self.gs.version then why[#why+1] = "worldVersion" end
    if self.heroProvince ~= (self.player and self.player.personal and self.player.personal.provinceId) then why[#why+1] = "heroProvince" end
    -- worldChanged 只含"必须整表重建"的原因；战争/备战增减不算 —— 它们只影响势力档位。
    local worldChanged = cur or self.worldVersion ~= self.gs.version
        or self.heroProvince ~= (self.player and self.player.personal and self.player.personal.provinceId)
    local _snap0 = Profiling and MonthWork.clock() or 0
    local current = self:activitySnapshot()
    if Profiling then
        M.profile.snapshotMs = (M.profile.snapshotMs or 0) + (MonthWork.clock() - _snap0) * 1000
        M.profile.snapshotCalls = (M.profile.snapshotCalls or 0) + 1
    end
    local activityChanged = false
    local promoted = nil
    local oldSnap = self.activity or {}
    --- 比较一张活动表；有变化就把双方国籍收集起来，供定向升档。
    ---@param cur table
    ---@param old table|nil
    local function scan(cur, old)
        for key, value in pairs(cur) do
            local prev = old and old[key]
            if not prev or prev.object ~= value.object or prev.a ~= value.a or prev.b ~= value.b then
                activityChanged = true
                -- 🔴 2026-11-18：战事只把交战国/备战双方升到 core（见 beginMonth 的
                --   `活动战争` / `活动备战` 两行），不改变任何人物档位。
                --   所以这里可以**定向升档**，不必整表重建 —— 原来每宣一次战就全量
                --   beginMonth 一次，实测战争月 war-preparation 因此涨到 24~53ms。
                promoted = promoted or {}
                promoted[#promoted + 1] = value.a
                promoted[#promoted + 1] = value.b
            end
            MonthWork.checkpoint("lod.activity-snapshot")
        end
        for key in pairs(old or {}) do
            if not cur[key] then activityChanged = true end
            MonthWork.checkpoint("lod.activity-stale")
        end
    end
    scan(current.wars, oldSnap.wars)
    scan(current.preps, oldSnap.preps)
    if Profiling and (worldChanged or activityChanged) then
        if activityChanged then why[#why+1] = "activity" end
        M.profile.why = M.profile.why or {}
        local k = table.concat(why, "+")
        M.profile.why[k] = (M.profile.why[k] or 0) + 1
    end
    if worldChanged then
        self:beginMonth(t)
    elseif activityChanged then
        -- 战事增减：只升档，不重建。战事结束时保持 core 也无害（多跑几次而已），
        -- 下个月 beginMonth 会按真实关系重新分层并走正常的降档保持期。
        self.activity = current
        for _, fid in ipairs(promoted or {}) do
            local e = validId(fid) and self.entities.faction[fid]
            if e and e.tier ~= M.CORE then
                e.tier, e.reason, e.promotedMonth, e.demoteMonth = M.CORE, "活动战争", self.month, nil
            end
        end
    end
    if Profiling then
        M.profile = M.profile or {}
        M.profile.refreshMs = (M.profile.refreshMs or 0) + (MonthWork.clock() - t0) * 1000
        M.profile.refreshCalls = (M.profile.refreshCalls or 0) + 1
        if worldChanged then M.profile.rebuilds = (M.profile.rebuilds or 0) + 1 end
    end
end

---@return boolean
function Controller:isCurrent()
    local gs = self.gs
    return not self.dirty and self.month ~= nil and self.factions == gs.factions
        and self.provinces == gs.provinces and self.wanderers == gs.wanderers
        and self.playerId == gs.playerCharacterId and self.epoch == Context.getBindingEpoch(gs)
end

---@param kind string person/faction
---@param id any
---@return string|nil tier
---@return string reason
function Controller:classify(kind, id)
    if not self:isCurrent() then return nil, "refresh-required" end
    local bucket = self.entities[kind]
    local e = validId(id) and bucket and bucket[id]
    if not e then return nil, "missing-entity" end
    return e.tier, e.reason
end

---@param id number
---@param channel string
---@param interval number
---@return number
local function slot(id, channel, interval)
    -- 相位算法统一到 core/MonthPhase（2026-11-11 抽出），
    -- 避免各处各写一份、以后改一处漏一处。数值与原实现完全一致。
    return MonthPhase.slot(id, channel, interval)
end

--- 纯资格查询（仅计数），不消费机会；检查结束需markRun，即使最终选择“无行动”。
--- 白名单外返回false/unsupported-channel，调用方不得用本接口包裹必要结算。
---@param kind string
---@param id any
---@param channel string
---@return boolean due
---@return string reason
function Controller:shouldRun(kind, id, channel)
    if CHANNELS[channel] ~= kind then return false, "unsupported-channel" end
    if not self:isCurrent() then return false, "refresh-required" end
    local bucket = self.entities[kind]
    local e = validId(id) and bucket and bucket[id]
    if not e then return false, "missing-entity" end
    self.counters.checked = self.counters.checked + 1
    local record = self.records[channel] and self.records[channel][id]
    local now = assert(self.month)
    local due, reason = false, "not-due"
    if record and record.object == e.object and record.lastRun >= now then
        reason = "already-ran"
    elseif e.wakeVersion > (record and record.wakeVersion or 0) then
        due, reason = true, "wake"
    elseif e.promotedMonth == now then
        due, reason = true, "promoted"
    else
        local period = self.intervals[e.tier]
        local since = record and record.lastRun or e.firstSeen
        if now - since >= period then due, reason = true, "max-wait"
        elseif now % period == slot(id, channel, period) then due, reason = true, "slot" end
    end
    local counter = due and "eligible" or "skipped"
    self.counters[counter] = self.counters[counter] + 1
    return due, reason
end

--- 先执行原业务检查，再提交标记；本方法不会调用业务、不会转账，也不提供异常回滚。
---@param kind string
---@param id any
---@param channel string
---@return boolean marked
---@return string reason
function Controller:markRun(kind, id, channel)
    local due, reason = self:shouldRun(kind, id, channel)
    if not due then return false, reason end
    local e = self.entities[kind][id]
    self.records[channel] = self.records[channel] or {}
    self.records[channel][id] = { object = e.object, lastRun = assert(self.month), wakeVersion = e.wakeVersion }
    self.counters.committed = self.counters.committed + 1
    return true, reason
end

--- 将指定实体的各可选通道唤醒一次；同月已经完成的通道留到下月，不突破去重。
--- 数据变化后仍需beginMonth重建关联；wake不伪造战争、任务或关联状态。
---@param kind string
---@param id any
---@param reason string
---@return boolean
function Controller:wake(kind, id, reason)
    if not self:isCurrent() then return false end
    local bucket = self.entities[kind]
    local e = validId(id) and bucket and bucket[id]
    if not e then return false end
    e.wakeVersion, e.wakeReason = e.wakeVersion + 1, reason
    return true
end

---@return table<string, number>
function Controller:getStats()
    local result = {}
    for key, value in pairs(self.counters) do result[key] = value end
    return result
end

return M
