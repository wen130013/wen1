-- 侠客游历验证（2026-10-24，批 2 · 功能 A）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererTravelProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① findRoute：相邻省 1 跳；不可达返回 nil；同省返回空表
--   ② daysForHop：地形越差越慢
--   ③ startTravel：盘缠不足拒绝、海洋拒绝、同省拒绝
--   ④ tick：逐跳推进、扣盘缠、到时到达
--   ⑤ 盘缠耗尽会中断
--   ⑥ cancel 中止
local GS = require("core.GameState")
local Travel = require("systems/WandererTravel")
local W = require("systems/WandererSystem")
local Context = require("core.PlayerContext")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Travel] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Travel] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    print("[Travel] ===== 开始验证 =====")

    -- 找一个有邻居的陆地省
    local startPid, neighbourPid
    for pid, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland and p.neighbors and #p.neighbors > 0 then
            for _, nid in ipairs(p.neighbors) do
                local np = gs.provinces[nid]
                if np and not np.isOcean then
                    startPid, neighbourPid = pid, nid
                    break
                end
            end
        end
        if startPid then break end
    end
    if not startPid then
        print("[Travel] SKIP 找不到合适的省")
        engine:Exit()
        return
    end
    print(string.format("[Travel] 起点=%s(%s) 邻省=%s", tostring(startPid),
        tostring(gs.provinces[startPid].name), tostring(neighbourPid)))

    -- ① findRoute
    local route1 = Travel.findRoute(gs, startPid, neighbourPid)
    check("相邻省路线长度", route1 and #route1 or -1, 1)
    check("路线终点正确", route1 and route1[#route1] or -1, neighbourPid)

    local route0 = Travel.findRoute(gs, startPid, startPid)
    check("同省返回空路线", route0 and #route0 or -1, 0)

    local routeBad = Travel.findRoute(gs, startPid, 999999)
    check("不存在目标返回 nil", routeBad, nil)

    -- ② 地形系数
    local plainDays, desertDays
    for pid, p in pairs(gs.provinces or {}) do
        local t = p.terrain
        if t == "平原" and not plainDays then plainDays = Travel.daysForHop(gs, pid) end
        if t == "沙漠" and not desertDays then desertDays = Travel.daysForHop(gs, pid) end
    end
    if plainDays and desertDays then
        checkTrue("沙漠比平原慢", desertDays > plainDays,
            string.format("平原=%d 沙漠=%d", plainDays, desertDays))
    else
        print("[Travel] SKIP 地形比较（数据里没找到平原/沙漠）")
    end

    -- ③ / ④ 用一个真实侠客走一趟
    local c = W.create(gs, { provinceId = startPid })
    Context.ensurePerson(gs, c)
    c.personal.provinceId = startPid

    -- 盘缠不足
    c.personal.gold = 0
    local okPoor, msgPoor = Travel.startTravel(gs, c, neighbourPid)
    check("盘缠不足拒绝", okPoor and 1 or 0, 0)
    checkTrue("拒绝时有原因", msgPoor and msgPoor:find("盘缠") ~= nil, msgPoor)

    -- 目标是自己
    c.personal.gold = 100
    local okSame = Travel.startTravel(gs, c, startPid)
    check("同省拒绝", okSame and 1 or 0, 0)

    -- 海洋拒绝
    local oceanPid = nil
    for pid, p in pairs(gs.provinces or {}) do
        if p.isOcean then oceanPid = pid break end
    end
    if oceanPid then
        local okOcean = Travel.startTravel(gs, c, oceanPid)
        check("海洋拒绝", okOcean and 1 or 0, 0)
    end

    -- 正常出发
    local goldBefore = c.personal.gold
    local okGo, msgGo = Travel.startTravel(gs, c, neighbourPid)
    checkTrue("正常启程成功", okGo, msgGo)
    checkTrue("启程后行程存在", c.personal.travel ~= nil)

    -- ④ 逐跳推进：把时钟推到到达日
    local t = c.personal.travel
    -- tick 用"出发后过了几天"比；把每跳的到达日设为 0 = 立即到达
    for _, leg in ipairs(t.legs) do leg.dayAfter = 0 end
    Travel.tick(gs, c)
    check("tick 后到达目标", c.personal.provinceId, neighbourPid)
    check("tick 后行程清空", c.personal.travel, nil)
    check("扣了盘缠", c.personal.gold, goldBefore - #t.legs * Travel.COST_PER_HOP)

    -- ⑤ 盘缠耗尽中断：造一个 2 跳以上的行程，钱只够第一跳
    local route2 = nil
    local twoHop = nil
    for _, nid in ipairs(gs.provinces[neighbourPid].neighbors or {}) do
        if nid ~= startPid then
            local np = gs.provinces[nid]
            if np and not np.isOcean then twoHop = nid break end
        end
    end
    if twoHop then
        c.personal.provinceId = startPid
        c.personal.gold = 100
        local ok2 = Travel.startTravel(gs, c, twoHop)
        if ok2 then
            local tt = c.personal.travel
            -- 钱降到只够 0 跳
            c.personal.gold = 0
            for _, leg in ipairs(tt.legs) do leg.dayAfter = 0 end
            Travel.tick(gs, c)
            check("钱尽中断行程", c.personal.travel, nil)
            checkTrue("钱尽后停在半路", c.personal.provinceId ~= twoHop or #tt.legs == 1,
                "停在 " .. tostring(c.personal.provinceId))
        else
            print("[Travel] SKIP 钱尽中断（2 跳路程启程失败）")
        end
    end

    -- ⑥ cancel
    c.personal.provinceId = startPid
    c.personal.gold = 100
    if Travel.startTravel(gs, c, neighbourPid) then
        check("cancel 成功", Travel.cancel(gs, c) and 1 or 0, 1)
        check("cancel 后行程清空", c.personal.travel, nil)
    end

    print(string.format("[Travel] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
