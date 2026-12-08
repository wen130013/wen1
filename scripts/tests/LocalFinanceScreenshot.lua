-- 地方财政内部截图入口，沿用实际BuildingScreenshot的main/暂停/受控滚动脚手架。
-- 输出统一/workspace/screenshots/person-finance；不拷assets、不对外发内部URI。
-- LOCAL_FINANCE_SHOT_VIEW=ruler|appointment|magistrate|buildings|buildingActions|overview|dropdown
-- 真实Button/Dropdown任命/守恒拨款/建设预付，真人和真实百越领土动态选取。
local GameUI = require("ui.GameUI")
local UILib = require("urhox-libs/UI")
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Context = require("core.PlayerContext")
local Finance = require("systems.LocalFinance")
local Buildings = require("systems.BuildingSystem")
local BuildingPanel = require("ui.panels.BuildingsPanel")
require("main")
local originalStart = Start
local frames = 0
local mode = os.getenv("LOCAL_FINANCE_SHOT_VIEW") or "ruler"
---@type table<string, any>
local slotsBefore = {}
---@type table<string, any>
local fixture = {}
local function key(id) return string.format("%.0f", id) end
local function localId(pid) return "local:" .. key(fixture.fid) .. ":" .. key(pid) end
local function slotSnapshot()
    local paths = { "save.json", "save_last.txt", "saves/legacy_migrated.flag" }
    for i = 1, 10 do paths[#paths + 1] = "saves/slot_" .. i .. ".json" end
    local out = {}
    for _, path in ipairs(paths) do
        if fileSystem:FileExists(path) then
            local file = File(path, FILE_READ)
            assert(file and file:IsOpen(), "不能只读检查玩家槽" .. path)
            out[path] = { size = file.size, text = file:ReadString() }
            file:Dispose()
        else out[path] = false end
    end
    return out
end
local function verifySlots()
    local current = slotSnapshot()
    for path, before in pairs(slotsBefore) do
        local after = current[path]
        assert(type(after) == type(before), "内部截图改变玩家槽存在状态" .. path)
        if type(before) == "table" then assert(after.size == before.size and after.text == before.text, "内部截图改变玩家槽内容" .. path) end
    end
    print("[LocalFinanceScreenshot] SAVE_SLOTS_UNCHANGED 十槽/最近槽/迁移文件仅只读")
end
---@return LocalFinancePanelWidgets
local function widgets()
    return assert(GameUI.refs.localFinanceWidgets, "财政控件尚未挂真实UI树") --[[@as LocalFinancePanelWidgets]]
end
---@return BuildingsPanelWidgets
local function buildingWidgets()
    return assert(GameUI.refs.buildingsWidgets, "建筑控件尚未挂真实UI树") --[[@as BuildingsPanelWidgets]]
end
---@param dropdown Dropdown
local function choose(dropdown, value)
    assert(not dropdown.props.disabled, "真实下拉被禁用" .. tostring(value))
    for _, option in ipairs(dropdown.props.options or {}) do
        if option.value == value then
            dropdown:Open(); dropdown:SelectOption(option)
            assert(dropdown:GetValue() == value and not dropdown:IsOpen(), "真实下拉选择失败")
            return
        end
    end
    error("真实Dropdown无选项" .. tostring(value))
end
local function appoint(pid)
    GameUI.showLocalFinancePanel(pid)
    local w = widgets()
    choose(w.actorChoice, fixture.actorId)
    assert(not w.buttons.assign:IsDisabled(), "截图任命按钮disabled")
    w.buttons.assign:OnClick(nil)
    local appointment = Finance.appointment(GS, pid)
    assert(appointment and appointment.actorId == fixture.actorId, "截图未真实任命真人县令")
end
local function prepare()
    Time.pause()
    local best, count = nil, 0
    for _, f in pairs(GS.factions) do
        local provinces = Buildings.listProvinces(GS, f.id)
        local ruler = f.leaderId and Context.find(GS, f.leaderId)
        if f.alive ~= false and ruler and ruler.alive ~= false and #provinces > count then best, count = f, #provinces end
    end
    local f = assert(best, "截图没有实际国君")
    assert(count > 20 and GS.setPlayerCharacter(f.leaderId), "截图没有当前真实跨页大辖区国君")
    local provinces = Buildings.listProvinces(GS, f.id)
    fixture.fid, fixture.rulerId, fixture.p1, fixture.p2 = f.id, f.leaderId, provinces[1].id, provinces[2].id
    for _, c in ipairs(f.characters or {}) do
        if c.id ~= f.leaderId and c.alive ~= false and (c.age or 0) >= 18 and not c.training_ then fixture.actorId = c.id; break end
    end
    local actor = assert(Context.find(GS, fixture.actorId), "截图无真实成年县令对象")
    local ruler = assert(Context.find(GS, fixture.rulerId))
    ruler.personal.gold, actor.personal.gold, f.gold = 37.25, 19.75, 1234
    appoint(fixture.p1)
    widgets().buttons.grant300:OnClick(nil)
    assert(Finance.resolve(GS, localId(fixture.p1)).gold == 300 and f.gold == 934, "截图拨300未等额支出/入账")
    appoint(fixture.p2)
    widgets().buttons.grant100:OnClick(nil)
    assert(Finance.resolve(GS, localId(fixture.p2)).gold == 100 and f.gold == 834, "截图拨100未等额支出/入账")
    if mode == "magistrate" or mode == "buildings" or mode == "buildingActions" then
        assert(GS.setPlayerCharacter(fixture.actorId))
        GameUI.showLocalFinancePanel(fixture.p1)
        choose(widgets().accountChoice, localId(fixture.p1))
        assert(GS.playerFactionId == nil and Context.controlledFactionId(GS) == nil, "截图县令错误获得全国权")
        if mode == "buildings" or mode == "buildingActions" then
            widgets().buttons.buildings:OnClick(nil)
            local bw = buildingWidgets()
            assert(bw.panel:IsVisible() and #bw.provinces == 1 and bw.provinceId == fixture.p1, "截图建筑辖区不是当前县")
            choose(bw.buildingChoice, "market")
            bw.buttons.build:OnClick(nil)
            local queue = Buildings.get(GS, fixture.p1).queue
            assert(queue and queue.payerAccountId == localId(fixture.p1) and queue.cost == 60, "截图建设未真实地方预付60")
            assert(Finance.resolve(GS, localId(fixture.p1)).gold == 240 and f.gold == 834 and actor.personal.gold == 19.75,
                "截图建设跨账户扣钱")
            bw.buttons.maintenance:OnClick(nil)
            assert(Buildings.get(GS, fixture.p1).autoMaintain, "截图未真实授权县建筑维护")
            BuildingPanel.refresh(GameUI.refs, GS, true)
        end
    else
        GameUI.showLocalFinancePanel(fixture.p1)
        choose(widgets().actorChoice, fixture.actorId)
    end
    GameUI.refreshLocalFinancePanel(GS, true)
    GameUI.update(GS, Time); UILib.Layout()
    local box = (mode == "buildings" or mode == "buildingActions") and buildingWidgets().box or widgets().box
    local layout = box:GetAbsoluteLayout()
    assert(layout.w > 0 and layout.h > 0 and GameUI.isPointOverPanel(layout.x + layout.w / 2, layout.y + layout.h / 2), "截图浮层box地图点击穿透")
    print(string.format("[LocalFinanceScreenshot] READY %s；现世界%s国%d/%d省/真人国君%d/县令%d；任命/400拨款守恒，非免费建设",
        mode, f.name or "未名", f.id, count, fixture.rulerId, fixture.actorId))
end
local function position()
    GameUI.update(GS, Time); UILib.Layout()
    local w = widgets()
    if mode == "overview" then
        w.buttons.next:OnClick(nil)
        UILib.Layout()
        local body, title = w.body:GetAbsoluteLayout(), w.overviewTitle:GetAbsoluteLayout()
        w.scroll:SetScroll(0, math.max(0, title.y - body.y))
    elseif mode == "appointment" then
        local body, province = w.body:GetAbsoluteLayout(), w.provinceChoice:GetAbsoluteLayout()
        w.scroll:SetScroll(0, math.max(0, province.y - body.y - 24))
    elseif mode == "buildingActions" then
        local bw = buildingWidgets()
        local body, permission = bw.body:GetAbsoluteLayout(), bw.permission:GetAbsoluteLayout()
        bw.scroll:SetScroll(0, math.max(0, permission.y - body.y))
    elseif mode == "buildings" then buildingWidgets().scroll:ScrollToTop()
    elseif mode == "dropdown" then
        w.scroll:ScrollToTop(); w.accountChoice:Open(); w.accountChoice:OnWheel(0, -3)
    else w.scroll:ScrollToTop() end
    print("[LocalFinanceScreenshot] POSITIONED " .. mode)
end
function Start()
    assert(os.getenv("SHOT_MODE") == "1" and not os.getenv("SHOT_LOAD") and not os.getenv("SHOT_EDITOR") and not os.getenv("SHOT_SELECT"), "截图必须真实main SHOT_MODE=1")
    slotsBefore = slotSnapshot()
    originalStart()
    SubscribeToEvent("Update", "HandleLocalFinanceScreenshot")
end
function HandleLocalFinanceScreenshot()
    frames = frames + 1
    if frames ~= 18 and frames ~= 70 and frames ~= 118 then return end
    local fn = frames == 18 and prepare or frames == 70 and position or verifySlots
    local ok, err = xpcall(fn, debug.traceback)
    if not ok then print("[LocalFinanceScreenshot] FAIL " .. tostring(err)); engine:Exit() end
end
