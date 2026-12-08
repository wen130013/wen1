-- AL1+AL2 专项：同盟系统（结盟/解盟 + 盟友可过境）。
--
-- AL1 结盟：两国同意 → relations 共享记录上 ally=true（天然对称）。
-- AL2 通行：盟友的省，另一方军队可过境（照 EU4"同战盟友自动互相通行"）。
--
-- 反例守住：交战中不能结盟；已同盟不能重复结；非盟友（中立）仍不能过境。
local Dip = require("systems.DiplomacySystem")
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")
local MIL = Config.Military

local function world()
    local function P(id, owner, nb)
        return { id = id, ownerId = owner, garrison = 0, morale = 100, neighbors = nb, terrain = "平原" }
    end
    return {
        playerFactionId = 1,
        factions = {
            [1] = { id = 1, name = "甲", provinces = { 1 }, capitalId = 1, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
            [2] = { id = 2, name = "乙", provinces = { 2 }, capitalId = 2, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
            [3] = { id = 3, name = "丙", provinces = { 3 }, capitalId = 3, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
        },
        -- 1-2-3 一字排开
        provinces = { [1] = P(1, 1, { 2 }), [2] = P(2, 2, { 1, 3 }), [3] = P(3, 3, { 2 }) },
        armies = {}, battles = {}, wars = {}, relations = {}, manpower = {},
    }
end

local function run()
    -- ① AL1：结盟，双向对称
    do
        local gs = world()
        assert(not Dip.isAlly(gs, 1, 2), "初始不该是盟友")
        assert(Dip.formAlliance(gs, 1, 2), "结盟失败")
        assert(Dip.isAlly(gs, 1, 2) and Dip.isAlly(gs, 2, 1), "结盟不对称（单向）")
        assert(Dip.isAlly(gs, 1, 2) == Dip.isAlly(gs, 2, 1), "两向读取不一致")
        local allies = Dip.getAllies(gs, 1)
        assert(#allies == 1 and allies[1] == 2, "getAllies 结果不对")
        print("[Alliance] PASS ① 结盟成功且双向对称（ally 挂在共享记录上）")
    end

    -- ② AL1 反例：重复结盟 / 交战中结盟
    do
        local gs = world()
        assert(Dip.formAlliance(gs, 1, 2), "首次结盟失败")
        local ok, reason = Dip.canFormAlliance(gs, 1, 2)
        assert(not ok and reason == "已经是同盟", "重复结盟未被拒：" .. tostring(reason))

        local gs2 = world()
        gs2.relations[1] = { [2] = { value = 0, atWar = true } }
        gs2.relations[2] = { [1] = gs2.relations[1][2] }
        local ok2, reason2 = Dip.canFormAlliance(gs2, 1, 2)
        assert(not ok2 and reason2 == "交战中不能结盟", "交战中结盟未被拒：" .. tostring(reason2))
        print("[Alliance] PASS ② 重复结盟/交战中结盟被拒")
    end

    -- ③ AL1：解盟（掉关系值）
    do
        local gs = world()
        Dip.formAlliance(gs, 1, 2)
        local before = Dip.getRelationValue(gs, 1, 2)
        assert(Dip.breakAlliance(gs, 1, 2), "解盟失败")
        assert(not Dip.isAlly(gs, 1, 2) and not Dip.isAlly(gs, 2, 1), "解盟不对称")
        assert(Dip.getRelationValue(gs, 1, 2) == before - 20, "解盟未掉关系值")
        assert(not Dip.breakAlliance(gs, 1, 2), "非盟友却解盟成功")
        print("[Alliance] PASS ③ 解盟成功、掉关系值、重复解盟被拒")
    end

    -- ④ AL2：盟友可过境（非盟友不行）
    do
        local gs = world()
        gs.provinces[1].garrison = 500
        gs.factions[1].armySize = 500
        -- 非盟友：不能进乙(2)的省
        assert(not Military.canPassThrough(gs, 1, 2), "非盟友却能进别国省")
        -- 结盟后：能进
        Dip.formAlliance(gs, 1, 2)
        assert(Military.canPassThrough(gs, 1, 2), "盟友却不能过境（AL2 失效）")
        assert(Military.canPassThrough(gs, 2, 1), "过境不对称")
        print("[Alliance] PASS ④ 结盟后可过境、非盟友不可（AL2）")
    end

    -- ⑤ AL2 端到端（方案 A）：盟友省**纯过境、不驻防**（兵不送人）
    do
        local gs = world()
        gs.provinces[1].garrison = 500
        gs.factions[1].armySize = 500
        gs.provinces[2].garrison = 100
        gs.factions[2].armySize = 100
        Dip.formAlliance(gs, 1, 2)
        -- 甲从省1 走到盟友省2 作为**终点** → 不该并进盟友驻军
        local ok = Military.orderMove(gs, 1, 1, 2, 200)
        assert(ok, "盟友间调军失败")
        local beforeAlly = gs.provinces[2].garrison
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        assert(gs.provinces[2].garrison == beforeAlly,
            string.format("军队并进了盟友驻军（盟友 %d → %d），等于送兵", beforeAlly, gs.provinces[2].garrison))
        -- 兵力守恒：甲的总兵力不变（退回或保留军令，总之没送人）
        local myTotal = (gs.provinces[1].garrison or 0)
        for _, a in ipairs(gs.armies) do if a.factionId == 1 then myTotal = myTotal + a.size end end
        assert(myTotal == 500, string.format("甲兵力不守恒（%d ≠ 500）", myTotal))
        print("[Alliance] PASS ⑤ 盟友省纯过境不驻防（方案 A），兵力不送人")
    end

    -- ⑤b AL2 解围：军队走到**有战斗的盟友省** → 并入守方参战
    do
        local gs = world()
        gs.provinces[1].garrison = 300
        gs.factions[1].armySize = 300
        gs.provinces[2].garrison = 200
        gs.factions[2].armySize = 200
        gs.provinces[3].garrison = 600
        gs.factions[3].armySize = 600
        Dip.formAlliance(gs, 1, 2)
        -- 丙(3) 打乙(2) 的省 → 开战
        gs.relations[2] = gs.relations[2] or {}
        gs.relations[2][3] = { value = 0, atWar = true }
        gs.relations[3] = gs.relations[3] or {}
        gs.relations[3][2] = gs.relations[2][3]
        gs.provinces[2].neighbors = { 1, 3 }
        Military.orderMove(gs, 3, 3, 2, 400)
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        assert(gs.battles[2], "丙未开战")
        -- 甲(1) 是乙的盟友，从省1 派兵去省2 → 应并入守方（解围）
        Military.orderMove(gs, 1, 1, 2, 200)
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        local b = gs.battles[2]
        assert(b and b.def.factionId == 2, "解围战斗结构不对")
        assert(b.def.size == 200 + 200,
            string.format("盟友援军未并入守方解围（def.size=%d，期望 400）", b.def.size))
        print("[Alliance] PASS ⑤b 盟友解围：走到有战斗的盟友省 → 并入守方")
    end

    -- ⑥ 解盟后立刻不能过境（规则即时生效）
    do
        local gs = world()
        Dip.formAlliance(gs, 1, 2)
        assert(Military.canPassThrough(gs, 1, 2), "结盟后应能过境")
        Dip.breakAlliance(gs, 1, 2)
        assert(not Military.canPassThrough(gs, 1, 2), "解盟后仍能过境（规则未即时生效）")
        print("[Alliance] PASS ⑥ 解盟后通行权即时失效")
    end

    print("[Alliance] ALL PASS")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[Alliance] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[Alliance] FAIL " .. tostring(err))
    end
    engine:Exit()
end
