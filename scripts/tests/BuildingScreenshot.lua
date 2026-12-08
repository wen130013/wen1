-- 建筑内部静态截图专用入口。真实main SHOT_MODE=1，不写存档、不替代触控验收。
-- 输出仅 /workspace/screenshots/building。env BUILDING_SHOT_VIEW=top|actions|overview|dropdown|ordinary|self
local UI = require("ui.GameUI")
local UILib = require("urhox-libs/UI")
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Context = require("core.PlayerContext")
local Buildings = require("systems.BuildingSystem")
local Panel = require("ui.panels.BuildingsPanel")
require("main")
local originalStart = Start
local frames = 0
---@type table<string, any>
local fixture = {}
local mode = os.getenv("BUILDING_SHOT_VIEW") or "top"
local function prepare()
    Time.pause()
    local bestFaction, count = nil, 0
    for _, f in pairs(GS.factions) do
        local provinces = Buildings.listProvinces(GS, f.id)
        if f.leaderId and #provinces > count then bestFaction, count = f, #provinces end
    end
    assert(bestFaction and count > 20, "截图无真实多页国君fixture")
    assert(GS.setPlayerCharacter(bestFaction.leaderId))
    local f = GS.factions[bestFaction.id]
    local provinces = Buildings.listProvinces(GS, f.id)
    local p1, p2 = provinces[1].id, provinces[2].id
    fixture.fid, fixture.p1, fixture.p2 = f.id, p1, p2
    local ruler = Context.find(GS, f.leaderId)
    ruler.personal.gold = 37.25
    ruler.portraitKey = "scholar"
    f.gold = 1234
    -- 非免费建设：两条队列通过真实UI按钮预付；仅损坏建筑状态是受控fixture。
    UI.showBuildingsPanel(p1)
    local w = UI.refs.buildingsWidgets --[[@as BuildingsPanelWidgets]]
    w.buildingChoice:SetValue("market")
    w.buttons.build:OnClick(nil)
    UI.showBuildingsPanel(p2)
    Buildings.get(GS, p2).buildings.market = { level = 1, condition = 50, active = true }
    Panel.refresh(UI.refs, GS, true)
    w.buttons.repair:OnClick(nil)
    local repairQueue = Buildings.get(GS, p2).queue
    assert(repairQueue and repairQueue.kind == "repair" and repairQueue.cost == 15, "截图维修按钮未真实预付15金")
    assert(Buildings.get(GS, p1).queue and Buildings.get(GS, p1).queue.cost == 60 and f.gold == 1159, "截图两条队列未真实扣75公库")
    w.buttons.maintenance:OnClick(nil)
    if mode == "ordinary" or mode == "self" then
        local ordinary
        for _, c in ipairs(f.characters) do if c.id ~= f.leaderId and c.alive ~= false then ordinary = c; break end end
        assert(ordinary, "截图缺普通人物")
        ordinary.posts, ordinary.isRuler = nil, false
        ordinary.personal.gold, ordinary.portraitKey = 19.75, "wenwu"
        assert(GS.setPlayerCharacter(ordinary.id))
    end
    if mode == "self" then
        UI.openNavigation("self")
    else UI.showBuildingsPanel(p2) end
    UI.update(GS, Time)
    UILib.Layout()
    local box = w.box:GetAbsoluteLayout()
    assert(mode == "self" or UI.isPointOverPanel(box.x + box.w / 2, box.y + box.h / 2), "建筑框地图点击穿透")
    print("[BuildingScreenshot] READY 真实main/" .. mode .. "，27省分页fixture；队列预付，静态暂停")
end
local function position()
    UI.update(GS, Time)
    UILib.Layout()
    local w = UI.refs.buildingsWidgets --[[@as BuildingsPanelWidgets]]
    if mode == "overview" then
        w.buttons.next:OnClick(nil)
        UILib.Layout()
        w.scroll:ScrollToBottom()
    elseif mode == "actions" or mode == "ordinary" then
        local body, permission = w.body:GetAbsoluteLayout(), w.permission:GetAbsoluteLayout()
        w.scroll:SetScroll(0, math.max(0, permission.y - body.y))
    elseif mode == "dropdown" then
        w.scroll:ScrollToTop()
        w.provinceChoice:Open()
        w.provinceChoice:OnWheel(0, -3)
    elseif mode == "self" then UI.refs.selfScroll:ScrollToTop()
    else w.scroll:ScrollToTop() end
    print("[BuildingScreenshot] POSITIONED " .. mode)
end
function Start()
    assert(os.getenv("SHOT_MODE") == "1", "截图必须SHOT_MODE=1")
    originalStart()
    SubscribeToEvent("Update", "HandleBuildingScreenshot")
end
function HandleBuildingScreenshot()
    frames = frames + 1
    if frames == 18 or frames == 70 then
        local ok, err = xpcall(frames == 18 and prepare or position, debug.traceback)
        if not ok then print("[BuildingScreenshot] FAIL " .. tostring(err)); engine:Exit() end
    end
end
