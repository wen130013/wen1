-- M07-B 专项：溃退逐省可见（不再一条直线、不再退几跳都固定 4 天）。
--
-- 改动前：MilitarySystem.retreat 只发一条 from→best 军令，无 routePath，
--   totalHours 固定 ROUT_RETREAT_HOURS(96=4天) → 退 1 跳和退 3 跳一样快、地图画直线。
-- 改动后：BFS 记 prev 还原逐省路径，写进 routePath，由 updateArmies 逐段续接。
--
-- 本用例守住：
--   ① 退 1 跳：路径长度 1、routePath 只有终点
--   ② 退 3 跳：routePath 含 3 个中间/终点省，且逐段真的推进（中途站不停留、不并兵）
--   ③ 越远的溃退花的时间越多（逐段累加，不是固定 4 天）
--   ④ 中途站只续路，不并兵、不改变兵力
--   ⑤ 走到己方省才并兵（兵力守恒）
--   ⑥ 无路可退仍返回 false（不伪造撤退）
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")

local MIL = Config.Military

-- 造一条直线走廊：1 - 2 - 3 - 4 - 5（1 是战败省，5 是己方省）
--   2/3/4 是敌国（已交战，可穿过），5 是己方
local function corridor(hops)
    -- hops = 从 1 到己方省要经过几跳
    local gs = { playerFactionId = 1, factions = {
        [1] = { id = 1, name = "甲", provinces = { 1 }, capitalId = 1, armySize = 1000,
            mainUnitId = "light_inf", policies = {}, characters = {} },
        [2] = { id = 2, name = "乙", provinces = {}, capitalId = 99, armySize = 0,
            mainUnitId = "light_inf", policies = {}, characters = {} },
    }, provinces = {}, armies = {}, battles = {}, wars = {},
        relations = { [1] = { [2] = { atWar = true } }, [2] = { [1] = { atWar = true } } } }

    local n = hops + 1        -- 1 是起点，末位是己方省
    for i = 1, n do
        gs.provinces[i] = { id = i, ownerId = (i == n) and 1 or 2,
            garrison = 0, morale = 100, neighbors = {} }
    end
    for i = 1, n do
        if i > 1 then table.insert(gs.provinces[i].neighbors, i - 1) end
        if i < n then table.insert(gs.provinces[i].neighbors, i + 1) end
    end
    gs.provinces[n].garrison = 500
    return gs, n
end

local function run()
    -- ① 退 1 跳
    do
        local gs, dest = corridor(1)
        local ok, best = Military.retreat(gs, 1, 100, 1, 50, { light_inf = 1 })
        assert(ok and best == dest, "1 跳溃退未找到己方省")
        assert(#gs.armies == 1, "未生成溃退军令")
        local a = gs.armies[1]
        assert(a.to == dest, "第一跳终点不是己方省")
        assert(a.routePath and #a.routePath == 1 and a.routePath[1] == dest,
            "1 跳溃退的 routePath 不正确")
        print("[RetreatPath] PASS 退 1 跳：直达己方省，routePath 长度为 1")
    end

    -- ②③④⑤ 退 3 跳：逐段推进、越远越慢、中途不并兵
    do
        local gs, dest = corridor(3)   -- 1 → 2 → 3 → 4（4 是己方）
        local ok = Military.retreat(gs, 1, 100, 1, 50, { light_inf = 1 })
        assert(ok, "3 跳溃退未成功")
        local a = gs.armies[1]
        assert(a.routePath and #a.routePath == 3,
            string.format("3 跳溃退的 routePath 长度应为 3，实际 %s", tostring(a.routePath and #a.routePath)))
        assert(a.routePath[1] == 2 and a.routePath[2] == 3 and a.routePath[3] == 4,
            "3 跳溃退路径不是 2→3→4")
        assert(a.to == 2, "第一跳应为 2")
        assert(gs.provinces[dest].garrison == 500, "溃退出发前己方省驻军被改动")

        -- 逐段推进：每段走满 ROUT_RETREAT_HOURS 后应切到下一跳，且中途站不并兵
        local segHours = MIL.ROUT_RETREAT_HOURS or 96
        -- 第 1 段
        Military.updateArmies(gs, segHours, 10)
        assert(#gs.armies == 1, "溃退军令在第 1 站后消失了")
        local a2 = gs.armies[1]
        assert(a2.to == 3 and a2.routePath and #a2.routePath == 2,
            string.format("第 1 站后未续到第 2 跳（to=%s, routePath=%s）",
                tostring(a2.to), tostring(a2.routePath and #a2.routePath)))
        assert(a2.size == 100, "中途站改变了溃退兵力")
        assert(gs.provinces[2].garrison == 0, "中途敌省被误并兵")
        print("[RetreatPath] PASS 退 3 跳：第 1 站后逐段续接，中途站不并兵")

        -- 第 2 段
        Military.updateArmies(gs, segHours, 10)
        local a3 = gs.armies[1]
        assert(a3 and a3.to == dest, "第 2 站后未续到终点")
        assert(gs.provinces[3].garrison == 0, "第二个中途敌省被误并兵")

        -- 第 3 段：到达己方省 → 并兵、军令消失
        Military.updateArmies(gs, segHours, 10)
        assert(#gs.armies == 0, "到达己方省后溃退军令未消失")
        assert(gs.provinces[dest].garrison == 600, "溃兵未并入己方省驻军（500+100）")
        print("[RetreatPath] PASS 走到己方省才并兵（500+100=600），兵力守恒")
    end

    -- ③ 越远越慢：比较 1 跳与 3 跳的到达所需总时间
    do
        local function daysToArrive(hops)
            local gs, dest = corridor(hops)
            Military.retreat(gs, 1, 100, 1, 50, { light_inf = 1 })
            local segHours = MIL.ROUT_RETREAT_HOURS or 96
            local elapsed, guard = 0, 0
            while #gs.armies > 0 and guard < 100 do
                Military.updateArmies(gs, segHours, 10)
                elapsed = elapsed + segHours
                guard = guard + 1
            end
            return elapsed
        end
        local t1 = daysToArrive(1)
        local t3 = daysToArrive(3)
        assert(t3 > t1,
            string.format("退 3 跳（%d 小时）不比退 1 跳（%d 小时）慢，逐段未生效", t3, t1))
        print(string.format("[RetreatPath] PASS 越远越慢：1 跳 %d 小时 < 3 跳 %d 小时", t1, t3))
    end

    -- ⑥ 无路可退 → false
    do
        local gs = { factions = { [1] = { id = 1, name = "甲", provinces = { 1 } } },
            provinces = { [1] = { id = 1, ownerId = 1, garrison = 100, morale = 100, neighbors = { 2 } },
                [2] = { id = 2, ownerId = 2, garrison = 0, morale = 100, neighbors = { 1 } } },
            armies = {}, battles = {},
            relations = { [1] = { [2] = { atWar = true } }, [2] = { [1] = { atWar = true } } } }
        local ok = Military.retreat(gs, 1, 100, 1, 50, { light_inf = 1 })
        assert(ok == false, "四周无己方省却返回了撤退成功")
        print("[RetreatPath] PASS 无路可退返回 false（不伪造撤退）")
    end

    -- ⑦ M07-C：停止行军时两头都落不了脚 → 逐省撤回（不再瞬间并兵）
    --   走廊：1(己方,有兵) - 2(敌) - 3(敌) - 4(己方,安全)
    --   让一支军队走在 2→3 的途中，目标 3 也落不了脚（敌省）→ 停止应转成逐省撤回。
    do
        local gs = corridor(3)   -- 1 - 2 - 3 - 4，4 是己方
        gs.provinces[1].garrison = 100
        -- 造一支已到达敌省 2 的军队（模拟"目标失效后要撤回"）
        gs.armies[1] = { factionId = 1, from = 1, to = 2, size = 100, morale = 80,
            unitMix = { light_inf = 1 }, progress = 999, totalHours = 96, realElapsed = 999 }
        local before = gs.provinces[4].garrison
        local ok, destId, withdrawing = Military.stopArmy(gs, gs.armies[1])
        assert(ok, "停止行军未成功")
        assert(withdrawing == true, "两头落不了脚时未转成撤回行军（仍瞬间并兵）")
        assert(#gs.armies == 1, "撤回行军未保留军令（被瞬间并兵删掉了）")
        assert(gs.provinces[4].garrison == before, "撤回尚未到达，安全省驻军已被提前改动")
        local a = gs.armies[1]
        assert(a.withdrawing and a.retreating and a.routePath and #a.routePath == 2,
            "撤回军令字段不正确（应逐省路径 2→3→4 的后两跳或直达）")
        print(string.format("[RetreatPath] PASS 停止时两头落不了脚 → 逐省撤回（目标 %s，未瞬间并兵）",
            tostring(destId)))

        -- 走完撤回路径 → 兵并入安全省
        local segHours = MIL.ROUT_RETREAT_HOURS or 96
        local guard = 0
        while #gs.armies > 0 and guard < 20 do
            Military.updateArmies(gs, segHours, 10)
            guard = guard + 1
        end
        assert(#gs.armies == 0, "撤回走完未归营")
        assert(gs.provinces[4].garrison == before + 100, "撤回兵力未并入安全省")
        print("[RetreatPath] PASS 撤回走完归营，兵力守恒")
    end

    print("[RetreatPath] ALL PASS")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[RetreatPath] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[RetreatPath] FAIL " .. tostring(err))
    end
    engine:Exit()
end
