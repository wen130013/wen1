-- 战争分测试：验证战争分随「占领省 / 首都 / 战斗」正确变化。
-- 关注：① 占省加分 ② 占首都加分 ③ 战斗胜利加分 ④ 全占=100 ⑤ 双方分数对称
local War = require("systems.WarSystem")
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")
local MIL = Config.Military

local OUT = {}
local function say(s) OUT[#OUT + 1] = s end

local function P(id, owner, nb)
    return { id = id, ownerId = owner, garrison = 0, morale = 100, neighbors = nb, terrain = "平原" }
end

-- 甲(1) 有省 1,4；乙(2) 有省 2,3（3 是首都）
local function world()
    local gs = { playerFactionId = 1, factions = {
        [1] = { id = 1, name = "甲", provinces = { 1, 4 }, capitalId = 1, armySize = 2000,
            prestige = 0, mainUnitId = "light_inf", policies = {}, characters = {} },
        [2] = { id = 2, name = "乙", provinces = { 2, 3 }, capitalId = 3, armySize = 2000,
            prestige = 0, mainUnitId = "light_inf", policies = {}, characters = {} },
    }, provinces = {
        [1] = P(1, 1, { 2, 4 }), [2] = P(2, 2, { 1, 3 }), [3] = P(3, 2, { 2 }), [4] = P(4, 1, { 1 }),
    }, armies = {}, battles = {}, wars = {}, relations = {}, manpower = {} }
    gs.relations[1] = { [2] = { atWar = true } }
    gs.relations[2] = { [1] = { atWar = true } }
    return gs
end

local function run()
    local gs = world()
    local war = War.startWar(gs, 1, 2)
    say(string.format("开战：甲 armySize=%d 乙 armySize=%d 乙省数=%d",
        war.aArmy or 0, war.dArmy or 0, #(war.dProvinceIds or {})))

    local s0 = War.getScore(gs, war, 1)
    say(string.format("① 刚开战：甲分=%.1f 乙分=%.1f（应都是 0）", s0, War.getScore(gs, war, 2)))

    -- ② 占领乙一个省（2 个里占 1）
    gs.provinces[2].occupiedBy = 1
    local s1 = War.getScore(gs, war, 1)
    say(string.format("② 占乙 1/2 省：甲分=%.1f 乙分=%.1f", s1, War.getScore(gs, war, 2)))

    -- ③ 占领乙首都
    gs.provinces[3].occupiedBy = 1
    local s2 = War.getScore(gs, war, 1)
    say(string.format("③ 再占乙首都：甲分=%.1f 乙分=%.1f", s2, War.getScore(gs, war, 2)))

    -- ④ 全占
    local s3 = War.getScore(gs, war, 1)
    say(string.format("④ 全占乙：甲分=%.1f（应=100 上限）乙分=%.1f", s3, War.getScore(gs, war, 2)))

    -- ⑤ 战斗分：小仗 vs 大战
    local gs2 = world()
    local w2 = War.startWar(gs2, 1, 2)
    local before = War.getScore(gs2, w2, 1)
    War.recordBattle(gs2, 1, 2, 10)          -- 小仗
    local afterSmall = War.getScore(gs2, w2, 1)
    War.recordBattle(gs2, 1, 2, 1000)         -- 大战
    local afterBig = War.getScore(gs2, w2, 1)
    say(string.format("⑤ 战斗分：开战=%.1f → 小仗(10兵)=%.1f → 大战(1000兵)=%.1f",
        before, afterSmall, afterBig))

    -- ⑥ 对称性：一方加分 = 另一方减分
    say(string.format("⑥ 对称性：甲=%.1f 乙=%.1f（应互为相反数）",
        War.getScore(gs2, w2, 1), War.getScore(gs2, w2, 2)))

    -- ⑦ 解放占领省 → 分数回落
    gs.provinces[2].occupiedBy = nil
    gs.provinces[3].occupiedBy = nil
    say(string.format("⑦ 解放全部占领省：甲分=%.1f（应回落到接近 0）", War.getScore(gs, war, 1)))

    -- ⑧ 真实战斗是否推高战争分（走 processBattles）
    local gs3 = world()
    gs3.provinces[1].garrison = 1500
    gs3.provinces[2].garrison = 300
    local w3 = War.startWar(gs3, 1, 2)
    Military.orderMove(gs3, 1, 1, 2, 1000)
    Military.updateArmies(gs3, MIL.MOVE_DAYS * 24, 10)
    local d = 0
    while gs3.battles[2] and d < 200 do Military.processBattles(gs3, 24); d = d + 1 end
    say(string.format("⑧ 真实打一场(%d天,甲1000打乙300)：甲战争分=%.1f 乙=%.1f",
        d, War.getScore(gs3, w3, 1), War.getScore(gs3, w3, 2)))

    print("[WarScore] ===== 战争分测试 =====")
    for _, l in ipairs(OUT) do print("[WarScore] " .. l) end
    print("[WarScore] 完成")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[WarScore] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[WarScore] FAIL " .. tostring(err))
    end
    engine:Exit()
end
