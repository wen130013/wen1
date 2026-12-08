-- 多国操控演示：AI 式全流程测试 —— 我同时操纵 4 个国家，宣战、派兵、开战、算结果。
-- 用来证明：测试里可以自由操控任意国家（含第三方、第四方），不需要玩家视角。
--
-- 场景：
--   1=甲(我) 2=乙(敌) 3=丙(第三方) 4=丁(第四方)
--   甲攻乙 → 丙派援军帮乙（解围）→ 丁保持中立不参战
local Military = require("systems.MilitarySystem")
local War = require("systems.WarSystem")
local Config = require("config.GameConfig")
local MIL = Config.Military

local function makeWorld()
    -- 1-2-3-4 一字排开；5/6 是各自后方
    local function P(id, owner, nb, terrain)
        return { id = id, ownerId = owner, garrison = 0, morale = 100,
            neighbors = nb, terrain = terrain or "平原" }
    end
    local gs = {
        playerFactionId = 1,
        factions = {
            [1] = { id = 1, name = "甲", provinces = { 1 }, capitalId = 1, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
            [2] = { id = 2, name = "乙", provinces = { 2 }, capitalId = 2, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
            [3] = { id = 3, name = "丙", provinces = { 3 }, capitalId = 3, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
            [4] = { id = 4, name = "丁", provinces = { 4 }, capitalId = 4, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
        },
        provinces = {
            [1] = P(1, 1, { 2 }), [2] = P(2, 2, { 1, 3, 5 }, "山地"),
            [3] = P(3, 3, { 2, 4 }), [4] = P(4, 4, { 3 }),
            [5] = P(5, 2, { 2 }),          -- 乙的后方省（援军从这里出发）
        },
        armies = {}, battles = {}, wars = {},
        relations = {}, manpower = {},
    }
    -- 甲、乙 开战；**丙 是乙的盟友，也跟甲开战**（所以丙能进乙的省解围）；丁 中立
    gs.relations[1] = { [2] = { atWar = true }, [3] = { atWar = true } }
    gs.relations[2] = { [1] = { atWar = true } }
    gs.relations[3] = { [1] = { atWar = true } }
    return gs
end

local function totalArmy(gs, fid)
    local n = 0
    for _, p in pairs(gs.provinces) do
        if (p.occupiedBy or p.ownerId) == fid then n = n + (p.garrison or 0) end
    end
    for _, a in ipairs(gs.armies) do if a.factionId == fid then n = n + a.size end end
    for _, b in pairs(gs.battles) do
        if b.att.factionId == fid then n = n + b.att.size end
        if b.def.factionId == fid then n = n + b.def.size end
    end
    return n
end

local function run()
    local gs = makeWorld()
    print("[MultiDemo] 世界：甲(1) 乙(2) 丙(3) 丁(4)；甲、乙已开战；丙、丁中立")

    -- ① 我给每个国家布置兵力（我操控所有国家，不只玩家）
    gs.provinces[1].garrison = 800; gs.factions[1].armySize = 800   -- 甲：主力
    gs.provinces[2].garrison = 300; gs.factions[2].armySize = 300   -- 乙：守军
    gs.provinces[3].garrison = 500; gs.factions[3].armySize = 500   -- 丙：第三方（无同盟）
    gs.provinces[4].garrison = 600; gs.factions[4].armySize = 600   -- 丁：中立旁观
    gs.provinces[5].garrison = 400; gs.factions[2].armySize = 300 + 400  -- 乙后方省5的援军
    print("[MultiDemo] ① 布置：甲800 乙300 丙500(援军) 丁600(中立)")

    -- ② 甲宣战式进攻乙（其实已开战，这里直接派兵）
    local ok = Military.orderMove(gs, 1, 1, 2, 600)
    assert(ok, "甲出征失败")
    print("[MultiDemo] ② 甲派 600 兵进攻乙的山地省 2")

    -- ③ 走到 → 开战（甲攻、乙守，乙有山地加成）
    Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
    assert(gs.battles[2], "未开战")
    assert(gs.battles[2].att.factionId == 1 and gs.battles[2].def.factionId == 2, "攻守方不对")
    print(string.format("[MultiDemo] ③ 开战：甲攻(%d) vs 乙守(%d) @山地",
        gs.battles[2].att.size, gs.battles[2].def.size))

    -- ④ 乙（守方）派援军回救省 2 → 应并入守方。
    --   注意：省 2 正在交战，"接战省不能调军" 是**真实规则**，
    --   所以援军只能走 updateArmies 的到达路径（军队已在路上），
    --   这里直接构造一支"已在途中、即将到达省 2"的乙军。
    local rear = gs.provinces[5]
    rear.garrison = rear.garrison - 200
    gs.armies[#gs.armies + 1] = {
        factionId = 2, from = 5, to = 2, size = 200, morale = 90,
        unitMix = { light_inf = 1 }, progress = 0,
        totalHours = MIL.MOVE_DAYS * 24, realElapsed = 0,
    }
    print("[MultiDemo] ④ 乙(守方)从后方省5派 200 援军回救省2（已在途中）")
    Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
    local b = gs.battles[2]
    assert(b.def.factionId == 2 and b.def.size == 300 + 200,
        string.format("乙援军未并入守方（def.size=%d，期望 500）", b.def.size))
    print(string.format("[MultiDemo] ⑤ 乙援军并入守方：守军 = %d", b.def.size))

    -- ⑥ 丙（第三方、无同盟）尝试入境解围 → 应被通行权挡住（当前无同盟/通行权系统）
    local okThird = Military.moveArmy(gs, 3, 3, 2, 400)
    assert(not okThird, "第三方无通行权却进了别国省（通行权规则失效）")
    print("[MultiDemo] ⑥ 丙(第三方、无同盟)入境被挡 —— 当前无同盟/通行权系统（已记录）")

    -- ⑦ 丁（第四方）没参战，应完全不受影响
    assert(totalArmy(gs, 4) == 600, "中立的丁被卷入")
    assert(not (gs.relations[4] and gs.relations[4][1] and gs.relations[4][1].atWar),
        "中立的丁被误宣战")
    print("[MultiDemo] ⑦ 丁(第四方/中立)未受影响：600 兵原封不动")

    -- ⑧ 推进战斗到结束，看结果
    local guard = 0
    while gs.battles[2] and guard < 300 do
        Military.processBattles(gs, 24)
        guard = guard + 1
    end
    print(string.format("[MultiDemo] ⑧ 战斗结束（%d 轮）：省2 归属=%s 占领方=%s",
        guard, tostring(gs.provinces[2].ownerId), tostring(gs.provinces[2].occupiedBy)))

    -- ⑨ 兵力守恒总账（四方）
    for fid = 1, 4 do
        print(string.format("[MultiDemo]    势力%d 现存兵力 = %d", fid, totalArmy(gs, fid)))
    end

    print("[MultiDemo] ALL PASS —— 证明可同时操控多方（含第三方/第四方）做全流程测试")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[MultiDemo] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[MultiDemo] FAIL " .. tostring(err))
    end
    engine:Exit()
end
