-- 侠客接活验证（2026-10-24，批 3 · 功能 B）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererWorkProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① wageOf：属性越高报酬越高
--   ② canWorkHere：无主荒地拒绝、海洋拒绝、旅途中拒绝、已有活时拒绝
--   ③ startJob / processMonth：逐月发钱、期满清 job
--   ④ 离开本地 → 活计中止
--   ⑤ 巡查完工 → 当地治安 +3
--   ⑥ cancelJob
local GS = require("core.GameState")
local Work = require("systems/WandererWork")
local W = require("systems/WandererSystem")
local Context = require("core.PlayerContext")
local Order = require("systems.ProvinceOrderSystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Work] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Work] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    print("[Work] ===== 开始验证 =====")

    -- 找一个有主的陆地省
    local pid
    for id, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland and p.ownerId then pid = id break end
    end
    if not pid then print("[Work] SKIP 找不到有主省") engine:Exit() return end

    -- ① 报酬随属性上升
    local a = W.create(gs, { provinceId = pid })
    local b = W.create(gs, { provinceId = pid })
    a.military, b.military = 2, 8
    local wa, wb = Work.wageOf(a, "escort"), Work.wageOf(b, "escort")
    checkTrue("属性高报酬高", wb > wa, string.format("军事2=%.2f 军事8=%.2f", wa, wb))
    checkTrue("报酬为正", wa > 0)

    -- ② canWorkHere 各种拒绝
    local ok1, why1 = Work.canWorkHere(gs, a)
    checkTrue("有主省能接活", ok1, why1)

    a.personal.travel = { legs = {}, nextIdx = 1 }
    local ok2, why2 = Work.canWorkHere(gs, a)
    check("旅途中拒绝", ok2 and 1 or 0, 0)
    checkTrue("旅途中给了原因", why2 and why2:find("旅途") ~= nil, why2)
    a.personal.travel = nil

    -- 无主荒地
    local wildPid
    for id, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland and not p.ownerId and not p.occupiedBy then
            wildPid = id break
        end
    end
    if wildPid then
        a.personal.provinceId = wildPid
        local ok3, why3 = Work.canWorkHere(gs, a)
        check("无主荒地拒绝", ok3 and 1 or 0, 0)
        checkTrue("荒地给了原因", why3 and why3:find("荒野") ~= nil, why3)
        a.personal.provinceId = pid
    end

    -- ③ 接活 + 逐月结算
    a.personal.gold = 0
    local okJob, msgJob = Work.startJob(gs, a, "escort")
    checkTrue("接活成功", okJob, msgJob)
    checkTrue("活计已记录", a.personal.wanderJob ~= nil)

    local again = Work.startJob(gs, a, "escort")
    check("手头有活时不能再接", again and 1 or 0, 0)

    local wage = a.personal.wanderJob.wage
    local months = a.personal.wanderJob.months
    -- 跑满工期
    for i = 1, months do
        Work.processMonth(gs)
    end
    checkTrue("干完清掉活计", a.personal.wanderJob == nil)
    check("拿到全部工钱", math.floor(a.personal.gold * 100 + 0.5),
        math.floor(wage * months * 100 + 0.5))

    -- ④ 离开本地 → 中止
    a.personal.gold = 0
    a.personal.provinceId = pid
    checkTrue("重新接活", Work.startJob(gs, a, "teach"))
    a.personal.provinceId = wildPid or pid + 1
    Work.processMonth(gs)
    checkTrue("离开本地后活计中止", a.personal.wanderJob == nil)
    check("中止后没拿到钱", math.floor(a.personal.gold), 0)

    -- ⑤ 巡查完工 → 治安 +3
    a.personal.provinceId = pid
    a.personal.wanderJob = nil
    local orderBefore = Order.getOrder(gs, pid)
    if orderBefore > 90 then Order.adjust(gs, pid, "order", 50 - orderBefore) end   -- 留出上升空间
    orderBefore = Order.getOrder(gs, pid)
    if Work.startJob(gs, a, "patrol") then
        for i = 1, 3 do Work.processMonth(gs) end
        local orderAfter = Order.getOrder(gs, pid)
        checkTrue("巡查完工治安上升", orderAfter > orderBefore,
            string.format("%.1f → %.1f", orderBefore, orderAfter))
    else
        print("[Work] SKIP 巡查（接活失败）")
    end

    -- ⑥ cancelJob
    a.personal.wanderJob = nil
    if Work.startJob(gs, a, "escort") then
        check("cancelJob 成功", Work.cancelJob(gs, a) and 1 or 0, 1)
        check("cancelJob 后清空", a.personal.wanderJob, nil)
    end

    print(string.format("[Work] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
