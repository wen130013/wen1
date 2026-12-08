-- 郡守/刺史单独考课 验证（2026-10-20）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/MiddleAssessProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Assess = require("systems/AssessmentSystem")
local Cmd = require("systems/CommanderySystem")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok
    if type(got) == "number" and type(want) == "number" then ok = math.abs(got - want) < 0.001
    else ok = (got == want) end
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Mid] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond) check(name, cond and true or false, true) end

local frames, done = 0, false
function HandleP(e, d)
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true
    local gs = GS
    ---@diagnostic disable-next-line: undefined-field
    local f = gs.factions[gs.playerFactionId]
    if not f then print("[Mid] 无玩家势力") engine:Exit() return end

    -- 找省多的国家（能分出郡/州）
    local bestFid, bestN = nil, 0
    for _, ff in pairs(gs.factions) do
        local n = 0
        for _, pp in pairs(gs.provinces) do
            if not pp.isOcean and not pp.isWasteland and pp.ownerId == ff.id then n = n + 1 end
        end
        if n > bestN then bestFid, bestN = ff.id, n end
    end
    if bestN < 3 or not bestFid then print("[Mid] 无合适国家") engine:Exit() return end
    ---@type number
    local fid = bestFid
    Cmd.regroup(gs, fid)

    local pool = {}
    for _, c in ipairs(CS.listOf(gs, fid)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and (c.age or 0) < 55 then pool[#pool + 1] = c end
    end
    if #pool < 2 then print("[Mid] 人才不足") engine:Exit() return end
    local js, cs2 = pool[1], pool[2]
    js.management = 5; js.traits = {}
    cs2.intrigue = 5; cs2.traits = {}

    local g = Cmd.grouping(gs, fid)
    ---@type number[]
    local cmd1 = g.commanderies[1] or {}
    ---@type number[]
    local pref1 = g.prefectures[1] or {}
    checkTrue("有郡可测", cmd1 and #cmd1 > 0)
    checkTrue("有州可测", pref1 and #pref1 > 0)

    -- ===== 郡守考课 =====
    Cmd.setHolder(gs, fid, "junshou", 1, js.id)
    -- 全郡完成定额 → 政格过
    for _, pid in ipairs(cmd1) do
        local p = gs.provinces[pid]
        if p then p.quotaShort = false; p.corruptionExposed = false end
    end
    local r = Assess.assessMiddle(gs, fid, "junshou", 1, js)
    checkTrue("郡守·结果非nil", r ~= nil)
    checkTrue("郡守·政格过", r and r.meritDetail and r.meritDetail:find("完成定额") ~= nil)
    check("郡守·四格全过=4", r and r.grid and r.grid.passed, 4)
    check("郡守·优等", r and r.verdict, "promote")
    checkTrue("郡守·带 middle 标记", r and r.middle == true)

    -- 全郡欠缴 → 政格不过
    for _, pid in ipairs(cmd1) do
        local p = gs.provinces[pid]
        if p then p.quotaShort = true end
    end
    local r2 = Assess.assessMiddle(gs, fid, "junshou", 1, js)
    checkTrue("郡守·欠缴→政不过", r2 and r2.grid and r2.grid.passed < 4)
    for _, pid in ipairs(cmd1) do
        local p = gs.provinces[pid]
        if p then p.quotaShort = false end
    end

    -- 郡内贪腐曝光 → 守格不过
    ---@type number
    local pid0 = cmd1[1]
    local p0 = gs.provinces[pid0]
    if p0 then
        p0.corruptionExposed = true
        local r3 = Assess.assessMiddle(gs, fid, "junshou", 1, js)
        checkTrue("郡守·辖区贪腐→守不过", r3 and r3.grid and r3.grid.passed < 4)
        p0.corruptionExposed = false
    end

    -- 低管理 → 才格不过
    js.management = 2
    local r4 = Assess.assessMiddle(gs, fid, "junshou", 1, js)
    checkTrue("郡守·低管理→才不过", r4 and r4.grid and r4.grid.passed < 4)
    js.management = 5

    -- ===== 刺史考课 =====
    Cmd.setHolder(gs, fid, "cishi", 1, cs2.id)
    local s = Assess.ensure(gs)
    -- 清掉州内考课记录 → 无贪官 → 政格不过
    for _, pid in ipairs(pref1) do s.records[pid] = nil end
    local rc = Assess.assessMiddle(gs, fid, "cishi", 1, cs2)
    checkTrue("刺史·无贪官→政不过", rc and rc.grid and rc.grid.passed < 4)
    checkTrue("刺史·详情含查出贪官", rc and rc.meritDetail and rc.meritDetail:find("查出贪官") ~= nil)

    -- 州内有贪官被查出 → 政格过
    ---@type number
    local pid1 = pref1[1]
    local p1 = gs.provinces[pid1]
    if p1 then
        s.records[pid1] = { provinceId = pid1, verdict = "greed", reason = "测试" }
        local rc2 = Assess.assessMiddle(gs, fid, "cishi", 1, cs2)
        checkTrue("刺史·有贪官→政过", rc2 and rc2.grid and rc2.grid.passed >= 3)
        check("刺史·优等", rc2 and rc2.verdict, "promote")
    end

    -- 低谋略 → 才格不过
    cs2.intrigue = 2
    local rc3 = Assess.assessMiddle(gs, fid, "cishi", 1, cs2)
    checkTrue("刺史·低谋略→才不过", rc3 and rc3.grid and rc3.grid.passed < 4)
    cs2.intrigue = 5

    -- 致仕
    cs2.age = 65
    local rc4 = Assess.assessMiddle(gs, fid, "cishi", 1, cs2)
    check("刺史·年老致仕", rc4 and rc4.verdict, "retire")
    cs2.age = 30

    print(string.format("[Mid] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
