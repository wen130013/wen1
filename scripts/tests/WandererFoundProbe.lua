-- 侠客据地自立验证（2026-10-24，批 5A）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererFoundProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① canFoundAt：荒地拒绝、海洋拒绝、有主省拒绝、无主非荒地通过
--   ② canFoundWith：名声不足 / 盘缠不足 / 旅途中 / 有活时 各自拒绝
--   ③ found：成功后成国君、省归新国、侠客表移除、不标 _isRebel
--   ④ 失败路径不留脏数据
local GS = require("core.GameState")
local Found = require("systems/WandererFound")
local W = require("systems/WandererSystem")
local Context = require("core.PlayerContext")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Found] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Found] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    print("[Found] ===== 开始验证 =====")

    -- 找三类省：荒地 / 有主 / 无主非荒地
    local wastePid, ownedPid, freePid
    for pid, p in pairs(gs.provinces or {}) do
        if p.isWasteland and not wastePid then wastePid = pid end
        if not p.isWasteland and not p.isOcean and p.ownerId and not ownedPid then ownedPid = pid end
        if not p.isWasteland and not p.isOcean and not p.ownerId and not freePid then freePid = pid end
    end
    print(string.format("[Found] 荒地=%s 有主=%s 无主非荒地=%s",
        tostring(wastePid), tostring(ownedPid), tostring(freePid)))

    -- ① canFoundAt
    if wastePid then
        local ok, msg = Found.canFoundAt(gs, wastePid)
        check("荒地拒绝", ok and 1 or 0, 0)
        checkTrue("荒地给了原因", msg and msg:find("荒地") ~= nil, msg)
    end
    if ownedPid then
        local ok, msg = Found.canFoundAt(gs, ownedPid)
        check("有主省拒绝", ok and 1 or 0, 0)
    end
    check("不存在省拒绝", Found.canFoundAt(gs, 999999) and 1 or 0, 0)
    local oceanPid
    for pid, p in pairs(gs.provinces or {}) do
        if p.isOcean then oceanPid = pid break end
    end
    if oceanPid then
        check("海洋拒绝", Found.canFoundAt(gs, oceanPid) and 1 or 0, 0)
    end

    if not freePid then
        print("[Found] SKIP 无主非荒地（地图里没有）")
        print(string.format("[Found] 结果 PASS=%d FAIL=%d", pass, fail))
        engine:Exit()
        return
    end
    local okFree = Found.canFoundAt(gs, freePid)
    checkTrue("无主非荒地通过", okFree,
        "省" .. tostring(freePid) .. " " .. tostring(gs.provinces[freePid].name))

    -- ② canFoundWith
    local c = W.create(gs, { provinceId = freePid })
    c.prestige, c.personal.gold = 0, 0
    local okA, msgA = Found.canFoundWith(c)
    check("名声不足拒绝", okA and 1 or 0, 0)
    checkTrue("名声不足说明", msgA and msgA:find("名声") ~= nil, msgA)

    c.prestige = Found.MIN_PRESTIGE
    c.personal.gold = 0
    local okB, msgB = Found.canFoundWith(c)
    check("盘缠不足拒绝", okB and 1 or 0, 0)
    checkTrue("盘缠不足说明", msgB and msgB:find("盘缠") ~= nil, msgB)

    c.personal.gold = Found.MIN_GOLD
    c.personal.travel = { legs = {}, nextIdx = 1 }
    check("旅途中拒绝", Found.canFoundWith(c) and 1 or 0, 0)
    c.personal.travel = nil

    c.personal.wanderJob = { kind = "escort", months = 3, progress = 0, wage = 2 }
    check("有活时拒绝", Found.canFoundWith(c) and 1 or 0, 0)
    c.personal.wanderJob = nil

    checkTrue("条件齐备通过", Found.canFoundWith(c))

    -- ③ found
    local fidBefore = 0
    for _ in pairs(gs.factions) do fidBefore = fidBefore + 1 end
    local nBefore = #W.list(gs)
    local okFound, msgFound = Found.found(gs, c)
    checkTrue("立国成功", okFound, msgFound)

    checkTrue("势力数 +1", (function()
        local n = 0
        for _ in pairs(gs.factions) do n = n + 1 end
        return n == fidBefore + 1
    end)())

    ---@type number
    local newFid = c.factionId
    checkTrue("侠客有了 factionId", newFid ~= nil, "fid=" .. tostring(newFid))
    check("侠客表少一人", #W.list(gs), nBefore - 1)
    check("不再是侠客", c.isWanderer, nil)
    checkTrue("成为国君", c.isRuler == true)
    check("新国 leaderId 指向本人", gs.factions[newFid].leaderId, c.id)
    check("省归新国", gs.provinces[freePid].ownerId, newFid)
    check("不标 _isRebel", gs.factions[newFid]._isRebel, nil)
    check("名声清零", c.prestige, 0)
    check("盘缠花光", math.floor(c.personal.gold or 0), 0)
    checkTrue("Context.find 能找到（已转正式人物）", Context.find(gs, c.id) == c)

    -- ④ 失败不留脏数据
    local c2 = W.create(gs, { provinceId = freePid })
    c2.prestige, c2.personal.gold = 0, 0
    local nFactions2 = 0
    for _ in pairs(gs.factions) do nFactions2 = nFactions2 + 1 end
    local okFail = Found.found(gs, c2)
    check("条件不足立国失败", okFail and 1 or 0, 0)
    checkTrue("失败后没多出势力", (function()
        local n = 0
        for _ in pairs(gs.factions) do n = n + 1 end
        return n == nFactions2
    end)())
    checkTrue("失败后侠客还在侠客表", W.get(gs, c2.id) == c2)

    print(string.format("[Found] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
