-- 非紧急AI日错峰：日历只登记到期，现实帧只在完整业务事务之间让出。
-- 不借MonthWork锁、不保存协程/人物/军账快照，不重结税/工资/家庭或期限事务。
-- 研究沿用制作清单0.11：P社频率钩子、Unciv单批临时状态、timeslicing；不复制第三方代码。
local LOD = require("systems.SimulationLOD")
local Context = require("core.PlayerContext")
local Family = require("systems.FamilySystem")
local Work = require("core.MonthWork")
local Time = require("core.TimeSystem")
-- 调度 while 循环里逐任务 require；两者都可能反向依赖本模块，用惰性缓存。
local PersonAICache, AIManagerCache
local function personAI()
    if not PersonAICache then PersonAICache = require("systems.PersonAI") end
    return PersonAICache
end
local function aiManager()
    if not AIManagerCache then AIManagerCache = require("ai.AIManager") end
    return AIManagerCache
end
local M = {}

-- 月度诊断日志开关（与 MonthlyTick 的 VERBOSE_SEG_LOG 同一判据）。
--   print + string.format 在弱机上不便宜，而这些只是诊断输出。
local VERBOSE = (os.getenv and os.getenv("MONTH_SEG_LOG") == "1")
    or (function()
        local ok, cfg = pcall(require, "config.GameConfig")
        if ok and type(cfg) == "table" and type(cfg.DebugLog) == "table" then
            return cfg.DebugLog.MONTH_SEG == true
        end
        return false
    end)()
---@type table<table, table>
local worlds = setmetatable({}, { __mode = "k" })
local CHANNELS = { person = { "person.plan", "person.social" },
    faction = { "faction.strategy", "faction.diplomacy", "faction.build", "faction.policy",
                -- 🔴 2026-11-18：补官也进日桶（原来每月全量，实测 33+6ms）。
                --   ⚠️ 必须与 SimulationLOD.CHANNELS 保持同步：月结那边 staggered 非空时
                --   `due` 恒为 false，只能靠日桶执行；漏加 = AI 永不补官。
                "faction.appoint", "faction.appoint-local",
                -- 🔴 2026-11-18 第二批：求和 + 战争推进也进日桶（同 SimulationLOD）。
                "faction.peace", "faction.conduct-war" } }
local KINDS = { ["person.plan"] = "person", ["person.social"] = "person",
    ["faction.strategy"] = "faction", ["faction.diplomacy"] = "faction",
    ["faction.build"] = "faction", ["faction.policy"] = "faction",
    ["faction.appoint"] = "faction", ["faction.appoint-local"] = "faction",
    ["faction.peace"] = "faction", ["faction.conduct-war"] = "faction" }
local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}; for k, value in pairs(v) do out[k] = copy(value) end
    return out
end
local function integer(v) return type(v) == "number" and v == v and v > -math.huge and v < math.huge and v == math.floor(v) end
-- cjson数字回读为浮点；ID/月序逻辑键不得出现101与101.0双轨。
local function numberKey(value)
    assert(integer(value), "错峰逻辑键必须为有限整数")
    return tostring(math.floor(value))
end
local function stamp(t)
    assert(type(t) == "table" and integer(t.year) and integer(t.month) and t.month >= 1 and t.month <= 12, "错峰需要有效年月")
    local d = t.day or 1
    assert(integer(d) and d >= 1 and d <= 30, "错峰需要有效日期")
    return { year = t.year, month = t.month, day = d, hour = t.hour or 0 }
end
local function month(t) return t.year * 12 + t.month end
local function dateKey(t) return month(t) * 32 + t.day end
local function days(t)
    -- 本项目历法TimeSystem固定每月30天，不按公历闰年造不可到达的31日。
    return 30
end
local function newState(gs)
    local s = { gs = gs, factions = gs.factions, provinces = gs.provinces, family = gs.familyState,
        lod = LOD.new(gs), tasks = {}, head = 1, prepared = {}, history = {}, emergency = {},
        now = stamp(Time.getState()), initialized = false, running = false, failed = false,
        cpuMs = 0, transactions = 0, maxTaskMs = 0, maxTaskLabel = "", months = {}, costs = {}, completed = 0,
        epoch = Context.getBindingEpoch(gs) }
    local wake = s.lod.wake
    s.lod.wake = function(controller, kind, id, reason)
        local ok = wake(controller, kind, id, reason)
        if ok then s.refreshPending = true end
        return ok
    end
    return s
end
local function state(gs)
    local s = worlds[gs]
    if not s then s = newState(gs); worlds[gs] = s end
    return s
end
local function object(gs, kind, id)
    if kind == "faction" then return gs.factions and gs.factions[id] end
    return Context.find(gs, id)
end
local function live(gs, kind, id, obj)
    if not obj or obj.alive == false or object(gs, kind, id) ~= obj then return false end
    if kind == "faction" then return id ~= gs.playerFactionId end
    return id ~= gs.playerCharacterId and obj.factionId and gs.factions[obj.factionId] ~= nil
        and obj.personal and obj.personal.personality and (obj.age or 0) >= require("data.FamilyConfig").adultAge
end
local function savedMark(s, channel, id, sourceMonth)
    local records = s.history[channel] and s.history[channel][numberKey(id)]
    return records and records[numberKey(sourceMonth)] == true
end
local function mark(s, channel, id, sourceMonth)
    s.history[channel] = s.history[channel] or {}
    local records = s.history[channel][numberKey(id)] or {}
    s.history[channel][numberKey(id)] = records
    records[numberKey(sourceMonth)] = true
end
-- LOD身份/对象刷新可丢运行时record，但不能清同周期已消费的机会。
local function rebindHistory(s)
    for channel, records in pairs(s.history) do
        s.lod.records[channel] = s.lod.records[channel] or {}
        for idText, completed in pairs(records) do
            local id, lastRun = tonumber(idText), nil
            for key in pairs(completed) do
                local value = tonumber(key)
                if not lastRun or value > lastRun then lastRun = value end
            end
            local e = s.lod.entities[KINDS[channel]][id]
            if e and lastRun then
                local old = s.lod.records[channel][id]
                if not old or old.object ~= e.object or old.lastRun < lastRun then
                    s.lod.records[channel][id] = { object = e.object, lastRun = lastRun, wakeVersion = 0 }
                end
            end
        end
    end
end
local function compactHistory(s)
    local keep = { [numberKey(month(s.now))] = true }
    for i = s.head, #s.tasks do keep[numberKey(s.tasks[i].sourceMonth)] = true end
    for channel, records in pairs(s.history) do
        for idText, completed in pairs(records) do
            local latest = -math.huge
            for key in pairs(completed) do latest = math.max(latest, tonumber(key)) end
            -- 每ID至多保留最新完成月供LOD最长等待，其余只保当前/尚在队列源周期。
            for key in pairs(completed) do
                if not keep[key] and tonumber(key) ~= latest then completed[key] = nil end
            end
            if not next(completed) then records[idText] = nil end
        end
        if not next(records) then s.history[channel] = nil end
    end
end
local function appendMonth(s, t, refreshing)
    local now = month(t)
    if s.prepared[numberKey(now)] and not refreshing then return end
    local pending = {}
    for i = s.head, #s.tasks do
        local task = s.tasks[i]
        if task.sourceMonth == now then
            for channel in pairs(task.channels) do pending[channel .. ":" .. numberKey(task.id)] = task end
        end
    end
    assert(not s.failed, "错峰失败不能准备新周期")
    -- 强制重建：月结中途会改世界（宣战/任命/任务），这里必须按**最终**状态重算关联，
    -- 不能走同月幂等拿到月结早先那份快照。
    s.lod:beginMonth(t, true); rebindHistory(s)
    -- 在野人才判据（循环外取一次，避免每个实体 pcall）
    local okPA, PA = pcall(require, "systems.PersonAI")
    local needsSim = (okPA and PA and PA.needsSimulation) or nil
    local additions = {}
    for _, kind in ipairs({ "person", "faction" }) do
        local ids = {}
        for id in pairs(s.lod.entities[kind]) do ids[#ids + 1] = id end
        table.sort(ids)
        for _, id in ipairs(ids) do
            local e = s.lod.entities[kind][id]
            if live(s.gs, kind, id, e.object) then
                -- 2026-11-06：在野人才不排日程。他们是招贤面板的候选数据，
                -- 没有任何主动行为；每月为他们建任务/算通道是纯浪费。
                -- 用与 PersonAI 同一判据（君主/官职/玩家/有任务/在历练）。
                if kind == "person" and needsSim and not needsSim(s.gs, e.object) then
                    goto continueEntity
                end
                -- plan/social共享日槽，保留原“同一空闲候选点”，不额外给每日休养机会。
                local hash = kind == "person" and 17 or 29
                local grants = {}
                for ci, channel in ipairs(CHANNELS[kind]) do
                    local prior = savedMark(s, channel, id, now)
                    local due, why = s.lod:shouldRun(kind, id, channel)
                    local already = pending[channel .. ":" .. numberKey(id)]
                    if already and (why == "promoted" or why == "wake") then already.dueDay = math.min(already.dueDay, t.day) end
                    if not prior and not already and due then
                        local emergency = s.emergency[channel] and s.emergency[channel][numberKey(id)] == now
                        if emergency then
                            -- 危机检查已在月结做完；只在常规本来到期时记一次，不伪造远方到期。
                            mark(s, channel, id, now); s.lod:markRun(kind, id, channel)
                        elseif kind == "person" then grants[channel] = true
                        else
                            local day = (why == "promoted" or why == "wake") and t.day
                                or 1 + (id + hash + ci * 7 + now % 31) % days(t)
                            additions[#additions + 1] = { kind = kind, id = id, sourceMonth = now,
                                dueDay = day, channels = { [channel] = true }, object = e.object }
                        end
                    end
                end
                if next(grants) then
                    local day = refreshing and t.day or 1 + (id + hash + now % 31) % days(t)
                    additions[#additions + 1] = { kind = kind, id = id, sourceMonth = now,
                        dueDay = day, channels = grants, object = e.object }
                end
            end
            ::continueEntity::
            -- 逐实体排日程本来整段跑完（手机端 400ms+ 无法让出）。
            -- 这里只做让出，不改变任何判定/顺序：恢复后从下一个实体继续。
            Work.checkpoint("staggered.append")
        end
    end
    table.sort(additions, function(a, b)
        if a.dueDay ~= b.dueDay then return a.dueDay < b.dueDay end
        if a.kind ~= b.kind then return a.kind < b.kind end
        if a.id ~= b.id then return a.id < b.id end
        return next(a.channels) < next(b.channels)
    end)
    -- 正常历法按月单调追加；旧月积压不覆盖、不合并、不补算不存在的周期。
    for _, task in ipairs(additions) do
        if s.legacyFloor and task.sourceMonth == s.legacyFloor.month and task.dueDay <= s.legacyFloor.day then
            for channel in pairs(task.channels) do mark(s, channel, task.id, task.sourceMonth) end
        else s.tasks[#s.tasks + 1] = task end
    end
    if refreshing then
        local remaining = {}
        for i = s.head, #s.tasks do remaining[#remaining + 1] = s.tasks[i] end
        table.sort(remaining, function(a, b)
            local aa, bb = a.sourceMonth * 32 + a.dueDay, b.sourceMonth * 32 + b.dueDay
            if aa ~= bb then return aa < bb end
            if a.kind ~= b.kind then return a.kind < b.kind end
            return a.id < b.id
        end)
        s.tasks, s.head = remaining, 1
    end
    s.legacyFloor = nil
    -- 历法单调，完成旧周期无需永久保存所有prepared键；旧任务自己保sourceMonth。
    for key in pairs(s.prepared) do if tonumber(key) < now - 1 then s.prepared[key] = nil end end
    s.prepared[numberKey(now)] = true
    s.now, s.initialized, s.refreshDay, s.refreshPending = stamp(t), true, false, false
    s.epoch = Context.getBindingEpoch(s.gs)
    compactHistory(s)
    if VERBOSE then
        print(string.format("[StaggeredAI:v1] 月序%s 日桶%d项；1/3/6月LOD，必要事务仍月结", numberKey(now), #additions))
    end
end
local function fail(s, err)
    s.failed, s.running, s.error = true, false, tostring(err)
    print("[StaggeredAI] 失败，禁止继续/保存；不重试可能已提交的事务 " .. s.error)
end
local function measure(s, label, fn)
    s.running = true
    local start = os.clock()
    -- 独立一次性协程不属于MonthWork owner，所有既有checkpoint自然早退。
    -- 模组裸yield不是允许的事务边界：不保存/续跑其半成品。
    local thread = coroutine.create(fn)
    local ok, err = coroutine.resume(thread)
    local elapsed = math.max(0, (os.clock() - start) * 1000)
    s.cpuMs, s.transactions = s.cpuMs + elapsed, s.transactions + 1
    local category = label:match("^[^:]+") or label
    if category:sub(1, 7) == "refresh" then category = "refresh" end
    local cost = s.costs[category] or { cpuMs = 0, transactions = 0, maxTaskMs = 0 }
    s.costs[category] = cost
    cost.cpuMs, cost.transactions = cost.cpuMs + elapsed, cost.transactions + 1
    cost.maxTaskMs = math.max(cost.maxTaskMs, elapsed)
    local key = numberKey(month(s.now))
    local sample = s.months[key] or { cpuMs = 0, transactions = 0, maxTaskMs = 0 }
    s.months[key] = sample
    for sampleKey in pairs(s.months) do
        if tonumber(sampleKey) < month(s.now) - 23 then s.months[sampleKey] = nil end
    end
    sample.cpuMs, sample.transactions = sample.cpuMs + elapsed, sample.transactions + 1
    sample.maxTaskMs = math.max(sample.maxTaskMs, elapsed)
    if elapsed > s.maxTaskMs then s.maxTaskMs, s.maxTaskLabel = elapsed, label end
    s.running = false
    if not ok then fail(s, debug.traceback(thread, tostring(err))); return false end
    if coroutine.status(thread) ~= "dead" then fail(s, "事务非法yield：" .. label); return false end
    if elapsed > 20 then print(string.format("[StaggeredLongTask] %s %.2fms；完整事务，软预算非硬上限", label, elapsed)) end
    return true
end

function M.reset(gs) worlds[gs] = newState(gs) end
function M.getLOD(gs) return state(gs).lod end
function M.noteEmergency(gs, kind, id, channel, t)
    assert(KINDS[channel] == kind, "危机通道不匹配")
    local s = state(gs)
    s.emergency[channel] = s.emergency[channel] or {}
    s.emergency[channel][numberKey(id)] = month(t)
end
-- 从Monthly完整必要段之后调用；不在此执行任何日AI事务。
function M.prepareMonth(gs, t)
    local s = state(gs)
    appendMonth(s, stamp(t))
end
function M.onDay(gs, t)
    local s = state(gs)
    s.now = stamp(t)
    s.refreshDay = true
    -- 新月已由Monthly准备；初月只置初始化待办，首pump才查询世界。
end
function M.hasDueBacklog(gs)
    local s = worlds[gs]
    if not s then return true end
    if s.failed or not s.initialized or s.refreshDay or s.refreshPending or s.epoch ~= Context.getBindingEpoch(gs) or s.lod.dirty then return true end
    local task = s.tasks[s.head]
    return task ~= nil and task.sourceMonth * 32 + task.dueDay <= dateKey(s.now)
end
function M.isFailed(gs) local s = worlds[gs]; return s ~= nil and s.failed end
function M.getStatus(gs)
    local s = worlds[gs]
    if not s then return { running = false, failed = false, queued = 0, completed = 0,
        cpuMs = 0, transactions = 0, maxTaskMs = 0, maxTaskLabel = "", months = {}, categories = {} } end
    return { running = s.running, failed = s.failed, error = s.error, queued = #s.tasks - s.head + 1,
        completed = s.completed, cpuMs = s.cpuMs, transactions = s.transactions,
        maxTaskMs = s.maxTaskMs, maxTaskLabel = s.maxTaskLabel, months = copy(s.months), categories = copy(s.costs) }
end
function M.pump(gs, budget)
    if Work.isBusy() or Time.getState().paused then return end
    local s = state(gs)
    if s.failed or s.running then return end
    if s.factions ~= gs.factions or s.provinces ~= gs.provinces or s.family ~= gs.familyState then
        fail(s, "世界容器已替换但未reset/restore"); return
    end
    local started, units = os.clock(), 0
    local function canStart()
        if budget and budget.canStart then return budget.canStart() and units < 256 end
        return (os.clock() - started) * 1000 < 2 and units < 16
    end
    if s.refreshDay and s.initialized then
        if not canStart() then return end
        units = units + 1
        if not measure(s, "refresh-day", function()
            local oldEntities = s.lod.entities
            s.lod:refreshActivity(s.now)
            if s.lod.entities ~= oldEntities then appendMonth(s, s.now, true) end
            s.refreshDay = false
        end) then return end
    end
    if not s.initialized then
        s.now = stamp(Time.getState())
        if not canStart() then return end
        units = units + 1
        if not measure(s, "prepare:" .. numberKey(month(s.now)), function() appendMonth(s, s.now) end) then return end
    elseif s.refreshPending or s.epoch ~= Context.getBindingEpoch(gs) or s.lod.dirty then
        if not canStart() then return end
        units = units + 1
        if not measure(s, "refresh-identity", function() appendMonth(s, s.now, true) end) then return end
    end
    while M.hasDueBacklog(gs) and not s.failed and canStart() do
        local task = s.tasks[s.head]
        local label = (task.kind == "person" and "person" or next(task.channels))
            .. ":" .. numberKey(task.id) .. ":" .. numberKey(task.sourceMonth)
        units = units + 1
        if not measure(s, label, function()
            local obj = object(gs, task.kind, task.id)
            -- queued对象被替换/移除/成为玩家：取消旧对象机会，不把旧闭包授给同ID新对象。
            if task.cancelled ~= true and obj == task.object and live(gs, task.kind, task.id, obj) then
                local grants = {}
                for channel in pairs(task.channels) do
                    if not savedMark(s, channel, task.id, task.sourceMonth) then grants[channel] = true end
                end
                if next(grants) then
                    local factions, provinces, family, epoch = gs.factions, gs.provinces, gs.familyState, Context.getBindingEpoch(gs)
                    if task.kind == "person" then personAI().processStaggered(gs, task.id, s.now, grants)
                    else aiManager().processStaggered(gs, task.id, next(grants), s.now) end
                    assert(gs.factions == factions and gs.provinces == provinces and gs.familyState == family
                        and Context.getBindingEpoch(gs) == epoch and object(gs, task.kind, task.id) == obj,
                        "公开回调改变世界/身份/对象，停止后续错峰事务")
                end
            end
            for channel in pairs(task.channels) do
                mark(s, channel, task.id, task.sourceMonth)
                if task.sourceMonth == s.lod.month and s.lod:isCurrent() then
                    s.lod:markRun(task.kind, task.id, channel)
                end
            end
        end) then return end
        s.head, s.completed = s.head + 1, s.completed + 1
    end
    -- 已消费任务不无限保留；只在全队列完成时O(1)释放，不每帧复制世界/任务数组。
    if s.head > 1 and s.head > #s.tasks then
        s.tasks, s.head = {}, 1
        compactHistory(s)
    end
end

-- 只保存稳定ID、逻辑日期、通道标记及LOD元数据，不保存对象/闭包/CPU统计。
function M.collect(gs)
    local s = worlds[gs]
    if not s then return nil end
    assert(not s.running and not s.failed, "错峰事务运行/失败时禁止保存")
    local out = { version = 1, now = copy(s.now), initialized = s.initialized,
        prepared = copy(s.prepared), history = copy(s.history), emergency = copy(s.emergency), tasks = {},
        lod = { month = s.lod.month, entities = { person = {}, faction = {} }, records = {} },
        legacyFloor = copy(s.legacyFloor), refreshPending = s.refreshPending == true, refreshDay = s.refreshDay == true }
    for i = s.head, #s.tasks do
        local task = s.tasks[i]
        out.tasks[#out.tasks + 1] = { kind = task.kind, id = task.id, sourceMonth = task.sourceMonth,
            dueDay = task.dueDay, channels = copy(task.channels),
            cancelled = task.cancelled == true or object(gs, task.kind, task.id) ~= task.object }
    end
    for kind, entries in pairs(s.lod.entities) do
        for id, e in pairs(entries) do
            out.lod.entities[kind][numberKey(id)] = { tier = e.tier, reason = e.reason, firstSeen = e.firstSeen,
                promotedMonth = e.promotedMonth, demoteMonth = e.demoteMonth,
                wakeVersion = e.wakeVersion, wakeReason = e.wakeReason }
        end
    end
    for channel, entries in pairs(s.lod.records) do
        out.lod.records[channel] = {}
        for id, record in pairs(entries) do
            out.lod.records[channel][numberKey(id)] = { lastRun = record.lastRun, wakeVersion = record.wakeVersion }
        end
    end
    return out
end
function M.restore(gs, data, t)
    -- 解析/校验完整成功后才替换运行时；坏档不能默默清历史重做行动。
    local ok, result = pcall(function()
        local s = newState(gs)
        s.now = stamp(t or Time.getState())
        if data == nil then
            s.legacyFloor = { month = month(s.now), day = 30 }
            return s
        end
        assert(type(data) == "table" and data.version == 1, "不支持的错峰存档版本")
        assert(type(data.tasks) == "table" and type(data.history) == "table" and type(data.prepared) == "table", "错峰存档字段缺失")
        s.initialized, s.prepared = data.initialized == true, {}
        for key, value in pairs(data.prepared) do
            local n = tonumber(key); assert(integer(n) and value == true, "排期标记非法")
            s.prepared[numberKey(n)] = true
        end
        s.refreshDay = data.refreshDay == true
        -- fresh beginMonth会刷新activity基线；不能让保存前尚未消费的日刷新因此消失。
        s.refreshPending = data.refreshPending == true or s.refreshDay
        s.legacyFloor = copy(data.legacyFloor)
        if s.legacyFloor then assert(integer(s.legacyFloor.month) and integer(s.legacyFloor.day), "旧档迁移标记非法") end
        s.history, s.emergency = {}, {}
        for channel, entries in pairs(data.emergency or {}) do
            assert(KINDS[channel] and type(entries) == "table", "危机记录通道非法")
            s.emergency[channel] = {}
            for idText, sourceMonth in pairs(entries) do
                local id = tonumber(idText)
                assert(integer(id) and id > 0 and integer(sourceMonth), "危机记录非法")
                s.emergency[channel][numberKey(id)] = sourceMonth
            end
        end
        for channel, records in pairs(data.history) do
            assert(KINDS[channel] and type(records) == "table", "错峰历史通道非法")
            s.history[channel] = {}
            for idText, recordsByMonth in pairs(records) do
                local id = assert(tonumber(idText))
                assert(integer(id) and id > 0 and type(recordsByMonth) == "table", "错峰历史非法")
                local completed = {}; s.history[channel][numberKey(id)] = completed
                for key, done in pairs(recordsByMonth) do
                    local value = tonumber(key)
                    assert(integer(value) and done == true, "错峰历史月份非法")
                    completed[numberKey(value)] = true
                end
            end
        end
        s.lod:beginMonth(s.now)
        local metadata = data.lod and data.lod.entities or {}
        for kind, entries in pairs(metadata) do
            assert(CHANNELS[kind] and type(entries) == "table", "LOD实体类型非法")
            for idText, record in pairs(entries) do
                local id = assert(tonumber(idText))
                assert(integer(id) and type(record) == "table" and s.lod.intervals[record.tier]
                    and integer(record.firstSeen) and integer(record.wakeVersion), "LOD元数据非法")
                local entityBucket = s.lod.entities[kind] --[[@as table<number, table>]]
                local e = entityBucket[id]
                if e then
                    for _, key in ipairs({ "tier", "reason", "firstSeen", "promotedMonth", "demoteMonth", "wakeVersion", "wakeReason" }) do e[key] = record[key] end
                end
            end
        end
        for channel, entries in pairs(data.lod and data.lod.records or {}) do
            assert(KINDS[channel] and type(entries) == "table", "LOD记录通道非法")
            s.lod.records[channel] = {}
            for idText, record in pairs(entries) do
                local id = assert(tonumber(idText))
                assert(integer(id) and type(record) == "table" and integer(record.lastRun)
                    and integer(record.wakeVersion) and record.wakeVersion >= 0, "LOD记录非法")
                local entityBucket = s.lod.entities[KINDS[channel]] --[[@as table<number, table>]]
                local e = entityBucket[id]
                if e then s.lod.records[channel][id] = { object = e.object, lastRun = record.lastRun, wakeVersion = record.wakeVersion } end
            end
        end
        rebindHistory(s)
        local previous = -math.huge
        for _, task in ipairs(data.tasks) do
            assert(type(task) == "table" and CHANNELS[task.kind] and integer(task.id) and task.id > 0
                and integer(task.sourceMonth) and integer(task.dueDay) and task.dueDay >= 1 and task.dueDay <= 30
                and type(task.channels) == "table" and next(task.channels), "错峰任务非法")
            for channel, grant in pairs(task.channels) do assert(KINDS[channel] == task.kind and grant == true, "错峰任务通道非法") end
            local key = task.sourceMonth * 32 + task.dueDay
            assert(key >= previous, "错峰任务顺序非法"); previous = key
            assert(task.cancelled == nil or type(task.cancelled) == "boolean", "错峰任务取消标记非法")
            s.tasks[#s.tasks + 1] = { kind = task.kind, id = task.id, sourceMonth = task.sourceMonth,
                dueDay = task.dueDay, channels = copy(task.channels), cancelled = task.cancelled == true,
                object = object(gs, task.kind, task.id) }
        end
        return s
    end)
    if not ok then
        local s = state(gs); fail(s, "restore: " .. tostring(result)); return false, tostring(result)
    end
    worlds[gs] = result
    return true
end
return M
