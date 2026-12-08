-- 侠客部曲验证（2026-10-24）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererHostProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① 招募：钱不够拒绝、超上限拒绝、成功扣钱加人
--   ② 上限随军事属性提高
--   ③ 月饷：够了扣钱、不够逃兵
--   ④ 遣散
--   ⑤ 非侠客不能招募
local GS = require("core.GameState")
local Host = require("systems/WandererHost")
local W = require("systems/WandererSystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Host] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Host] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    print("[Host] ===== 开始验证 =====")

    local pid
    for id, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland and p.ownerId then pid = id break end
    end
    if not pid then print("[Host] SKIP") engine:Exit() return end

    local c = W.create(gs, { provinceId = pid })

    -- ② 上限随军事提高
    c.military = 3
    local capLow = Host.capacityOf(c)
    c.military = 8
    local capHigh = Host.capacityOf(c)
    checkTrue("军事越高部曲上限越高", capHigh > capLow,
        string.format("军事3=%d 军事8=%d", capLow, capHigh))
    c.military = 5

    -- ① 招募
    c.personal.gold = 0
    local okPoor, msgPoor = Host.recruit(gs, c, "light_inf")
    check("钱不够拒绝", okPoor and 1 or 0, 0)
    checkTrue("拒绝说明了盘缠", msgPoor and msgPoor:find("盘缠") ~= nil, msgPoor)

    local cost = Host.recruitCost("light_inf")
    checkTrue("招募价为正", cost and cost > 0, "cost=" .. tostring(cost))
    c.personal.gold = cost * 3
    local goldBefore = c.personal.gold
    local ok1, msg1 = Host.recruit(gs, c, "light_inf")
    checkTrue("招募成功", ok1, msg1)
    check("扣了钱", c.personal.gold, goldBefore - cost)
    check("部曲 +100 人", Host.totalOf(c), 100)

    -- 超上限
    c.personal.gold = 100000
    local cap = Host.capacityOf(c)
    local guard = 0
    while Host.totalOf(c) < cap and guard < 100 do
        Host.recruit(gs, c, "light_inf")
        guard = guard + 1
    end
    local beforeTotal = Host.totalOf(c)
    local okFull, msgFull = Host.recruit(gs, c, "light_inf")
    check("超上限拒绝", okFull and 1 or 0, 0)
    checkTrue("拒绝说明了满员", msgFull and msgFull:find("已满") ~= nil, msgFull)
    check("没超上限", Host.totalOf(c), beforeTotal)

    -- ③ 月饷：够了扣钱
    local upkeepTotal = Host.upkeepTotal(c)
    checkTrue("月饷为正", upkeepTotal > 0, string.format("%.1f", upkeepTotal))
    c.personal.gold = math.ceil(upkeepTotal) + 10
    local g2 = c.personal.gold
    local n2 = Host.totalOf(c)
    Host.processMonth(gs)
    check("发饷后钱减少", c.personal.gold < g2, true)
    check("发饷后部曲不变", Host.totalOf(c), n2)

    -- 不够 → 逃兵
    c.personal.gold = 0
    local n3 = Host.totalOf(c)
    Host.processMonth(gs)
    checkTrue("欠饷后部曲减少", Host.totalOf(c) < n3,
        string.format("%d → %d", n3, Host.totalOf(c)))
    check("欠饷后钱归零", math.floor(c.personal.gold), 0)

    -- ④ 遣散
    c.personal.gold = 100000
    Host.recruit(gs, c, "archer")
    local beforeD = Host.totalOf(c)
    local okDis, msgDis = Host.dismiss(gs, c, "archer")
    checkTrue("遣散成功", okDis, msgDis)
    checkTrue("遣散后人数减少", Host.totalOf(c) < beforeD,
        string.format("%d → %d", beforeD, Host.totalOf(c)))

    -- ⑤ 非侠客不能招募
    local normal = { id = 99999, isWanderer = nil, personal = { gold = 1000 } }
    local okNormal = Host.recruit(gs, normal, "light_inf")
    check("非侠客拒绝招募", okNormal and 1 or 0, 0)

    -- 边界
    check("不存在兵种拒绝", Host.recruit(gs, c, "no_such_unit") and 1 or 0, 0)
    check("无部曲时月饷为 0", Host.upkeepTotal({ personal = {} }), 0)
    check("无部曲摘要", Host.summary({ personal = {} }), "无部曲")

    -- ⑥ 5C 残兵：仍存团数，战损必须按真实整数人数落账。
    c.personal.host = { light_inf = 1, heavy_cav = 1 }
    check("混编尺寸100加50", Host.totalOf(c), 150)
    check("混编损失37人", Host.applyLoss(c, 37), 37)
    check("战损后恰好113人", Host.totalOf(c), 113)
    local detail = Host.detailOf(c)
    check("各兵种残兵人数和", (detail.light_inf or 0) + (detail.heavy_cav or 0), 113)
    c.personal.host = { light_inf = 0.63 }
    check("0.63团是63人", Host.totalOf(c), 63)
    checkTrue("残兵月饷按比例", math.abs(Host.upkeepTotal(c) - Host.upkeepOf("light_inf") * 0.63) < 0.000001)
    c.personal.gold = 1000
    local residualDue = Host.upkeepTotal(c)
    Host.processMonth(gs)
    checkTrue("残兵真实发饷", math.abs(c.personal.gold - (1000 - residualDue)) < 0.000001)
    check("发饷不补回满团", Host.totalOf(c), 63)
    Host.dismiss(gs, c, "light_inf")
    check("遣散不足一团清空", Host.totalOf(c), 0)
    c.personal.host = { light_inf = 0.63, heavy_cav = 0.4 }
    c.personal.gold = 0
    Host.processMonth(gs)
    check("欠饷不足一团清空", Host.totalOf(c), 0)
    c.personal.host = { light_inf = 0.01 }
    check("超额战损只扣实兵", Host.applyLoss(c, 100), 1)
    check("不会产生负残兵", Host.totalOf(c), 0)

    print(string.format("[Host] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
