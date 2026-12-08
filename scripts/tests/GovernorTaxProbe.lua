-- 县令加成验证（只读）：任命高/低管理县令前后，该省金收入与粮食收入对比。
local GS = require("core.GameState")
local Econ = require("systems.EconomySystem")
local Finance = require("systems.LocalFinance")
local CS = require("systems.CharacterSystem")
local Time = require("core.TimeSystem")
require("main")
local gameStart = Start
local frames, done = 0, false
function HandleP(e, d)
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true
    ---@diagnostic disable-next-line: undefined-field
    local f = GS.factions[GS.playerFactionId]
    ---@diagnostic disable-next-line: undefined-field
    local pid = f.provinces[1]
    local p = GS.provinces[pid]
    local season = Time.getSeason and Time.getSeason() or "春"
    local g0, fd0 = Econ.getProvinceIncome(p, season, GS, Time.getState())
    print(string.format("[GovTax] 省%d(%s) baseGold=%s baseFood=%s 无县令: 金=%.2f 粮=%.2f",
        pid, tostring(p.name), tostring(p.baseGold), tostring(p.baseFood), g0, fd0))
    -- 找一个 management 最高的人当县令
    local best, bv = nil, -99
    for _, c in ipairs(CS.listOf(GS, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and (c.management or 0) > bv then
            best, bv = c, c.management or 0
        end
    end
    local Context = require("core.PlayerContext")
    local ruler = Context.actualGovernor(GS, f.id)
    print(string.format("[GovTax] 国君代理=%s id=%s", ruler and tostring(ruler.name) or "nil",
        ruler and tostring(ruler.id) or "nil"))
    -- 对照：找 management 最低的成年男性，验证低于基准时是负加成
    local worst, wv = nil, 99
    for _, c in ipairs(CS.listOf(GS, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and (c.management or 0) < wv then
            worst, wv = c, c.management or 0
        end
    end
    local function tryAppoint(who, label, val)
        if not who or not ruler then return end
        local ok, reason = Finance.appoint(GS, ruler.id, who.id, pid)
        local g1, fd1 = Econ.getProvinceIncome(p, season, GS, Time.getState())
        print(string.format("[GovTax] %s: 任命 %s 为县令(management=%d) ok=%s | 金=%.2f(Δ%+.2f) 粮=%.2f(Δ%+.2f) bonus=%.3f | %s",
            label, tostring(who.name), val, tostring(ok), g1, g1 - g0, fd1, fd1 - fd0,
            Finance.governorTaxBonus(GS, pid), tostring(reason)))
    end
    tryAppoint(worst, "低管理", wv)
    tryAppoint(best, "高管理", bv)
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
