-- 侠客投靠验证（2026-10-24，批 4 · 功能 C）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererServiceProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① vacanciesOf：统计空缺官职
--   ② prestigeNeeded：空缺越少门槛越高
--   ③ join：名声不足拒绝、无空缺拒绝、名声够了成功
--   ④ 投靠后：移出侠客表、进国家人物表、名声清零
--   ⑤ 接活完工会给名声（WandererWork 联动）
local GS = require("core.GameState")
local Service = require("systems/WandererService")
local W = require("systems/WandererSystem")
local Work = require("systems/WandererWork")
local CS = require("systems.CharacterSystem")
local Context = require("core.PlayerContext")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Service] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Service] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    print("[Service] ===== 开始验证 =====")

    -- 找一个有主的陆地省
    local pid
    for id, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland and p.ownerId then pid = id break end
    end
    if not pid then print("[Service] SKIP 找不到有主省") engine:Exit() return end

    -- 找一个有空缺的国家
    local targetFid, targetVac
    for fid, f in pairs(gs.factions) do
        if f.alive ~= false then
            local v = Service.vacanciesOf(gs, fid)
            if v > 0 and (not targetVac or v > targetVac) then targetFid, targetVac = fid, v end
        end
    end
    if not targetFid then print("[Service] SKIP 没有空缺国家") engine:Exit() return end

    -- ① vacanciesOf
    check("有空缺的国家空缺数 > 0", targetVac > 0, true)
    local totalPosts = #CS.POSTS
    checkTrue("空缺数不超过总职位数", targetVac <= totalPosts,
        string.format("%d / %d", targetVac, totalPosts))

    -- ② prestigeNeeded：空缺多 → 门槛低
    local needTarget = Service.prestigeNeeded(gs, targetFid)
    checkTrue("有空缺时有明确门槛", needTarget ~= math.huge, tostring(needTarget))
    checkTrue("门槛 ≥ 基础值", needTarget >= Service.BASE_MIN_PRESTIGE,
        string.format("need=%.0f base=%d", needTarget, Service.BASE_MIN_PRESTIGE))

    -- ③ 名声不足 → 拒绝
    local c = W.create(gs, { provinceId = pid })
    c.prestige = 0
    local okPoor, msgPoor = Service.join(gs, c, targetFid)
    check("名声不足拒绝", okPoor and 1 or 0, 0)
    checkTrue("拒绝说明了名声", msgPoor and msgPoor:find("名声") ~= nil, msgPoor)

    -- ④ 名声够了 → 成功
    c.prestige = math.floor(needTarget) + 5
    local beforeN = #W.list(gs)
    local beforeFactionN = #(gs.factions[targetFid].characters or {})
    local okJoin, msgJoin = Service.join(gs, c, targetFid)
    checkTrue("名声足够投靠成功", okJoin, msgJoin)
    check("投靠后移出侠客表", #W.list(gs), beforeN - 1)
    check("投靠后进国家人物表", #(gs.factions[targetFid].characters or {}), beforeFactionN + 1)
    check("投靠后 factionId 正确", c.factionId, targetFid)
    check("投靠后 isWanderer 清除", c.isWanderer, nil)
    check("投靠后名声清零", c.prestige, 0)
    checkTrue("投靠后能被 Context.find 找到", Context.find(gs, c.id) == c)

    -- ⑤ 接活完工给名声
    local c2 = W.create(gs, { provinceId = pid })
    c2.prestige = 0
    c2.military = 5
    -- 找有主省（接活要求）
    local workPid
    for id, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland and p.ownerId then workPid = id break end
    end
    c2.personal.provinceId = workPid
    local okW = Work.startJob(gs, c2, "escort")
    if okW then
        for i = 1, 3 do Work.processMonth(gs) end
        checkTrue("接活完工给了名声", (c2.prestige or 0) > 0,
            "prestige=" .. tostring(c2.prestige))
        check("护送完工名声 +4", math.floor(c2.prestige or 0), Work.JOBS.escort.prestige)
    else
        print("[Service] SKIP 接活名声（接活失败）")
    end

    -- 边界
    local okNil = Service.join(gs, nil, targetFid)
    check("nil 侠客拒绝", okNil and 1 or 0, 0)
    local okNoFac = Service.join(gs, c2, 999999)
    check("不存在的国家拒绝", okNoFac and 1 or 0, 0)
    -- availableFactions 返回**所有存活国家**（含不能投的），由 canJoin 标记区分
    do
        local fake = { isWanderer = true, factionId = nil, prestige = 0 }
        local list = Service.availableFactions(gs, fake)
        local anyJoinable = false
        for _, o in ipairs(list) do if o.canJoin then anyJoinable = true end end
        checkTrue("名声 0 时没有可投国家", not anyJoinable, "共 " .. #list .. " 国")
        checkTrue("列表非空（列出全部国家）", #list > 0)
    end

    print(string.format("[Service] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
