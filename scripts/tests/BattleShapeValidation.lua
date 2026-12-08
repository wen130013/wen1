-- 战斗队形测试：一打一 / 多打一 / 一对多 / 多打多。
-- 关注：① 能不能打下来（分出胜负）② 用了多少天 ③ 兵力是否守恒 ④ 时间是否合理。
-- 走真实规则：MilitarySystem.startBattle + processBattles（不是纯 CombatRules）。
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")
local MIL = Config.Military

local function P(id, owner, nb, terrain)
    return { id = id, ownerId = owner, garrison = 0, morale = 100,
        neighbors = nb, terrain = terrain or "平原" }
end

-- 造世界：省 1 = 甲(1) 的省（攻方起点）；省 2 = 乙(2) 的省（战场）
local function world()
    local gs = {
        playerFactionId = 1,
        factions = {
            [1] = { id = 1, name = "甲", provinces = { 1 }, capitalId = 1, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
            [2] = { id = 2, name = "乙", provinces = { 2 }, capitalId = 2, armySize = 0,
                mainUnitId = "light_inf", policies = {}, characters = {} },
        },
        provinces = {
            [1] = P(1, 1, { 2, 4 }, "平原"),
            [2] = P(2, 2, { 1, 3 }, "平原"),
            [3] = P(3, 2, { 2 }, "平原"),   -- 乙的后方省（溃兵退这里）
            [4] = P(4, 1, { 1 }, "平原"),   -- 甲的后方省
        },
        armies = {}, battles = {}, wars = {}, relations = {}, manpower = {},
    }
    gs.relations[1] = { [2] = { atWar = true } }
    gs.relations[2] = { [1] = { atWar = true } }
    return gs
end

local function totalOf(gs, fid)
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

-- 跑一场：攻方 attSize 打守方 defSize（守方驻在省 2），返回一个结果表
local function runOne(attSize, defSize, terrain)
    local gs = world()
    gs.provinces[2].terrain = terrain or "平原"
    gs.provinces[1].garrison = attSize
    gs.factions[1].armySize = attSize
    gs.provinces[2].garrison = defSize
    gs.factions[2].armySize = defSize
    local before1, before2 = attSize, defSize

    Military.orderMove(gs, 1, 1, 2, attSize)
    Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
    if not gs.battles[2] then
        return { started = false, before1 = before1, before2 = before2 }
    end
    local days, guard = 0, 0
    while gs.battles[2] and guard < 2000 do
        Military.processBattles(gs, 24)
        days = days + 1
        guard = guard + 1
    end
    local winner = (gs.provinces[2].occupiedBy == 1) and "甲胜"
        or ((gs.provinces[2].garrison or 0) > 0 and "乙守" or "?")
    return {
        started = true, days = days, winner = winner,
        before1 = before1, before2 = before2,
        after1 = totalOf(gs, 1), after2 = totalOf(gs, 2),
    }
end

local OUT = {}
local function line(label, att, def, terrain)
    local r = runOne(att, def, terrain)
    if not r.started then
        OUT[#OUT+1] = string.format("  %-20s %6d vs %-6d -> NOBATTLE", label, att, def)
        return
    end
    -- 守恒：伤亡 = 战前 - 战后，必须 >=0 且 <= 战前（不能凭空增减）
    local loss1 = r.before1 - r.after1
    local loss2 = r.before2 - r.after2
    local ok1 = (loss1 >= 0 and loss1 <= r.before1) and "OK" or "BROKEN"
    local ok2 = (loss2 >= 0 and loss2 <= r.before2) and "OK" or "BROKEN"
    OUT[#OUT+1] = string.format("  %-20s %6d vs %-6d -> %4d d  %-4s  A %d->%d(-%d)[%s] B %d->%d(-%d)[%s]",
        label, att, def, r.days, r.winner,
        r.before1, r.after1, loss1, ok1, r.before2, r.after2, loss2, ok2)
end

local function run()
    print("[BattleShape] RUN START")
    print("[BattleShape] ===== 一打一 =====")
    print("[BattleShape] before first line call")
    line("完全对等", 1000, 1000)
    print("[BattleShape] after first line call")
    line("略优 1.2:1", 1200, 1000)
    line("略劣 1:1.2", 1000, 1200)
    line("优势 2:1", 2000, 1000)
    line("劣势 1:2", 1000, 2000)

    print("[BattleShape] ===== 多打一（攻方人多）=====")
    line("10:1", 10000, 1000)
    line("100:1", 100000, 1000)
    line("5:1 山地守", 5000, 1000, "山地")
    line("20:1 山地守", 20000, 1000, "山地")

    print("[BattleShape] ===== 一对多（守方人多）=====")
    line("1:10", 1000, 10000)
    line("1:100", 1000, 100000)
    line("1:5 攻方攻山地", 1000, 5000, "山地")

    print("[BattleShape] ===== 多打多（双方都大）=====")
    line("5000 vs 5000", 5000, 5000)
    line("10000 vs 5000", 10000, 5000)
    line("5000 vs 10000", 5000, 10000)
    line("50000 vs 50000", 50000, 50000)

    print("[BattleShape] ===== 小规模（几百级）=====")
    line("300 vs 300", 300, 300)
    line("500 vs 100", 500, 100)
    line("100 vs 500", 100, 500)

    print("[BattleShape] ========== RESULTS ==========")
    for _, l in ipairs(OUT) do print("[BattleShape]" .. l) end
    print("[BattleShape] 完成")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[BattleShape] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[BattleShape] FAIL " .. tostring(err))
    end
    engine:Exit()
end
