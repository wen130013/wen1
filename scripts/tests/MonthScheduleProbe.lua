-- 月结调度专项：独立入口，不加载main、不写玩家槽、不跑完整世界/性能长测。
-- 真实MonthWork、MonthlyTick私有seg、Quota.refreshAll、Order.processMonth；不手摘业务。
-- Monthly只验证真实seg边界，不冒称完整MonthlyTick集成（另见MonthBarrierProbe）。
-- 沿用制作清单0.11已查证timeslicing/一致输入研究和三现有Probe的局部夹具/finally。
-- 可选注入3a9e819真实旧源码全文（不是路径），不提供时明确SKIP旧版本对照：
-- MONTH_SCHEDULE_OLD_QUOTA="$(git show 3a9e819:scripts/systems/QuotaSystem.lua)"
-- MONTH_SCHEDULE_OLD_ORDER="$(git show 3a9e819:scripts/systems/ProvinceOrderSystem.lua)"
-- 427def4的Order是旧单档规则，不能当作本轮只加安全点之前的基准；长度/hash严格拒绝。
-- Finance仅payment/debit终端为带世界marker的小测试双；其余规则/建筑/国君查询真实调用。
-- CPU替换os.clock表字段，墙钟只注入Work的wallMs upvalue，不写time引擎userdata。
local Work = require("core.MonthWork")
local Monthly = require("systems.MonthlyTick")
local Quota = require("systems.QuotaSystem")
local Order = require("systems.ProvinceOrderSystem")
local Finance = require("systems.LocalFinance")
local Economy = require("systems.EconomySystem")
local Assessment = require("systems.AssessmentSystem")
local Building = require("systems.BuildingSystem")
local Config = require("config.GameConfig")
local checks, groups = 0, 0
local group = "bootstrap"
local marker = "MonthScheduleProbe:isolated-world"
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, message)
    checks = checks + 1
    assert(ok, "[MonthScheduleProbe] " .. group .. " #" .. checks .. " " .. message)
end
local function near(actual, expected, message)
    expect(type(actual) == "number" and math.abs(actual - expected) < 0.000001,
        message .. " actual=" .. tostring(actual) .. " expected=" .. tostring(expected))
end
local function copy(v, memo)
    if type(v) == "function" then return nil end
    if type(v) ~= "table" then return v end
    memo = memo or {}
    if memo[v] then return memo[v] end
    local out = {}; memo[v] = out
    for k, value in pairs(v) do
        if type(k) ~= "function" and type(value) ~= "function" then out[copy(k, memo)] = copy(value, memo) end
    end
    return out
end
local function difference(a, b, path, seen, reverse)
    path, seen, reverse = path or "$", seen or {}, reverse or {}
    if type(a) ~= type(b) then return path .. " type " .. type(a) .. "/" .. type(b) end
    if type(a) ~= "table" then
        if a ~= b then return path .. " " .. tostring(a) .. "/" .. tostring(b) end
        return nil
    end
    if seen[a] then return seen[a] ~= b and (path .. " alias") or nil end
    if reverse[b] then return path .. " reverse alias" end
    seen[a], reverse[b] = b, a
    for k, v in pairs(a) do
        local d = difference(v, b[k], path .. "[" .. tostring(k) .. "]", seen, reverse)
        if d then return d end
    end
    for k in pairs(b) do if a[k] == nil then return path .. " extra[" .. tostring(k) .. "]" end end
    return nil
end
local function equal(a, b, message)
    local d = difference(a, b)
    expect(not d, message .. (d and (" " .. d) or ""))
end
local function slot(fn, name)
    assert(type(debug.getupvalue) == "function" and type(debug.setupvalue) == "function", "需要真实debug upvalue，不能复制调度器凑绿")
    for i = 1, 200 do
        local key, value = debug.getupvalue(fn, i)
        if not key then break end
        if key == name then return i, value end
    end
    error("真实闭包缺少 " .. name .. "；请检查构建是否保留upvalue名称", 0)
end
local function child(fn, name) local _, value = slot(fn, name); return value end
-- 正常返回/断言异常均恢复；即使一项cleanup失败，仍尝试其余cleanup，不吞原始错误。
local function patched(body)
    ---@type function[]
    local undo = {}
    local function defer(fn) undo[#undo + 1] = fn end
    local function field(owner, key, value)
        local old = owner[key]
        defer(function() owner[key] = old; assert(owner[key] == old, "字段恢复失败 " .. tostring(key)) end)
        owner[key] = value
    end
    local function closure(fn, key, value)
        local i, old = slot(fn, key)
        defer(function()
            assert(debug.setupvalue(fn, i, old) == key)
            local _, actual = debug.getupvalue(fn, i)
            assert(actual == old, "闭包恢复失败 " .. key)
        end)
        assert(debug.setupvalue(fn, i, value) == key)
    end
    local ok, result = xpcall(function() return body(field, closure, defer) end, trace)
    local errors = {}
    for i = #undo, 1, -1 do
        local cleaned, err = xpcall(undo[i], trace)
        if not cleaned then errors[#errors + 1] = tostring(err) end
    end
    if not ok then table.insert(errors, 1, tostring(result)) end
    if #errors > 0 then error(table.concat(errors, "\nFINALLY: "), 0) end
    return result
end
-- 完全局部的合成时钟：推进秒/毫秒，不busy-wait、不睡眠、不修改引擎time。
local function clocks(field, closure)
    local c = { cpu = 0.0, wall = 0.0 }
    field(os, "clock", function() return c.cpu / 1000 end)
    closure(Work.start, "wallMs", function() return c.wall end)
    return c
end
local function test(name, fn)
    group, groups = name, groups + 1
    print("[MonthScheduleProbe] CASE " .. name)
    assert(not Work.isBusy(), "上一测试泄漏作业，不可偷偷丢弃后继续")
    patched(function(_, closure, defer)
        closure(Work.start, "barrier_", nil)
        defer(function() Work.shutdown() end)
        Work.configure(6, 256)
        fn()
        expect(not Work.isBusy(), "本组结束无遗留作业")
        Work.configure(6, 256)
    end)
    print("[MonthScheduleProbe] PASS " .. name)
end
local function bucketCount(s)
    local n = 0
    for _, count in ipairs(s.sliceBuckets) do n = n + count end
    equal(n, s.slices, "切片桶次数守恒")
end

local function schedulerTests()
    test("真实Monthly.seg多个短阶段共享同一6ms预算", function()
        patched(function(field, closure)
            local c = clocks(field, closure)
            local seg = child(Monthly.onNewMonth, "seg")
            closure(seg, "segs_", {})
            closure(seg, "segName_", "")
            closure(seg, "segStart_", 0)
            local reached = {}
            Work.start("short-segments", function()
                for i = 1, 5 do
                    c.cpu, c.wall = c.cpu + 0.2, c.wall + 0.2
                    seg("短阶段" .. i); reached[#reached + 1] = i
                end
            end)
            Work.pump()
            local s = Work.getStatus()
            equal(reached, { 1, 2, 3, 4, 5 }, "真实seg没有逐阶段必yield")
            equal({ s.status, s.slices, s.units, s.yieldsForced }, { "finished", 1, 5, 0 }, "五阶段一次pump完成")
            near(s.cpuMs, 1, "共享片累计CPU")
            bucketCount(s); Work.release()

            closure(seg, "segs_", {}); closure(seg, "segName_", ""); closure(seg, "segStart_", 0)
            local entered = {}
            Work.start("shared-budget", function()
                for i = 1, 4 do
                    entered[#entered + 1] = i
                    c.cpu, c.wall = c.cpu + 2, c.wall + 2
                    seg("预算阶段" .. i)
                end
            end)
            Work.pump(); s = Work.getStatus()
            equal(entered, { 1, 2, 3 }, "合计6ms在第三边界让出，不是各阶段重置预算")
            equal({ s.status, s.slices, s.units, s.yieldsTime, s.yieldsForced }, { "running", 1, 3, 1, 0 }, "共享时间预算真实触发")
            Work.pump(); s = Work.getStatus()
            equal(entered, { 1, 2, 3, 4 }, "续片不重做第三阶段")
            equal({ s.status, s.slices, s.units, s.yieldsTime }, { "finished", 2, 4, 1 }, "第二片复用剩余执行栈")
            near(s.cpuMs, 8, "四阶段CPU无重放")
            Work.release()
        end)
    end)

    test("16单元墙钟采样也共用6ms、超限才yield", function()
        patched(function(field, closure)
            local c = clocks(field, closure)
            local done = 0
            Work.start("wall-budget-sample", function()
                for _ = 1, 17 do
                    done = done + 1; c.wall = c.wall + 0.5
                    Work.checkpoint("wall.unit")
                end
            end)
            Work.pump()
            local s = Work.getStatus()
            equal({ done, s.status, s.units, s.yieldsTime, s.yieldsForced }, { 16, "running", 16, 1, 0 }, "CPU未涨但第16点墙钟8ms触发时间预算")
            near(s.cpuMs, 0, "墙钟预算不能伪算CPU")
            Work.pump(); s = Work.getStatus()
            equal({ done, s.status, s.units, s.slices }, { 17, "finished", 17, 2 }, "尾单位在下一片完成而非逐阶段空等")
            Work.release()
        end)
    end)

    test("maxUnits=1逐单位/完成后重复pump幂等/状态桶副本", function()
        patched(function(field, closure)
            clocks(field, closure); Work.configure(6, 1)
            local done, locks = {}, {}
            Work.setBarrier(function(locked) locks[#locks + 1] = locked end)
            Work.start("one-unit", function()
                for i = 1, 4 do done[#done + 1] = i; Work.checkpoint("unit." .. i) end
            end)
            for i = 1, 4 do
                Work.pump()
                local s = Work.getStatus()
                equal({ #done, s.units, s.slices, s.yieldsUnits, s.status }, { i, i, i, i, "running" }, "每pump只推进一个完整单位 " .. i)
                local original = copy(s)
                s.sliceBuckets[1], s.sliceBuckets[7], s.label = -123, -1, "poison"
                equal(Work.getStatus(), original, "running桶/外层字段不能污染作业")
            end
            expect(not pcall(Work.release), "最后单位已yield但尚未return不能release")
            Work.pump()
            local finished = copy(Work.getStatus())
            equal({ finished.status, finished.units, finished.slices }, { "finished", 4, 5 }, "尾return只占结束片、不增单位")
            local dirty = Work.getStatus(); dirty.sliceBuckets[1] = -1
            equal(Work.getStatus(), finished, "finished状态的桶仍隔离")
            for _ = 1, 4 do Work.pump() end
            equal(Work.getStatus(), finished, "死协程不能重新pump计时/重复执行")
            equal(done, { 1, 2, 3, 4 }, "业务单位仅各执行一次")
            Work.release()
            local last = copy(Work.getLastStatus())
            local external = Work.getLastStatus(); external.sliceBuckets[1], external.sliceBuckets[7] = -77, 88
            equal(Work.getLastStatus(), last, "已release的last嵌套桶不可被外部修改")
            for _ = 1, 3 do Work.pump() end
            equal(Work.getLastStatus(), last, "idle pump不覆盖last")
            equal(locks, { true, false }, "成对开关栅栏一次")
            bucketCount(last)
        end)
    end)

    test("failed不可release/重复pump不重做/显式fail不能伪finished", function()
        patched(function(field, closure)
            clocks(field, closure)
            local unlocks, attempts = 0, 0
            Work.setBarrier(function(locked) if not locked then unlocks = unlocks + 1 end end)
            for _, mode in ipairs({ "throw", "explicit" }) do
                Work.start("failure-" .. mode, function()
                    attempts = attempts + 1
                    if mode == "throw" then error("MONTH_SCHEDULE_EXPECTED_FAULT") end
                    Work.fail("MONTH_SCHEDULE_EXPLICIT_FAIL")
                end)
                Work.pump()
                local s = copy(Work.getStatus())
                equal(s.status, "failed", "错误保持failed " .. mode)
                expect(Work.isBusy() and Work.isFailed() and not Work.canMutate(), "失败保持外部保护锁")
                expect(tostring(s.error):find(mode == "throw" and "MONTH_SCHEDULE_EXPECTED_FAULT" or "MONTH_SCHEDULE_EXPLICIT_FAIL", 1, true), "保留错误原因")
                expect(not pcall(Work.release), "failed必须拒绝release")
                for _ = 1, 4 do Work.pump() end
                equal(Work.getStatus(), s, "失败后pump不再resume/改profile")
                equal(attempts, mode == "throw" and 1 or 2, "失败单位只执行一次")
                equal(unlocks, 0, "失败不得伪解锁")
                -- 仅结束这个被丢弃的测试世界，不是恢复半结算；下轮是全新局部作业。
                Work.shutdown()
                Work.setBarrier(function(locked) if not locked then unlocks = unlocks + 1 end end)
            end
        end)
    end)

    test("片间隔/CPU排除等待/最终unlockWall含解锁回调", function()
        patched(function(field, closure)
            local c = clocks(field, closure); c.wall = 100
            local clocksSeen, locks = {}, {}
            Work.setBarrier(function(locked)
                locks[#locks + 1] = locked
                if not locked then c.wall = c.wall + 17 end
            end)
            Work.start("gaps", function()
                c.cpu, c.wall = 2, 103
                clocksSeen[#clocksSeen + 1] = Work.clock() * 1000
                Work.checkpoint("gap.first", true)
                clocksSeen[#clocksSeen + 1] = Work.clock() * 1000
                c.cpu, c.wall = 5, 135
                Work.checkpoint("gap.second", true)
                clocksSeen[#clocksSeen + 1] = Work.clock() * 1000
                c.cpu, c.wall = 6, 180
            end)
            Work.pump(); c.wall = 128; Work.pump(); c.wall = 175; Work.pump()
            local s = Work.getStatus()
            equal(s.status, "finished", "墙钟夹具完整完成")
            near(s.gapMs, 65, "累计片间等待25+40ms")
            near(s.maxGapMs, 40, "最长片间等待")
            near(s.wallMs, 80, "完成墙钟含等待和片内耗时")
            near(s.cpuMs, 6, "CPU不计两片之间等待")
            near(clocksSeen[1], 2, "首次owner CPU时钟")
            near(clocksSeen[2], 2, "续片时owner时钟不跳入25ms墙钟等待")
            near(clocksSeen[3], 5, "第二续片不重复累计CPU")
            equal(s.sliceBuckets, { 3, 0, 0, 0, 0, 0 }, "三个短片全部落入≤6桶")
            c.wall = 190; Work.release(); s = Work.getLastStatus()
            near(s.unlockWallMs, 107, "最终解锁含return后10ms与解锁回调17ms")
            near(s.wallMs, 80, "完成墙钟不被最终解锁覆盖")
            equal(locks, { true, false }, "等待不额外开关屏障")
        end)
    end)

    test("overCpu/overWall严格超限与解锁后重算", function()
        patched(function(field, closure)
            local c = clocks(field, closure)
            Work.setBarrier(function(locked) if not locked then c.wall = c.wall + 1 end end)
            Work.start("at-limits", function() c.cpu, c.wall = 1200, 8000 end)
            Work.pump()
            local s = Work.getStatus()
            near(s.cpuMs, 1200, "CPU门槛恰为1200")
            equal({ s.overCpu, s.overWall }, { false, false }, "恰好1200/8000不算超限")
            Work.release(); s = Work.getLastStatus()
            equal({ s.overCpu, s.overWall, s.unlockWallMs }, { false, true, 8001 }, "解锁回调使最终墙钟在8001越线")
            local startCpu, startWall = c.cpu, c.wall
            Work.start("above-limits", function() c.cpu, c.wall = startCpu + 1201, startWall + 8001 end)
            Work.pump(); s = Work.getStatus()
            equal({ s.overCpu, s.overWall }, { true, true }, "两门槛超限均置flag")
            equal(s.sliceBuckets, { 0, 0, 0, 0, 0, 1 }, "长原子单元落>50ms桶，预算非硬实时")
            equal(s.maxUnitStage, "作业收尾", "无checkpoint长尾仍计最长单元")
            Work.release(); bucketCount(Work.getLastStatus())
        end)
    end)
end

local function localWorld(gs) assert(gs._monthScheduleProbe == marker, "测试终端拒绝非专项世界") end
local provinceIds = { 3, 9, 42, 55, 66, 77, 88, 101, 400, 900 }
local function fixture()
    local gs = { _monthScheduleProbe = marker, provinces = {}, factions = {}, battles = { [42] = { localOnly = true } },
        scheduleFinance = { accounts = { shared = { id = "shared", gold = 15 }, war = { id = "war", gold = 100 },
            light = { id = "light", gold = 7 }, auto = { id = "auto", gold = 10 } }, ledger = {}, attempts = {} } }
    for _, fid in ipairs({ 10, 20 }) do
        local ruler = { id = fid + 1000, factionId = fid, alive = true, age = 35,
            traits = { fid == 10 and "贪婪" or "公正" } }
        gs.factions[fid] = { id = fid, alive = true, leaderId = ruler.id, characters = { ruler } }
    end
    local function province(id, owner, population, stability, mood, account)
        gs.provinces[id] = { id = id, ownerId = owner, population = population, stability = stability, mood = mood,
            name = "调度夹具省" .. id, terrain = "平原", baseGold = id / 3 + 2, baseFood = 20,
            garrison = 0, scheduleAccount = account, quotaPaid = 1.25 }
    end
    province(3, 10, 10000, 59, 45, "shared")
    province(9, 10, 20000, 29, 48, "shared")
    province(42, 20, 10000, 61, 55, "war")
    province(55, 10, 8000, 99, 99, "light")
    province(66, 20, 6000, nil, nil, "auto")
    province(77, 10, 1000, 40, 45, nil)
    province(88, 20, 1000, 0, 0, nil)
    province(101, nil, 1000, 15, 10, nil)
    province(400, 10, 10000, 73, 74, "shared"); gs.provinces[400].isOcean = true
    province(900, 20, 10000, 83, 84, "war"); gs.provinces[900].isWasteland = true
    gs.provinces[3].orderMaintain, gs.provinces[3].orderLevel, gs.provinces[3].garrison = true, 3, 1000
    gs.provinces[9].orderMaintain, gs.provinces[9].orderLevel, gs.provinces[9].garrison = true, 2, 2000
    gs.provinces[9].terrain = "丘陵"
    gs.provinces[42].orderMaintain, gs.provinces[42].orderLevel, gs.provinces[42].garrison = true, 2, 20000
    gs.provinces[55].orderMaintain, gs.provinces[55].orderLevel = true, 1
    gs.provinces[66].orderLevel = -1
    gs.provinces[77].occupiedBy = 20
    gs.provinces[88].orderMaintainOff = true
    gs.provinces[101].orderMaintain, gs.provinces[101].orderLevel = true, 2
    gs.buildingState = { provinces = { ["3"] = { buildings = { yamen = { active = true, condition = 100, level = 1 } } } } }
    -- 只控制夹具省份容器输入遍历；不patch全局pairs，也绝不排序流水/返回数组凑等价。
    setmetatable(gs.provinces, { __pairs = function(t)
        local i = 0
        return function()
            i = i + 1; local id = provinceIds[i]
            if id then return id, t[id] end
        end
    end })
    return gs
end
local function rules(field)
    local order = copy(Config.ProvinceOrder)
    order.ORDER_DEFAULT, order.MOOD_DEFAULT = 60, 60
    order.ORDER_MIN, order.ORDER_MAX, order.MOOD_MIN, order.MOOD_MAX = 0, 100, 0, 100
    order.UPKEEP_PER_POP, order.UPKEEP_ORDER_GAIN, order.ORDER_DECAY = 0.0005, 1, -1
    order.ORDER_MAINTAIN_DEFAULT, order.ORDER_AUTO_MAINTAIN = 2, true
    order.ORDER_MAINTAIN_LEVELS = { { costMul = 0, gainMul = 0 }, { costMul = 0.5, gainMul = 1 },
        { costMul = 1, gainMul = 2 }, { costMul = 2, gainMul = 4 } }
    order.ORDER_HIGH, order.ORDER_LOW, order.MOOD_NEUTRAL = 60, 30, 50
    order.MOOD_ORDER_HIGH_GAIN, order.MOOD_ORDER_LOW_HIT, order.MOOD_RECOVERY = 1, -2, 1
    order.ORDER_WAR_HIT, order.MOOD_WAR_HIT = -5, -3
    field(Config, "ProvinceOrder", order)
    local assessment = copy(Config.Assessment)
    assessment.QUOTA_RATIO, assessment.QUOTA_EMPEROR_GREED, assessment.QUOTA_EMPEROR_MAX = 1, 0.3, 1.6
    field(Config, "Assessment", assessment)
end
local function terminals(field, gs, calls)
    field(Finance, "payment", function(world, pid)
        localWorld(world); assert(world == gs)
        local p = assert(world.provinces[pid])
        local account = p.scheduleAccount and world.scheduleFinance.accounts[p.scheduleAccount] or nil
        calls[#calls + 1] = { name = "Finance.payment", pid = pid, account = account and account.id }
        return account
    end)
    field(Finance, "debit", function(world, id, amount, reason)
        localWorld(world); assert(world == gs and reason == "治安维护" and amount > 0)
        local account = assert(world.scheduleFinance.accounts[id], "不是夹具账户")
        local before = account.gold
        local paid = before >= amount
        world.scheduleFinance.attempts[#world.scheduleFinance.attempts + 1] = { id = id, amount = amount, before = before, paid = paid }
        if paid then
            account.gold = before - amount
            world.scheduleFinance.ledger[#world.scheduleFinance.ledger + 1] = { id = id, amount = -amount, before = before, after = account.gold, reason = reason }
        end
        calls[#calls + 1] = { name = "Finance.debit", id = id, amount = amount, paid = paid }
        return paid
    end)
end
-- 只包装观测并委托原函数，不把quota/order/建筑/国君系数替成假实现。
local function observe(field, owner, key, label, gs, calls)
    ---@type function
    local original = assert(owner[key])
    field(owner, key, function(...)
        local args = table.pack(...)
        local semantic = {}
        for i = 1, args.n do semantic[i] = args[i] == gs and "world" or copy(args[i]) end
        calls[#calls + 1] = { name = label, args = semantic, n = args.n }
        local result = table.pack(original(...))
        calls[#calls + 1] = { name = label .. ":return", values = copy(result) }
        return table.unpack(result, 1, result.n)
    end)
end
local function execute(quota, order, sliced, reference)
    return patched(function(field, closure)
        clocks(field, closure); rules(field)
        local gs, calls, boundaries, results = fixture(), {}, {}, {}
        terminals(field, gs, calls)
        field(math, "random", function() error("Quota/Order专项不应消费随机数", 0) end)
        -- 恢复Quota首次查询的lazy Assessment槽，避免把运行痕迹遗留到后续专项。
        local assessment = child(quota.targetFor, "assessment")
        closure(assessment, "AssessmentSystem_", child(assessment, "AssessmentSystem_"))
        for _, spec in ipairs({ { quota, "ensure", "quota.ensure" }, { quota, "targetFor", "quota.targetFor" },
            { Assessment, "quotaRatio", "assessment.quotaRatio" }, { Economy, "getProvinceIncome", "economy.getProvinceIncome" },
            { order, "ensure", "order.ensure" }, { order, "maintenanceCost", "order.maintenanceCost" },
            { order, "maintainLevel", "order.maintainLevel" }, { order, "orderGain", "order.orderGain" },
            { Building, "effects", "building.effects" } }) do
            observe(field, spec[1], spec[2], spec[3], gs, calls)
        end
        local checkpoint = Work.checkpoint
        field(Work, "checkpoint", function(stage, force)
            expect(stage == "quota.province" or stage == "quota.scan" or stage == "quota.complete"
                or stage == "order.province" or stage == "order.complete", "仅预定安全点，不在扣钱/民心半步yield")
            boundaries[#boundaries + 1] = { stage = stage, world = copy(gs), calls = copy(calls) }
            return checkpoint(stage, force)
        end)
        local function body()
            results.quota = table.pack(quota.refreshAll(gs))
            results.order = table.pack(order.processMonth(gs, { year = -770, month = 2 }))
        end
        if sliced then
            Work.configure(6, 1); Work.start("real-quota-order", body)
            for i = 1, #reference.boundaries do
                Work.pump()
                local s = Work.getStatus()
                equal({ s.status, s.units, s.slices, #boundaries }, { "running", i, i, i }, "真实系统每泵只推进一个安全单元 " .. i)
                expect(not Work.canMutate(), "外部观测时保护锁仍在")
                local expected = assert(reference.boundaries[i], "同步参考缺边界")
                equal(boundaries[i], expected, "片后完整省事务/轨迹与同步该边界严格相等 " .. i)
                equal(gs, expected.world, "泵返回时不能暴露维护扣款/治安/民心半事务 " .. i)
                if expected.stage:find("quota.", 1, true) == 1 then
                    expect(results.quota == nil, "quota.complete也须续片return才暴露计数")
                else
                    equal(results.quota, reference.results.quota, "进入Order前quota返回值已完整赋值")
                end
                expect(results.order == nil, "order.complete让出后尚未return")
            end
            Work.pump()
            equal(Work.getStatus().status, "finished", "全部逐省事务之后才结束")
            local before = copy({ gs = gs, calls = calls, results = results, profile = Work.getStatus() })
            for _ = 1, 3 do Work.pump() end
            equal({ gs = gs, calls = calls, results = results, profile = Work.getStatus() }, before, "重复pump不重复维护/流水/返回")
            Work.release()
        else
            body()
            expect(not Work.isBusy(), "同步接口安全点零作业副作用")
        end
        return { world = copy(gs), calls = copy(calls), results = copy(results), boundaries = boundaries }
    end)
end
local function businessOracle(result)
    local gs, stats = result.world, result.results.order[1]
    equal(result.results.quota, { [1] = 7, n = 1 }, "真实refreshAll只返回7个有主陆地省")
    equal(result.results.order.n, 1, "processMonth返回个数不变")
    equal(stats, { maintained = 4, unpaid = 2, war = 1, suppressed = 3 }, "成功/不足/战争/驻军统计独立期望")
    for pid, values in pairs({ [3] = { 65, 46.5 }, [9] = { 28, 47 }, [42] = { 58, 57 },
        [55] = { 100, 100 }, [66] = { 62, 61 }, [77] = { 39, 46 }, [88] = { 0, 0 }, [101] = { 14, 8 } }) do
        near(gs.provinces[pid].stability, values[1], "独立治安期望 " .. pid)
        near(gs.provinces[pid].mood, values[2], "独立民心完整事务期望 " .. pid)
    end
    equal(gs.provinces[9].orderMaintain, false, "不足时关闭当月维护")
    expect(gs.provinces[9].orderMaintainOff ~= true, "不足不得冒充主动关闭")
    equal({ gs.provinces[66].orderMaintain, gs.provinces[66].orderLevel }, { true, 2 }, "自动维护补中档")
    equal(gs.provinces[77].orderMaintain, false, "被占领省不自动开维护")
    equal(gs.provinces[88].orderMaintainOff, true, "保留玩家主动关闭")
    equal(gs.provinces[101].quotaTarget, 0, "无主陆地补零但不计算定额")
    for _, pid in ipairs({ 3, 9, 42, 55, 66, 77, 88 }) do
        local p = gs.provinces[pid]
        local ratio = p.ownerId == 10 and 1.45 or 0.5
        local terrain = pid == 9 and 0.9 or 1
        near(p.quotaTarget, (pid / 3 + 2) * terrain * ratio, "真实国君性格/地形定额 " .. pid)
        near(p.quotaPaid, 1.25, "重算不重复收款/清已缴 " .. pid)
    end
    local untouched = fixture()
    for _, pid in ipairs({ 400, 900 }) do equal(gs.provinces[pid], untouched.provinces[pid], "海洋/废土全部字段不改 " .. pid) end
    equal(gs.scheduleFinance.ledger, {
        { id = "shared", amount = -10, before = 15, after = 5, reason = "治安维护" },
        { id = "war", amount = -5, before = 100, after = 95, reason = "治安维护" },
        { id = "light", amount = -2, before = 7, after = 5, reason = "治安维护" },
        { id = "auto", amount = -3, before = 10, after = 7, reason = "治安维护" },
    }, "流水逐笔原序独立核算、失败无扣款")
    equal(gs.scheduleFinance.attempts[2], { id = "shared", amount = 10, before = 5, paid = false }, "共享账户前省支出后省不足、不重排")
    local counts = {}
    for _, call in ipairs(result.calls) do counts[call.name] = (counts[call.name] or 0) + 1 end
    equal(counts["quota.targetFor"], 7, "真实targetFor逐有主陆省调用")
    equal(counts["assessment.quotaRatio"], 2, "真实国君系数每国一次、不是逐省重扫")
    equal(counts["building.effects"], 4, "四个成功维护省真实读取建筑效果")
end
local function baseline(variable, bytes, fingerprint, key, current)
    local source = os.getenv and os.getenv(variable)
    if not source or source == "" then
        print("[MonthScheduleProbe] SKIP " .. variable .. " 未注入；当前真实同步/切片对照仍必跑，不宣称旧版通过")
        return nil
    end
    source = source:gsub("\n+$", "")
    local hash = 2166136261
    for i = 1, #source do hash = ((hash ~ source:byte(i)) * 16777619) & 0xffffffff end
    expect(#source == bytes and hash == fingerprint, "旧源码不是3a9e819全文 " .. variable)
    print(string.format("[MonthScheduleProbe] SOURCE %s 3a9e819 bytes=%d FNV1a=%08x", variable, #source, hash))
    local chunk, err = load(source, "@3a9e819/" .. variable, "t", _G)
    expect(chunk ~= nil, "旧源码编译失败 " .. tostring(err))
    local module = assert(chunk)()
    expect(type(module) == "table" and type(module[key]) == "function" and module[key] ~= current[key], "旧/当前必须独立真实闭包")
    return module
end
local function run()
    schedulerTests()
    local sync = {}
    test("真实Quota/Order同步与逐省切片完整世界/返回/流水原序", function()
        sync = execute(Quota, Order, false)
        equal(#sync.boundaries, 17, "7有主陆省+quota.complete+8陆省+order.complete，不为空省逐个yield")
        local expectedStages = { "quota.province", "quota.province", "quota.province", "quota.province",
            "quota.province", "quota.province", "quota.province", "quota.complete",
            "order.province", "order.province", "order.province", "order.province",
            "order.province", "order.province", "order.province", "order.province", "order.complete" }
        for i, point in ipairs(sync.boundaries) do
            equal(point.stage, expectedStages[i], "阶段安全点顺序 " .. i)
        end
        businessOracle(sync)
        local sliced = execute(Quota, Order, true, sync)
        equal(sliced, sync, "当前真实同步/切片全部字段、返回、业务轨迹与安全点严格相等")
        businessOracle(sliced)
    end)
    test("空省16点分组扫描/尾complete不逐空省yield", function()
        patched(function(field, closure)
            clocks(field, closure)
            for _, count in ipairs({ 0, 15, 16, 17, 32, 35 }) do
                local function emptyWorld()
                    local gs = { _monthScheduleProbe = marker, provinces = {}, factions = {} }
                    for id = 1, count do
                        gs.provinces[id] = { id = id, ownerId = 10,
                            isOcean = id % 2 == 0, isWasteland = id % 2 ~= 0,
                            quotaTarget = 99, quotaPaid = 7, stability = 81, mood = 82 }
                    end
                    setmetatable(gs.provinces, { __pairs = function(t)
                        local i = 0
                        return function()
                            i = i + 1
                            if i <= count then return i, t[i] end
                        end
                    end })
                    return gs
                end
                local stages = {}
                for _ = 1, math.floor(count / 16) do stages[#stages + 1] = "quota.scan" end
                stages[#stages + 1], stages[#stages + 2] = "quota.complete", "order.complete"
                local active = { world = emptyWorld(), boundaries = {}, results = {} }
                local checkpoint = Work.checkpoint
                -- 仅观测真实安全点；最后一组结束前恢复包装，避免不同夹具层层相套。
                patched(function(replace)
                    replace(Work, "checkpoint", function(stage, force)
                        expect(stage == "quota.scan" or stage == "quota.complete" or stage == "order.complete",
                            "全海洋/废土不得冒出province事务 " .. count)
                        active.boundaries[#active.boundaries + 1] = { stage = stage, world = copy(active.world) }
                        return checkpoint(stage, force)
                    end)
                    local function body()
                        active.results.quota = table.pack(Quota.refreshAll(active.world))
                        active.results.order = table.pack(Order.processMonth(active.world, { year = -770, month = 2 }))
                    end
                    local original = copy(active.world)
                    body()
                    local reference = copy(active)
                    equal(active.world, original, "空省同步完整字段不改 " .. count)
                    equal(active.results, { quota = { [1] = 0, n = 1 }, order = {
                        [1] = { maintained = 0, unpaid = 0, war = 0 }, n = 1 } }, "空省真实返回 " .. count)
                    equal(#active.boundaries, #stages, "16省一scan加两尾点 " .. count)
                    for i, point in ipairs(active.boundaries) do equal(point.stage, stages[i], "空扫描标签原序 " .. count .. "/" .. i) end
                    active = { world = emptyWorld(), boundaries = {}, results = {} }
                    Work.configure(6, 1); Work.start("empty-scan-" .. count, body)
                    for i, stage in ipairs(stages) do
                        Work.pump()
                        local s = Work.getStatus()
                        equal({ s.status, s.units, s.slices, #active.boundaries }, { "running", i, i, i }, "空扫描精确逐安全单元 " .. count .. "/" .. i)
                        equal(active.boundaries[i], reference.boundaries[i], "空扫描同步/片边界严格相等 " .. count .. "/" .. i)
                        equal(active.world, original, "空扫描yield无数据变更 " .. count .. "/" .. i)
                        if stage ~= "order.complete" then expect(active.results.quota == nil, "quota.complete尚未return") end
                        expect(active.results.order == nil, "order.complete尚未return")
                    end
                    Work.pump()
                    equal({ Work.getStatus().status, Work.getStatus().slices }, { "finished", #stages + 1 }, "空扫描无需逐省空等 " .. count)
                    equal(active, reference, "空扫描真实同步/切片世界边界返回全部相等 " .. count)
                    local finished = copy(Work.getStatus())
                    Work.pump(); equal(Work.getStatus(), finished, "空扫描finished重复pump幂等")
                    Work.release()
                end)
            end
        end)
    end)
    test("可选3a9e819真实旧源码与当前同步/切片等价", function()
        local oldQuota = baseline("MONTH_SCHEDULE_OLD_QUOTA", 5380, 0x8453b758, "refreshAll", Quota)
        local oldOrder = baseline("MONTH_SCHEDULE_OLD_ORDER", 13221, 0x4f2ee5f8, "processMonth", Order)
        if oldQuota or oldOrder then
            local old = execute(oldQuota or Quota, oldOrder or Order, false)
            equal(old.world, sync.world, "已注入旧阶段完整世界严格相等")
            equal(old.results, sync.results, "已注入旧阶段返回严格相等")
            equal(old.calls, sync.calls, "已注入旧阶段真实业务调用/返回原序相等")
            businessOracle(old)
            print("[MonthScheduleProbe] BASELINE范围 quota=" .. tostring(oldQuota ~= nil) .. " order=" .. tostring(oldOrder ~= nil) .. "；共用当前真实依赖，不是全仓旧版本")
        end
    end)
    test("finally强制故障恢复clock/upvalue/字段且无全局测试变量", function()
        local beforeClock, beforeWall = os.clock, child(Work.start, "wallMs")
        local beforeDebit, beforeRules = Finance.debit, Config.ProvinceOrder
        local ok, err = pcall(function()
            patched(function(field, closure)
                clocks(field, closure); field(Finance, "debit", function() error("unused") end)
                field(Config, "ProvinceOrder", {})
                error("MONTH_SCHEDULE_FINALLY_SENTINEL")
            end)
        end)
        expect(not ok and tostring(err):find("MONTH_SCHEDULE_FINALLY_SENTINEL", 1, true), "故障必须传播不假PASS")
        expect(os.clock == beforeClock and child(Work.start, "wallMs") == beforeWall, "合成时钟终于恢复")
        expect(Finance.debit == beforeDebit and Config.ProvinceOrder == beforeRules, "终端/配置表identity恢复")
    end)
end

function Start()
    assert(not Work.isBusy(), "必须独立专项入口，拒绝挂在玩家正在月结的世界")
    checks, groups = 0, 0
    -- 保存已有barrier、last/profile、预算；只丢弃本测试的失败作业，不动玩家世界。
    patched(function(_, closure, defer)
        closure(Work.start, "job_", nil)
        closure(Work.start, "barrier_", nil)
        closure(Work.getLastStatus, "last_", {})
        closure(Work.configure, "budgetMs_", 6)
        closure(Work.configure, "maxUnits_", 256)
        defer(function() Work.shutdown(); Work.configure(6, 256) end)
        run()
        equal({ child(Work.configure, "budgetMs_"), child(Work.configure, "maxUnits_") }, { 6, 256 }, "测试默认维持6ms/256而非旧32")
    end)
    print(string.format("[MonthScheduleProbe] %d组 %d断言 ALL PASS（本地逻辑，不是手机性能/完整月结验收；缺旧源码明确SKIP）", groups, checks))
end
