-- 考课政策轴 + AI 地方官任命 验证（2026-10-20 考课制批 5a）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/AssessmentAIProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Assess = require("systems/AssessmentSystem")
local Policy = require("systems.PolicySystem")
local Policies = require("data.Policies")
local Cmd = require("systems/CommanderySystem")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
local AIManager = require("ai/AIManager")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[AI] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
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
    if not f then print("[AI] 无玩家势力") engine:Exit() return end
    local ruler = Context.actualGovernor(gs, f.id)
    if not ruler then print("[AI] 无国政代理") engine:Exit() return end

    -- 1) 考课政策轴存在且三档
    local axis = Policy.findAxis("assessment")
    checkTrue("考课轴存在", axis ~= nil)
    check("考课轴三档", axis and #axis.options or 0, 3)
    check("考课默认中道", Policy.getAxisIndex(f, "assessment"), 2)

    -- 2) 宽/严 影响暴露率
    local pool = {}
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and not c.posts then pool[#pool + 1] = c end
    end
    if #pool < 2 then print("[AI] 人才不足") engine:Exit() return end
    ---@diagnostic disable-next-line: undefined-field
    ---@type number
    local pid = f.provinces[1]
    local p = gs.provinces[pid]
    local who = pool[1]
    who.traits = {}
    assert(Finance.appoint(gs, ruler.id, who.id, pid), "任命失败")
    p.taxSiphonTotal = 300
    p.inspected = false
    local function setPolicy(oid)
        Policy.setAxis(gs, f.id, "assessment", oid)
    end
    setPolicy("中")
    local chMid = Assess.exposeChance(gs, pid, who)
    setPolicy("严")
    local chStrict = Assess.exposeChance(gs, pid, who)
    setPolicy("宽")
    local chLoose = Assess.exposeChance(gs, pid, who)
    checkTrue("严 > 中", chStrict > chMid)
    checkTrue("中 > 宽", chMid > chLoose)
    setPolicy("中")

    -- 3) AI 地方官任命：清空该国任命，跑一次 AI，应重新任命县令
    for _, ap in pairs(gs.localFinanceState.appointments) do
        if ap.factionId == f.id then ap.active = false end
    end
    -- 找一个 AI 国家（非玩家）来测（玩家国不走 AI）
    local aiFid, aiF = nil, nil
    for fid, ff in pairs(gs.factions) do
        if ff.alive ~= false and fid ~= gs.playerFactionId then
            local n = 0
            for _, pp in pairs(gs.provinces) do
                if not pp.isOcean and not pp.isWasteland and pp.ownerId == fid then n = n + 1 end
            end
            if n >= 3 then aiFid, aiF = fid, ff break end
        end
    end
    if not aiFid then print("[AI] 无合适 AI 国") engine:Exit() return end
    -- 清空 AI 国的县令
    for _, ap in pairs(gs.localFinanceState.appointments) do
        if ap.factionId == aiFid then ap.active = false end
    end
    local beforeN = 0
    for _, ap in pairs(gs.localFinanceState.appointments) do
        if ap.active ~= false and ap.factionId == aiFid then beforeN = beforeN + 1 end
    end
    AIManager.processAI(gs, aiFid, nil)
    local afterN = 0
    for _, ap in pairs(gs.localFinanceState.appointments) do
        if ap.active ~= false and ap.factionId == aiFid then afterN = afterN + 1 end
    end
    checkTrue("AI 任命了县令", afterN > beforeN)

    -- 4) AI 郡守/刺史
    local st = Cmd.stats(gs, aiFid)
    checkTrue("AI 有郡守", st.junshouFilled >= 1)

    print(string.format("[AI] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
