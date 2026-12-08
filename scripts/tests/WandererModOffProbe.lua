-- ============================================================================
-- WandererModOffProbe.lua — 关掉「人物与官制」后侠客模块的空代理验证（2026-11-15）
--
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererModOffProbe.lua \
--         -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖 8 个侠客模块在 people 关闭后：
--   ① isEnabled() == false
--   ② 查询返回中性值（不 nil、不崩）
--   ③ 动作明确失败（false + 中文原因）
--   ④ main.lua 的日程码（Travel.tick / Host 等）照常可调
-- ============================================================================
local Features = require("core.Features")
local GS = require("core.GameState")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[ModOff] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[ModOff] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleProbe()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    print("[ModOff] ===== 开始验证 =====")

    -- 先确认 people 确实是关闭状态
    local peopleOn = Features.on("people")
    check("people 模块已关闭", peopleOn, false)
    if peopleOn then
        print("[ModOff] ⚠️ 人物模块仍启用，请先 setEnabled('100007', false) 再跑")
    end

    local gs = GS
    local fake = { id = 1, name = "测试侠客", isWanderer = true, alive = true,
        personal = { provinceId = 1, gold = 100 } }

    -- ------------------------------------------------------------------
    -- ① WandererSystem
    -- ------------------------------------------------------------------
    do
        local W = require("systems.WandererSystem")
        check("WandererSystem.isEnabled", W.isEnabled(), false)
        checkTrue("WandererSystem.list 空表", type(W.list(gs)) == "table" and #W.list(gs) == 0)
        check("WandererSystem.get", W.get(gs, 1), nil)
    end

    -- ------------------------------------------------------------------
    -- ② WandererHost
    -- ------------------------------------------------------------------
    do
        local H = require("systems.WandererHost")
        check("Host.isEnabled", H.isEnabled(), false)
        check("Host.totalOf", H.totalOf(fake), 0)
        check("Host.upkeepOf", H.upkeepOf(fake), 0)
        checkTrue("Host.detailOf 空表", type(H.detailOf(fake)) == "table")
    end

    -- ------------------------------------------------------------------
    -- ③ WandererTravel
    -- ------------------------------------------------------------------
    do
        local T = require("systems.WandererTravel")
        check("Travel.isEnabled", T.isEnabled(), false)
        check("Travel.daysForHop", T.daysForHop(gs, 1), 1)
        check("Travel.findRoute", T.findRoute(gs, 1, 2, 8), nil)
        check("Travel.progressText", T.progressText(fake), nil)
        local ok, msg = T.startTravel(gs, fake, 2)
        check("Travel.startTravel 拒绝", ok, false)
        checkTrue("Travel.startTravel 有中文原因", type(msg) == "string" and #msg > 0, msg)
        check("Travel.tick 返回 false", T.tick(gs, fake), false)
        check("Travel.cancel 返回 false", T.cancel(gs, fake), false)
        -- main.lua 日程里会无条件调 tick，这里模拟一遍确认不崩
        local ran = pcall(function() T.tick(gs, fake) end)
        checkTrue("日程调用 tick 不崩", ran)
    end

    -- ------------------------------------------------------------------
    -- ④ WandererWork
    -- ------------------------------------------------------------------
    do
        local K = require("systems.WandererWork")
        check("Work.isEnabled", K.isEnabled(), false)
        checkTrue("Work.jobs 类型正常", K.JOBS == nil or type(K.JOBS) == "table")
    end

    -- ------------------------------------------------------------------
    -- ⑤ WandererTrade
    -- ------------------------------------------------------------------
    do
        local Tr = require("systems.WandererTrade")
        check("Trade.isEnabled", Tr.isEnabled(), false)
        check("Trade.buyPrice", Tr.buyPrice(gs, 1, "food"), nil)
        check("Trade.sellPrice", Tr.sellPrice(gs, 1, "food"), nil)
        check("Trade.marketPrice", Tr.marketPrice(gs, 1, "food"), nil)
        check("Trade.holding", Tr.holding(fake, "food"), 0)
        check("Trade.loadOf", Tr.loadOf(fake), 0)
        check("Trade.capacityOf", Tr.capacityOf(fake), 20)
        checkTrue("Trade.localMarket 空表",
            type(Tr.localMarket(gs, fake)) == "table" and #Tr.localMarket(gs, fake) == 0)
        local ok, msg = Tr.buy(gs, fake, "food", 1)
        check("Trade.buy 拒绝", ok, false)
        checkTrue("Trade.buy 有中文原因", type(msg) == "string" and #msg > 0, msg)
        local ok2, msg2 = Tr.sell(gs, fake, "food", 1)
        check("Trade.sell 拒绝", ok2, false)
        checkTrue("Trade.sell 有中文原因", type(msg2) == "string" and #msg2 > 0, msg2)
        Tr.addLoot(fake, "food", 5, 1)      -- 不崩即可
        checkTrue("Trade.addLoot 不崩", true)
    end

    -- ------------------------------------------------------------------
    -- ⑥ WandererService
    -- ------------------------------------------------------------------
    do
        local S = require("systems.WandererService")
        check("Service.isEnabled", S.isEnabled(), false)
        check("Service.vacanciesOf", S.vacanciesOf(gs, 1), 0)
        check("Service.prestigeNeeded", S.prestigeNeeded(gs, 1), math.huge)
        checkTrue("Service.availableFactions 空表",
            type(S.availableFactions(gs, fake)) == "table"
            and #S.availableFactions(gs, fake) == 0)
        check("Service.getPrestige", S.getPrestige(fake), 0)
        S.addPrestige(fake, 10)             -- 不崩即可
        check("Service.addPrestige 不改值", S.getPrestige(fake), 0)
        local ok, msg = S.join(gs, fake, 1)
        check("Service.join 拒绝", ok, false)
        checkTrue("Service.join 有中文原因", type(msg) == "string" and #msg > 0, msg)
    end

    -- ------------------------------------------------------------------
    -- ⑦ WandererRaid
    -- ------------------------------------------------------------------
    do
        local R = require("systems.WandererRaid")
        check("Raid.isEnabled", R.isEnabled(), false)
        check("Raid.isWanted", R.isWanted(nil, 1), false)
        check("Raid.winChance", R.winChance(100, 100), 0)
        check("Raid.roll", R.roll(), 0)
        check("Raid.garrisonOf", R.garrisonOf(gs, nil), 0)
        local rs = R.resolve(100, 100, 10, 10, 0.5, 0.5)
        checkTrue("Raid.resolve 结构完整",
            type(rs) == "table" and rs.won == false and rs.chance == 0
            and rs.attLoss == 0 and rs.attRemaining == 0)
        local pv = R.preview(gs, fake, 1)
        checkTrue("Raid.preview 结构完整",
            type(pv) == "table" and pv.canRaid == false and #tostring(pv.reason) > 0)
        local ok, msg = R.raid(gs, fake, 1)
        check("Raid.raid 拒绝", ok, false)
        checkTrue("Raid.raid 有中文原因", type(msg) == "string" and #msg > 0, msg)
    end

    -- ------------------------------------------------------------------
    -- ⑧ WandererFound
    -- ------------------------------------------------------------------
    do
        local F = require("systems.WandererFound")
        check("Found.isEnabled", F.isEnabled(), false)
        local ok1, msg1 = F.canFoundAt(gs, 1)
        check("Found.canFoundAt 拒绝", ok1, false)
        checkTrue("Found.canFoundAt 有中文原因", type(msg1) == "string" and #msg1 > 0, msg1)
        local ok2 = F.found(gs, fake, 1)
        check("Found.found 拒绝", ok2, false)
    end

    -- ------------------------------------------------------------------
    -- ⑨ 反向对照：其余模块（本体验证）仍然可用
    -- ------------------------------------------------------------------
    do
        local Provinces = require("data.Provinces")
        checkTrue("本体省份数据模块仍在",
            type(Provinces) == "table" and type(Provinces.reload) == "function")
        local Core = require("systems.CoreSystem")
        checkTrue("本体 CoreSystem 仍在", Core ~= nil)
    end

    print(string.format("[ModOff] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleProbe")
end
