-- M07-A/N2 专项：途经敌省的行为。
--   A（用户口径，照 AoH3）：路途省**不占领、不停留**，直接走向最终目标。
--   N2：途经省**有敌驻军**挡路 → 就地接战（照 AoH3 "自动触发战斗"）。
--
-- 走廊：1(己方,出发) - 2(敌,途经) - 3(敌,最终目标)
--   ① 途经省 2 空（守军 0）→ 不停不留、不占领、继续走向 3
--   ② 途经省 2 有敌驻军 → 在 2 接战（不继续走）
--   ③ 接战后打赢 → 不自动续路（停在占领的省，玩家再下令）
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")
local MIL = Config.Military

local function corridor()
    local gs = { playerFactionId = 1, factions = {
        [1] = { id = 1, name = "甲", provinces = { 1 }, capitalId = 1, armySize = 1000,
            mainUnitId = "light_inf", policies = {}, characters = {} },
        [2] = { id = 2, name = "乙", provinces = { 2, 3 }, capitalId = 3, armySize = 0,
            mainUnitId = "light_inf", policies = {}, characters = {} },
    }, provinces = {
        [1] = { id = 1, ownerId = 1, garrison = 500, morale = 100, neighbors = { 2 } },
        [2] = { id = 2, ownerId = 2, garrison = 0, morale = 100, neighbors = { 1, 3 }, terrain = "平原" },
        [3] = { id = 3, ownerId = 2, garrison = 0, morale = 100, neighbors = { 2 }, terrain = "平原" },
    }, armies = {}, battles = {}, wars = {},
        relations = { [1] = { [2] = { atWar = true } }, [2] = { [1] = { atWar = true } } } }
    return gs
end

local function run()
    -- ① 途经空敌省 → 不占领、继续走
    do
        local gs = corridor()
        local ok, army = Military.orderMove(gs, 1, 1, 3, 200)
        assert(ok, "调军失败")
        assert(army.routePath and #army.routePath == 2, "路径不是 2→3")
        -- 走完第一段（1→2）
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        assert(#gs.armies == 1, "到达途经省后军令消失了")
        local a = gs.armies[1]
        assert(a.to == 3, string.format("空敌省没有直接续路（to=%s）", tostring(a.to)))
        assert(gs.provinces[2].occupiedBy == nil, "空敌省被误占领（应直接通过）")
        assert(gs.provinces[2].garrison == 0, "空敌省被误驻军")
        assert(a.size == 200, "途经站改变了兵力")
        print("[ViaProvince] PASS ① 途经空敌省：不占领、不停留、继续走向最终目标")
    end

    -- ② 途经省有敌驻军 → 就地接战
    do
        local gs = corridor()
        gs.provinces[2].garrison = 300     -- 途经省有守军
        local ok, army = Military.orderMove(gs, 1, 1, 3, 200)
        assert(ok, "调军失败")
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        assert(gs.battles[2] ~= nil, "途经省有敌驻军却没有接战（直接穿过了）")
        assert(#gs.armies == 0, "接战后行军军令未消失")
        local b = gs.battles[2]
        assert(b.att.factionId == 1 and b.att.size == 200, "接战攻方不对")
        assert(b.def.factionId == 2 and b.def.size == 300, "接战守方不对")
        assert(gs.provinces[2].garrison == 0, "守军未转入战斗守方")
        print("[ViaProvince] PASS ② 途经省有敌驻军 → 就地接战（不穿过）")
    end

    -- ③ 接战打赢 → 停在占领的省，不自动续路
    do
        local gs = corridor()
        gs.provinces[2].garrison = 20      -- 极弱守军，必败
        local ok = Military.orderMove(gs, 1, 1, 3, 200)
        assert(ok, "调军失败")
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        assert(gs.battles[2] ~= nil, "未接战")
        -- 推进战斗到结束
        local guard = 0
        while gs.battles[2] and guard < 200 do
            Military.processBattles(gs, 24)
            guard = guard + 1
        end
        assert(gs.battles[2] == nil, "战斗未结束")
        assert(gs.provinces[2].occupiedBy == 1, "打赢后未占领途经省")
        -- 我方（势力 1）不应有续路军令 —— 停在被占领的省，等玩家再下令。
        --   （败方势力 2 可能留下溃退军令，那不是"我方续路"，不在此断言范围。）
        for _, a in ipairs(gs.armies) do
            assert(a.factionId ~= 1,
                "打赢后我方自动续路走向了最终目标（应停下等玩家下令）")
        end
        print("[ViaProvince] PASS ③ 途经接战打赢 → 停在被占领省，我方不自动续路")
    end

    print("[ViaProvince] ALL PASS")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[ViaProvince] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[ViaProvince] FAIL " .. tostring(err))
    end
    engine:Exit()
end
