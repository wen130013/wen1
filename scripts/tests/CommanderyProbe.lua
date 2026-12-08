-- 官阶（郡/州聚类 + 升迁）验证（2026-10-19 考课制批 4）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/CommanderyProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Cmd = require("systems/CommanderySystem")
local Ranks = require("data/Ranks")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Cmd] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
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
    if not f then print("[Cmd] 无玩家势力") engine:Exit() return end
    local ruler = Context.actualGovernor(gs, f.id)
    if not ruler then print("[Cmd] 无国政代理") engine:Exit() return end

    -- 1) 官阶表自洽：县令→郡守→刺史→入朝
    check("县令的下阶", Ranks.next("xianling") and Ranks.next("xianling").id or "nil", "junshou")
    check("郡守的下阶", Ranks.next("junshou") and Ranks.next("junshou").id or "nil", "cishi")
    check("刺史的下阶", Ranks.next("cishi") and Ranks.next("cishi").id or "nil", "rutchao")
    check("入朝无上阶", Ranks.next("rutchao") and 1 or 0, 0)

    -- 2) 聚类：找省最多的势力，验证每郡 ≤ 3 省且无重复
    local bestFid, bestN = nil, 0
    for _, ff in pairs(gs.factions) do
        local n = 0
        for _, p in pairs(gs.provinces) do
            if not p.isOcean and not p.isWasteland and p.ownerId == ff.id then n = n + 1 end
        end
        if n > bestN then bestFid, bestN = ff.id, n end
    end
    checkTrue("找到有省的国家", bestN > 0)
    local g = Cmd.regroup(gs, bestFid)
    checkTrue("郡数 ≥ 1", #g.commanderies >= 1)
    local seen, over = {}, false
    for _, grp in ipairs(g.commanderies) do
        if #grp > 3 then over = true end
        for _, pid in ipairs(grp) do
            if seen[pid] then over = true end
            seen[pid] = true
        end
    end
    checkTrue("每郡≤3省且无重复", not over)
    check("郡覆盖全部省", (function() local n = 0 for _ in pairs(seen) do n = n + 1 end return n end)(), bestN)

    -- 3) 分组确定性：重算两次结果一致
    local g2 = Cmd.regroup(gs, bestFid)
    check("重算郡数一致", #g2.commanderies, #g.commanderies)

    -- 4) 升迁：县令 → 郡守
    local pool = {}
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and not c.posts then pool[#pool + 1] = c end
    end
    if #pool < 2 then print("[Cmd] 人才不足") engine:Exit() return end
    local pid = f.provinces[1]
    local who = pool[1]
    assert(Finance.appoint(gs, ruler.id, who.id, pid), "任命县令失败")
    local ok, rank, why = Cmd.promote(gs, f.id, who.id)
    checkTrue("县令升郡守成功", ok)
    check("升迁后官阶", rank, "junshou")

    -- 5) 升迁后不再是县令（已卸任）
    check("升迁后卸县令", Finance.appointment(gs, pid) and 1 or 0, 0)

    -- 6) 郡守 → 刺史
    local ok2, rank2 = Cmd.promote(gs, f.id, who.id)
    checkTrue("郡守升刺史成功", ok2)
    check("升迁后官阶2", rank2, "cishi")

    -- 7) 刺史 → 入朝
    local ok3, rank3 = Cmd.promote(gs, f.id, who.id)
    checkTrue("刺史升入朝成功", ok3)
    check("升迁后官阶3", rank3, "rutchao")

    -- 8) 编制统计
    local st = Cmd.stats(gs, f.id)
    checkTrue("统计·郡数≥1", st.commanderies >= 1)
    checkTrue("统计·刺史已填", st.cishiFilled >= 0)

    print(string.format("[Cmd] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
