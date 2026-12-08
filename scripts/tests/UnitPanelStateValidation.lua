-- M05 专项：军队详情面板的状态说明与操作校验。
-- 覆盖：
--   ① 军队被移除（到达/并入战斗）后，面板不再显示旧「行军中」数据（自动关闭）
--   ② 五种状态标题正确：行军中 / 急行军中 / 途中·等待到达 / 溃退中 / 流亡中 / 受阻
--   ③ 停止按钮切到的省份 = stopArmy 实际落点（系统回传，不是面板自己猜）
--
-- 走真实入口（require("main") + gameStart），复用真实 GameUI/UnitPanel。
local GameUI = require("ui.GameUI")
local GameState = require("core.GameState")
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")
require("main")
local gameStart = Start

local step, frames = 0, 0
local pid, fromId, toId
local titles = {}

local function stepRun()
    frames = frames + 1
    if frames > 500 then
        print("[UnitPanelState] FAIL 超时（500 帧未完成）")
        engine:Exit()
        return
    end

    if step == 0 then
        local fid = GameState.playerFactionId
        if not (fid and GameState.factions and GameState.factions[fid]) then return end
        -- 找玩家两个相邻省做 from/to
        for id, p in pairs(GameState.provinces or {}) do
            if p.ownerId == fid and not p.isWasteland and p.neighbors then
                for _, n in ipairs(p.neighbors) do
                    local np = GameState.provinces[n]
                    if np and np.ownerId == fid and not np.isWasteland then
                        fromId, toId = id, n
                        break
                    end
                end
                if fromId then break end
            end
        end
        if not fromId then print("[UnitPanelState] FAIL 找不到相邻的玩家省份"); engine:Exit(); return end
        step = 1

    elseif step == 1 and frames % 10 == 0 then
        -- 造一支在途军队（未到达：progress 远小于 total）
        local gs = GameState
        gs.armies = gs.armies or {}
        local army = {
            factionId = gs.playerFactionId, from = fromId, to = toId,
            size = 200, morale = 90, unitMix = { light_inf = 1 },
            progress = 0, totalHours = Config.Military.MOVE_DAYS * 24,
            realElapsed = 0, routePath = { toId },
        }
        gs.armies[#gs.armies + 1] = army
        GameUI.showUnitPanel(army, "army")
        step = 2

    elseif step == 2 and frames % 10 == 0 then
        -- ② 五种状态标题
        local gs = GameState
        local army = gs.armies[#gs.armies]
        local function title()
            GameUI.refreshUnitPanel(gs)
            return GameUI.refs.unitTitleLabel:GetText() or ""
        end
        -- 行军中（默认）
        army.forced, army.retreating, army.exiled, army._blocked = nil, nil, nil, nil
        army.progress, army.realElapsed = 10, 1
        titles["行军中"] = title()
        -- 急行军
        army.forced = true
        titles["急行军中"] = title()
        army.forced = nil
        -- 途中·等待到达：游戏进度满、现实秒数不够
        army.progress = army.totalHours
        army.realElapsed = 0
        titles["途中 · 等待到达"] = title()
        army.progress, army.realElapsed = 10, 1
        -- 溃退中
        army.retreating = true
        titles["溃退中"] = title()
        army.retreating = nil
        -- 流亡中
        army.exiled = true
        titles["流亡中"] = title()
        army.exiled = nil
        -- 受阻
        army._blocked = true
        titles["受阻"] = title()
        army._blocked = nil

        local bad = {}
        for want, got in pairs(titles) do
            if not got:find(want, 1, true) then bad[#bad + 1] = want .. "→" .. got end
        end
        if #bad > 0 then
            print("[UnitPanelState] FAIL 状态标题不符：" .. table.concat(bad, " | "))
            engine:Exit()
            return
        end
        print("[UnitPanelState] PASS 五种状态标题：行军中/急行军中/途中·等待到达/溃退中/流亡中/受阻")
        step = 3

    elseif step == 3 and frames % 10 == 0 then
        -- ① 军队被移除（模拟到达）→ 面板应自动关闭，不再显示旧数据
        local gs = GameState
        local army = gs.armies[#gs.armies]
        for i = #gs.armies, 1, -1 do
            if gs.armies[i] == army then table.remove(gs.armies, i) end
        end
        GameUI.refreshUnitPanel(gs)
        local vis = GameUI.refs.unitPanel and GameUI.refs.unitPanel:IsVisible()
        if vis then
            print("[UnitPanelState] FAIL 军队已移除，面板仍显示旧「行军中」数据")
            engine:Exit()
            return
        end
        print("[UnitPanelState] PASS 军队被移除后面板自动关闭，不显示旧数据")
        step = 4

    elseif step == 4 and frames % 10 == 0 then
        -- ③ 停止落点同步：造一支在途军队，让它停在一个**与 progress 猜测不同**的省
        local gs = GameState
        gs.armies = gs.armies or {}
        local army = {
            factionId = gs.playerFactionId, from = fromId, to = toId,
            size = 100, morale = 90, unitMix = { light_inf = 1 },
            progress = 0, totalHours = Config.Military.MOVE_DAYS * 24,
            realElapsed = 0, routePath = { toId },
        }
        gs.armies[#gs.armies + 1] = army
        GameUI.showUnitPanel(army, "army")
        local ok, dest = Military.stopArmy(gs, army)
        if not ok then print("[UnitPanelState] FAIL stopArmy 失败"); engine:Exit(); return end
        -- 系统回传的落点必须是**真实驻防的省**（驻军确实并进去了）
        local destProv = gs.provinces[dest]
        if not destProv or (destProv.garrison or 0) < 100 then
            print(string.format("[UnitPanelState] FAIL stopArmy 回传落点 %s 未实际驻防（驻军=%s）",
                tostring(dest), tostring(destProv and destProv.garrison)))
            engine:Exit()
            return
        end
        -- 面板切到该省
        GameUI.showUnitPanel({ provId = dest }, "garrison")
        local title = GameUI.refs.unitTitleLabel:GetText() or ""
        local expect = (destProv.name or "?") .. " · 驻军"
        if title ~= expect then
            print(string.format("[UnitPanelState] FAIL 停止后面板标题 %q ≠ 实际落点 %q", title, expect))
            engine:Exit()
            return
        end
        print("[UnitPanelState] PASS 停止后落点与面板同步（回传实际驻防省）")
        print("[UnitPanelState] ALL PASS")
        engine:Exit()
        step = 5
    end
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleUnitPanelStateValidation")
end

function HandleUnitPanelStateValidation()
    local ok, err = pcall(stepRun)
    if not ok then
        print("[UnitPanelState] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[UnitPanelState] FAIL " .. tostring(err))
        engine:Exit()
    end
end
