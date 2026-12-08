-- 领土变化自动重算分组 验证（2026-10-20）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/RegroupProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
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
    print(string.format("[Regroup] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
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
    if not f then print("[Regroup] 无玩家势力") engine:Exit() return end

    -- 找一个省多的国家
    local bestFid, bestN = nil, 0
    for _, ff in pairs(gs.factions) do
        local n = 0
        for _, pp in pairs(gs.provinces) do
            if not pp.isOcean and not pp.isWasteland and pp.ownerId == ff.id then n = n + 1 end
        end
        if n > bestN then bestFid, bestN = ff.id, n end
    end
    if bestN < 6 or not bestFid then print("[Regroup] 无合适国家") engine:Exit() return end
    ---@type number
    local fid = bestFid
    local ff = gs.factions[fid]

    -- 1) 初始分组
    local g0 = Cmd.regroup(gs, fid)
    local cmdCount0 = #g0.commanderies
    checkTrue("初始有郡", cmdCount0 >= 2)

    -- 2) 任命一个郡守（第 1 郡）
    local who = nil
    for _, c in ipairs(CS.listOf(gs, fid)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 then who = c break end
    end
    if not who then print("[Regroup] 无候选人") engine:Exit() return end
    Cmd.setHolder(gs, fid, "junshou", 1, who.id)
    checkTrue("郡守已任命", Cmd.holderOf(gs, fid, "junshou", 1) ~= nil)
    local g1 = Cmd.grouping(gs, fid)
    local grp1 = g1.commanderies[1]

    -- 3) 领土没变 → processMonth 后郡守仍在
    Cmd.processMonth(gs)
    checkTrue("领土没变·郡守保留", Cmd.holderOf(gs, fid, "junshou", 1) ~= nil)

    -- 4) 领土变了（把第 1 郡里的一个省割给别人）→ processMonth 后郡守被卸
    local lostPid = grp1 and grp1[1]
    checkTrue("取到待割省", lostPid ~= nil)
    local otherFid = nil
    for _, ff2 in pairs(gs.factions) do
        if ff2.id ~= fid and ff2.alive ~= false then otherFid = ff2.id break end
    end
    if otherFid and lostPid then
        gs.provinces[lostPid].ownerId = otherFid   -- 模拟割让
        local stats = Cmd.processMonth(gs)
        checkTrue("领土变化·有清理", stats.cleared >= 1)
        checkTrue("领土变化·郡守被卸", Cmd.holderOf(gs, fid, "junshou", 1) == nil)
        -- 新分组已不含该省
        local g2 = Cmd.grouping(gs, fid)
        local stillIn = false
        for _, grp in ipairs(g2.commanderies) do
            for _, p in ipairs(grp) do if p == lostPid then stillIn = true end end
        end
        checkTrue("新分组不含已割省", not stillIn)
        -- 恢复（不影响后续测试）
        gs.provinces[lostPid].ownerId = fid
        Cmd.processMonth(gs)
    else
        print("[Regroup] 跳过：无其他势力")
    end

    -- 5) 幂等：领土不变时重算两次结果一致
    local a1 = Cmd.regroup(gs, fid)
    local n1 = #a1.commanderies
    local a2 = Cmd.regroup(gs, fid)
    check("重算幂等", #a2.commanderies, n1)

    -- 6) 领土变化后**分组真的更新了**（不是永远用旧分组）
    --   割掉一省后，省总数应减少
    local total0 = 0
    for _, pp in pairs(gs.provinces) do
        if not pp.isOcean and not pp.isWasteland and pp.ownerId == fid then total0 = total0 + 1 end
    end
    local cutPid = nil
    for _, grp in ipairs(a1.commanderies) do for _, p in ipairs(grp) do cutPid = p break end break end
    if cutPid and otherFid then
        gs.provinces[cutPid].ownerId = otherFid
        -- ⚠️ 必须先跑 processMonth（月结重算）——`grouping` 只在**无缓存**时才现算，
        --   领土变了但缓存还在 → 会返回旧分组。这正是本补做要解决的问题。
        Cmd.processMonth(gs)
        local g3 = Cmd.grouping(gs, fid)
        check("分组随领土更新(经月结)", #g3.provinces, total0 - 1)
        gs.provinces[cutPid].ownerId = fid
        Cmd.processMonth(gs)
    end

    print(string.format("[Regroup] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
