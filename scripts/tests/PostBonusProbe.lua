-- 职位加成验证（只读）：对比"任命高属性丞相前后"的金收入修正值。
local GS = require("core.GameState")
local CS = require("systems.CharacterSystem")
local Modifiers = require("systems.Modifiers")
require("main")
local gameStart = Start
local frames, done = 0, false
function HandleP(e, d)
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true
    local f = GS.factions[GS.playerFactionId]
    local function goldMod()
        return Modifiers.applyFloat(100, "faction", "goldIncome", { gameState = GS, faction = f })
    end
    -- 找一个 management 最高的人当丞相
    local best, bv = nil, 0
    for _, c in ipairs(CS.candidatesFor(GS, f.id)) do
        if math.abs((c.management or 3) - 3) > math.abs(bv) then best, bv = c, (c.management or 3) - 3 end
    end
    print(string.format("[PostBonus] 任命前 goldIncome修正=%.2f", goldMod()))
    if best then
        CS.appoint(GS, f.id, "chancellor", best.id)
        print(string.format("[PostBonus] 任命 %s 为丞相(management偏移=%d) 后 goldIncome修正=%.2f",
            tostring(best.name), bv, goldMod()))
    else
        print("[PostBonus] 无候选人")
    end
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
