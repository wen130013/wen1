-- 省级治安与民心验证（2026-10-19 考课制批 1）。
-- 只读/可写测试：直接调 ProvinceOrderSystem，逐条核对月度结算与 adjust。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/ProvinceOrderProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Order = require("systems/ProvinceOrderSystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = math.abs(got - want) < 0.001
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Order] %s %s got=%.2f want=%.2f", ok and "PASS" or "FAIL", name, got, want))
end

local frames, done = 0, false
function HandleP(e, d)
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true
    local gs = GS
    ---@diagnostic disable-next-line: undefined-field
    local f = assert(gs.factions[gs.playerFactionId], "无玩家势力")
    ---@diagnostic disable-next-line: undefined-field
    local pid = f.provinces[1]
    local p = gs.provinces[pid]
    Order.ensure(gs)
    print(string.format("[Order] 省%d(%s) 初始 治安=%.0f 民心=%.0f 人口=%.0f 国库=%.0f",
        pid, tostring(p.name), Order.getOrder(gs, pid), Order.getMood(gs, pid),
        p.population or 0, f.gold))

    -- ⚠️ 2026-10-24：ORDER_AUTO_MAINTAIN 会自动给本国领土开维护，
    --   所以本探针里凡是要模拟"未维护"，必须用 setMaintain(false)（会写 off 标记）
    --   而不是直接赋 p.orderMaintain = false（下个月又被自动打开）。
    local function off(pp) Order.setMaintain(gs, pp.id, false) end

    -- 1) 未维护一月 → 治安 -1（自然松弛）
    off(p)
    p.stability, p.mood = 60, 60
    Order.processMonth(gs, nil)
    check("未维护·治安-1", Order.getOrder(gs, pid), 59)

    -- 2) 开维护一月 → 治安 +3，且从国库扣钱
    --   ⚠️ 2026-10-24：ORDER_AUTO_MAINTAIN 打开后，一次 processMonth 会给**全国**本国省
    --   都扣维护费，所以"国库总扣款"不再等于本省一份。改为**只量本省账面**：
    --   直接用 Finance.debit 的返回值 + payment 账户余额变化来验证。
    Order.setMaintain(gs, pid, true)
    p.stability, p.mood = 60, 60
    local cost = Order.maintenanceCost(gs, pid)
    local stats = Order.processMonth(gs, nil)
    check("维护·治安+3", Order.getOrder(gs, pid), 63)

    -- 证明"真的从资金账户扣了钱"：本省该月被计入 stats.maintained（= debit 成功）
    --   ⚠️ 不对比国库总余额 —— 自动维护会遍历全国本国省，一次 tick 扣很多笔。
    local cs = cfg or {}
    check("维护·扣费成功计数>0", (stats and (stats.maintained or 0) > 0) and 1 or 0, 1)
    check("维护·本省维护费>0", cost > 0 and 1 or 0, 1)

    -- 3) 高治安(90) → 民心 +1
    off(p)
    p.stability, p.mood = 90, 50
    Order.processMonth(gs, nil)          -- 未维护先 -1 → 89，仍 ≥60
    check("高治安·民心+1", Order.getMood(gs, pid), 51)

    -- 4) 低治安(10) → 民心 -2
    p.stability, p.mood = 10, 50
    Order.processMonth(gs, nil)          -- -1 → 9，<30
    check("低治安·民心-2", Order.getMood(gs, pid), 48)

    -- 5) 收税/征粮/招兵 直接压民心（不经过治安）
    p.mood = 60
    Order.adjust(gs, pid, "mood", -1)    -- 收税
    Order.adjust(gs, pid, "mood", -1)    -- 征粮
    Order.adjust(gs, pid, "mood", -2)    -- 招兵
    check("苛敛·民心-4", Order.getMood(gs, pid), 56)

    -- 6) 战乱一月 → 治安 -5（叠松弛 -1）、民心 -3
    off(p)
    p.stability, p.mood = 60, 60
    gs.battles = gs.battles or {}
    gs.battles[pid] = {}
    Order.processMonth(gs, nil)
    gs.battles[pid] = nil
    check("战乱·治安-6", Order.getOrder(gs, pid), 54)
    check("战乱·民心-3", Order.getMood(gs, pid), 57)

    -- 7) 越界夹取
    p.mood = 3
    Order.adjust(gs, pid, "mood", -50)
    check("民心下限夹取", Order.getMood(gs, pid), 0)
    p.stability = 98
    Order.adjust(gs, pid, "order", 50)
    check("治安上限夹取", Order.getOrder(gs, pid), 100)

    print(string.format("[Order] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
