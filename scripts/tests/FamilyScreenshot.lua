-- 受控自身家庭面板截图入口：真实新局，不写存档。
local UI = require("ui.GameUI")
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Family = require("systems.FamilySystem")
require("main")
local gameStart=Start
local frame=0
function Start()
    gameStart()
    SubscribeToEvent("Update","HandleFamilyScreenshot")
end
function HandleFamilyScreenshot()
    frame=frame+1
    if frame==18 then
        Time.pause()
        local c=Family.live(GS,GS.playerCharacterId)
        if c then Family.record(GS,c,"查看自己的家庭与亲属；资产、任务和关系使用实际状态") end
        UI.showSelfPanel()
        UI.update(GS,Time.getState())
    elseif frame==70 then
        local refs=UI.refs
        local y=tonumber(os.getenv("FAMILY_SHOT_SCROLL") or "170") or 170
        refs.selfScroll:SetScroll(0,y)
    end
end
