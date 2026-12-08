-- 郡守/刺史治理效果 验证（2026-10-20）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/RankEffectProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Cmd = require("systems/CommanderySystem")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
local Econ = require("systems.EconomySystem")
local Assess = require("systems.AssessmentSystem")
local Time = require("core.TimeSystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok
    if type(got) == "boolean" or type(want) == "boolean" then
        ok = (got == want)
    else
        ok = math.abs((got or 0) - (want or 0)) < 0.001
    end
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Rank] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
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
    if not f then print("[Rank] 无玩家势力") engine:Exit() return end
    local ruler = Context.actualGovernor(gs, f.id)
    if not ruler then print("[Rank] 无国政代理") engine:Exit() return end

    -- 找一个省多到能分郡的国家
    local bestFid, bestN = nil, 0
    for _, ff in pairs(gs.factions) do
        local n = 0
        for _, pp in pairs(gs.provinces) do
            if not pp.isOcean and not pp.isWasteland and pp.ownerId == ff.id then n = n + 1 end
        end
        if n > bestN then bestFid, bestN = ff.id, n end
    end
    if bestN < 3 or not bestFid then print("[Rank] 无合适国家") engine:Exit() return end
    ---@type number
    local bestFidN = bestFid
    local ff = gs.factions[bestFidN]
    local fRuler = Context.actualGovernor(gs, bestFid)
    if not fRuler then print("[Rank] 该国无代理") engine:Exit() return end

    Cmd.regroup(gs, bestFid)
    local pids = {}
    for _, pp in pairs(gs.provinces) do
        if not pp.isOcean and not pp.isWasteland and pp.ownerId == bestFid then pids[#pids + 1] = pp.id end
    end
    table.sort(pids)
    ---@type number
    local pid = pids[1]
    local p = gs.provinces[pid]
    local season = Time.getSeason and Time.getSeason() or "春"

    -- ===== 郡守加成 =====
    -- 无郡守 → 0
    check("无郡守·加成0", Cmd.junshouTaxBonus(gs, pid), 0)

    -- 找高管理的人当郡守
    local pool = {}
    for _, c in ipairs(CS.listOf(gs, bestFid)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 then pool[#pool + 1] = c end
    end
    if #pool < 1 then print("[Rank] 人才不足") engine:Exit() return end
    local best, bv = nil, -1
    for _, c in ipairs(pool) do if (c.management or 0) > bv then best, bv = c, c.management or 0 end end
    local gi = Cmd.commanderyOf(gs, bestFid, pid)
    checkTrue("找到所属郡", gi ~= nil)
    Cmd.setHolder(gs, bestFid, "junshou", gi, best.id)
    local bonus = Cmd.junshouTaxBonus(gs, pid)
    check("郡守加成=(管理-3)×0.04", bonus, (bv - 3) * 0.04)

    -- 郡守加成真的进了税收
    local gBefore, fdBefore = Econ.getProvinceIncome(p, season, gs)
    Cmd.clearHolder(gs, bestFid, "junshou", gi)
    local gNo, fdNo = Econ.getProvinceIncome(p, season, gs)
    Cmd.setHolder(gs, bestFid, "junshou", gi, best.id)
    checkTrue("有郡守税收更高", gBefore >= gNo)

    -- 取最高：低管理郡守不覆盖高管理县令
    if bv > 3 then
        -- 造一个管理 1 的郡守 → 加成负数；但若县令加成更高，应取县令
        local worst = nil
        for _, c in ipairs(pool) do if not worst or (c.management or 0) < (worst.management or 0) then worst = c end end
        if worst and worst.id ~= best.id then
            Cmd.setHolder(gs, bestFid, "junshou", gi, worst.id)
            local jb = Cmd.junshouTaxBonus(gs, pid)
            local gb = Finance.governorTaxBonus(gs, pid)
            local gLow, _ = Econ.getProvinceIncome(p, season, gs)
            -- 收入应等于「用 max(县令,郡守)」的结果，而不是两者相加
            checkTrue("取最高·不加总", math.abs(gLow - (gNo + (p.baseGold or 0) * math.max(gb, jb) * 1)) < 5)
            Cmd.setHolder(gs, bestFid, "junshou", gi, best.id)
        end
    end

    -- ===== 刺史监察 =====
    check("无刺史·监察0", Cmd.cishiInspectBonus(gs, pid), 0)
    local p2 = gs.provinces[pid]
    p2.taxSiphonTotal = 300
    p2.inspected = false
    -- ⚠️ 两处都要控制：
    --   ① 暴露率被夹在 [0.05, 0.90] → 基数要低，才有头部空间（曾因基数触顶偶发失败）
    --   ② 刺史加成 = (谋略−基准)×每点，**低谋略是负数**（会降暴露率）→ 必须给高谋略
    --   故：卸御史大夫 + 压低**县令**谋略（降基数），但把**刺史**谋略设高（保正加成）。
    CS.dismiss(gs, bestFid, "censor")
    local savedIntrigue = best.intrigue
    best.intrigue = 1
    local chBase = Assess.exposeChance(gs, pid, best)
    local pi = Cmd.prefectureOf(gs, bestFid, pid)
    checkTrue("找到所属州", pi ~= nil)
    -- 另找一个高谋略的人当刺史（不能用 best，他的谋略已被压低）
    local cishi = best
    for _, c in ipairs(CS.listOf(gs, bestFid)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and c.id ~= best.id
            and (c.intrigue or 0) > (cishi.intrigue or 0) then cishi = c end
    end
    cishi.intrigue = 5
    Cmd.setHolder(gs, bestFid, "cishi", pi, cishi.id)
    local chWith = Assess.exposeChance(gs, pid, best)
    -- ⚠️ 期望值**从配置算**，不硬编码 —— 否则改配置时期望值跟着变，测试永远 PASS（假测试）
    local acfg = require("config.GameConfig").Assessment or {}
    local expectInsp = ((cishi.intrigue or 3) - (acfg.CISHI_INSPECT_BASE_INTRIGUE or 3))
        * (acfg.CISHI_INSPECT_PER_INTRIGUE or 0.05)
    checkTrue("高谋略刺史加成>0", expectInsp > 0)
    check("刺史监察=(谋略-3)×每点", Cmd.cishiInspectBonus(gs, pid), expectInsp)
    -- ⚠️ 用**严格大于**：系数为 0 时相等，`>=` 会恒真（曾踩过）
    checkTrue("有刺史·暴露率严格更高", chWith > chBase)
    best.intrigue = savedIntrigue
    -- 直接验算：加了多少，等于刺史监察加成
    checkTrue("刺史加进暴露率", math.abs((chWith - chBase) - expectInsp) < 0.001)

    print(string.format("[Rank] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
