-- 深查：为什么 1000 攻 1200 守，攻方反而赢？
-- 逐轮打印：双方兵力、士气、有效战力、伤亡、结果
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")
local MIL = Config.Military
local Units = require("data.Units")
local CombatRules = require("systems.CombatRules")

local function P(id, owner, nb, terrain)
    return { id = id, ownerId = owner, garrison = 0, morale = 100, neighbors = nb, terrain = terrain or "平原" }
end

local function world()
    local gs = { playerFactionId = 1, factions = {
        [1] = { id = 1, name = "甲", provinces = { 1, 4 }, capitalId = 1, armySize = 1000,
            mainUnitId = "light_inf", policies = {}, characters = {} },
        [2] = { id = 2, name = "乙", provinces = { 2, 3 }, capitalId = 3, armySize = 1200,
            mainUnitId = "light_inf", policies = {}, characters = {} },
    }, provinces = {
        [1] = P(1, 1, { 2, 4 }, "平原"), [2] = P(2, 2, { 1, 3 }, "平原"),
        [3] = P(3, 2, { 2 }, "平原"),    [4] = P(4, 1, { 1 }, "平原"),
    }, armies = {}, battles = {}, wars = {}, relations = {}, manpower = {} }
    gs.relations[1] = { [2] = { atWar = true } }
    gs.relations[2] = { [1] = { atWar = true } }
    return gs
end

local function run()
    local gs = world()
    gs.provinces[1].garrison = 1000
    gs.provinces[2].garrison = 1200
    Military.orderMove(gs, 1, 1, 2, 1000)
    Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
    local b = gs.battles[2]
    assert(b, "未开战")

    local f1, f2 = gs.factions[1], gs.factions[2]
    print("[Deep] 兵种: 甲主力=" .. tostring(f1.mainUnitId) .. " 乙主力=" .. tostring(f2.mainUnitId))
    print("[Deep] 开局 甲=" .. b.att.size .. " 士气" .. b.att.morale
        .. " | 乙=" .. b.def.size .. " 士气" .. b.def.morale)
    print("[Deep] 地形=" .. tostring(gs.provinces[2].terrain))

    -- 逐轮：手工复刻 processBattles 的一轮，打印中间量
    for round = 1, 15 do
        if not gs.battles[2] then
            print("[Deep] 第 " .. round .. " 轮前战斗已结束")
            break
        end
        local terrainMod = 1.0   -- 平原
        local atkStr = Units.power(f1, f2, b.att.size, false, b.att.unitMix, b.def.unitMix)
            * (b.att.morale or 100) / 100
        local defStr = Units.power(f2, f1, b.def.size, true, b.def.unitMix, b.att.unitMix)
            * (b.def.morale or 100) / 100 * terrainMod
        local r = CombatRules.resolveRound(b.att, b.def, atkStr, defStr, MIL)
        print(string.format(
            "[Deep] 第%2d轮 战力 甲%.0f 乙%.0f | 损 甲-%d 乙-%d | 兵 甲%d 乙%d | 士气 甲%.1f 乙%.1f | 结果=%s",
            round, atkStr, defStr, r.attLoss, r.defLoss, r.attSize, r.defSize,
            r.attMorale, r.defMorale, r.outcome or "-"))
        b.att.size, b.def.size = r.attSize, r.defSize
        b.att.morale, b.def.morale = r.attMorale, r.defMorale
        if r.outcome then
            print("[Deep] 结束于第 " .. round .. " 轮，结果=" .. tostring(r.outcome)
                .. " 原因=" .. tostring(r.reason))
            break
        end
    end
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[Deep] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[Deep] FAIL " .. tostring(err))
    end
    engine:Exit()
end
