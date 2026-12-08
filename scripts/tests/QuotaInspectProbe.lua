-- 定额下达 + 巡查查贪接线 验证（2026-10-20 考课制补做）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/QuotaInspectProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Quota = require("systems/QuotaSystem")
local Assess = require("systems/AssessmentSystem")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[QI] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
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
    if not f then print("[QI] 无玩家势力") engine:Exit() return end
    ---@diagnostic disable-next-line: undefined-field
    ---@type number
    local pid = f.provinces[1]
    local p = gs.provinces[pid]
    local ruler = Context.actualGovernor(gs, f.id)
    if not ruler then print("[QI] 无国政代理") engine:Exit() return end

    -- ===== 定额 =====
    Quota.refreshAll(gs)
    local target = Quota.targetFor(gs, pid)
    checkTrue("定额 > 0", target > 0)
    check("refreshAll 写进 p.quotaTarget", p.quotaTarget, target)

    -- 实缴不足 → 欠缴
    p.quotaPaid = 0
    checkTrue("未缴 → 欠缴", Quota.short(gs, pid))

    -- 缴够 → 不欠
    Quota.pay(gs, pid, target)
    checkTrue("缴够 → 不欠", not Quota.short(gs, pid))

    -- settle 写 quotaShort 并清零
    Quota.settle(gs)
    check("settle 后 quotaShort=false", p.quotaShort, false)
    check("settle 后 quotaPaid 清零", p.quotaPaid, 0)

    -- 欠缴 → 考课「政」格不过
    p.quotaTarget, p.quotaPaid = 100, 0
    Quota.settle(gs)
    check("欠缴 → quotaShort=true", p.quotaShort, true)

    -- 皇帝贪婪 → 定额更高
    local greedyRuler = Context.find(gs, f.leaderId)
    if greedyRuler then
        local base = Assess.quotaRatio(gs, f.id)
        greedyRuler.traits = { "贪婪" }
        local greed = Assess.quotaRatio(gs, f.id)
        checkTrue("贪君定额更高", greed > base)
        greedyRuler.traits = {}
    end

    -- 上缴经 Finance.transfer 记入定额
    local pool = {}
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and not c.posts then pool[#pool + 1] = c end
    end
    if #pool >= 1 then
        assert(Finance.appoint(gs, ruler.id, pool[1].id, pid), "任命失败")
        -- 给地方公库拨钱，再上缴
        Finance.transfer(gs, ruler.id, pid, 100)
        local before = p.quotaPaid or 0
        local okUp = Finance.transfer(gs, ruler.id, pid, -30)
        checkTrue("上缴成功", okUp)
        check("上缴记入定额", p.quotaPaid, before + 30)
    end

    -- ===== 巡查查贪 =====
    -- 让该省县令有累计私吞，然后模拟巡查完成
    p.taxSiphonTotal = 50
    p.corruptionExposed = false
    p.inspected = false
    local ap = Finance.appointment(gs, pid)
    if ap then
        local gov = Context.find(gs, ap.actorId)
        -- 直接调考课暴露率：巡查前
        local chBefore = Assess.exposeChance(gs, pid, gov)
        p.inspected = true
        local chAfter = Assess.exposeChance(gs, pid, gov)
        checkTrue("巡查抬高暴露率", chAfter > chBefore)
    end

    -- 模拟 ProfessionSystem 巡查完成的接线效果（写 inspected + corruptionExposed）
    p.inspected = true
    p.corruptionExposed = true
    local r = Assess.assessOne(gs, pid, Finance.appointment(gs, pid), 1000)
    if r then
        checkTrue("被查出 → 守格不过", r.grid and r.grid.integrity == false or r.verdict == "greed")
    end

    print(string.format("[QI] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
