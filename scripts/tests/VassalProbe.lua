-- 附庸（封国）验证（2026-10-24）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/VassalProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① vassalsOf 只返回直接附庸（排除自己、排除已灭国）
--   ② breakVassal：解除后 vassalOf 清空、关系压到 -35、进入 60 月冷却
--   ③ breakVassal 拒绝"不是我的附庸"
--   ④ tributeOf 与 EconomySystem 的 10% 口径一致
--   ⑤ 解除后可以宣战（附庸期间不行）
local GS = require("core.GameState")
local VassalPanel = require("ui/panels.VassalPanel")
local Diplomacy = require("systems/DiplomacySystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Vassal] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Vassal] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    print("[Vassal] ===== 开始验证 =====")

    -- ------------------------------------------------------------------
    -- ① vassalsOf
    -- ------------------------------------------------------------------
    do
        local list = VassalPanel.vassalsOf(gs, gs.playerFactionId)
        local allDirect, noSelf = true, true
        for _, v in ipairs(list) do
            if v.vassalOf ~= gs.playerFactionId then allDirect = false end
            if v.id == gs.playerFactionId then noSelf = false end
        end
        checkTrue("附庸都是直接附庸", allDirect)
        checkTrue("不含自己", noSelf)
        print(string.format("[Vassal] 开局附庸数=%d", #list))
    end

    -- ------------------------------------------------------------------
    -- ② / ③ / ④ 手工造一个附庸试解除
    -- ------------------------------------------------------------------
    do
        ---@type number
        local suzerainId = gs.playerFactionId
        -- 找一个其他存活势力当附庸
        local target = nil
        for fid, f in pairs(gs.factions) do
            if fid ~= suzerainId and f.alive ~= false then target = f break end
        end
        if not target then
            print("[Vassal] SKIP 无其他势力可作附庸")
        else
            -- 造关系行（防止 nil）
            gs.relations = gs.relations or {}
            gs.relations[target.id] = gs.relations[target.id] or {}
            gs.relations[target.id][suzerainId] = { value = 0, atWar = false, peaceCooldown = 0 }
            gs.relations[suzerainId] = gs.relations[suzerainId] or {}
            gs.relations[suzerainId][target.id] = { value = 0, atWar = false, peaceCooldown = 0 }

            -- 设成附庸
            target.vassalOf = suzerainId
            target.gold, target.food = 1000, 500

            -- ④ 进贡口径
            local tg, tf = VassalPanel.tributeOf(target)
            check("进贡金 = 10%", tg, 100)
            check("进贡粮 = 10%", tf, 50)

            -- 附庸期间不能宣战
            local f1 = gs.factions[suzerainId]
            f1.gold, f1.food = 10000, 10000
            local canWar = Diplomacy.canDeclareWar(gs, suzerainId, target.id)
            check("附庸期间不可宣战", canWar and 1 or 0, 0)

            -- ③ 拒绝解除非附庸：拿第三个势力试
            local other = nil
            for fid, f in pairs(gs.factions) do
                if fid ~= suzerainId and fid ~= target.id and f.alive ~= false then other = f break end
            end
            if other then
                local okBad = VassalPanel.breakVassal(gs, other.id, suzerainId)
                check("拒绝解除非附庸", okBad and 1 or 0, 0)
            end

            -- ② 正常解除
            local okBreak, msg = VassalPanel.breakVassal(gs, target.id, suzerainId)
            checkTrue("解除成功", okBreak, msg)
            check("解除后 vassalOf 清空", target.vassalOf, nil)

            local rel = gs.relations[target.id][suzerainId]
            check("解除后关系 = -35", rel.value, -35)
            checkTrue("解除后进入冷却", (rel.peaceCooldown or 0) >= 60,
                "cooldown=" .. tostring(rel.peaceCooldown))

            -- ⑤ 解除后是否可宣战（冷却期内仍不可；这是对的行为，验证冷却生效）
            local canWarAfter = Diplomacy.canDeclareWar(gs, suzerainId, target.id)
            check("解除后冷却期内仍不可宣战", canWarAfter and 1 or 0, 0)

            -- 清掉冷却再试 → 应可宣战
            rel.peaceCooldown = 0
            gs.relations[suzerainId][target.id].peaceCooldown = 0
            local canWarFree = Diplomacy.canDeclareWar(gs, suzerainId, target.id)
            check("冷却结束后可宣战", canWarFree and 1 or 0, 1)

            -- 复原，避免影响后续
            target.vassalOf = nil
        end
    end

    -- ------------------------------------------------------------------
    -- ⑥ 边界：不存在的势力
    -- ------------------------------------------------------------------
    do
        local okNone = VassalPanel.breakVassal(gs, 999999, 888888)
        check("不存在势力返回失败", okNone and 1 or 0, 0)
        check("空势力附庸列表", #VassalPanel.vassalsOf(gs, 999999), 0)
    end

    print(string.format("[Vassal] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
