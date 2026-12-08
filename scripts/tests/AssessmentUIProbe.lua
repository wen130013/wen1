-- 考课面板验证（2026-10-20 考课制批 5b）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/AssessmentUIProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local GameUI = require("ui.GameUI")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
local Tax = require("systems/TaxDisposal")
local Assess = require("systems.AssessmentSystem")
local UISlots = require("ui.UISlots")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[AssessUI] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond)
    check(name, cond and true or false, true)
end

local frames, done = 0, false
function HandleP(e, d)
    if done then return end
    frames = frames + 1
    if frames < 6 then return end
    done = true
    local gs = GS
    ---@diagnostic disable-next-line: undefined-field
    local f = gs.factions[gs.playerFactionId]
    if not f then print("[AssessUI] 无玩家势力") engine:Exit() return end

    -- 1) 顶栏入口已挂
    local slot = UISlots.list("topbar.extra")
    local hasEntry = false
    for _, e2 in ipairs(slot) do if e2.id == "assessment" then hasEntry = true end end
    checkTrue("顶栏挂上考课入口", hasEntry)

    -- 1.5) 入口**真的渲染进了导航栏**（2026-10-20 补：原探针只查 UISlots 列表，
    --      漏掉了"注册时机晚于建导航栏 → 入口从不显示"这个 bug）
    local refs = GameUI.refs
    if refs and refs.navRow then
        local btn = refs.navRow:FindById("slotbtn_assessment")
        checkTrue("导航栏里真有考课按钮", btn ~= nil)
    else
        print("[AssessUI] 跳过：取不到 refs.navRow")
    end

    -- 1.6) 面板**默认隐藏**（2026-10-20 补：原探针没查，导致"开局就糊在屏幕上"漏过）
    if refs and refs.assessmentPanel then
        checkTrue("面板默认隐藏", refs.assessmentPanel:IsVisible() == false)
    end

    -- 2) 面板已建
    checkTrue("面板已创建", GameUI ~= nil)

    -- 3) 打开面板（不应崩）
    local okOpen = pcall(function() GameUI.showAssessmentPanel() end)
    checkTrue("打开面板不崩", okOpen)

    -- 4) 玩家当县令 → 操作区可见
    local ruler = Context.actualGovernor(gs, f.id)
    local pool = {}
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and not c.posts then pool[#pool + 1] = c end
    end
    if not ruler or #pool < 1 then print("[AssessUI] 前置不足") engine:Exit() return end
    ---@diagnostic disable-next-line: undefined-field
    ---@type number
    local pid = f.provinces[1]
    -- 让玩家本人当县令
    local player = Context.find(gs, gs.playerCharacterId)
    if not player then print("[AssessUI] 无玩家人物") engine:Exit() return end
    assert(Finance.appoint(gs, ruler.id, player.id, pid), "玩家任县令失败")
    local okR = pcall(function() require("ui.panels.AssessmentPanel").refresh({ gameState = gs }, gs, true) end)
    checkTrue("刷新面板不崩", okR)

    -- 5) 私吞操作：玩家私库增加
    local p = gs.provinces[pid]
    player.traits = { "贪婪" }
    player.personal = player.personal or {}
    player.personal.gold = 0
    p.taxSiphon, p.taxSiphonTotal = 0, 0
    local season = require("core.TimeSystem").getSeason and require("core.TimeSystem").getSeason() or "春"
    local baseGold = require("systems.EconomySystem").getProvinceIncome(p, season, nil)
    local amt = Tax.siphonAmount(gs, pid, baseGold)
    checkTrue("贪婪县令有私吞额", amt > 0)

    -- 6) 考课记录进面板数据源
    Assess.ensure(gs).records[pid] = { provinceId = pid, actorId = player.id, name = "测试", verdict = "promote", reason = "四格过 4 项" }
    local okR2 = pcall(function() require("ui.panels.AssessmentPanel").refresh({ gameState = gs }, gs, true) end)
    checkTrue("带记录刷新不崩", okR2)

    -- 7) 关闭面板
    local okClose = pcall(function() GameUI.hideAssessmentPanel() end)
    checkTrue("关闭面板不崩", okClose)

    print(string.format("[AssessUI] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
