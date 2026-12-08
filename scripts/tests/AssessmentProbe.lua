-- 考课验证（2026-10-19 考课制批 3）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/AssessmentProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Assess = require("systems/AssessmentSystem")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
local Order = require("systems/ProvinceOrderSystem")
local Tax = require("systems/TaxDisposal")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Assess] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond)
    check(name, cond and true or false, true)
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
    if not f then print("[Assess] 无玩家势力") engine:Exit() return end
    ---@diagnostic disable-next-line: undefined-field
    ---@type number
    local pid = f.provinces[1]
    local p = gs.provinces[pid]
    local ruler = Context.actualGovernor(gs, f.id)
    if not ruler then print("[Assess] 无国政代理") engine:Exit() return end

    local pool = {}
    for _, c in ipairs(CS.listOf(GS, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and not c.posts then pool[#pool + 1] = c end
    end
    if #pool < 2 then print("[Assess] 人才不足") engine:Exit() return end

    local now = 1000  -- 假月份

    -- 1) 致仕：年老
    local old = pool[1]
    old.age = 65; old.traits = {}
    assert(Finance.appoint(gs, ruler.id, old.id, pid), "任命失败")
    local r = Assess.assessOne(gs, pid, Finance.appointment(gs, pid), now)
    check("年老致仕", r.verdict, "retire")

    -- 2) 致仕：有疾
    local sick = pool[2]
    sick.age = 30; sick.traits = { "久病" }
    assert(Finance.appoint(gs, ruler.id, sick.id, pid), "任命失败")
    r = Assess.assessOne(gs, pid, Finance.appointment(gs, pid), now)
    check("有疾致仕", r.verdict, "retire")

    -- 3) 四格评分：才(管理≥3) + 年(任职≥24)
    local good = pool[1]
    good.age = 30; good.traits = {}; good.management = 5
    assert(Finance.appoint(gs, ruler.id, good.id, pid), "任命失败")
    local ap = Finance.appointment(gs, pid)
    ap.startedMonth = now - 30          -- 任满 30 月
    p.taxSiphonTotal = 0; p.corruptionExposed = false; p.quotaShort = false
    p.mood = 60
    local g = Assess.score(gs, pid, good, ap, now)
    checkTrue("才·管理5过", g.talent)
    checkTrue("年·任满30月过", g.tenure)
    checkTrue("守·无贪过", g.integrity)
    checkTrue("政·无欠账过", g.merit)
    check("四格全过=4", g.passed, 4)

    -- 4) 四格：低管理 + 新任期 → 只过 2 项 → 劣等
    local bad = pool[2]
    bad.age = 30; bad.traits = {}; bad.management = 2
    assert(Finance.appoint(gs, ruler.id, bad.id, pid), "任命失败")
    local ap2 = Finance.appointment(gs, pid)
    ap2.startedMonth = now - 5
    r = Assess.assessOne(gs, pid, ap2, now)
    check("劣等(过2项)", r.verdict, "demote")

    -- 5) 贪腐：累计私吞 + 暴露率 100% → 革职
    local greedy = pool[1]
    greedy.age = 30; greedy.traits = { "贪婪" }
    assert(Finance.appoint(gs, ruler.id, greedy.id, pid), "任命失败")
    local ap3 = Finance.appointment(gs, pid)
    ap3.startedMonth = now - 30
    p.taxSiphonTotal = 500
    p.mood = 60
    greedy.intrigue = 1
    -- 暴露率应在 [MIN, MAX] 内，且**巡查/低谋略/高私吞**能显著抬高它
    p.inspected = false
    local chBase = Assess.exposeChance(gs, pid, greedy)
    p.inspected = true
    local chInspected = Assess.exposeChance(gs, pid, greedy)
    checkTrue("暴露率在合法区间", chBase >= 0.05 and chBase <= 0.90)
    checkTrue("巡查抬高暴露率", chInspected > chBase)
    -- 强制判定：巡查 + 高累计私吞 → 50 次内必被查出
    local exposed = false
    for _ = 1, 50 do
        if math.random() < chInspected then exposed = true break end
    end
    checkTrue("高暴露率能查出", exposed)
    -- 被查出 → 革职（assessOne 走暴露分支）
    local hitGreed = false
    for _ = 1, 50 do
        local rr = Assess.assessOne(gs, pid, ap3, now)
        if rr and rr.verdict == "greed" then hitGreed = true break end
    end
    checkTrue("查出贪墨→革职", hitGreed)

    -- 6) 考课不因性格扣分（关键口径：性格不进评分项）
    local honest = pool[2]
    honest.age = 30; honest.traits = { "公正" }; honest.management = 5
    assert(Finance.appoint(gs, ruler.id, honest.id, pid), "任命失败")
    local ap4 = Finance.appointment(gs, pid)
    ap4.startedMonth = now - 30
    p.taxSiphonTotal = 0; p.corruptionExposed = false; p.quotaShort = false; p.inspected = false
    p.mood = 60
    local gh = Assess.score(gs, pid, honest, ap4, now)
    check("公正·四格全过", gh.passed, 4)

    -- 7) 酷：民心低 → 革职
    p.mood = 10
    r = Assess.assessOne(gs, pid, ap4, now)
    check("民心低·酷", r.verdict, "cruel")

    -- 8) 考课后累计私吞清零
    p.taxSiphonTotal = 300
    Assess.run(gs, { year = 100 })
    check("考课后累计清零", p.taxSiphonTotal, 0)

    print(string.format("[Assess] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
