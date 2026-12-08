-- 侠客倒卖验证（2026-10-24，批 5B）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoxRuntime tests/WandererTradeProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① 价格：产出高的省便宜，产出低的省贵
--   ② 本地卖出价 < 买入价（本地卖必亏，逼你去别处）
--   ③ buy：钱不够拒绝、超载重拒绝、成功扣钱加货
--   ④ sell：没货拒绝、成功加钱减货、盈亏计算正确
--   ⑤ 异地倒卖赚钱（核心验证）
local GS = require("core.GameState")
local Trade = require("systems/WandererTrade")
local W = require("systems/WandererSystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Trade] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Trade] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    print("[Trade] ===== 开始验证 =====")

    -- 找产出最高和最低的陆地省（用 baseFood）
    local hiPid, hiVal, loPid, loVal
    for pid, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland then
            local v = p.baseFood or 0
            if not hiVal or v > hiVal then hiPid, hiVal = pid, v end
            if not loVal or v < loVal then loPid, loVal = pid, v end
        end
    end
    if not hiPid or not loPid then print("[Trade] SKIP 找不到省") engine:Exit() return end
    print(string.format("[Trade] 高产省=%s(%.1f) 低产省=%s(%.1f)",
        tostring(hiPid), hiVal, tostring(loPid), loVal))

    -- ① 价格：高产便宜、低产贵
    local pHi = Trade.buyPrice(gs, hiPid, "food")
    local pLo = Trade.buyPrice(gs, loPid, "food")
    checkTrue("高产省更便宜", pHi < pLo,
        string.format("高产 %s=%.2f 低产 %s=%.2f", tostring(hiPid), pHi, tostring(loPid), pLo))
    checkTrue("价格为正", pHi > 0 and pLo > 0)

    -- ② 本地卖出价 = 买价 × 0.6（本地卖必亏）
    local sellHere = Trade.sellPrice(gs, hiPid, "food")
    checkTrue("本地卖出价低于买入价", sellHere < pHi,
        string.format("买 %.2f 卖 %.2f", pHi, sellHere))
    checkTrue("本地回收约六成", math.abs(sellHere / pHi - 0.6) < 0.01)

    -- ③ buy
    local c = W.create(gs, { provinceId = hiPid })
    c.personal.provinceId = hiPid
    c.personal.gold = 0
    local okPoor, msgPoor = Trade.buy(gs, c, "food", 10)
    check("钱不够拒绝", okPoor and 1 or 0, 0)
    checkTrue("拒绝说明盘缠", msgPoor and msgPoor:find("盘缠") ~= nil, msgPoor)

    c.personal.gold = 1000
    local cap = Trade.capacityOf(c)
    checkTrue("载重有保底", cap >= 20, "cap=" .. cap)
    local okOver, msgOver = Trade.buy(gs, c, "food", cap + 100)
    check("超载重拒绝", okOver and 1 or 0, 0)
    checkTrue("拒绝说明载重", msgOver and msgOver:find("带不了") ~= nil, msgOver)

    local goldBefore = c.personal.gold
    local okBuy, msgBuy = Trade.buy(gs, c, "food", 10)
    checkTrue("买入成功", okBuy, msgBuy)
    checkTrue("扣了钱", c.personal.gold < goldBefore,
        string.format("%.2f → %.2f", goldBefore, c.personal.gold))
    check("持有 10 件", Trade.holding(c, "food"), 10)
    check("载重 10", Trade.loadOf(c), 10)

    -- ④ sell：本地卖必亏
    local goldAfterBuy = c.personal.gold
    local okSell, msgSell, profit = Trade.sell(gs, c, "food", 10)
    checkTrue("本地卖出成功", okSell, msgSell)
    check("卖完后不再持有", Trade.holding(c, "food"), 0)
    checkTrue("本地卖出亏损", profit ~= nil and profit < 0,
        "profit=" .. tostring(profit))

    -- 没货卖
    local okNo = Trade.sell(gs, c, "food", 5)
    check("没货拒绝", okNo and 1 or 0, 0)

    -- ⑤ 异地倒卖赚钱（核心）
    c.personal.provinceId = hiPid
    c.personal.gold = 1000
    c.personal.goods, c.personal.goodsCost = nil, nil
    local okB = Trade.buy(gs, c, "food", 10)
    if okB then
        c.personal.provinceId = loPid          -- 运到贵的省
        local goldBeforeSell = c.personal.gold
        local okS2, _, p2 = Trade.sell(gs, c, "food", 10)
        checkTrue("异地卖出成功", okS2)
        checkTrue("异地倒卖赚钱", p2 ~= nil and p2 > 0,
            "profit=" .. tostring(p2))
        checkTrue("钱比卖前多", c.personal.gold > goldBeforeSell,
            string.format("%.2f → %.2f", goldBeforeSell, c.personal.gold))
    else
        print("[Trade] SKIP 异地倒卖（买入失败）")
    end

    -- 边界
    check("非侠客拒绝买入", Trade.buy(gs, { isWanderer = nil, personal = {} }, "food", 1) and 1 or 0, 0)
    check("不存在的货拒绝", Trade.buy(gs, c, "nope", 1) and 1 or 0, 0)
    check("负数数量拒绝", Trade.buy(gs, c, "food", -5) and 1 or 0, 0)
    check("海洋价格 nil", Trade.buyPrice(gs, (function()
        for pid, p in pairs(gs.provinces) do if p.isOcean then return pid end end
        return 0
    end)(), "food"), nil)

    print(string.format("[Trade] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
