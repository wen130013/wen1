-- 月结去重专项：只造局部世界，不加载main、不写存档、不修改生产模块源码。
-- 主调用将 git show 4e54d1b:scripts/ai/AIManager.lua / systems/PersonAI.lua 的源码全文
-- 注入 MONTH_BASELINE_AI / MONTH_BASELINE_PERSON；不是文件路径，不访问外部依赖。
-- 第四项Finance.available基线由MONTH_BASELINE_FINANCE注入改前LocalFinance.lua全文。
-- 官方统一构建后入口 tests/MonthOptimizationProbe.lua；ALL PASS只是逻辑等价，不是手机性能验收。
-- 沿用制作清单0.11研究，只借鉴一致输入/分项对照；不运行完整processAI/processMonth，避免随机及无关月结。
local Intel = require("systems.BorderIntel")
local AIManager = require("ai.AIManager")
local PersonAI = require("systems.PersonAI")
local Military = require("systems.MilitarySystem")
local Diplomacy = require("systems.DiplomacySystem")
local War = require("systems.WarSystem")
local Actions = require("systems.FamilyActions")
local Context = require("core.PlayerContext")
local Finance = require("systems.LocalFinance")
local Family = require("systems.FamilySystem")
local Rules = require("config.GameConfig").AI
local FamilyConfig = require("data.FamilyConfig")
local originalCanSee = Intel.canSee
local originalGovernor = Context.isGovernor
local token = {} -- 只有本脚本自己的世界带此标记；临时stub拒绝任何真实世界。
local cases, passed, failed = 0, 0, 0

---@param condition any
---@param message string
local function expect(condition, message)
    assert(condition, message)
    passed = passed + 1
end

---@param value any
---@param memo? table
---@return any
local function clone(value, memo)
    if type(value) ~= "table" then return value end
    if value == token then return token end
    memo = memo or {}
    if memo[value] then return memo[value] end
    local out = {}
    memo[value] = out
    for key, item in pairs(value) do out[clone(key, memo)] = clone(item, memo) end
    return out
end

-- 不用cjson往返：保留数字键、空表、nil和索引指向同一人物的关系。
---@param a any
---@param b any
---@param seen? table
---@return boolean
local function same(a, b, seen)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    seen = seen or {}
    if seen[a] then return seen[a] == b end
    seen[a] = b
    for key, value in pairs(a) do if not same(value, b[key], seen) then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

---@param actual any
---@param expected any
---@param message string
local function equal(actual, expected, message)
    expect(same(actual, expected), message)
end

---@param actual number
---@param expected number
---@param message string
local function near(actual, expected, message)
    expect(type(actual) == "number" and math.abs(actual - expected) < 0.0000001,
        message .. " actual=" .. tostring(actual) .. " expected=" .. tostring(expected))
end

---@param err any
---@return string
local function trace(err)
    if debug and type(debug.traceback) == "function" then return debug.traceback(tostring(err), 2) end
    return tostring(err)
end

---@param name string
---@param fn function
local function test(name, fn)
    cases = cases + 1
    print("[MonthOptimizationProbe] CASE " .. name)
    local ok, err = xpcall(fn, trace)
    if not ok then
        failed = failed + 1
        print("[MonthOptimizationProbe] FAIL " .. name .. " " .. tostring(err))
    else
        print("[MonthOptimizationProbe] PASS " .. name)
    end
end

---@param gs table
local function localWorld(gs)
    assert(type(gs) == "table" and gs._monthProbe == token, "stub拒绝非专项世界")
end

-- finally覆盖callback抛错、assert失败和正常返回；逆序恢复，绝不遗留全局权限开洞。
---@param body fun(replace: function): any
---@return any
local function patched(body)
    ---@type {owner: table, key: any, value: any}[]
    local saved = {}
    local function replace(owner, key, value)
        saved[#saved + 1] = { owner = owner, key = key, value = owner[key] }
        owner[key] = value
    end
    local ok, result = xpcall(function() return body(replace) end, trace)
    for i = #saved, 1, -1 do
        local entry = saved[i]
        entry.owner[entry.key] = entry.value
    end
    for _, entry in ipairs(saved) do assert(entry.owner[entry.key] == entry.value, "finally恢复失败") end
    if not ok then error(result, 0) end
    return result
end

---@param fn function
---@param name string
---@return function
local function upvalue(fn, name)
    assert(debug and type(debug.getupvalue) == "function",
        "运行器无debug.getupvalue，不能以手摘函数冒充真实旧/新函数对照")
    for index = 1, 200 do
        local ok, key, value = pcall(debug.getupvalue, fn, index)
        assert(ok, "debug.getupvalue不可用：" .. tostring(key))
        if key == nil then break end
        if key == name then
            assert(type(value) == "function", "目标upvalue不是函数：" .. name)
            return value
        end
    end
    error("找不到真实upvalue：" .. name .. "；检查构建是否剥离调试名称", 0)
end

---@param variable string
---@return table
local function baseline(variable)
    local source = os.getenv(variable)
    assert(type(source) == "string" and #source > 0, "缺少基线源码全文环境变量 " .. variable)
    assert(type(load) == "function", "运行器不支持load，无法加载真实旧模块")
    local chunk, err = load(source, "@" .. variable .. "-4e54d1b", "t", _G)
    assert(chunk, "旧模块编译失败：" .. tostring(err))
    local module = chunk()
    assert(type(module) == "table", "旧模块没有返回表：" .. variable)
    -- chunk返回独立表，不改require缓存；只取目标闭包，不调用模块月度总入口。
    return module
end

-- BorderIntel的独立参考遍历：保留旧公开canSee作为逐省/逐军队oracle，不复制可见性实现。
---@param gs? table
---@param observerId? number
---@return number, table
local function referenceIntel(gs, observerId)
    local total, byFaction = 0, {}
    if not (gs and observerId) then return total, byFaction end
    local function add(fid, size, pid)
        if fid and fid ~= observerId and size > 0 and pid
            and not Diplomacy.isAlly(gs, observerId, fid) and originalCanSee(gs, observerId, pid) then
            total = total + size
            byFaction[fid] = (byFaction[fid] or 0) + size
        end
    end
    for pid, p in pairs(gs.provinces or {}) do add(p.occupiedBy or p.ownerId, p.garrison or 0, pid) end
    for _, army in ipairs(gs.armies or {}) do
        add(army.factionId, army.size or 0, army.to or army.toProvinceId or army.from or army.fromProvinceId)
    end
    return total, byFaction
end

---@return table
local function intelFixture()
    local relations = {}
    for a = 1, 4 do relations[a] = {} end
    for a = 1, 4 do
        for b = a + 1, 4 do
            local record = { ally = a == 1 and b == 3, atWar = false, value = 0, peaceCooldown = 0 }
            relations[a][b], relations[b][a] = record, record
        end
    end
    return {
        _monthProbe = token, fogOfWar = true, relations = relations,
        provinces = {
            [1] = { id = 1, ownerId = 1, garrison = 9, neighbors = { 2, 2, 7, 999 } },
            [2] = { id = 2, ownerId = 2, garrison = 10.25, neighbors = { 1 } },
            [3] = { id = 3, ownerId = 2, garrison = 200, neighbors = { 4 } },
            [4] = { id = 4, ownerId = 3, garrison = 30, neighbors = { 3 } },
            [5] = { id = 5, ownerId = 2, occupiedBy = 1, garrison = 7 },
            [6] = { id = 6, ownerId = 1, occupiedBy = 2, garrison = 40 },
            [7] = { id = 7, ownerId = 4, garrison = 11 },
            [8] = { id = 8, ownerId = 2, occupiedBy = 3, garrison = 12 },
            [9] = { id = 9, garrison = 99 }, -- 无主兵不归户。
        },
        factionProvinces = { [1] = { 1, 999, 1 }, [2] = { 2 } },
        armies = {
            { factionId = 2, size = 0.125, to = 2 },
            { factionId = 2, size = 0.25, toProvinceId = 2 },
            { factionId = 2, size = 0.5, from = 2 },
            { factionId = 2, size = 0.75, fromProvinceId = 2 },
            { factionId = 2, size = 3.5, to = 3, toProvinceId = 2, from = 2 },
            { factionId = 2, size = 4.5, toProvinceId = 3, from = 2 },
            { factionId = 2, size = 1.25, to = 999 },
            { factionId = 2, size = 2.375, to = 5 },
            { factionId = 2, size = 5.25, to = 6 },
            { factionId = 2, size = 100 }, { factionId = 2, size = -20, to = 2 },
            { factionId = 2, size = 0, to = 2 }, { factionId = 2, to = 2 },
            { factionId = 1, size = 300, to = 2 }, { factionId = 3, size = 300, to = 2 },
            { size = 300, to = 2 },
        },
    }
end

---@param gs? table
---@param observerId? number
---@param opts? table
---@return number
local function checkIntel(gs, observerId, opts)
    local before = clone(gs)
    local wanted, breakdown = referenceIntel(gs, observerId)
    local got, actual = Intel.visibleEnemyStrength(gs, observerId, opts)
    near(got, wanted, "可见总兵力与旧canSee参考一致")
    equal(actual, breakdown, "分国兵力一致（不丢fractional size）")
    equal(gs, before, "预建盟约夹具下查询无写入")
    expect(Intel.canSee == originalCanSee, "公开canSee接口仍是原函数")
    return got
end

local function testIntel()
    test("BorderIntel：雾/占领/盟友/坐标优先级/小数", function()
        local gs = intelFixture()
        near(checkIntel(gs, 1), 25.25, "独立固定期望，防oracle与新代码同时算空")
        local fog = checkIntel(gs, 1, { onlyAdjacent = true })
        gs.fogOfWar = false
        expect(checkIntel(gs, 1) > fog, "关雾严格增加可见敌兵")
        checkIntel(gs, 1, { onlyAdjacent = false })
        gs.fogOfWar = true
        checkIntel(gs, 2) -- 同一世界改观察方，不能复用上个观察方set。
    end)
    test("BorderIntel：缺省/缺索引/无省容器", function()
        local gs = intelFixture()
        gs.factionProvinces = nil
        near(checkIntel(gs, 1), 2.375, "无索引仍能看见己方实控省内的敌军")
        gs.factionProvinces = { [1] = { 999 } }
        checkIntel(gs, 1)
        gs.provinces = nil
        near(checkIntel(gs, 1), 0, "开雾缺目标省不可见")
        gs.fogOfWar = false
        expect(checkIntel(gs, 1) > 0, "关雾时不存在的目标省仍沿原canSee语义可见")
        checkIntel(nil, 1)
        checkIntel(gs, nil)
        checkIntel({ _monthProbe = token, fogOfWar = true }, 1)
    end)
    test("BorderIntel：调用间控制/邻接/索引/盟约/兵力变更", function()
        local gs = intelFixture()
        local first = checkIntel(gs, 1)
        gs.provinces[2].occupiedBy = 1
        near(checkIntel(gs, 1), first - 10.25, "驻军归实控方，军队仍归自身势力")
        gs.provinces[2].occupiedBy = nil
        gs.provinces[1].ownerId = 4 -- 特意保留旧索引：必须复现旧canSee，不擅自过滤索引。
        gs.provinces[1].occupiedBy = 2
        checkIntel(gs, 1)
        gs.provinces[1].neighbors = { 3 }
        local inland = checkIntel(gs, 1)
        expect(inland > first, "下一次调用看到新邻边而不是上次缓存")
        gs.relations[1][2].ally = true
        near(checkIntel(gs, 1), 0, "新盟约立即排除敌兵")
        gs.relations[1][2].ally = false
        gs.provinces[3].garrison = 222.375
        gs.armies[5].size = 7.125
        near(checkIntel(gs, 1), inland + 22.375 + 3.625, "驻军和行军小数修改立即生效")
        gs.factionProvinces[1] = { 4 }
        checkIntel(gs, 1) -- 盟友省进入索引也只按原canSee的索引语义处理。
        gs.provinces[3] = nil
        checkIntel(gs, 1)
        gs.fogOfWar = false
        checkIntel(gs, 1)
        gs.fogOfWar = true
        checkIntel(gs, 1)
    end)
end

---@return table
local function warFixture()
    local high = math.ceil(math.max(Rules.SUPPLY_THRESHOLD + Rules.SUPPLY_MOVE + 10,
        Rules.ATTACK_MIN_GARRISON + 10,
        (Rules.CLAIM_KEEP_GARRISON or 200) + (Rules.CLAIM_MIN_TROOPS or 100) + 10))
    return {
        _monthProbe = token, factions = { [1] = { id = 1 }, [2] = { id = 2 }, [3] = { id = 3 } },
        provinces = {
            [1] = { id = 1, ownerId = 1, garrison = high, neighbors = { 2, 3 } },
            [2] = { id = 2, ownerId = 1, garrison = 0, neighbors = { 1, 4 } },
            [3] = { id = 3, ownerId = 1, garrison = 0, neighbors = { 1, 5 } },
            [4] = { id = 4, ownerId = 1, garrison = 0, neighbors = { 2, 6 } },
            [5] = { id = 5, ownerId = 1, garrison = 0, neighbors = { 3, 7 } },
            [6] = { id = 6, ownerId = 2, garrison = 10, neighbors = { 4 } },
            [7] = { id = 7, ownerId = 2, garrison = 10, neighbors = { 5 } },
        },
        battles = {}, armies = {}, _controlled = { 1, 2, 3, 4, 5 }, _warScores = {},
    }
end

---@param fn function
---@param seed table
---@return table
local function conduct(fn, seed)
    local gs, calls, index = clone(seed), {}, { probeIndex = true }
    return patched(function(replace)
        replace(Military, "controlledProvinces", function(world, fid, supplied)
            localWorld(world)
            assert(fid == 1 and supplied == index, "共享index/faction未原样转交")
            return world._controlled
        end)
        replace(Military, "moveArmy", function(world, fid, from, to, size)
            localWorld(world)
            local p = assert(world.provinces[from], "军令源省不存在")
            assert(size >= 0 and size <= p.garrison, "军令超出当前驻军")
            calls[#calls + 1] = { factionId = fid, from = from, to = to, size = size }
            p.garrison = p.garrison - size -- 后续A/B必须读到阶段0已抽走的驻军。
            return true
        end)
        replace(Diplomacy, "isAtWar", function(world, fid, target)
            localWorld(world)
            assert(fid == 1)
            return world._warScores[target] ~= nil
        end)
        replace(War, "findWar", function(world, fid, target)
            localWorld(world)
            assert(fid == 1)
            return world._warScores[target] ~= nil and { target = target } or nil
        end)
        replace(War, "getScore", function(world, record, fid)
            localWorld(world)
            assert(fid == 1)
            return world._warScores[record.target]
        end)
        fn(gs, 1, index)
        return { gs = gs, calls = calls }
    end)
end

---@param old function
---@param current function
---@param seed table
---@return table
local function compareWar(old, current, seed)
    local before = clone(seed)
    local expected, actual = conduct(old, seed), conduct(current, seed)
    equal(actual, expected, "旧/新军令顺序、目标、兵量及整个局部世界一致")
    equal(seed, before, "输入seed未被两轮运行污染")
    return actual
end

---@param old function
---@param current function
local function testWar(old, current)
    test("AI：和平仍抢白地，不能提前return", function()
        local seed = warFixture()
        seed.provinces[6].ownerId = nil
        local result = compareWar(old, current, seed)
        equal(result.calls, {}, "白地邻省驻军不足不凭空出兵")
        seed.provinces[4].garrison = seed.provinces[1].garrison
        local result2 = compareWar(old, current, seed)
        equal(result2.calls, { { factionId = 1, from = 4, to = 6,
            size = seed.provinces[4].garrison - (Rules.CLAIM_KEEP_GARRISON or 200) } }, "和平白地军令独立期望")
    end)
    test("AI：战争无前线/全exhausted/战斗中前线", function()
        local seed = warFixture()
        seed._warScores[3] = 0 -- 对手存在但并不接壤。
        equal(compareWar(old, current, seed).calls, {}, "无前线后方不走动")
        seed._warScores = { [2] = -100 }
        equal(compareWar(old, current, seed).calls, {}, "战分垫底不进攻不补给")
        seed._warScores[2] = -99.999
        equal(compareWar(old, current, seed).calls, {}, "exhausted精确边界")
        seed._warScores[2] = 0
        seed.battles[4], seed.battles[5] = {}, {}
        equal(compareWar(old, current, seed).calls, {}, "交战源省不被当可行动前线")
    end)
    test("AI：双前线等距BFS保留邻居顺序", function()
        local seed = warFixture()
        seed._warScores[2] = 0
        equal(compareWar(old, current, seed).calls,
            { { factionId = 1, from = 1, to = 2, size = Rules.SUPPLY_MOVE } }, "等距路径先走邻居2")
        seed.provinces[1].neighbors = { 3, 2 }
        equal(compareWar(old, current, seed).calls,
            { { factionId = 1, from = 1, to = 3, size = Rules.SUPPLY_MOVE } }, "交换邻居后先走3")
        seed._warScores[2] = -99.998
        compareWar(old, current, seed) -- 未到停手阈值，不能误判exhausted。
    end)
    test("AI：阶段0→A当前驻军/最弱敌省/阶段B", function()
        local seed = warFixture()
        seed._warScores[2] = 0
        seed.provinces[4].garrison = seed.provinces[1].garrison
        seed.provinces[4].neighbors = { 8, 6, 7 }
        seed.provinces[8] = { id = 8, garrison = 0, neighbors = { 4 } }
        seed.provinces[7].garrison = 9
        local result = compareWar(old, current, seed)
        expect(#result.calls == 3, "必须同时执行白地、进攻、后方补给")
        equal(result.calls[1], { factionId = 1, from = 4, to = 8,
            size = seed.provinces[4].garrison - (Rules.CLAIM_KEEP_GARRISON or 200) }, "先抢白地")
        equal(result.calls[2], { factionId = 1, from = 4, to = 7,
            size = math.floor((Rules.CLAIM_KEEP_GARRISON or 200) * Rules.ATTACK_MOVE_RATIO) }, "A读扣后驻军并选最弱敌省")
        equal(result.calls[3], { factionId = 1, from = 1, to = 2, size = Rules.SUPPLY_MOVE }, "B仍按原前线图供给")
        seed._warScores[2] = -100
        expect(#compareWar(old, current, seed).calls == 1, "exhausted仍可抢白地")
    end)
    test("AI：空势力/空实控表/不可占地区", function()
        local seed = warFixture()
        seed._controlled = {}
        compareWar(old, current, seed)
        seed._controlled = { 1, 2, 3, 4, 5 }
        seed.provinces[4].garrison = seed.provinces[1].garrison
        seed.provinces[6].ownerId, seed.provinces[6].isOcean = nil, true
        seed.provinces[7].ownerId, seed.provinces[7].isWasteland = nil, true
        equal(compareWar(old, current, seed).calls, {}, "海洋/荒地不是白地")
        seed.factions[1] = nil
        compareWar(old, current, seed)
    end)
end

---@return table
local function personFixture()
    local function person(id, fid, age)
        return { id = id, factionId = fid, age = age, alive = true, personal = { gold = 3 } }
    end
    local common, ruler, regent = person(103, 1, 30), person(101, 1, 35), person(102, 1, 28)
    local playerRuler, playerNPC = person(201, 2, 35), person(202, 2, 30)
    local deadRuler = person(301, 3, 40)
    local gs = { _monthProbe = token, playerCharacterId = 202, playerFactionId = 2,
        factions = {
            [1] = { id = 1, alive = true, leaderId = 101, regentId = 102, gold = 751.234,
                characters = { common, ruler, regent } },
            [2] = { id = 2, alive = true, leaderId = 201, gold = 500, characters = { playerRuler, playerNPC } },
            [3] = { id = 3, alive = false, leaderId = 301, gold = 500, characters = { deadRuler } },
        },
    }
    return { gs = gs,
        index = { people = { common, ruler, regent, playerRuler, playerNPC, deadRuler, person(901, 99, 40) } },
        ai = { lastQuarter = {}, sentinel = "keep" }, stats = { authorizations = 2, authorizedGold = 1.25 },
        t = { year = -770, month = 1 },
    }
end

---@param fn function
---@param seed table
---@return table
local function authorize(fn, seed)
    local input, calls, checks = clone(seed), {}, {}
    return patched(function(replace)
        replace(Context, "isGovernor", function(gs, c, fid)
            localWorld(gs)
            local allowed = originalGovernor(gs, c, fid) -- 真权限原样执行，绝不stub为true。
            checks[#checks + 1] = { id = c.id, allowed = allowed }
            return allowed
        end)
        replace(Actions, "authorizeWork", function(gs, id, amount, t)
            localWorld(gs)
            calls[#calls + 1] = { id = id, amount = amount, t = clone(t) }
            return gs._authorizeOK ~= false -- 仅记录，不扣款、不造项目、不改真实国库。
        end)
        fn(input.gs, input.index, input.ai, input.t, input.stats)
        return { input = input, calls = calls, checks = checks }
    end)
end

---@param old function
---@param current function
---@param seed table
---@return table, table
local function comparePerson(old, current, seed)
    local before = clone(seed)
    local expected, actual = authorize(old, seed), authorize(current, seed)
    equal(actual.input, expected.input, "stats/季度ai/国库gold/全部人物字段与旧函数一致")
    equal(actual.calls, expected.calls, "authorizeWork调用次序/人物/金额/日期一致")
    expect(#actual.checks <= #expected.checks, "真实权限校验次数不增加")
    equal(seed, before, "共享seed保持原样")
    expect(Context.isGovernor == originalGovernor, "恢复原权限函数")
    return actual, expected
end

---@param old function
---@param current function
local function testPerson(old, current)
    test("PersonAI：成年国君/普通人/玩家国/失效国/缺国", function()
        local seed = personFixture()
        local actual, previous = comparePerson(old, current, seed)
        equal(actual.calls, { { id = 101, amount = 15, t = seed.t } }, "只有AI国成年在位国君授权")
        expect(#actual.checks < #previous.checks, "廉价筛选确实减少普通人及玩家国权限全表扫描")
        expect(#actual.checks == 2 and actual.checks[1].allowed, "实际权限仍验证国君和失效国候选")
        near(actual.input.stats.authorizedGold, 16.25, "stats按成功额度累加")
        near(actual.input.gs.factions[1].gold, 751.234, "记录mock不改变国库")
    end)
    test("PersonAI：16岁政治成年/幼主摄政/摄政先遍历", function()
        local seed = personFixture()
        seed.gs.factions[1].characters[2].age = 16
        expect(comparePerson(old, current, seed).calls[1].id == 101, "政治成年16不套家庭18岁")
        seed.gs.factions[1].characters[2].age = 15
        local regency = comparePerson(old, current, seed)
        equal(regency.calls, { { id = 102, amount = 15, t = seed.t } }, "幼主只能由有效同国摄政授权")
        local people = seed.index.people
        people[2], people[3] = people[3], people[2]
        expect(comparePerson(old, current, seed).calls[1].id == 102, "摄政先访问仍只授权一次")
        seed.gs.factions[1].characters[3].age = 15
        equal(comparePerson(old, current, seed).calls, {}, "未成年摄政不可代理")
    end)
    test("PersonAI：历练/死亡/非法年龄/异国摄政/非在位标签", function()
        local seed = personFixture()
        local ruler, regent = seed.gs.factions[1].characters[2], seed.gs.factions[1].characters[3]
        ruler.training_ = true
        equal(comparePerson(old, current, seed).calls, {}, "成年国君历练不能自动改给摄政")
        ruler.training_, ruler.age, regent.training_ = nil, 12, true
        equal(comparePerson(old, current, seed).calls, {}, "历练摄政无权")
        regent.training_, regent.alive = nil, false
        equal(comparePerson(old, current, seed).calls, {}, "亡故摄政无权")
        regent.alive, regent.factionId = true, 2
        equal(comparePerson(old, current, seed).calls, {}, "异国摄政无权")
        regent.factionId, ruler.age = 1, math.huge
        equal(comparePerson(old, current, seed).calls, {}, "非有限年龄不获权")
        ruler.age, ruler.alive = 35, false
        seed.gs.factions[1].characters[1].isRuler = true
        equal(comparePerson(old, current, seed).calls, {}, "非在位君主标签不能替亡故君主授权")
    end)
    test("PersonAI：玩家人物/玩家国/未处理与已处理季度", function()
        local seed = personFixture()
        seed.gs.playerCharacterId = 101
        equal(comparePerson(old, current, seed).calls, {}, "玩家人物不自动授权")
        seed.gs.playerCharacterId, seed.gs.playerFactionId = 202, 1
        equal(comparePerson(old, current, seed).calls, { { id = 201, amount = 10, t = seed.t } },
            "玩家国1不自动授权，非玩家国2继续正常授权")
        seed.gs.playerFactionId = 2
        local quarter = math.floor((Family.month(seed.t) - 1) / 3)
        seed.ai.lastQuarter[Family.key(1)] = quarter
        local sameQuarter = comparePerson(old, current, seed)
        equal(sameQuarter.calls, {}, "当季标记去重")
        seed.t.month = 4
        expect(#comparePerson(old, current, seed).calls == 1, "下季度允许再次授权")
        seed.ai.lastQuarter = nil
        expect(#comparePerson(old, current, seed).calls == 1, "缺lastQuarter按旧逻辑初始化")
    end)
    test("PersonAI：低金/小数向下分/授权失败仍写季度", function()
        local seed = personFixture()
        local f = seed.gs.factions[1]
        f.gold = (FamilyConfig.wage * FamilyConfig.contractMonths) / 0.02 - 0.01
        local poor = comparePerson(old, current, seed)
        equal(poor.calls, {}, "不足完整合同金额不调用授权")
        local key, quarter = Family.key(1), math.floor((Family.month(seed.t) - 1) / 3)
        equal(poor.input.ai.lastQuarter[key], quarter, "低金仍在原写入点标记季度")
        poor.input.gs.factions[1].gold = 1000
        equal(comparePerson(old, current, poor.input).calls, {}, "同季补金不会重新尝试")
        f.gold = 225.999
        local exact = comparePerson(old, current, seed)
        near(exact.calls[1].amount, 4.51, "额度向下到分且非四舍五入")
        f.gold, seed.gs._authorizeOK = 750, false
        local rejected = comparePerson(old, current, seed)
        expect(#rejected.calls == 1, "原授权失败不伪装成未调用")
        equal(rejected.input.stats, seed.stats, "原授权失败不累计stats")
        equal(rejected.input.ai.lastQuarter[key], quarter, "原授权失败也已写季度，写入点不后移")
        for _, gold in ipairs({ 0, -5 }) do
            f.gold = gold
            equal(comparePerson(old, current, seed).calls, {}, "非正国库不授权")
        end
    end)
end

---@return table
local function financeFixture()
    local ruler = { id = 11, factionId = 1, alive = true, age = 35 }
    local actor = { id = 12, factionId = 1, alive = true, age = 30 }
    local other = { id = 13, factionId = 1, alive = true, age = 32 }
    local gs = { _monthProbe = token,
        factions = { [1] = { id = 1, alive = true, leaderId = 11, gold = 251.25,
            characters = { ruler, actor, other } } },
        provinces = {}, localFinanceState = { accounts = {}, appointments = {} },
    }
    for pid = 1, 5 do
        gs.provinces[pid] = { id = pid, ownerId = 1 }
        local id = "local:1:" .. tostring(pid)
        gs.localFinanceState.accounts[id] = { id = id, kind = "local", provinceId = pid,
            factionId = 1, gold = pid + 0.25 }
        gs.localFinanceState.appointments[tostring(pid)] = { id = "term:" .. tostring(pid),
            actorId = pid == 1 and 12 or 13, active = true, factionId = 1, provinceId = pid }
    end
    return gs
end

-- 分别替换各模块自己的Finance表（旧available闭包不会引用新的Finance表）。
-- reconcile/resolve只记录，以隔离本轮条件顺序；incumbent及Context权限查找仍执行真实代码。
---@param module table
---@param seed table
---@param actorId? number
---@return table
local function available(module, seed, actorId)
    local gs, calls = clone(seed), { reconcile = 0, resolve = {}, find = {}, governor = 0 }
    local rawFind = Context.find
    return patched(function(replace)
        replace(module, "reconcile", function(world)
            localWorld(world)
            calls.reconcile = calls.reconcile + 1
            return { revoked = 0, closed = 0, cancelled = 0, refunded = 0 }
        end)
        replace(module, "resolve", function(world, id)
            localWorld(world)
            calls.resolve[#calls.resolve + 1] = id
            if id == "national:1" then
                return { id = id, kind = "national", factionId = 1, gold = world.factions[1].gold }
            end
            return assert(world.localFinanceState.accounts[id], "resolve拿到未知账户")
        end)
        replace(Context, "find", function(world, id)
            localWorld(world)
            calls.find[#calls.find + 1] = id or "nil"
            return rawFind(world, id)
        end)
        replace(Context, "isGovernor", function(world, c, fid)
            localWorld(world)
            calls.governor = calls.governor + 1
            return originalGovernor(world, c, fid)
        end)
        local out = module.available(gs, actorId)
        equal(gs, seed, "available条件顺序专项不改变局部游戏状态")
        return { out = clone(out), calls = calls }
    end)
end

---@param old table
---@param seed table
---@param actorId? number
---@return table, table
local function compareFinance(old, seed, actorId)
    local expected, actual = available(old, seed, actorId), available(Finance, seed, actorId)
    equal(actual.out, expected.out, "available名单/顺序/余额与旧模块完全一致")
    equal(actual.calls.resolve, expected.calls.resolve, "resolve调用名单与旧模块一致")
    equal(actual.calls.reconcile, expected.calls.reconcile, "reconcile调用次数保持原样")
    equal(actual.calls.reconcile, 1, "每次available仍调用reconcile一次")
    equal(actual.calls.governor, expected.calls.governor, "原国政校验次数不变")
    expect(#actual.calls.find <= #expected.calls.find, "Context.find次数不增加")
    return actual, expected
end

---@param old table
local function testFinance(old)
    test("Finance.available：本人任期/无权/国君/旁观", function()
        local seed = financeFixture()
        local actual, expected = compareFinance(old, seed, 12)
        expect(#actual.out == 1 and actual.out[1].id == "local:1:1", "本人仅获自己的县库")
        expect(#actual.calls.find < #expected.calls.find, "本人任期筛选减少无关incumbent查找")
        local all = compareFinance(old, seed, 11)
        expect(#all.out == 6 and all.out[1].kind == "national", "君主保留国库和全部本地库")
        compareFinance(old, seed, nil)
        compareFinance(old, seed, 999)
        seed.factions[1].characters[2].id = 14
        equal(compareFinance(old, seed, 14).out, {}, "无本人任期不取得公共账户")
    end)
    test("Finance.available：死亡/历练/未成年/任期撤销", function()
        local seed = financeFixture()
        local actor = seed.factions[1].characters[2]
        actor.alive = false
        equal(compareFinance(old, seed, 12).out, {}, "亡故人物无账户")
        actor.alive, actor.training_ = true, true
        equal(compareFinance(old, seed, 12).out, {}, "历练人物无账户")
        actor.training_, actor.age = nil, 17
        equal(compareFinance(old, seed, 12).out, {}, "匹配ID后仍经真实incumbent拒未成年")
        actor.age = 30
        seed.localFinanceState.appointments["1"].active = false
        equal(compareFinance(old, seed, 12).out, {}, "匹配本人但已撤任不获权")
        seed.localFinanceState.appointments["1"] = nil
        equal(compareFinance(old, seed, 12).out, {}, "缺任期不获权")
    end)
    test("Finance.available：失地/敌占/销户/迁籍/亡国", function()
        local seed = financeFixture()
        seed.provinces[1].ownerId = 2
        equal(compareFinance(old, seed, 12).out, {}, "正式失地即失本省权")
        seed.provinces[1].ownerId, seed.provinces[1].occupiedBy = 1, 2
        equal(compareFinance(old, seed, 12).out, {}, "敌占不能取得本省公共账户")
        seed.provinces[1].occupiedBy = nil
        seed.localFinanceState.accounts["local:1:1"].closed = true
        equal(compareFinance(old, seed, 12).out, {}, "已销户不获权")
        seed.localFinanceState.accounts["local:1:1"].closed = nil
        seed.localFinanceState.appointments["1"].factionId = 2
        equal(compareFinance(old, seed, 12).out, {}, "本人ID匹配仍须同国任期")
        seed.localFinanceState.appointments["1"].factionId = 1
        seed.factions[1].alive = false
        equal(compareFinance(old, seed, 12).out, {}, "亡国不获权")
    end)
end

-- 独立旧权限oracle：不用旧PersonAI间接覆盖，因为旧PersonAI也require当前Context。
---@param gs table
---@param c? table
---@param fid? number
---@return boolean, number, number
local function checkGovernor(gs, c, fid)
    local before, rawFind = clone(gs), Context.find
    local function countCheck(fn)
        local count = 0
        local allowed = patched(function(replace)
            replace(Context, "find", function(world, id)
                localWorld(world)
                count = count + 1
                return rawFind(world, id)
            end)
            return fn()
        end)
        return allowed, count
    end
    local wanted, oldFind = countCheck(function()
        return c ~= nil and Context.actualGovernor(gs, fid or c.factionId) == c
    end)
    local actual, newFind = countCheck(function() return Context.isGovernor(gs, c, fid) end)
    equal(actual, wanted, "isGovernor与原actualGovernor==c谓词一致")
    expect(newFind <= oldFind, "共享权限入口find次数不增加")
    equal(gs, before, "权限查询不写入游戏状态")
    return actual, newFind, oldFind
end

local function testGovernor()
    test("Context：普通人跳过查找，候选仍原实时校验", function()
        local seed = personFixture()
        local gs, people = seed.gs, seed.gs.factions[1].characters
        local normal, ruler, regent = people[1], people[2], people[3]
        local yes, count, previous = checkGovernor(gs, normal)
        expect(not yes and count == 0 and previous > 0, "普通人物直接false且不find国君")
        local allowed, candidateFind = checkGovernor(gs, ruler)
        expect(allowed and candidateFind > 0, "成年在位候选仍实时查国君")
        expect(not checkGovernor(gs, regent), "成年国君在位摄政无权")
        checkGovernor(gs, nil)
        checkGovernor(gs, { id = 901, factionId = 99 })
        checkGovernor(gs, ruler, 99)
        local impostor = clone(ruler)
        expect(not checkGovernor(gs, impostor), "相同ID不同对象不能冒充当前国君")
        ruler.age = 12
        expect(checkGovernor(gs, regent), "幼主由当前有效摄政代理")
        expect(not checkGovernor(gs, ruler), "幼主本人无国政权")
        regent.training_ = true
        expect(not checkGovernor(gs, regent), "历练摄政仍被真实权限拒绝")
        regent.training_, regent.alive = nil, false
        expect(not checkGovernor(gs, regent), "亡故摄政仍拒绝")
        regent.alive, regent.age = true, 15
        expect(not checkGovernor(gs, regent), "未成年摄政仍拒绝")
        regent.age, regent.factionId = 30, 2
        expect(not checkGovernor(gs, regent, 1), "异国摄政不能借显式fid取权")
    end)
    test("Context：任期/训练/死亡/人物容器调用间即时失效", function()
        local seed = personFixture()
        local gs, f = seed.gs, seed.gs.factions[1]
        local normal, ruler = f.characters[1], f.characters[2]
        expect(checkGovernor(gs, ruler), "初始在位者有权")
        ruler.training_ = true
        expect(not checkGovernor(gs, ruler), "成年国君历练不授代理权")
        ruler.training_, ruler.alive = nil, false
        expect(not checkGovernor(gs, ruler), "国君死亡即时失权")
        ruler.alive = true
        f.leaderId = normal.id
        expect(not checkGovernor(gs, ruler), "旧国君任期切换失权")
        expect(checkGovernor(gs, normal), "新任国君即时获权")
        local replacement = clone(normal)
        f.characters = { replacement, ruler }
        expect(not checkGovernor(gs, normal), "换人物容器后旧对象无权")
        expect(checkGovernor(gs, replacement), "新容器真实对象获权")
        f.characters = { ruler }
        expect(not checkGovernor(gs, replacement), "从当前表移除后不靠旧记录取权")
        f.characters = { replacement }
        f.alive = false
        expect(not checkGovernor(gs, replacement), "亡国无权")
        f.alive = true
        gs.factions = { [2] = gs.factions[2] }
        expect(not checkGovernor(gs, replacement), "整个国家容器替换后旧人无权")
    end)
end

local function run()
    test("基础设施：异常路径finally恢复且拒绝真实世界", function()
        local before = Military.moveArmy
        local ok = pcall(function()
            patched(function(replace)
                replace(Military, "moveArmy", function(gs) localWorld(gs) end)
                Military.moveArmy({}) -- 必须抛错；finally仍恢复原函数。
            end)
        end)
        expect(not ok, "stub不能用于真实/未标记世界")
        expect(Military.moveArmy == before, "异常后恢复Military.moveArmy")
    end)
    testIntel()
    test("取得真实AI旧/新闭包并执行独立夹具", function()
        local old = baseline("MONTH_BASELINE_AI")
        testWar(upvalue(old.processAI, "aiConductWar"), upvalue(AIManager.processAI, "aiConductWar"))
    end)
    test("取得真实PersonAI旧/新闭包并执行独立夹具", function()
        local old = baseline("MONTH_BASELINE_PERSON")
        testPerson(upvalue(old.processMonth, "authorizeBudgets"), upvalue(PersonAI.processMonth, "authorizeBudgets"))
    end)
    test("取得Finance旧/新模块并执行独立夹具", function()
        testFinance(baseline("MONTH_BASELINE_FINANCE"))
    end)
    testGovernor()
    print(string.format("[MonthOptimizationProbe] %s cases=%d assertions=%d failed=%d",
        failed == 0 and "ALL PASS" or "FAILED", cases, passed, failed))
end

function Start()
    local ok, err = xpcall(run, trace)
    if not ok then print("[MonthOptimizationProbe] FATAL " .. tostring(err)) end
    engine:Exit()
end
