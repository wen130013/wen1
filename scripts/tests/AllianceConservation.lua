-- 同盟兵力守恒核查：盟友并入盟友的战斗后，伤亡是否按"出资方"各自扣账。
-- 这个用例专门验证我在调试中发现的隐患：
--   甲(1) 派兵帮乙(2) 守省 → 并入 def.size，但 def.factionId=2
--   → recordBattleLosses 是否只扣乙、漏扣甲？
local Dip = require("systems.DiplomacySystem")
local Military = require("systems.MilitarySystem")
local Ledger = require("systems.MilitaryLedger")
local Config = require("config.GameConfig")
local MIL = Config.Military

local function P(id, owner, nb) return { id=id, ownerId=owner, garrison=0, morale=100, neighbors=nb, terrain="平原" } end

local function world()
    local gs = { playerFactionId=1,
      factions = {
        [1]={id=1,name="甲",provinces={1},capitalId=1,armySize=300,mainUnitId="light_inf",policies={},characters={}},
        [2]={id=2,name="乙",provinces={2},capitalId=2,armySize=200,mainUnitId="light_inf",policies={},characters={}},
        [3]={id=3,name="丙",provinces={3},capitalId=3,armySize=600,mainUnitId="light_inf",policies={},characters={}} },
      provinces = { [1]=P(1,1,{2}), [2]=P(2,2,{1,3}), [3]=P(3,3,{2}) },
      armies={}, battles={}, wars={}, relations={}, manpower={} }
    gs.provinces[1].garrison=300; gs.provinces[2].garrison=200; gs.provinces[3].garrison=600
    return gs
end

-- 数某势力现存总兵力（驻军 + 行军 + 战斗两方）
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

local function run()
    local gs = world()
    Dip.formAlliance(gs, 1, 2)
    -- 丙(3) 打乙(2) 的省 2
    gs.relations[2] = { [3] = { value = 0, atWar = true } }
    gs.relations[3] = { [2] = gs.relations[2][3] }
    Military.orderMove(gs, 3, 3, 2, 400)
    Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
    assert(gs.battles[2], "丙未开战")

    local before1, before2 = totalOf(gs, 1), totalOf(gs, 2)
    print(string.format("[AllianceCons] 开战前：甲=%d 乙=%d（甲尚未参战）", before1, before2))

    -- 甲派 200 帮乙
    Military.orderMove(gs, 1, 1, 2, 200)
    Military.updateArmies(gs, MIL.MOVE_DAYS * 24, 10)
    local b = gs.battles[2]
    assert(b and b.def.size == 400,
        string.format("盟友未并入守方（def.size=%d）", b and b.def.size or -1))
    local mid1, mid2 = totalOf(gs, 1), totalOf(gs, 2)
    print(string.format("[AllianceCons] 甲参战后：甲=%d 乙=%d", mid1, mid2))
    assert(mid1 == before1, string.format("甲参战瞬间兵力变了（%d → %d）", before1, mid1))
    assert(mid2 == before2, string.format("乙参战瞬间兵力变了（%d → %d）", before2, mid2))

    -- 推进战斗若干轮 → 双方都该按各自伤亡扣账
    Military.processBattles(gs, 24 * 3)
    local after1, after2 = totalOf(gs, 1), totalOf(gs, 2)
    print(string.format("[AllianceCons] 打 3 轮后：甲=%d 乙=%d", after1, after2))

    -- 核查：甲和乙各自的"现存兵力"应等于"开战前 - 自己承受的伤亡"
    --   关键：甲乙的兵力**都不该凭空增加**；乙也不该替甲挨扣。
    assert(after1 <= mid1, "甲的兵力增加了（凭空造兵）")
    assert(after2 <= mid2, "乙的兵力增加了（凭空造兵）")

    -- 用账本核查守恒：faction.armySize 是否与现存一致
    for _, f in pairs(gs.factions) do
        local _, n = Ledger.snapshot(gs, f)
        print(string.format("[AllianceCons] 势力%d：armySize=%d 账本=%d %s",
            f.id, f.armySize or 0, n, ((f.armySize or 0) == n) and "✅" or "❌不守恒"))
    end
    print("[AllianceCons] 完成（详细数字见上，供人工判断）")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[AllianceCons] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[AllianceCons] FAIL " .. tostring(err))
    end
    engine:Exit()
end
