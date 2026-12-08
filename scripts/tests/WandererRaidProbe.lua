-- 侠客5C劫掠专项：真实main启动，第5帧测试；只在局部世界发动，不碰真实存档槽。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererRaidProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
-- 反向验证：同一命令加 RAID_MUTATION=host / cooldown / order；仍执行正常断言，必须打印FAIL。
-- 同项参考：FreeCol 1690a5f3… SimpleCombatModel.java（GPL-2.0-or-later，只借方法不抄代码）；
-- CK3指南的收益/反制/冷却；AoH3具体劫掠公式未核实。数值按本项目已批准5C口径独立断言。
local GS = require("core.GameState")
local Raid = require("systems.WandererRaid")
local Host = require("systems.WandererHost")
local Trade = require("systems.WandererTrade")
local W = require("systems.WandererSystem")
local Service = require("systems.WandererService")
local Units = require("data.Units")
local CS = require("systems.CharacterSystem")
local Order = require("systems.ProvinceOrderSystem")
local Buildings = require("systems.BuildingSystem")
local Ledger = require("systems.MilitaryLedger")
local Context = require("core.PlayerContext")
local Time = require("core.TimeSystem")
require("main")
local gameStart = Start

local pass, fail, cases = 0, 0, 0
local frames, done = 0, false
local rollCalls = 0
local clock = { year = -770, month = 1, day = 1, hour = 6, speedIndex = 3, paused = true }
---@type table<string, any>
local saved = {}

---@param name string
---@param cond any
---@param detail any
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[RaidProbe] %s %s%s", ok and "PASS" or "FAIL", name,
        detail ~= nil and (" " .. tostring(detail)) or ""))
end

---@param value any
---@return string
local function describe(value)
    local text = tostring(value)
    if #text > 180 then return text:sub(1, 180) .. "…（快照长" .. #text .. "字节）" end
    return text
end

---@param name string
---@param got any
---@param want any
local function check(name, got, want)
    checkTrue(name, got == want, "got=" .. describe(got) .. " want=" .. describe(want))
end

---@param name string
---@param got number
---@param want number
local function near(name, got, want)
    checkTrue(name, type(got) == "number" and math.abs(got - want) < 0.000001,
        "got=" .. tostring(got) .. " want=" .. tostring(want))
end

-- 排序递归快照包括新增字段、嵌套表和对象共享关系；不用存档API，也不丢掉nil与空表的差异。
---@param value any
---@return string
local function snapshot(value)
    local seen, nextId = {}, 0
    local function visit(v)
        local kind = type(v)
        if kind ~= "table" then return kind .. ":" .. tostring(v) end
        if seen[v] then return "ref:" .. seen[v] end
        nextId = nextId + 1
        seen[v] = nextId
        local keys, parts = {}, { "table:" .. nextId .. "{" }
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b)
            local ka, kb = type(a), type(b)
            if ka ~= kb then return ka < kb end
            if ka == "number" then return a < b end
            return tostring(a) < tostring(b)
        end)
        for _, k in ipairs(keys) do parts[#parts + 1] = visit(k) .. "=" .. visit(v[k]) .. ";" end
        parts[#parts + 1] = "}"
        return table.concat(parts)
    end
    return visit(value)
end

---@param err any
---@return string
local function traceback(err)
    return debug.traceback(tostring(err), 2)
end

---@param name string
---@param fn function
local function testCase(name, fn)
    cases = cases + 1
    print("[RaidProbe] CASE " .. name)
    local ok, err = xpcall(fn, traceback)
    if not ok then checkTrue("异常明确FAIL：" .. name, false, err) end
end

-- 仅替换读时钟，不Time.restore，避免改真实时间状态或清掉真实累积器。
---@param day number
local function setDay(day)
    local year = math.floor((day - 1) / 360)
    local inYear = day - year * 360
    clock.year = year
    clock.month = math.floor((inYear - 1) / 30) + 1
    clock.day = (inYear - 1) % 30 + 1
end

---@param first number
---@param second number
local function fixedRoll(first, second)
    rollCalls = 0
    Raid.roll = function()
        rollCalls = rollCalls + 1
        if rollCalls > 2 then error("随机抽样次数超过两次") end
        return rollCalls == 1 and first or second
    end
end

-- 国家/省份/军令字段按真实Units、Order、Building、Ledger、CS接口构造；不替换这些接口。
---@param guard number|nil
---@return table gs
---@return table c
---@return table p
---@return table f
local function fixture(guard)
    setDay(-770 * 360 + 1)
    local p = { id = 101, name = "测试本省", ownerId = 1, garrison = guard or 0,
        baseGold = 10, baseFood = 100, morale = 100, stability = 60, mood = 60,
        population = 1000, unitMix = { light_inf = 1 }, neighbors = { 102, 103 } }
    local f = { id = 1, name = "测试甲国", alive = true, gold = 1000, food = 1000,
        armySize = guard or 0, capitalId = 101, mainUnitId = "light_inf", characters = {} }
    local gs = {
        provinces = {
            [101] = p,
            [102] = { id = 102, name = "测试次省", ownerId = 1, garrison = 0,
                baseGold = 10, baseFood = 100, morale = 100, stability = 60, mood = 60 },
            [103] = { id = 103, name = "测试乙省", ownerId = 2, garrison = 0,
                baseGold = 10, baseFood = 100, morale = 100, stability = 60, mood = 60 },
        },
        factions = { [1] = f, [2] = { id = 2, name = "测试乙国", alive = true, gold = 1000,
            food = 1000, armySize = 0, capitalId = 103, mainUnitId = "light_inf", characters = {} } },
        armies = {}, battles = {}, wanderers = {}, _charIndex = {},
    }
    local c = W.create(gs, { name = "劫掠专项侠客", age = 25, provinceId = 101, gold = 100 })
    c.personal.host = { light_inf = 1, heavy_cav = 1 }
    c.personal.hostMorale = 100
    c.prestige = 10
    return gs, c, p, f
end

---@param gs table
---@param c table|nil
---@param pid number|nil
---@param first number
---@param second number
---@return table
local function launch(gs, c, pid, first, second)
    fixedRoll(first, second)
    local ok, msg, report = Raid.raid(gs, c, pid)
    check("实际发动ok=true（不是获胜标记）", ok, true)
    checkTrue("发动有明确消息", type(msg) == "string" and #msg > 0, msg)
    checkTrue("发动有真实战报", type(report) == "table")
    check("实际发动恰好两次抽样", rollCalls, 2)
    if type(report) ~= "table" then error("发动没有战报，不能继续假通过") end
    return report
end

---@param name string
---@param gs table
---@param c table|nil
---@param pid number|nil
---@param text string
local function reject(name, gs, c, pid, text)
    local before = snapshot({ gs = gs, char = c })
    fixedRoll(0, 0)
    local view = Raid.preview(gs, c, pid)
    check(name .. "预估拒绝", view.canRaid, false)
    checkTrue(name .. "原因准确", view.reason:find(text, 1, true) ~= nil, view.reason)
    check(name .. "预估全世界纯读", snapshot({ gs = gs, char = c }), before)
    local ok, msg, report = Raid.raid(gs, c, pid)
    check(name .. "发动拒绝", ok, false)
    checkTrue(name .. "拒绝消息准确", msg:find(text, 1, true) ~= nil, msg)
    check(name .. "不返回成功战报", report, nil)
    check(name .. "不抽样", rollCalls, 0)
    check(name .. "人物/目标/账户全无副作用", snapshot({ gs = gs, char = c }), before)
end

local function activateMutation()
    local mode = os.getenv and os.getenv("RAID_MUTATION") or nil
    if not mode or mode == "" then return end
    if mode == "host" then
        Host.applyLoss = function() return 0 end
    elseif mode == "cooldown" then
        Raid.PERSON_COOLDOWN_DAYS = 0
        Raid.PROVINCE_COOLDOWN_DAYS = 0
    elseif mode == "order" then
        Order.adjust = function(gs, pid, key, delta)
            if delta < 0 then return key == "order" and Order.getOrder(gs, pid) or Order.getMood(gs, pid) end
            return saved.adjust(gs, pid, key, delta)
        end
    else
        error("未知RAID_MUTATION=" .. tostring(mode))
    end
    print("[RaidProbe] MUTATION_ACTIVATED " .. mode)
    -- 不改断言期望、不把FAIL当PASS：外部运行器应直接看到下面同一测试集的失败。
end

local function runTests()
    print("[RaidProbe] ===== 真实入口第5帧，开始5C验证 =====")
    saved.roll, saved.getState = Raid.roll, Time.getState
    saved.applyLoss, saved.adjust, saved.nextId = Host.applyLoss, Order.adjust, CS._nextId
    saved.personDays, saved.provinceDays = Raid.PERSON_COOLDOWN_DAYS, Raid.PROVINCE_COOLDOWN_DAYS
    activateMutation()

    -- 真实游戏世界不是空壳：先验证真实省、领主、人物及预估只读；不创建真实世界侠客。
    local worldBefore = snapshot(GS)
    testCase("真实main世界对象与纯读", function()
        local pid, fid, p, f, char = 0, 0, {}, {}, {}
        for id, province in pairs(GS.provinces or {}) do
            local owner = GS.factions and GS.factions[province.occupiedBy or province.ownerId]
            if not province.isOcean and not province.isWasteland and owner and owner.alive ~= false then
                pid, fid, p, f = id, province.occupiedBy or province.ownerId, province, owner
                char = owner.characters and owner.characters[1] or {}
                break
            end
        end
        checkTrue("真实GS已生成有主陆地省", pid > 0)
        if pid <= 0 then error("main第5帧未生成真实有主省，绝不SKIP通过") end
        checkTrue("省引用来自真实GS", GS.provinces[pid] == p)
        checkTrue("国家引用来自真实GS", GS.factions[fid] == f)
        checkTrue("本局真实人物存在", char.id ~= nil)
        if char.id then checkTrue("Context找到真实同对象", Context.find(GS, char.id) == char) end
        fixedRoll(0, 0)
        local v = Raid.preview(GS, nil, pid)
        check("真实省驻军取当前世界", v.garrison, Raid.garrisonOf(GS, p))
        check("真实省实控国家", v.factionId, p.occupiedBy or p.ownerId)
        check("nil侠客不能发动", v.canRaid, false)
        check("真实预估不抽样", rollCalls, 0)
        check("真实GS全部数据未写入", snapshot(GS), worldBefore)
    end)

    Time.getState = function() return clock end

    testCase("门槛49/50与真实侠客身份", function()
        local gs, c = fixture()
        checkTrue("W.create返回本局同对象", W.get(gs, c.id) == c and Context.find(gs, c.id) == c)
        c.personal.host = { light_inf = 0.49 }
        check("49人是真实残兵", Host.totalOf(c), 49)
        reject("49人", gs, c, 101, "至少需要50人")
        c.personal.host = { heavy_cav = 1 }
        check("一团重骑兵50人", Host.totalOf(c), 50)
        local before = snapshot(gs)
        local v = Raid.preview(gs, c, 101)
        check("正好50人可发动", v.canRaid, true)
        check("50人预估纯读", snapshot(gs), before)
        local r = launch(gs, c, 101, 0.999, 0.5)
        check("50人零驻军得手", r.won, true)
        check("50人不补成100人", Host.totalOf(c), 50)
    end)

    testCase("混编/双方对称/驻军与兵种风险", function()
        local gs, c, p = fixture(150)
        p.unitMix = { light_inf = 2 / 3, heavy_cav = 1 / 3 }
        check("100步兵加50骑兵=150人", Host.totalOf(c), 150)
        local before = snapshot(gs)
        fixedRoll(0, 0)
        local mixed = Raid.preview(gs, c, 101)
        near("相同混编双方战力对称", mixed.attackPower, mixed.defensePower)
        near("相同混编胜率一半", mixed.chance, 0.5)
        local expected = 50 + math.sqrt(120 * 90)
        near("混编按100/50兵种尺寸计战力", mixed.attackPower, expected)
        c.personal.host = { light_inf = 1 }
        local infantry = Raid.preview(gs, c, 101)
        c.personal.host = { heavy_cav = 1 }
        local cavalry = Raid.preview(gs, c, 101)
        checkTrue("步兵也贡献战力", mixed.attackPower > cavalry.attackPower)
        checkTrue("骑兵也贡献战力", mixed.attackPower > infantry.attackPower)
        c.personal.host = { light_inf = 1, heavy_cav = 1 }
        p.garrison = 300
        local more = Raid.preview(gs, c, 101)
        checkTrue("增驻军降低得手率", more.chance < mixed.chance)
        p.garrison, p.unitMix = 150, { light_inf = 1 }
        local lightGuard = Raid.preview(gs, c, 101)
        p.unitMix = { heavy_cav = 1 }
        local heavyGuard = Raid.preview(gs, c, 101)
        checkTrue("守军兵种变强提高风险", heavyGuard.chance < lightGuard.chance)
        p.unitMix = { light_inf = 2 / 3, heavy_cav = 1 / 3 }
        gs.buildingState = { provinces = { ["101"] = { buildings = { walls = { condition = 100, active = true } } } } }
        local builtBefore = snapshot(gs)
        local walls = Raid.preview(gs, c, 101)
        checkTrue("真实城垣提高守方风险", Buildings.defenseMultiplier(gs, 101) > 1 and walls.chance < mixed.chance)
        check("有建筑预估仍纯读", snapshot(gs), builtBefore)
        gs.buildingState = nil
        check("无建筑预估仍无隐性写入", snapshot(gs), before)
        check("所有预估零抽样", rollCalls, 0)
    end)

    testCase("纯resolve固定抽样与无护卫边界", function()
        local gs, c = fixture()
        local before = snapshot(gs)
        fixedRoll(0, 0)
        local won = Raid.resolve(150, 150, 100, 100, 0, 0)
        local lost = Raid.resolve(150, 150, 100, 100, 0.999, 0.5)
        check("同一战力低骰赢", won.won, true)
        check("同一战力高骰输", lost.won, false)
        checkTrue("纯败退损失严格过半", lost.attLoss > 75 and lost.attRemaining < 75)
        check("纯结算双方人数守恒", won.attLoss + won.attRemaining + won.defLoss + won.defRemaining, 300)
        local empty = Raid.resolve(50, 0, 10, 0, 0.999, 1)
        check("零护卫确定成功", empty.won, true)
        check("零护卫不凭空造成伤亡", empty.attLoss + empty.defLoss, 0)
        check("没有攻击者不凭空获胜", Raid.resolve(0, 0, 0, 0, 0, 0).won, false)
        check("纯resolve不访问随机源", rollCalls, 0)
        check("纯resolve不写世界", snapshot(gs), before)
        c.personal.host = nil
        reject("无部曲", gs, c, 101, "至少需要50人")
    end)

    testCase("零驻军收益守恒/治安民心名声/非占领", function()
        local gs, c, p, f = fixture()
        local r = launch(gs, c, 101, 0.999, 0.5)
        check("零驻军获胜", r.won, true)
        check("赢得金按本省产出两倍", r.gold, 20)
        check("粮限制在私人载重35", r.food, 35)
        check("私人金精确转入", c.personal.gold, 120)
        check("公库金精确扣款", f.gold, 980)
        check("金钱转账守恒", c.personal.gold + f.gold, 1100)
        check("粮食转账守恒", Trade.holding(c, "food") + f.food, 1000)
        check("零守军私人无战损", Host.totalOf(c), 150)
        check("治安精确-20", p.stability, 40)
        check("民心精确-15", p.mood, 45)
        check("名声精确+3", c.prestige, 13)
        check("通缉本局侠客", f.wantedWanderers[c.id], true)
        check("战报同一对象保存", c.personal.raidLastReport, r)
        check("省归属不变", p.ownerId, 1)
        check("不变占领方", p.occupiedBy, nil)
        check("不创建正规军令", #gs.armies, 0)
        check("不创建正规战斗", next(gs.battles), nil)
        check("侠客不变国君/国籍", c.factionId, nil)
        check("仍是本局侠客对象", W.get(gs, c.id), c)
    end)

    testCase("胜后clamp与公库不足/无资源", function()
        local gs, c, p, f = fixture()
        p.stability, p.mood, c.prestige = 8, 4, 99
        f.gold, f.food = 3, 2
        local r = launch(gs, c, 101, 0, 0)
        check("金受公库实存限制", r.gold, 3)
        check("粮受公库实存限制", r.food, 2)
        check("公库金不透支", f.gold, 0)
        check("公库粮不透支", f.food, 0)
        check("小公库金守恒", c.personal.gold + f.gold, 103)
        check("小公库粮守恒", Trade.holding(c, "food") + f.food, 2)
        check("治安下限clamp", p.stability, 0)
        check("民心下限clamp", p.mood, 0)
        check("名声上限clamp", c.prestige, 100)
        local gs2, c2, p2, f2 = fixture()
        f2.gold, f2.food, p2.baseGold, p2.baseFood = 0, 0, 0, 0
        local empty = launch(gs2, c2, 101, 0, 0)
        check("无公库也不虚造金粮", empty.gold + empty.food, 0)
        check("无收益仍有实质治安代价", p2.stability, 40)
    end)

    testCase("战后载重按真实残兵/满载与原货不消失", function()
        local gs, c, p, f = fixture(150)
        c.personal.goods = { food = 10, gold = 23 }
        c.personal.goodsCost = { food = { qty = 10, total = 8, fromPid = 101 } }
        local r = launch(gs, c, 101, 0, 0)
        check("赢仍有真实私人战损15", r.attLoss, 15)
        check("战损确实扣掉私人15人", Host.totalOf(c), 135)
        check("战前35战后33载重", Trade.capacityOf(c), 33)
        check("战后已满载不加粮", r.food, 0)
        check("不静默删原货", Trade.loadOf(c), 33)
        check("没加粮就不扣公粮", f.food, 1000)
        check("守军只扣当省45人", p.garrison, 105)
        local gs2, c2, _, f2 = fixture(150)
        c2.personal.goods = { gold = 32 }
        local r2 = launch(gs2, c2, 101, 0, 0)
        check("按战后剩余载重仅加1粮", r2.food, 1)
        check("加粮后真实载重恰好上限", Trade.loadOf(c2), Trade.capacityOf(c2))
        check("按实际1粮扣公庫", f2.food, 999)
        local gs3, c3 = fixture(150)
        c3.personal.goods = { gold = 40 }
        local r3 = launch(gs3, c3, 101, 0, 0)
        check("战后超载仍不加粮", r3.food, 0)
        check("原有超载货物不消失", Trade.holding(c3, "gold"), 40)
    end)

    testCase("败退过半/25%钱包/只损本地与实控方军账", function()
        local gs, c, p, owner = fixture(150)
        p.occupiedBy = 2
        local controller = gs.factions[2]
        gs.provinces[103].garrison = 80
        local army = { id = 9001, factionId = 2, size = 70, status = "marching", targetId = 103 }
        gs.armies[1] = army
        local battle = { att = { factionId = 1, size = 33 }, def = { factionId = 2, size = 40 } }
        gs.battles[102] = battle
        Ledger.reconcile(gs, controller)
        check("战前实控军账含其他省/军令/战斗", controller.armySize, 340)
        local unrelated = snapshot({ gs.provinces[103], army, battle, owner })
        local r = launch(gs, c, 101, 0.999, 0.5)
        check("发动成功但战报败退", r.won, false)
        checkTrue("实际部曲损失超过一半", 150 - Host.totalOf(c) > 75)
        check("私人真实损失等于战报", Host.totalOf(c), 150 - r.attLoss)
        check("钱包只损25%", c.personal.gold, 75)
        check("战报钱包损失25金", r.goldLost, 25)
        check("败退没有金粮收益", r.gold + r.food, 0)
        check("败退不伤治安", p.stability, 60)
        check("败退不伤民心", p.mood, 60)
        check("败退不加名声", c.prestige, 10)
        check("国家只扣本省战损", p.garrison, 150 - r.defLoss)
        check("国家总账含其他军令不漏账", controller.armySize, 340 - r.defLoss)
        check("其他省/军令/战斗/原主国无改动", snapshot({ gs.provinces[103], army, battle, owner }), unrelated)
        check("只通缉实控国家", Raid.isWanted(controller, c.id), true)
        check("原主国不被误通缉", Raid.isWanted(owner, c.id), false)
        check("战报记实控国", r.factionId, 2)
        check("败退不改变实控方", p.occupiedBy, 2)
        check("败退不改变正式归属", p.ownerId, 1)
        check("败退不新增军令", #gs.armies, 1)
        check("原战斗同对象不变", gs.battles[102], battle)
        check("败退不设省级得手冷却", p.raidLastDay, nil)
        check("败退仍记个人休整", c.personal.raidLastDay, Raid.nowDay())
    end)

    testCase("正规交战显示battle.def并拒绝重复使用", function()
        local gs, c, p = fixture()
        local battle = { att = { factionId = 2, size = 300 }, def = { factionId = 1, size = 77 } }
        gs.battles[101] = battle
        p.garrison = 0
        local view = Raid.preview(gs, c, 101)
        check("交战省真实显示77守军非0", view.garrison, 77)
        check("交战状态真实显示", view.inBattle, true)
        reject("正规交战中", gs, c, 101, "正规交战")
        check("没复制出第二场战斗", gs.battles[101], battle)
    end)

    testCase("负年360日历/缺记录/7与90日独立冷却", function()
        local gs, c, p = fixture()
        check("公元前770年日序", Raid.nowDay(), -277199)
        check("无历史记录不误当零日", Raid.remainingDays(nil, 90), 0)
        check("坏记录不制造永久冷却", Raid.remainingDays(0 / 0, 90), 0)
        local startDay = -277199
        launch(gs, c, 101, 0, 0)
        check("成功记个人负日序", c.personal.raidLastDay, startDay)
        check("成功记省级负日序", p.raidLastDay, startDay)
        local v0 = Raid.preview(gs, c, 101)
        check("当天个人要7天休整（独立固定值）", v0.personWait, 7)
        check("当天省要90天恢复（独立固定值）", v0.provinceWait, 90)
        reject("当日重抢", gs, c, 101, "休整")
        c.personal.provinceId = 102
        reject("换省仍要个人休整", gs, c, 102, "休整")
        setDay(startDay + 6)
        check("第6天个人仍剩1天", Raid.preview(gs, c, 102).personWait, 1)
        reject("第6天不能再发", gs, c, 102, "休整")
        setDay(startDay + 7)
        check("第7天换省可发动", Raid.preview(gs, c, 102).canRaid, true)
        c.personal.provinceId = 101
        check("第7天本省仍剩83天", Raid.preview(gs, c, 101).provinceWait, 83)
        reject("个人好了省未恢复", gs, c, 101, "恢复")
        local other = W.create(gs, { name = "另一名侠客", provinceId = 101 })
        other.personal.host, other.personal.hostMorale = { light_inf = 1 }, 100
        reject("其他侠客共享省级冷却", gs, other, 101, "恢复")
        setDay(startDay + 89)
        check("第89天省仍剩1天", Raid.preview(gs, other, 101).provinceWait, 1)
        reject("第89天不可抢", gs, other, 101, "恢复")
        setDay(startDay + 90)
        check("第90天其他侠客可抢", Raid.preview(gs, other, 101).canRaid, true)
        local r = launch(gs, other, 101, 0, 0)
        check("90天后真正再发动", r.won, true)
        setDay(-770 * 360 + 360)
        check("负年12月30日", Raid.nowDay(), -276840)
        setDay(-769 * 360 + 1)
        check("跨负年仍严格过1日", Raid.nowDay() - (-276840), 1)
    end)

    testCase("旅途/活计/死亡/陈旧同ID/远程全无副作用", function()
        local gs, c = fixture()
        c.personal.travel = { targetId = 102, path = { 101, 102 } }
        reject("旅途中", gs, c, 101, "旅途中")
        c.personal.travel = nil
        c.personal.wanderJob = { jobId = "escort", provinceId = 101 }
        reject("受雇中", gs, c, 101, "营生")
        c.personal.wanderJob = nil
        c.alive = false
        reject("人物已死", gs, c, 101, "存活侠客")
        c.alive = true
        local stale = { id = c.id, name = "陈旧同ID对象", isWanderer = true, alive = true,
            personal = { provinceId = 101, gold = 500, host = { light_inf = 1 }, hostMorale = 100 } }
        reject("陈旧同ID对象", gs, stale, 101, "本局存活侠客")
        reject("远程劫掠", gs, c, 102, "不能远程")
        c.personal.hostMorale = 0
        reject("士气为零", gs, c, 101, "士气")
        c.personal.hostMorale = 100
        gs.provinces[101].isOcean = true
        reject("海洋", gs, c, 101, "陆地")
        gs.provinces[101].isOcean = nil
        gs.provinces[101].ownerId = nil
        reject("无主地", gs, c, 101, "领主")
    end)

    testCase("劫粮成本/原地折价/混仓不可洗白", function()
        local gs, c = fixture()
        local r = launch(gs, c, 101, 0, 0)
        local cost = c.personal.goodsCost.food
        check("劫粮记真实产地", cost.fromPid, 101)
        check("劫粮无采购成本", cost.total, 0)
        check("劫粮成本记录数量", cost.qty, r.food)
        local market = Trade.marketPrice(gs, 101, "food")
        if not market then error("fixture陆地无真实粮价") end
        local goldBefore = c.personal.gold
        local ok, _, profit = Trade.sell(gs, c, "food", r.food)
        check("真实Trade卖劫粮", ok, true)
        near("原地劫粮仍只六成价", c.personal.gold - goldBefore, market * 0.6 * r.food)
        near("零成本盈亏按实际收入", profit or -999, market * 0.6 * r.food)
        check("卖空成本记录删除", c.personal.goodsCost.food, nil)
        local gs2, c2 = fixture()
        local bought, msg = Trade.buy(gs2, c2, "food", 5)
        check("原地先真实买入5粮", bought, true)
        if not bought then error("真实Trade买入失败：" .. tostring(msg)) end
        local oldCost = c2.personal.goodsCost.food.total
        local r2 = launch(gs2, c2, 101, 0, 0)
        check("买货混劫货仍保最早原产地", c2.personal.goodsCost.food.fromPid, 101)
        near("劫货不污染原采购总成本", c2.personal.goodsCost.food.total, oldCost)
        check("混仓成本数量和", c2.personal.goodsCost.food.qty, 5 + r2.food)
        local beforeSale = c2.personal.gold
        local sellOK = Trade.sell(gs2, c2, "food", 5 + r2.food)
        check("混仓可真实卖出", sellOK, true)
        near("买粮混劫粮不能洗成异地原价", c2.personal.gold - beforeSale, market * 0.6 * (5 + r2.food))
    end)

    testCase("坏档成本布尔值真实恢复后完整劫掠结算", function()
        local gs, original, p, f = fixture()
        original.personal.host = { light_inf = 1 }
        original.personal.goodsCost = { food = true }
        -- 真正走capture→restore；不把手造/陈旧人物绕过本局对象校验，也不碰真实存档槽。
        local data = W.capture(gs)
        W.restore(gs, data)
        local c = W.get(gs, original.id)
        checkTrue("坏档经W.restore恢复合法侠客", c ~= nil and c ~= original and c.isWanderer and c.alive)
        if not c then error("合法人物恢复失败，不能省略坏档测试") end
        check("坏档侠客仍是本局真实对象", Context.find(gs, c.id), c)
        check("真实restore保留异常布尔成本输入", c.personal.goodsCost.food, true)
        check("恢复后部曲正常100人", Host.totalOf(c), 100)
        check("坏档本省零驻军", p.garrison, 0)
        local beforePreview = snapshot(gs)
        check("坏档成本不影响劫掠资格", Raid.preview(gs, c, 101).canRaid, true)
        check("坏档预估仍纯读", snapshot(gs), beforePreview)
        fixedRoll(0, 0)
        local callOK, raidOK, msg, report = pcall(Raid.raid, gs, c, 101)
        checkTrue("坏档成本真实raid不抛错（pcall错必须FAIL）", callOK, callOK and msg or raidOK)
        check("坏档raid真正发动成功", raidOK, true)
        checkTrue("坏档raid返回成功战报", type(report) == "table" and report.won == true)
        check("坏档实际发动两次抽样", rollCalls, 2)
        check("坏档金转入私财", c.personal.gold, 120)
        check("坏档公金完整扣款", f.gold, 980)
        check("坏档全结算金守恒", c.personal.gold + f.gold, 1100)
        check("坏档按100人载重得30粮", Trade.holding(c, "food"), 30)
        check("坏档公粮完整扣款", f.food, 970)
        check("坏档全结算粮守恒", Trade.holding(c, "food") + f.food, 1000)
        check("坏档战报完整保存", c.personal.raidLastReport, report)
        check("坏档个人休整完整保存", c.personal.raidLastDay, -277199)
        check("坏档省恢复完整保存", p.raidLastDay, -277199)
        check("坏档治安完整扣20", p.stability, 40)
        check("坏档民心完整扣15", p.mood, 45)
        check("坏档名声完整加3", c.prestige, 13)
        check("坏档完整记通缉", Raid.isWanted(f, c.id), true)
        local cost = c.personal.goodsCost.food
        checkTrue("异常成本记录修复为table", type(cost) == "table")
        checkTrue("修复成本记录有真实零成本和原产地",
            type(cost) == "table" and cost.qty == 30 and cost.total == 0 and cost.fromPid == 101)
        check("坏档劫掠不占领", p.occupiedBy, nil)
        check("坏档劫掠不造正规军令", #gs.armies, 0)
        check("坏档劫掠不造正规战斗", next(gs.battles), nil)
    end)

    testCase("通缉拒投/available显示但不可投/其他国真join", function()
        local gs, c, _, f = fixture()
        launch(gs, c, 101, 0, 0)
        c.prestige = 100
        checkTrue("真实CS官职目录存在", #(CS.POSTS or {}) > 0)
        checkTrue("目标有真实空缺", Service.vacanciesOf(gs, 1) > 0)
        local before = snapshot(gs)
        local opts = Service.availableFactions(gs, c)
        local wanted, other = {}, {}
        for _, opt in ipairs(opts) do
            if opt.factionId == 1 then wanted = opt end
            if opt.factionId == 2 then other = opt end
        end
        check("通缉国仍在available列表", wanted.factionId, 1)
        check("列表明确通缉", wanted.wanted, true)
        check("名声100也不可普通投靠", wanted.canJoin, false)
        check("其他国家仍可join", other.canJoin, true)
        check("available全世界纯读", snapshot(gs), before)
        local ok, msg = Service.join(gs, c, 1)
        check("Service真实拒通缉", ok, false)
        checkTrue("Service消息说明通缉", msg:find("通缉", 1, true) ~= nil, msg)
        check("Service拒绝无副作用", snapshot(gs), before)
        check("底层W.joinFaction也不能绕过", W.joinFaction(gs, c.id, 1), false)
        check("底层拒绝仍无副作用", snapshot(gs), before)
        f.wantedWanderers = { [tostring(c.id)] = true }
        check("字符串通缉ID仍识别", Raid.isWanted(f, c.id), true)
        check("字符串通缉ID投效仍拒", Service.join(gs, c, 1), false)
        local joined, joinMsg = Service.join(gs, c, 2)
        check("未通缉国真实投效成功", joined, true)
        if not joined then error("其他国真实join失败：" .. tostring(joinMsg)) end
        check("投效进正确国家", c.factionId, 2)
        check("投效移出侠客表", W.get(gs, c.id), nil)
        check("真实CS索引同对象", gs._charIndex[c.id], c)
        check("Context在国家表查同对象", Context.find(gs, c.id), c)
        check("入仕不清原国通缉", Raid.isWanted(f, c.id), true)
        check("入仕不伪造赦免", gs.factions[2].wantedWanderers, nil)
    end)

    check("所有fixture测试未改变真实世界数据", snapshot(GS), worldBefore)
end

-- 任何case或入口异常均计FAIL；最终还原所有进程内替换，变异模式绝不改期望输出。
local function finish()
    if saved.roll then Raid.roll = saved.roll end
    if saved.getState then Time.getState = saved.getState end
    if saved.applyLoss then Host.applyLoss = saved.applyLoss end
    if saved.adjust then Order.adjust = saved.adjust end
    if saved.personDays ~= nil then Raid.PERSON_COOLDOWN_DAYS = saved.personDays end
    if saved.provinceDays ~= nil then Raid.PROVINCE_COOLDOWN_DAYS = saved.provinceDays end
    if saved.nextId ~= nil then CS._nextId = saved.nextId end
    print(string.format("[RaidProbe] 结果 CASES=%d ASSERTIONS=%d PASS=%d FAIL=%d", cases, pass + fail, pass, fail))
    engine:Exit()
end

function HandleWandererRaidProbe()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true
    local ok, err = xpcall(runTests, traceback)
    if not ok then checkTrue("专项入口异常明确FAIL", false, err) end
    finish()
end

function Start()
    local ok, err = xpcall(gameStart, traceback)
    if not ok then
        checkTrue("真实main启动异常明确FAIL", false, err)
        finish()
        return
    end
    SubscribeToEvent("Update", "HandleWandererRaidProbe")
end
