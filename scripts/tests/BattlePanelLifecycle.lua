-- 战斗详情面板生命周期：战斗结束后，面板不应继续显示旧战斗数据（M04）。
--
-- 走真实入口（require("main") + Start()），复用真实 GameUI/UnitPanel 初始化。
-- 复现：① 开战 + 开面板 → ② 战斗结束（清 gs.battles）→ ③ 刷新 → ④ 看面板是否还显示"交战中"

local GameUI = require("ui.GameUI")
local GameState = require("core.GameState")
require("main")
local gameStart = Start

local step, frames = 0, 0
local pid

local function makeBattle()
    return {
        att = { factionId = GameState.playerFactionId or 1, size = 500, initialSize = 500, morale = 90 },
        def = { factionId = 2, size = 300, initialSize = 300, morale = 80 },
        progress = 0, accHours = 0,
    }
end

local function stepRun()
    frames = frames + 1
    if frames > 400 then
        print("[BattleLifecycle] FAIL 超时（400 帧未完成）")
        engine:Exit()
        return
    end
    if step == 0 then
        local fid = GameState.playerFactionId
        if not (fid and GameState.factions and GameState.factions[fid]) then return end
        -- 找一个玩家自己的省做战场
        for id, p in pairs(GameState.provinces or {}) do
            if p.ownerId == fid then pid = id break end
        end
        if not pid then print("[BattleLifecycle] FAIL 找不到玩家省份"); engine:Exit(); return end
        step = 1
    elseif step == 1 and frames % 10 == 0 then
        -- ① 开战 + 打开面板
        GameState.battles = GameState.battles or {}
        GameState.battles[pid] = makeBattle()
        GameUI.showUnitPanel(GameState.battles[pid], "battle")
        local vis = GameUI.refs.unitPanel and GameUI.refs.unitPanel:IsVisible()
        print("[BattleLifecycle] ① 开战+开面板：可见=" .. tostring(vis))
        if not vis then print("[BattleLifecycle] FAIL 面板未打开"); engine:Exit(); return end
        step = 2
    elseif step == 2 and frames % 10 == 0 then
        local title = GameUI.refs.unitTitleLabel:GetText()
        print("[BattleLifecycle] ② 战斗中标题=" .. tostring(title))
        if not (title and title:find("交战中")) then
            print("[BattleLifecycle] FAIL 战斗中没有显示「交战中」")
            engine:Exit()
            return
        end
        step = 3
    elseif step == 3 and frames % 10 == 0 then
        -- ② 战斗结束（模拟 MilitarySystem 清场）
        GameState.battles[pid] = nil
        print("[BattleLifecycle] ③ 战斗已结束（清 gs.battles）")
        step = 4
    elseif step == 4 and frames % 10 == 0 then
        -- ③ 触发刷新（模拟 GameUI.update 的 0.25s 定时刷新）
        GameUI.refreshUnitPanel(GameState)
        step = 5
    elseif step == 5 and frames % 10 == 0 then
        -- ④ 判定
        local vis = GameUI.refs.unitPanel and GameUI.refs.unitPanel:IsVisible()
        local title = GameUI.refs.unitTitleLabel:GetText()
        print(string.format("[BattleLifecycle] ④ 战斗结束后：可见=%s 标题=%s",
            tostring(vis), tostring(title)))
        if vis and title and title:find("交战中") then
            print("[BattleLifecycle] FAIL 战斗已结束，面板仍显示「交战中」旧数据")
        else
            print("[BattleLifecycle] PASS 战斗结束后面板未显示旧战斗数据")
        end
        print("[BattleLifecycle] 完成")
        engine:Exit()
        step = 6
    end
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleBattlePanelLifecycle")
end

function HandleBattlePanelLifecycle()
    local ok, err = pcall(stepRun)
    if not ok then
        print("[BattleLifecycle] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[BattleLifecycle] FAIL " .. tostring(err))
        engine:Exit()
    end
end
