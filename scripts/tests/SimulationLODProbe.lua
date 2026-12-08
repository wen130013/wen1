-- SimulationLOD独立专项，沿用MonthOptimizationProbe局部世界/xpcall模板；不加载main、不写存档。
local LOD = require("systems.SimulationLOD")
local Context = require("core.PlayerContext")
local checks, groups, failures = 0, 0, 0

local function expect(ok, message)
    assert(ok, message)
    checks = checks + 1
end

local function test(name, fn)
    groups = groups + 1
    local ok, err = xpcall(fn, function(e) return debug.traceback(tostring(e), 2) end)
    if ok then print("[SimulationLODProbe] PASS " .. name)
    else failures = failures + 1; print("[SimulationLODProbe] FAIL " .. name .. " " .. err) end
end

local function fixture()
    local hero = { id = 1, factionId = 10, alive = true, age = 30, householdId = "home:1", houseId = "house:1",
        personal = { provinceId = 101, gold = 4.1 }, spouseId = 2, parentId = 3, childIds = { 4 } }
    local gs = { playerCharacterId = 1, playerFactionId = 10, factions = {}, provinces = {
        [101] = { ownerId = 10, neighbors = { 102 } },
        [102] = { ownerId = 20, neighbors = { 101 } },
        [103] = { ownerId = 30, neighbors = {} },
        [104] = { ownerId = 40, neighbors = {} },
        [105] = { ownerId = 50, neighbors = {} },
    }, wanderers = {}, relations = { [10] = { [30] = { ally = true } } } }
    gs.factions[10] = { id = 10, alive = true, leaderId = 1, characters = { hero,
        { id = 2, factionId = 10, personal = { provinceId = 103 } },
        { id = 3, factionId = 10 }, { id = 4, factionId = 10 },
        { id = 5, factionId = 10 },
        { id = 6, factionId = 10, householdId = "home:1" },
    } }
    for fid = 20, 50, 10 do
        gs.factions[fid] = { id = fid, alive = true, leaderId = fid, characters = {
            { id = fid, factionId = fid, age = 30, personal = { provinceId = 100 + fid / 10 } },
        } }
    end
    gs.wanderers = { { id = 70, personal = { provinceId = 101 } },
        { id = 71, houseId = "house:1", personal = { provinceId = 104 } },
        { id = 72, personal = { provinceId = 104 } },
        { id = 73, alive = false },
    }
    return gs, hero
end

local function clone(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, item in pairs(value) do result[key] = clone(item) end
    return result
end

local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for key, value in pairs(a) do if not same(value, b[key]) then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

local function tier(lod, kind, id, expected)
    expect(lod:classify(kind, id) == expected, kind .. tostring(id) .. " 等级不符")
end

local function run()
    test("三档真实关联/稀疏国家/侠客/亲属", function()
        local gs = fixture()
        local lod = LOD.new(gs, { logging = true })
        lod:beginMonth({ year = -770, month = 1 })
        for _, id in ipairs({ 1, 2, 3, 4, 6, 70 }) do tier(lod, "person", id, LOD.CORE) end
        for _, id in ipairs({ 5, 20, 30, 71 }) do tier(lod, "person", id, LOD.RELATED) end
        for _, id in ipairs({ 40, 50, 72 }) do tier(lod, "person", id, LOD.REMOTE) end
        tier(lod, "faction", 10, LOD.CORE)
        tier(lod, "faction", 20, LOD.RELATED)
        tier(lod, "faction", 30, LOD.RELATED)
        tier(lod, "faction", 40, LOD.REMOTE)
        expect(lod:classify("person", 73) == nil, "死亡人物被调度")
        expect(lod:classify("faction", 11) == nil, "空国家被调度")
    end)

    test("任务反向关联/课程/婚配不混用国家省人物ID", function()
        local gs, hero = fixture()
        local worker = gs.factions[40].characters[1]
        worker.personal.taskId = "task:1"
        gs.familyState = { tasks = { ["task:1"] = { id = "task:1", workerId = 40, targetId = 1,
            kind = "mediate", status = "active", factionId = 40 } }, proposals = { ["1"] = { fromId = 50, toId = 1 } },
            professions = { courses = { ["course:1"] = { status = "active", teacherId = 72,
                students = { ["71"] = { studentId = 71, status = "active", payer = { payerId = 1 } } } } } } }
        local lod = LOD.new(gs)
        lod:beginMonth({ year = 1, month = 1 })
        for _, id in ipairs({ 40, 50, 71, 72 }) do tier(lod, "person", id, LOD.CORE) end
        tier(lod, "faction", 40, LOD.CORE)
        -- 同一个targetId在非调解工作中不按人物目标解释，失效任务不能提升。
        gs.familyState.tasks["task:1"].kind = "work"
        gs.familyState.proposals = {}
        gs.familyState.professions.courses = {}
        local fresh = LOD.new(gs)
        fresh:beginMonth({ year = 1, month = 1 })
        tier(fresh, "person", 40, LOD.REMOTE)
        gs.familyState.tasks["task:1"].kind = "mediate"
        worker.personal.taskId = nil
        fresh:beginMonth({ year = 1, month = 2 })
        tier(fresh, "person", 40, LOD.REMOTE)
        expect(hero.personal.gold == 4.1, "任务关联改变金钱")
    end)

    test("战争备战保守升档/只读canonical盟约", function()
        local gs = fixture()
        gs.wars = { ["40_50"] = { aId = 40, dId = 50 } }
        gs.warPrep = { ["20>30"] = { attackerId = 20, targetId = 30, monthsLeft = 0 } }
        local lod = LOD.new(gs)
        lod:beginMonth({ year = 1, month = 1 })
        for _, id in ipairs({ 20, 30, 40, 50 }) do
            tier(lod, "faction", id, LOD.CORE)
            tier(lod, "person", id, LOD.CORE)
        end
        expect(gs.warPrep["20>30"].monthsLeft == 0, "LOD推进备战")
        expect(gs.relations[40] == nil, "查询lazy创建关系")
    end)

    test("默认1/3/6月检查频率与负年份错峰", function()
        local gs = fixture()
        local lod = LOD.new(gs)
        local counts, first, last = {}, {}, {}
        for m = 1, 24 do
            local year = -771 + math.floor((m - 1) / 12)
            local month = (m - 1) % 12 + 1
            lod:beginMonth({ year = year, month = month })
            for _, id in ipairs({ 2, 5, 72 }) do
                if lod:shouldRun("person", id, "person.social") then
                    counts[id] = (counts[id] or 0) + 1
                    first[id] = first[id] or m
                    if last[id] then expect(m - last[id] <= (id == 2 and 1 or id == 5 and 3 or 6), "超过最长等待") end
                    last[id] = m
                    expect(lod:markRun("person", id, "person.social"), "应能提交")
                    local due, reason = lod:shouldRun("person", id, "person.social")
                    expect(not due and reason == "already-ran", "同月重复检查")
                end
            end
        end
        expect(counts[2] == 24 and counts[5] == 8 and counts[72] == 4, "1/3/6周期不符")
        expect(first[5] <= 3 and first[72] <= 6, "首次等待过长")
        local stats = lod:getStats(); stats.committed = 999
        expect(lod:getStats().committed ~= 999, "统计副本泄露")
    end)

    test("远方实体错峰/按通道隔离/查询不消费", function()
        local gs = fixture()
        gs.wanderers = {}
        for id = 100, 159 do gs.wanderers[#gs.wanderers + 1] = { id = id } end
        local lod, buckets = LOD.new(gs), {}
        for month = 1, 6 do
            lod:beginMonth({ year = 1, month = month })
            buckets[month] = 0
            for id = 100, 159 do
                local due = lod:shouldRun("person", id, "person.social")
                if due then
                    expect(lod:shouldRun("person", id, "person.social"), "查询误消费")
                    expect(lod:markRun("person", id, "person.social"), "提交失败")
                    buckets[month] = buckets[month] + 1
                end
            end
        end
        for month = 1, 6 do expect(buckets[month] == 10, "所有远方集中同月") end
        lod:beginMonth({ year = 2, month = 1 })
        expect(lod:wake("person", 100, "测试"), "唤醒失败")
        expect(lod:markRun("person", 100, "person.social"), "社交应到期")
        expect(lod:shouldRun("person", 100, "person.plan"), "不同通道互相去重")
    end)

    test("自定义31月周期仍按ID分散", function()
        local gs = fixture()
        gs.wanderers = {}
        for id = 100, 130 do gs.wanderers[#gs.wanderers + 1] = { id = id } end
        local lod = LOD.new(gs, { intervals = { remote = 31 } })
        local total = 0
        for m = 1, 31 do
            lod:beginMonth({ year = math.floor((m - 1) / 12), month = (m - 1) % 12 + 1 })
            local eligible = 0
            for id = 100, 130 do
                if lod:shouldRun("person", id, "person.social") then
                    expect(lod:markRun("person", id, "person.social"), "自定义周期提交失败")
                    eligible = eligible + 1
                end
            end
            expect(eligible == 1, "周期31时ID散列退化为同槽")
            total = total + eligible
        end
        expect(total == 31, "自定义周期漏掉实体")
    end)

    test("唤醒去重/下月保留/晋档立即/降档缓冲", function()
        local gs = fixture()
        local lod = LOD.new(gs)
        lod:beginMonth({ year = 1, month = 1 })
        expect(lod:wake("person", 72, "任务变化"), "唤醒失败")
        expect(lod:markRun("person", 72, "person.social"), "唤醒未生效")
        lod:wake("person", 72, "本月又有变化")
        expect(not lod:shouldRun("person", 72, "person.social"), "唤醒突破同月去重")
        lod:beginMonth({ year = 1, month = 2 })
        local due, reason = lod:shouldRun("person", 72, "person.social")
        expect(due and reason == "wake", "迟到唤醒未保留")
        expect(lod:markRun("person", 72, "person.social"), "唤醒提交失败")
        gs.wanderers[3].personal.provinceId = 101
        lod:beginMonth({ year = 1, month = 3 })
        tier(lod, "person", 72, LOD.CORE)
        expect(lod:shouldRun("person", 72, "person.social"), "晋档未立即允许")
        gs.wanderers[3].personal.provinceId = 104
        for month = 4, 5 do lod:beginMonth({ year = 1, month = month }); tier(lod, "person", 72, LOD.CORE) end
        lod:beginMonth({ year = 1, month = 6 })
        tier(lod, "person", 72, LOD.REMOTE)
    end)

    test("快照显式失效/同月刷新不重跑/回退不追补", function()
        local gs = fixture()
        local lod = LOD.new(gs)
        lod:beginMonth({ year = -770, month = 12 })
        expect(lod:markRun("person", 2, "person.social"), "核心首次检查")
        lod:beginMonth({ year = -770, month = 12 })
        expect(not lod:shouldRun("person", 2, "person.social"), "同月刷新重复")
        lod:invalidate()
        local due, reason = lod:shouldRun("person", 2, "person.social")
        expect(not due and reason == "refresh-required", "失效仍可调度")
        lod:beginMonth({ year = -769, month = 1 })
        expect(lod:markRun("person", 2, "person.social"), "跨年断档")
        lod:beginMonth({ year = -760, month = 1 })
        expect(lod:wake("person", 72, "跳过多年"), "跳月后唤醒失败")
        expect(lod:markRun("person", 72, "person.social"), "跳月未检查")
        expect(not lod:shouldRun("person", 72, "person.social"), "重放多年积压")
        lod:beginMonth({ year = -770, month = 1 })
        expect(lod:shouldRun("person", 2, "person.social"), "时间回退未清历史")
    end)

    test("身份epoch/换局/同ID换对象在重建后清标记", function()
        local gs = fixture()
        local lod = LOD.new(gs)
        lod:beginMonth({ year = 1, month = 1 })
        lod:markRun("person", 2, "person.social")
        expect(Context.bind(gs, 2), "切换主角失败")
        expect(not lod:isCurrent(), "epoch变化未失效")
        expect(Context.bind(gs, 1), "切回主角失败")
        expect(not lod:isCurrent(), "A-B-A未失效")
        lod:beginMonth({ year = 1, month = 1 })
        expect(lod:markRun("person", 2, "person.social"), "新身份沿用旧标记")
        local replacement = clone(gs.factions[10].characters[2])
        gs.factions[10].characters[2] = replacement
        lod:beginMonth({ year = 1, month = 1 })
        expect(lod:shouldRun("person", 2, "person.social"), "同ID换人物沿用旧记录")
        gs.factions = clone(gs.factions)
        expect(not lod:isCurrent(), "换局根对象未失效")
        lod:beginMonth({ year = 1, month = 1 })
        expect(lod:shouldRun("person", 2, "person.social"), "换局沿用标记")
    end)

    test("旁观/失效旧record/无国籍主角/非法ID与通道", function()
        local gs = fixture()
        gs.playerCharacterId = nil
        gs.playerCharacterRecord = { id = 999, factionId = 10 }
        local lod = LOD.new(gs)
        lod:beginMonth({ year = 1, month = 1 })
        tier(lod, "person", 72, LOD.CORE)
        gs.playerCharacterId = 999
        lod:beginMonth({ year = 1, month = 2 })
        tier(lod, "person", 72, LOD.CORE)
        gs.playerCharacterId = 70
        lod:beginMonth({ year = 1, month = 3 })
        tier(lod, "person", 70, LOD.CORE)
        tier(lod, "person", 72, LOD.REMOTE)
        for _, id in ipairs({ 0, -1, 0.5, math.huge, "72" }) do
            expect(lod:classify("person", id --[[@as any]]) == nil, "非法ID")
        end
        local due, reason = lod:shouldRun("faction", 10, "economy.settle")
        expect(not due and reason == "unsupported-channel", "必要结算被降频")
        expect(not lod:shouldRun("person", 70, "faction.build"), "实体种类混用")
        expect(not lod:wake("province", 101, "无通道"), "非法种类唤醒")
        expect(not pcall(function() LOD.new(gs, { intervals = { remote = 0 } }) end), "非法周期未拒绝")
        expect(not pcall(function() lod:beginMonth({ year = 1, month = 0 }) end), "非法月份未拒绝")
    end)

    test("世界深比较只读/随机调用序列不变/模块未自动接入", function()
        local gs = fixture()
        local before = clone(gs)
        math.randomseed(20261101)
        local expected = math.random()
        math.randomseed(20261101)
        local lod = LOD.new(gs, { logging = true })
        for month = 1, 12 do
            lod:beginMonth({ year = 1, month = month })
            for _, id in ipairs({ 2, 5, 72 }) do
                if lod:shouldRun("person", id, "person.social") then lod:markRun("person", id, "person.social") end
            end
            lod:wake("person", 72, "专项")
        end
        expect(math.random() == expected, "LOD消耗游戏随机数")
        expect(same(gs, before), "LOD修改业务世界")
        lod:reset()
        expect(not lod:isCurrent(), "reset仍有效")
        expect(next(lod:getStats()) == nil, "reset统计未清")
    end)
end

function Start()
    print("[SimulationLODProbe] BEGIN 独立局部世界，不写玩家存档")
    run()
    print(string.format("[SimulationLODProbe] SUMMARY %d组 %d断言 %d失败", groups, checks, failures))
    assert(failures == 0, "SimulationLOD专项失败")
    print("[SimulationLODProbe] ALL PASS")
end
