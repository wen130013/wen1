-- 交战省的面板显示（M04 第二步）：战斗中 prov.garrison 被清零、守军转入 battle.def.size。
-- 省份面板若照读 prov.garrison → 显示「驻军: 0」「无驻军」，玩家以为守军凭空没了。
-- 断言：面板要显示守方**真实兵力**（battle.def.size），且不再提示「无驻军」。
--
-- 走真实入口（require("main") + gameStart），复用真实 GameUI 面板。
local GameUI = require("ui.GameUI")
local GameState = require("core.GameState")
require("main")
local gameStart = Start

local step, frames = 0, 0
local pid, defSize

local function stepRun()
    frames = frames + 1
    if frames > 400 then
        print("[BattleProvincePanel] FAIL 超时（400 帧未完成）")
        engine:Exit()
        return
    end
    if step == 0 then
        local fid = GameState.playerFactionId
        if not (fid and GameState.factions and GameState.factions[fid]) then return end
        for id, p in pairs(GameState.provinces or {}) do
            if p.ownerId == fid and not p.isWasteland then pid = id break end
        end
        if not pid then print("[BattleProvincePanel] FAIL 找不到玩家省份"); engine:Exit(); return end
        step = 1
    elseif step == 1 and frames % 10 == 0 then
        -- 布置：玩家省原有守军 300；敌军 500 来攻 → 守军转入战斗守方，garrison 清零
        defSize = 300
        local prov = GameState.provinces[pid]
        prov.garrison = defSize
        GameState.battles = GameState.battles or {}
        GameState.battles[pid] = {
            att = { factionId = 2, size = 500, initialSize = 500, morale = 90 },
            def = { factionId = GameState.playerFactionId, size = defSize,
                initialSize = defSize, morale = 80 },
            progress = 0, accHours = 0,
        }
        prov.garrison = 0   -- 与 MilitarySystem.startBattle 一致：守军转入战斗
        GameUI.showProvincePanel(pid, prov)
        print(string.format("[BattleProvincePanel] ① 开战：面板驻军行=%s",
            tostring(GameUI.refs.provGarrison and GameUI.refs.provGarrison:GetText())))
        step = 2
    elseif step == 2 and frames % 10 == 0 then
        -- 走真实刷新路径（面板打开时每帧刷）
        if GameUI.update then GameUI.update(GameState) end
        local txt = GameUI.refs.provGarrison and GameUI.refs.provGarrison:GetText() or ""
        local hint = GameUI.refs.provActionHint and GameUI.refs.provActionHint:GetText() or ""
        print(string.format("[BattleProvincePanel] ② 战斗中：驻军行=%q 提示=%q", txt, hint))
        local n = tonumber(txt:match("驻军: (%d+)"))
        if not n or n ~= defSize then
            print(string.format("[BattleProvincePanel] FAIL 交战中面板未显示守方真实兵力（期望 %d，实际 %s）",
                defSize, tostring(n)))
            engine:Exit()
            return
        end
        if hint:find("无驻军") then
            print("[BattleProvincePanel] FAIL 交战中面板仍提示「无驻军」")
            engine:Exit()
            return
        end
        print("[BattleProvincePanel] PASS 交战中面板显示守方真实兵力、不提示无驻军")
        step = 3
    elseif step == 3 and frames % 10 == 0 then
        -- 战斗结束：battles 清空、garrison 回写 → 面板回到普通显示
        GameState.battles[pid] = nil
        GameState.provinces[pid].garrison = 180
        if GameUI.update then GameUI.update(GameState) end
        local txt = GameUI.refs.provGarrison and GameUI.refs.provGarrison:GetText() or ""
        local n = tonumber(txt:match("驻军: (%d+)"))
        if n ~= 180 then
            print(string.format("[BattleProvincePanel] FAIL 战斗结束后面板未回到驻军真值（实际 %s）", tostring(n)))
            engine:Exit()
            return
        end
        print("[BattleProvincePanel] PASS 战斗结束后面板回到驻军真值")
        print("[BattleProvincePanel] ALL PASS")
        engine:Exit()
        step = 4
    end
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleBattleProvincePanel")
end

function HandleBattleProvincePanel()
    local ok, err = pcall(stepRun)
    if not ok then
        print("[BattleProvincePanel] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[BattleProvincePanel] FAIL " .. tostring(err))
        engine:Exit()
    end
end
