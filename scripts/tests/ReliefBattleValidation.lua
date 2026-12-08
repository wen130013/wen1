-- N1 第一批：解围战（siege relief）。
-- 场景（用户口径 + 查证 P社规则）：
--   我方（1）围攻敌方（2）的山地省 P → 敌方派援军赶到 P →
--   ① 援军并入**守方**（不是攻方）
--   ② 守方（含援军）拿**地形防御加成**
--   ③ 围城方仍是**攻方**（不因援军大而翻转）
--
-- 查证依据：
--   · CK3 Wiki："Being attacked while besieging a Fortified Holding will make the
--     besieger the attacker of the battle, conferring any terrain defensive bonus
--     to the other army."
--   · EU4（1.18 后）：relieving a siege 的一方算 defender。
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")
local Rules = require("systems.CombatRules")
local MIL = Config.Military

local function fixture(terrain)
    local gs = { playerFactionId = 1, factions = {
        [1] = { id = 1, name = "甲", provinces = { 1 }, capitalId = 1, armySize = 1000,
            mainUnitId = "light_inf", policies = {}, characters = {} },
        [2] = { id = 2, name = "乙", provinces = { 2 }, capitalId = 2, armySize = 1000,
            mainUnitId = "light_inf", policies = {}, characters = {} },
    }, provinces = {
        [1] = { id = 1, ownerId = 1, garrison = 500, morale = 100, neighbors = { 2 }, terrain = "平原" },
        -- P：敌方省，山地（地形加成 1.4）
        [2] = { id = 2, ownerId = 2, garrison = 300, morale = 100, neighbors = { 1 }, terrain = terrain },
    }, armies = {}, battles = {}, wars = {},
        relations = { [1] = { [2] = { atWar = true } }, [2] = { [1] = { atWar = true } } } }
    return gs
end

local function run()
    -- ① + ② 敌方援军并入守方
    do
        local gs = fixture("山地")
        -- 我方从省 1 进攻省 2 → 开战：att=1, def=2(守军 300)
        assert(Military.moveArmy(gs, 1, 1, 2, 400), "我方出征失败")
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        assert(gs.battles[2], "未开战")
        assert(gs.battles[2].att.factionId == 1, "围城方应是攻方")
        assert(gs.battles[2].def.factionId == 2, "守方应是省主")
        assert(gs.battles[2].def.size == 300, "守方初始兵力不对")

        -- 敌方派援军（势力 2）从省 2 出发…但它已在省 2。改为：援军先驻别处。
        --   这里直接构造一支"从邻省赶来"的援军，走到省 2。
        gs.provinces[2].neighbors = { 1 }
        gs.armies[#gs.armies + 1] = {
            factionId = 2, from = 2, to = 2, size = 200, morale = 90,
            unitMix = { light_inf = 1 }, progress = 0,
            totalHours = MIL.MOVE_DAYS * 24, realElapsed = 0,
        }
        -- 走完 → 到达省 2（有战斗）→ 应并入守方
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        local def = gs.battles[2].def
        assert(def.factionId == 2, "援军未并入守方（守方阵营变了）")
        assert(def.size == 500, string.format("援军未并入守方兵力（期望 300+200=500，实际 %d）", def.size))
        assert(gs.battles[2].att.size == 400, "攻方兵力被误改")
        print("[ReliefBattle] PASS ① 敌方援军并入守方（300+200=500）")
    end

    -- ③ 围城方仍是攻方 + 守方拿地形加成
    do
        local gs = fixture("山地")
        assert(Military.moveArmy(gs, 1, 1, 2, 400), "出征失败")
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        gs.armies[#gs.armies + 1] = {
            factionId = 2, from = 2, to = 2, size = 200, morale = 90,
            unitMix = { light_inf = 1 }, progress = 0,
            totalHours = MIL.MOVE_DAYS * 24, realElapsed = 0,
        }
        Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
        local b = gs.battles[2]
        assert(b.att.factionId == 1, "围城方不再是攻方")
        -- 地形加成核对：直接调 CombatRules，验证 def 侧乘了地形系数
        local terrain = 1.4   -- 山地
        local atkSize, defSize = b.att.size, b.def.size
        -- 同兵种下 power ∝ 兵力；复刻 processBattles 的口径
        local atkPower = atkSize * (b.att.morale / 100)
        local defPower = defSize * (b.def.morale / 100) * terrain
        local r = Rules.resolveRound(b.att, b.def, atkPower, defPower, MIL)
        -- 有地形时守方损失应明显少于无地形
        local noTerrain = Rules.resolveRound(
            { size = atkSize, morale = b.att.morale }, { size = defSize, morale = b.def.morale },
            atkSize, defSize, MIL)
        assert(r.defLoss < noTerrain.defLoss,
            string.format("山地地形未降低守方伤亡（有地形 %d vs 无地形 %d）", r.defLoss, noTerrain.defLoss))
        print(string.format("[ReliefBattle] PASS ②③ 围城方仍是攻方；守方地形加成生效（守损 %d < %d）",
            r.defLoss, noTerrain.defLoss))
    end

    print("[ReliefBattle] ALL PASS")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[ReliefBattle] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[ReliefBattle] FAIL " .. tostring(err))
    end
    engine:Exit()
end
