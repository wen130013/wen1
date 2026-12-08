-- 月度 tick 耗时拆解：逐个子系统计时，找出瓶颈。
local GameState = require("core.GameState")
require("main")
local gameStart = Start

local frames, done = 0, false

function Start()
    gameStart()
    SubscribeToEvent("Update", "H")
end

function H()
    frames = frames + 1
    if done or frames < 60 then return end
    done = true

    local N = 10
    local function timeIt(name, fn)
        local t0 = os.clock()
        for _ = 1, N do fn() end
        local dt = (os.clock() - t0) * 1000 / N
        print(string.format("[Perf] %-24s %8.2f ms/次", name, dt))
        return dt
    end

    local CS = require("systems.CharacterSystem")
    local Eco = require("systems.EconomySystem")
    local Dip = require("systems.DiplomacySystem")
    local AI = require("ai.AIManager")
    local Pol = require("systems.PolicySystem")
    local Tech = require("systems.TechSystem")
    local Res = require("data.Resources")
    local GS = GameState

    print("[Perf] ===== 月度子系统耗时拆解（24 国 / 2457 省）=====")
    timeIt("人物月度", function() CS.processMonthTraining(GS); CS.processMonthSchemes(GS) end)
    timeIt("经济结算", function() Eco.processMonth(GS) end)
    timeIt("资源结算", function()
        for _, f in pairs(GS.factions) do if f.alive then Res.settleMonthly(GS, f) end end
    end)
    timeIt("外交月度", function() Dip.processMonthlyDiplomacy(GS) end)
    timeIt("AI 决策(全部)", function()
        for _, f in pairs(GS.factions) do
            if f.alive and f.id ~= GS.playerFactionId then AI.processAI(GS, f.id) end
        end
    end)
    timeIt("变法月度", function() Pol.processMonthly(GS) end)
    timeIt("科技月度", function() Tech.monthlyTick(GS) end)
    -- 2026-10-20 补：原工具漏掉的项（含考课制新增的系统）
    timeIt("PersonAI", function() require("systems.PersonAI").processMonth(GS) end)
    timeIt("建筑月度", function() require("systems.BuildingSystem").processMonth(GS) end)
    timeIt("税收处置(私吞)", function() require("systems.TaxDisposal").settle(GS) end)
    timeIt("定额重算", function() require("systems.QuotaSystem").refreshAll(GS) end)
    timeIt("郡州重算(新)", function() require("systems.CommanderySystem").processMonth(GS) end)
    timeIt("考课引擎(新)", function() require("systems.AssessmentSystem").run(GS, require("core.TimeSystem").getState()) end)

    print("[Perf] 完成")
    engine:Exit()
end
