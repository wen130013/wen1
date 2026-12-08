-- 朝官升迁链 验证（2026-10-20）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/CourtLadderProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local CS = require("systems/CharacterSystem")
local Cmd = require("systems/CommanderySystem")
local Assess = require("systems/AssessmentSystem")
local Context = require("core.PlayerContext")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok
    if type(got) == "number" and type(want) == "number" then ok = math.abs(got - want) < 0.001
    else ok = (got == want) end
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Ladder] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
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
    if not f then print("[Ladder] 无玩家势力") engine:Exit() return end

    -- 1) 层级数据存在且合理
    local ch = CS.postDef("chancellor")
    local censor = CS.postDef("censor")
    local revenue = CS.postDef("minister_revenue")
    local astro = CS.postDef("astrologer")
    checkTrue("丞相 tier=4", ch and ch.tier == 4)
    checkTrue("御史大夫 tier=3", censor and censor.tier == 3)
    checkTrue("户部尚书 tier=2", revenue and revenue.tier == 2)
    checkTrue("太史令 tier=1", astro and astro.tier == 1)

    -- 2) 六部 order 照唐制前行/中行/后行
    local personnel = CS.postDef("minister_personnel")
    local war = CS.postDef("minister_war")
    local justice = CS.postDef("minister_justice")
    local works = CS.postDef("minister_works")
    local rites = CS.postDef("minister_rites")
    checkTrue("吏部(前行) > 兵部(前行)", (personnel.order or 0) > (war.order or 0))
    checkTrue("兵部 > 刑部(中行)", (war.order or 0) > (justice.order or 0))
    checkTrue("刑部 > 户部(中行)", (justice.order or 0) > (revenue.order or 0))
    checkTrue("户部 > 工部(后行)", (revenue.order or 0) > (works.order or 0))
    checkTrue("工部 > 礼部(后行)", (works.order or 0) > (rites.order or 0))

    -- 3) vacantAbove：从太史令往上，应能列出更高空缺
    for _, p in ipairs(CS.POSTS) do CS.dismiss(gs, f.id, p.id) end
    local vac = CS.vacantAbove(gs, f.id, "astrologer")
    checkTrue("太史令之上有空缺", #vac > 0)
    checkTrue("最低的更高空缺是六部(后行)", vac[1] and vac[1].tier == 2)

    -- 4) 逐级迁转：太史令 → 六部 → 御史大夫 → 三公
    local who = nil
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and (c.age or 0) < 55 and not c.posts then who = c break end
    end
    if not who then print("[Ladder] 无候选人") engine:Exit() return end
    who.management = 5; who.military = 5; who.intrigue = 5; who.diplomacy = 5; who.learning = 5

    assert(CS.appoint(gs, f.id, "astrologer", who.id), "授太史令失败")
    check("初始为太史令", CS.highestPost(who) and CS.highestPost(who).id, "astrologer")

    -- 连续升迁，记录路径
    local path = { "astrologer" }
    for i = 1, 12 do
        local ok, newPost = Cmd.promoteToCourt(gs, f.id, who.id)
        if not ok then break end
        -- ⚠️ promoteToCourt 返回的是**中文名**（p.name），不是 id —— 这里要转成 id
        local id = nil
        for _, p in ipairs(CS.POSTS) do if p.name == newPost then id = p.id break end end
        path[#path + 1] = id or tostring(newPost)
    end
    checkTrue("升迁路径 ≥ 3 步", #path >= 3)
    -- ⚠️ 补：**首步必须是最接近的更高空缺**（否则"逐级递增"可能被倒序路径骗过）
    --   太史令之上最近的应是六部（后行，礼部）
    check("首步为六部(后行)", path[2], "minister_rites")
    -- 每一步 tier/order 都严格递增
    local monotonic = true
    for i = 2, #path do
        local a, b = CS.postDef(path[i - 1]), CS.postDef(path[i])
        if not a or not b then monotonic = false break end
        local okStep = (b.tier or 0) > (a.tier or 0)
            or ((b.tier or 0) == (a.tier or 0) and (b.order or 0) > (a.order or 0))
        if not okStep then monotonic = false break end
    end
    checkTrue("路径逐级递增", monotonic)
    -- 最终应能到三公
    local top = CS.highestPost(who)
    checkTrue("最终到三公(tier4)", top and top.tier == 4)
    -- 只留一个朝职（逐级迁转，不堆职）
    local cnt = 0
    for _ in pairs(who.posts or {}) do cnt = cnt + 1 end
    check("朝职只有一个", cnt, 1)

    -- 5) 朝官考课：有部门指标的职（户部）能算出 duty
    for _, p in ipairs(CS.POSTS) do CS.dismiss(gs, f.id, p.id) end
    local min2 = nil
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and (c.age or 0) < 55 then min2 = c break end
    end
    if min2 then
        min2.management = 5
        assert(CS.appoint(gs, f.id, "minister_revenue", min2.id), "授户部尚书失败")
        local r = Assess.assessCourtier(gs, f.id, CS.postDef("minister_revenue"), min2)
        checkTrue("户部有部门指标", r and r.duty == "tax")
        checkTrue("朝官结果带 court 标记", r and r.court == true)
        -- 御史有抓贪指标
        CS.dismiss(gs, f.id, "minister_revenue")
        assert(CS.appoint(gs, f.id, "censor", min2.id), "授御史大夫失败")
        local r2 = Assess.assessCourtier(gs, f.id, CS.postDef("censor"), min2)
        checkTrue("御史有抓贪指标", r2 and r2.duty == "corrupt")
        -- 无指标职（礼部）→ 政格默认过
        CS.dismiss(gs, f.id, "censor")
        assert(CS.appoint(gs, f.id, "minister_rites", min2.id), "授礼部尚书失败")
        local r3 = Assess.assessCourtier(gs, f.id, CS.postDef("minister_rites"), min2)
        checkTrue("礼部无指标·政格默认过", r3 and r3.duty == nil)
    end

    print(string.format("[Ladder] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
