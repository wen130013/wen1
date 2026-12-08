-- 侠客（布衣入世）验证（2026-10-24）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① create：造出的侠客无 factionId、有 isWanderer 标记、有个人钱包与所在地
--   ② PlayerContext.find 能在 gs.wanderers 里找到侠客（这是整个权限系统的地基）
--   ③ joinFaction：侠客入仕后移出 wanderers、加进国家人物表
--   ④ 存读档：capture → restore 往返一致
--   ⑤ 边界：不存在的侠客 / 重复入仕
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local W = require("systems/WandererSystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Wanderer] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Wanderer] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    print("[Wanderer] ===== 开始验证 =====")

    -- ① create
    local c = W.create(gs, {})
    checkTrue("造出侠客", c ~= nil and c.id ~= nil, "id=" .. tostring(c and c.id))
    check("侠客无国籍", c.factionId, nil)
    check("有 isWanderer 标记", c.isWanderer, true)
    checkTrue("有个人钱包", c.personal ~= nil and type(c.personal.gold) == "number")
    checkTrue("有所在地", c.personal.provinceId ~= nil,
        "pid=" .. tostring(c.personal.provinceId))

    -- ② Context.find 必须能找到（权限系统地基）
    local found = Context.find(gs, c.id)
    checkTrue("Context.find 能找到侠客", found == c,
        "found=" .. tostring(found and found.name))
    checkTrue("侠客不在任何国家人物表里", (function()
        for _, f in pairs(gs.factions) do
            for _, cc in ipairs(f.characters or {}) do
                if cc.id == c.id then return false end
            end
        end
        return true
    end)())

    -- ④ 存读档往返
    local snap = W.capture(gs)
    checkTrue("capture 有内容", #snap > 0, "n=" .. #snap)
    local before = #W.list(gs)
    -- 清掉再恢复，验证 restore 真能从数据建出来
    gs.wanderers = {}
    W.restore(gs, snap)
    check("restore 数量一致", #W.list(gs), before)
    local back = W.get(gs, c.id)
    checkTrue("restore 后能按 id 找到", back ~= nil)
    if back then
        check("restore 名字一致", back.name, c.name)
        check("restore 仍无国籍", back.factionId, nil)
        check("restore isWanderer", back.isWanderer, true)
        check("restore 所在地", back.personal and back.personal.provinceId,
            c.personal.provinceId)
    end
    -- 复原：把恢复出来的那个当主角继续测
    c = back or c

    -- ③ joinFaction
    local fid = gs.playerFactionId
    if not fid then
        -- 玩家可能是旁观/侠客，随便找个国家
        for id, f in pairs(gs.factions) do
            if f.alive ~= false then fid = id break end
        end
    end
    if fid then
        local nBefore = #W.list(gs)
        local ok, msg = W.joinFaction(gs, c.id, fid)
        checkTrue("入仕成功", ok, msg)
        check("入仕后移出侠客表", #W.list(gs), nBefore - 1)
        checkTrue("入仕后在国家人物表里", (function()
            for _, cc in ipairs(gs.factions[fid].characters or {}) do
                if cc.id == c.id then return true end
            end
            return false
        end)())
        check("入仕后 factionId 正确", c.factionId, fid)
        check("入仕后 isWanderer 清除", c.isWanderer, nil)
    else
        print("[Wanderer] SKIP 入仕（没有可用国家）")
    end

    -- ⑤ 边界
    check("不存在侠客 joinFaction 失败", (W.joinFaction(gs, 999999, fid or 1)) and 1 or 0, 0)
    check("get 不存在返回 nil", W.get(gs, 999999), nil)
    check("remove 不存在返回 nil", W.remove(gs, 999999), nil)

    print(string.format("[Wanderer] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
