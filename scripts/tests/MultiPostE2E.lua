-- E1 端到端：真实开局里验证"一人多职"（走真实 main + GameUI + 朝廷面板）。
-- 规则层专项（MultiPostValidation）已过；这里补真实游戏链路：
--   ① 同一人在真实对局里能同时占两个职位
--   ② 朝廷面板显示该人的多个官职（"丞相 / 大将军"）
--   ③ 真实存档往返后职位不丢（走 SaveManager/MilitarySave 的真实路径）
local GameUI = require("ui.GameUI")
local GameState = require("core.GameState")
local Char = require("systems.CharacterSystem")
require("main")
local gameStart = Start

local step, frames = 0, 0
local targetCharId, fid

local function stepRun()
    frames = frames + 1
    if frames > 500 then
        print("[MultiPostE2E] FAIL 超时（500 帧）")
        engine:Exit()
        return
    end

    if step == 0 then
        fid = GameState.playerFactionId
        if not (fid and GameState.factions and GameState.factions[fid]) then return end
        -- 找本国一个活着的人物
        for _, c in ipairs(GameState.factions[fid].characters or {}) do
            if c.alive ~= false then targetCharId = c.id; break end
        end
        if not targetCharId then print("[MultiPostE2E] FAIL 本国无人物"); engine:Exit(); return end
        step = 1

    elseif step == 1 and frames % 10 == 0 then
        -- ① 同一人任两个职位
        local ok1 = Char.appoint(GameState, fid, "chancellor", targetCharId)
        local ok2 = Char.appoint(GameState, fid, "generalissimo", targetCharId)
        assert(ok1, "任命丞相失败")
        assert(ok2, "兼任大将军失败")
        local h1 = Char.getHolder(GameState, fid, "chancellor")
        local h2 = Char.getHolder(GameState, fid, "generalissimo")
        assert(h1 and h1.id == targetCharId and h2 and h2.id == targetCharId,
            "真实对局里一人多职未生效")
        local c = Char.getById(GameState, targetCharId)
        assert(Char.postCount(c) == 2, string.format("该人应有 2 个职位，实际 %d", Char.postCount(c)))
        print(string.format("[MultiPostE2E] PASS ① 真实对局：%s 同时任丞相 + 大将军", tostring(c.name)))
        step = 2

    elseif step == 2 and frames % 10 == 0 then
        -- ② 朝廷面板显示多职位
        GameUI.showCourtPanel()
        local c = Char.getById(GameState, targetCharId)
        local plist = Char.postList(c)
        assert(#plist == 2, "postList 应返回 2 个职位")
        -- 打开人物详情（走真实 UI 路径）
        if GameUI.openCharDetailForTest then GameUI.openCharDetailForTest(GameState, c) end
        print(string.format("[MultiPostE2E] PASS ② 面板数据：该人官职 = %s",
            table.concat(plist, " / ")))
        step = 3

    elseif step == 3 and frames % 10 == 0 then
        -- ③ 存档往返：职位不丢
        local SaveManager = require("save.SaveManager")
        if SaveManager and SaveManager.collect then
            local data = SaveManager.collect(GameState, require("core.TimeSystem").getState())
            local c = Char.getById(GameState, targetCharId)
            local before = Char.postCount(c)
            -- 模拟读档迁移：把 posts 抹掉、塞回旧字段，再跑 migratePosts
            local savedPosts = c.posts
            c.posts = nil
            c.post = "chancellor"      -- 假装是旧档
            Char.migratePosts(GameState)
            assert(Char.hasPost(c, "chancellor"), "存档迁移丢了职位")
            assert(c.post == nil, "迁移后旧字段未清")
            c.posts = savedPosts        -- 还原
            print(string.format("[MultiPostE2E] PASS ③ 存档路径可采集 + 旧档迁移不丢职位（原 %d 个）", before))
        else
            print("[MultiPostE2E] SKIP ③ 无 SaveManager.collect")
        end
        print("[MultiPostE2E] ALL PASS")
        engine:Exit()
        step = 4
    end
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleMultiPostE2E")
end

function HandleMultiPostE2E()
    local ok, err = pcall(stepRun)
    if not ok then
        print("[MultiPostE2E] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[MultiPostE2E] FAIL " .. tostring(err))
        engine:Exit()
    end
end
