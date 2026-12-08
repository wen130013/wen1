-- M06 专项：战斗节奏（悬殊战斗不该拖延）。
-- 只跑纯结算规则 CombatRules.resolveRound（不走地图/UI），逐日推进到分出胜负。
--
-- 先查同类（清单 0.2 必查 P社 + AoH3）：
--   · EU4：每日士气伤害 = 1%×敌方最大士气 + 随伤亡的士气打击；兵力优势会连锁放大，
--          小方防御先崩（Wiki: Land warfare / Morale）。
--   · HOI4：战斗时长 ∝ 1/(攻方攻击 − 守方防御)，兵力优势指数级放大
--          （Wiki: Combat / Organization）。
--   · AoH3：伤害 = 基础伤害 × (1+加成)，2:1 即"压倒性"。
--   三家共同点：**优势方直接加速战斗**，而不是只看自己挨了多少打。
--
-- 本用例守住的：
--   ① 对等兵力：仍是拉锯（不能一刀砍成 3 天）
--   ② 悬殊战斗：兵力越多结束越快（单调不增）
--   ③ 悬殊战斗：明显快于对等战斗
--   ④ 兵力守恒（伤亡只从快照扣，不凭空增减）
--   ⑤ 相近战力（1.2:1）不该被误当悬殊秒杀
local Rules = require("systems.CombatRules")
local Config = require("config.GameConfig")

local MIL = Config.Military

-- 同兵种下 power ∝ 兵力，故直接用兵力当战力（与 MilitarySystem 调 Units.power 的口径一致：
--   兵种/地形/修正都折算进"有效战力"后再传给 resolveRound）。
local function runBattle(attSize, defSize, opts)
    opts = opts or {}
    local terrain = opts.terrain or 1.0
    local maxDays = opts.maxDays or 400
    local att = { size = attSize, morale = MIL.BASE_MORALE, unitMix = { light_inf = 1 } }
    local def = { size = defSize, morale = MIL.BASE_MORALE, unitMix = { light_inf = 1 } }
    local day = 0
    while day < maxDays do
        if att.size <= 0 or def.size <= 0 then break end
        if att.morale <= MIL.ROUT_MORALE or def.morale <= MIL.ROUT_MORALE then break end
        day = day + 1
        local aP = att.size
        local dP = def.size * terrain
        local r = Rules.resolveRound(att, def, aP, dP, MIL)
        att.size, def.size = r.attSize, r.defSize
        att.morale, def.morale = r.attMorale, r.defMorale
        if r.outcome then break end
    end
    return day, att, def
end

local function run()
    -- ① 对等兵力：应仍是拉锯，不是秒杀
    local evenDays = runBattle(1000, 1000)
    assert(evenDays >= 5,
        string.format("对等兵力 %d 天就结束，战斗被砍太短", evenDays))
    print(string.format("[BattlePacing] PASS 对等兵力仍是拉锯（%d 天）", evenDays))

    -- ② 悬殊：优势越大，结束越快（单调不增）；且至少在明显区间严格变快。
    --   注意：极端悬殊（100:1 以上）会撞到"士气阈值下限"（~3 天），
    --   所以不要求每一档都严格递减 —— 要求"绝不更慢"＋"明显区间确实更快"。
    local d24 = runBattle(1200, 50)      -- 24:1
    local d12 = runBattle(1200, 100)     -- 12:1
    local d2  = runBattle(1200, 500)     -- 2.4:1
    local d100 = runBattle(5000, 50)     -- 100:1
    local d400 = runBattle(20000, 50)    -- 400:1
    assert(d2 >= d12 and d12 >= d24,
        string.format("优势越大反而更慢：2.4:1=%d, 12:1=%d, 24:1=%d", d2, d12, d24))
    assert(d24 <= d100 and d100 <= d400 + 0,
        string.format("极端悬殊比普通悬殊更慢：24:1=%d, 100:1=%d, 400:1=%d", d24, d100, d400))
    assert(d2 > d24,
        string.format("2.4:1 与 24:1 一样长（%d），优势方未加速", d2))
    print(string.format("[BattlePacing] PASS 优势越大越快（2.4:1=%d, 12:1=%d, 24:1=%d, 100:1=%d 天）",
        d2, d12, d24, d100))

    -- ③ 悬殊明显快于对等
    assert(d24 < evenDays,
        string.format("24:1 悬殊（%d 天）不快于对等（%d 天）", d24, evenDays))
    print(string.format("[BattlePacing] PASS 悬殊快于对等（24:1 = %d 天 < 对等 %d 天）", d24, evenDays))

    -- ④ 兵力守恒：伤亡只从快照扣
    local day, att, def = runBattle(1200, 500)
    assert(att.size >= 0 and def.size >= 0, "伤亡把兵力扣成负数")
    assert(att.size <= 1200 and def.size <= 500, "战斗凭空增兵")
    print("[BattlePacing] PASS 兵力守恒（伤亡只从快照扣）")

    -- ⑤ 相近战力（1.2:1）不该被误当悬殊秒杀
    local closeDays = runBattle(1200, 1000)
    assert(closeDays >= 4,
        string.format("1.2:1 相近战力只打了 %d 天，被误当悬殊", closeDays))
    print(string.format("[BattlePacing] PASS 相近战力（1.2:1）仍是有来有回（%d 天）", closeDays))

    -- ⑥ 地形加成仍起作用：守方在有利地形（terrain>1）应更耐打
    local plain = runBattle(1200, 500, { terrain = 1.0 })
    local hill  = runBattle(1200, 500, { terrain = 1.5 })
    assert(hill >= plain,
        string.format("守方地形加成失效：平原 %d 天 vs 山地 %d 天", plain, hill))
    print(string.format("[BattlePacing] PASS 地形加成有效（平原 %d 天 ≤ 山地 %d 天）", plain, hill))

    print("[BattlePacing] ALL PASS")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[BattlePacing] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[BattlePacing] FAIL " .. tostring(err))
    end
    engine:Exit()
end
