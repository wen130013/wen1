-- 贪腐（性格驱动私吞）验证（2026-10-19 考课制批 2）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/CorruptionProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Corruption = require("data.Corruption")
local Tax = require("systems/TaxDisposal")
local Order = require("systems/ProvinceOrderSystem")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
local Time = require("core.TimeSystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = math.abs(got - want) < 0.01
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Corr] %s %s got=%.3f want=%.3f", ok and "PASS" or "FAIL", name, got, want))
end

local frames, done = 0, false
function HandleP(e, d)
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true
    local gs = GS
    ---@diagnostic disable-next-line: undefined-field
    local f = gs.factions[gs.playerFactionId]
    if not f then print("[Corr] 无玩家势力，中止") engine:Exit() return end
    ---@diagnostic disable-next-line: undefined-field
    ---@type number
    local pid = f.provinces[1]
    local p = gs.provinces[pid]
    local season = Time.getSeason and Time.getSeason() or "春"
    local ruler = Context.actualGovernor(gs, f.id)
    if not ruler then print("[Corr] 无实际国政代理，中止") engine:Exit() return end

    -- 1) 性格系数：贪婪 > 1，公正 < 1（**任何性格都能贪，只是多少不同**）
    check("贪婪 siphon>1", Corruption.modsOf({ traits = { "贪婪" } }).siphon > 1 and 1 or 0, 1)
    check("公正 siphon<1", Corruption.modsOf({ traits = { "公正" } }).siphon < 1 and 1 or 0, 1)
    check("无特质 siphon=1", Corruption.modsOf({ traits = {} }).siphon, 1.0)
    check("狡诈 expose<0", Corruption.modsOf({ traits = { "狡诈" } }).expose < 0 and 1 or 0, 1)

    -- 找两个成年男性做县令
    ---@type table[]
    local pool = {}
    for _, c in ipairs(CS.listOf(GS, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and not c.posts then pool[#pool + 1] = c end
    end
    assert(#pool >= 2, "人才不足，无法验证")
    local greedy, honest = pool[1], pool[2]
    greedy.traits = { "贪婪" }
    honest.traits = { "公正" }
    greedy.personal = greedy.personal or {}
    honest.personal = honest.personal or {}

    -- 2) 无县令 → 无私吞
    p.taxSiphon = 0
    check("无县令·私吞0", Tax.siphonAmount(gs, pid, 100), 0)

    -- 3) 任命贪婪县令 → 私吞额 = 100 × 0.20 × 1.50 = 30
    assert(Finance.appoint(gs, ruler.id, greedy.id, pid), "任命贪婪县令失败")
    check("贪婪·私吞30", Tax.siphonAmount(gs, pid, 100), 30)

    -- 4) 换公正县令 → 私吞额 = 100 × 0.20 × 0.20 = 4
    assert(Finance.appoint(gs, ruler.id, honest.id, pid), "任命公正县令失败")
    check("公正·私吞4", Tax.siphonAmount(gs, pid, 100), 4)

    -- 5) settle 真实落账：钱进县令私库、p.taxSiphon 有值
    assert(Finance.appoint(gs, ruler.id, greedy.id, pid), "重新任命贪婪县令失败")
    greedy.personal = greedy.personal or {}
    greedy.personal.gold = 0
    local baseGold = require("systems.EconomySystem").getProvinceIncome(p, season, nil)
    Tax.settle(gs)
    check("settle·私吞额一致", p.taxSiphon, baseGold * 0.30)
    check("settle·钱入私库", greedy.personal.gold, p.taxSiphon)

    -- 6) 私吞**不扣民心**（关键口径：私吞 vs 加征）
    p.mood = 60
    Tax.settle(gs)
    check("私吞·民心不动", Order.getMood(gs, pid), 60)

    -- 7) 加征 → 钱入私库 + 民心跌
    local before = greedy.personal.gold
    p.mood = 60
    assert(Tax.extort(gs, pid, 50), "加征失败")
    check("加征·钱入私库", greedy.personal.gold, before + 50)
    check("加征·民心-3", Order.getMood(gs, pid), 57)

    -- 8) 私吞额夹上限（贪婪叠加也不会超 MAX）
    local g2 = pool[3] or pool[1]
    g2.traits = { "贪婪", "贪婪" }
    check("私吞率夹上限", Tax.siphonAmount(gs, pid, 1000) <= 1000 * 0.8 + 0.01 and 1 or 0, 1)

    print(string.format("[Corr] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
