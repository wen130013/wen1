-- 入朝真授中央官职 验证（2026-10-20）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/CourtPromotionProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Cmd = require("systems/CommanderySystem")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok
    if type(got) == "number" and type(want) == "number" then
        ok = math.abs(got - want) < 0.001
    else
        ok = (got == want)
    end
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Court] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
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
    if not f then print("[Court] 无玩家势力") engine:Exit() return end
    local ruler = Context.actualGovernor(gs, f.id)
    if not ruler then print("[Court] 无国政代理") engine:Exit() return end

    -- 找一个候选人
    local who = nil
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and c.id ~= ruler.id then who = c break end
    end
    if not who then print("[Court] 无候选人") engine:Exit() return end

    -- 1) 清空所有中央官职 → 有缺
    for _, p in ipairs(CS.POSTS) do CS.dismiss(gs, f.id, p.id) end
    local hasVacant = false
    for _, p in ipairs(CS.POSTS) do if not CS.getHolder(gs, f.id, p.id) then hasVacant = true end end
    checkTrue("清空后有缺", hasVacant)

    -- 2) 入朝：应授到御史大夫（优先监察）
    who.intrigue = 5
    local ok, postName = Cmd.promoteToCourt(gs, f.id, who.id)
    checkTrue("入朝成功", ok)
    check("优先授御史大夫", postName, "御史大夫")
    checkTrue("真拿到了官职", CS.getHolder(gs, f.id, "censor") ~= nil)
    checkTrue("该人是御史大夫", CS.hasPost(who, "censor"))

    -- 3) 御史大夫已满 → 授其他空缺（按最强属性）
    who.intrigue = 2
    who.management = 5
    local who2 = nil
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and c.id ~= ruler.id and c.id ~= who.id then who2 = c break end
    end
    if who2 then
        local ok2, post2 = Cmd.promoteToCourt(gs, f.id, who2.id)
        checkTrue("第二人入朝成功", ok2)
        checkTrue("不是御史大夫（已满）", post2 ~= "御史大夫")
    end

    -- 4) 朝中无缺 → 拒绝
    for _, p in ipairs(CS.POSTS) do
        -- 填满所有空缺
        if not CS.getHolder(gs, f.id, p.id) then
            local filler = nil
            for _, c in ipairs(CS.listOf(gs, f.id)) do
                if c.alive and c.gender == "男" and (c.age or 0) >= 18 then filler = c break end
            end
            if filler then CS.appoint(gs, f.id, p.id, filler.id) end
        end
    end
    local anyVacant = false
    for _, p in ipairs(CS.POSTS) do if not CS.getHolder(gs, f.id, p.id) then anyVacant = true end end
    if not anyVacant then
        local ok3, _, why = Cmd.promoteToCourt(gs, f.id, who.id)
        checkTrue("朝中无缺被拒", not ok3)
        -- 2026-10-20 改：文案随"按层级找更高空缺"改为「朝中无更高空缺」
        check("无缺原因", why, "朝中无更高空缺")
    else
        print("[Court] 跳过：无法填满所有官职")
    end

    -- 5) 走完整升迁链：县令→郡守→刺史→入朝（授到官）
    Cmd.regroup(gs, f.id)
    local pids = {}
    for _, pp in pairs(gs.provinces) do
        if not pp.isOcean and not pp.isWasteland and pp.ownerId == f.id then pids[#pids + 1] = pp.id end
    end
    table.sort(pids)
    if #pids >= 3 then
        local Finance = require("systems.LocalFinance")
        -- ⚠️ 必须**腾出空缺**：上面把朝职都填满了，若不腾空则"入朝"必然失败
        --   （2026-10-20 改：入朝现在按层级找**更高**空缺，满员则升不上去）
        for _, p in ipairs(CS.POSTS) do CS.dismiss(gs, f.id, p.id) end
        local hero = nil
        for _, c in ipairs(CS.listOf(gs, f.id)) do
            if c.alive and c.gender == "男" and (c.age or 0) >= 18 and c.id ~= ruler.id then hero = c break end
        end
        if hero then
            hero.management = 5; hero.military = 5; hero.intrigue = 5
            assert(Finance.appoint(gs, ruler.id, hero.id, pids[1]), "任县令失败")
            local okA, rA = Cmd.promote(gs, f.id, hero.id)
            checkTrue("县令→郡守", okA and rA == "junshou")
            local okB, rB = Cmd.promote(gs, f.id, hero.id)
            checkTrue("郡守→刺史", okB and rB == "cishi")
            local okC, rC = Cmd.promote(gs, f.id, hero.id)
            checkTrue("刺史→入朝", okC and rC == "rutchao")
            -- 入朝后真的在朝中有职
            local inCourt = false
            for _, p in ipairs(CS.POSTS) do
                local h = CS.getHolder(gs, f.id, p.id)
                if h and h.id == hero.id then inCourt = true end
            end
            checkTrue("入朝后真在朝为官", inCourt)
            -- 刺史职已卸
            checkTrue("入朝后卸刺史", Cmd.rankOf(gs, hero.id) == nil)
        end
    end

    print(string.format("[Court] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
