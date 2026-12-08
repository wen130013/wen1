-- 真实main建筑集成专项。仅修改此测试文件，不改生产，不写玩家槽、不构建。
-- 运行：SHOT_MODE=1 /workspace/.cli/UrhoXRuntime tests/BuildingIntegration.lua
--       -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
-- 真实UI实例/按钮OnClick/Dropdown选择；绕disabled的闭包调用仅用于验证过期权限守卫。
-- API核对：BuildingsPanel/NavigationHUD/GameUI/BuildingSystem/TechSystem/SaveManager/
-- GameLoader/TimeSystem及实际UI库Button、Dropdown（scrollOffset_，非scrollOffset）。
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local Time = require("core.TimeSystem")
local GameUI = require("ui.GameUI")
local UILib = require("urhox-libs/UI")
local Panel = require("ui.panels.BuildingsPanel")
local HUD = require("ui.NavigationHUD")
local Buildings = require("systems.BuildingSystem")
local Catalog = require("data.Buildings")
local Tech = require("systems.TechSystem")
local Save = require("save.SaveManager")
require("main")
local originalStart = Start
local frames, finished, assertions, passed, failed = 0, false, 0, 0, 0
---@type table<string, any>
local fixture = {}
---@type table<string, any>
local slotsBefore = {}
---@type string[]
local failures = {}

local function copy(value) return cjson.decode(cjson.encode(value)) end
local function month(t) return math.floor(t.year * 12 + t.month) end
local function key(id) return string.format("%.0f", id) end
local function expect(ok, text)
    assertions = assertions + 1
    assert(ok, text)
end
local function near(actual, expected, text)
    expect(type(actual) == "number" and math.abs(actual - expected) < 1e-7,
        text .. "；actual=" .. tostring(actual) .. " expected=" .. tostring(expected))
end
local function equal(actual, expected, path)
    if type(expected) ~= "table" then
        if type(expected) == "number" then near(actual, expected, path)
        else expect(actual == expected, path .. "；actual=" .. tostring(actual) .. " expected=" .. tostring(expected)) end
        return
    end
    expect(type(actual) == "table", path .. "不是表")
    for k, value in pairs(expected) do equal(actual[k], value, path .. "." .. tostring(k)) end
    for k in pairs(actual) do expect(expected[k] ~= nil, path .. "出现额外字段" .. tostring(k)) end
end
local function case(name, fn)
    local before = assertions
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        passed = passed + 1
        print(string.format("[BuildingIntegration] PASS %s (%d assertions)", name, assertions - before))
    else
        failed = failed + 1
        failures[#failures + 1] = name .. ": " .. tostring(err)
        print("[BuildingIntegration] FAIL " .. failures[#failures])
    end
end

-- 只读比较真实沙箱里的槽文件，不调用会迁移/写最近槽的listSlots/load/save API。
local function slotSnapshot()
    local paths = { "save.json", "save_last.txt", "saves/legacy_migrated.flag" }
    for i = 1, 10 do paths[#paths + 1] = "saves/slot_" .. i .. ".json" end
    local out = {}
    for _, path in ipairs(paths) do
        if fileSystem:FileExists(path) then
            local file = File(path, FILE_READ)
            assert(file and file:IsOpen(), "无法只读检查玩家槽" .. path)
            out[path] = { size = file.size, text = file:ReadString() }
            file:Dispose()
        else out[path] = false end
    end
    return out
end

---@return BuildingsPanelWidgets
local function widgets()
    local w = GameUI.refs.buildingsWidgets --[[@as BuildingsPanelWidgets?]]
    assert(w, "真实BuildingsPanel尚未创建")
    return w
end
local function refresh()
    Panel.refresh(GameUI.refs, GS, true)
    GameUI.update(GS, Time)
end
---@param button Button
local function click(button)
    expect(button ~= nil and type(button.props.onClick) == "function", "真实按钮/闭包不存在")
    button:OnClick(nil)
end
---@param dropdown Dropdown
local function selectValue(dropdown, value)
    local option
    for _, candidate in ipairs(dropdown.props.options or {}) do
        if candidate.value == value then option = candidate; break end
    end
    expect(option ~= nil, "Dropdown缺选项" .. tostring(value))
    dropdown:Open()
    dropdown:SelectOption(option)
    expect(dropdown:GetValue() == value and not dropdown:IsOpen(), "真实Dropdown选项未生效或未关闭")
end
local function open(pid, buildingId)
    GameUI.showBuildingsPanel(pid)
    if buildingId then selectValue(widgets().buildingChoice, buildingId) end
    return widgets()
end
local function resetBuildings(gold)
    expect(GS.setPlayerCharacter(fixture.rulerId), "不能恢复真实国君身份")
    GS.buildingState = nil
    Buildings.ensure(GS)
    GS.factions[fixture.fid].gold = gold or 1000
    open(fixture.pids[1], "market")
end
local function livingPerson(id) return assert(Context.find(GS, id), "人物未在现世界活表") end
local function readOnlySnapshot()
    local balances = {}
    for fid, f in pairs(GS.factions) do balances[key(fid)] = f.gold end
    return { buildings = copy(GS.buildingState), gold = balances,
        private = livingPerson(GS.playerCharacterId).personal.gold }
end
local function assertUnchanged(before, text)
    equal(readOnlySnapshot(), before, text)
end

local function setup()
    Time.pause()
    expect(os.getenv("SHOT_MODE") == "1", "必须真实main SHOT_MODE=1")
    expect(not os.getenv("SHOT_LOAD") and not os.getenv("SHOT_EDITOR") and not os.getenv("SHOT_SELECT"), "不能切换至其他main入口")
    local ruler = Context.find(GS, GS.playerCharacterId)
    expect(ruler ~= nil, "真实main没有玩家人物")
    local f = GS.factions[ruler.factionId]
    expect(f.leaderId == ruler.id and Context.controlledFactionId(GS) == f.id, "主角不是真实在位国君")
    local provinces = Buildings.listProvinces(GS, f.id)
    fixture.initialFid, fixture.initialProvinceCount = f.id, #provinces
    if #provinces <= 20 then
        -- SHOT_MODE真实默认是齐国4省，不伪造21省；切换现世界真实27省百越国君作分页压力fixture。
        local bestFaction, bestProvinces
        for _, candidate in pairs(GS.factions) do
            local ps = Buildings.listProvinces(GS, candidate.id)
            if candidate.alive ~= false and candidate.leaderId and #ps > 20
                and (not bestProvinces or #ps > #bestProvinces) then bestFaction, bestProvinces = candidate, ps end
        end
        expect(bestFaction ~= nil, "真实世界无21省以上国君，无法分页验收")
        expect(GS.setPlayerCharacter(bestFaction.leaderId), "真实切换大辖区国君失败")
        ruler, f, provinces = livingPerson(bestFaction.leaderId), bestFaction, bestProvinces
    end
    expect(#provinces > 20, "真实分页fixture不足21省")
    fixture.fid, fixture.rulerId, fixture.pids = f.id, ruler.id, {}
    for _, p in ipairs(provinces or {}) do fixture.pids[#fixture.pids + 1] = p.id end
    for _, c in ipairs(f.characters or {}) do
        if c.id ~= ruler.id and c.alive ~= false then fixture.ordinaryId = c.id; break end
    end
    expect(fixture.ordinaryId ~= nil, "开局缺普通人物")
    for fid, other in pairs(GS.factions) do
        if fid ~= f.id and other.alive ~= false then
            local ps = Buildings.listProvinces(GS, fid)
            if #ps > 0 then fixture.otherFid, fixture.outsidePid = fid, ps[1].id; break end
        end
    end
    expect(fixture.outsidePid ~= nil, "开局缺辖区外省")
    ruler.personal.gold = 37.25
    local ordinary = livingPerson(fixture.ordinaryId)
    ordinary.posts, ordinary.isRuler, ordinary.personal.gold = nil, false, 19.75
    print(string.format("[BuildingIntegration] FIXTURE 实际main：国%d，国君%d，普通人物%d，正式领土%d省；外省%d",
        f.id, ruler.id, ordinary.id, #provinces, fixture.outsidePid))
    print(string.format("[BuildingIntegration] FIXTURE 原main国%d/%d省；仅显式切现世界国君供20行分页，不修改领土或静态数据", fixture.initialFid, fixture.initialProvinceCount))
end

local function uiTests()
    case("01 真导航按钮/互斥菜单/关闭与重开下拉", function()
        local r = GameUI.refs
        local w = widgets()
        expect(r.rootPanel:FindById("topBuildingsBtn") == r.navButtons.buildings, "建筑入口不是真导航实例")
        expect(r.rootPanel:FindById("buildingsPanel") == w.panel, "建筑面板未挂真实UI树")
        expect(#w.rows == 20, "并非20行固定池")
        GameUI.hideNavigationMenu()
        GameUI.hideBuildingsPanel()
        click(r.flagMenuBtn)
        expect(r.navigation:IsVisible(), "国旗按钮未打开菜单")
        click(r.navButtons.buildings)
        expect(w.panel:IsVisible() and not r.navigation:IsVisible(), "建筑入口未收起政务菜单")
        expect(r.navigationActive == "buildings", "建筑导航高亮未同步")
        UILib.Layout()
        local box = w.box:GetAbsoluteLayout()
        expect(box.w > 0 and box.h > 0, "真实建筑框布局为零")
        expect(GameUI.isPointOverPanel(box.x + box.w / 2, box.y + box.h / 2), "建筑框中心地图点击穿透")
        w.provinceChoice:Open()
        click(w.buttons.close)
        expect(not w.panel:IsVisible() and not w.provinceChoice:IsOpen() and not w.buildingChoice:IsOpen(), "关闭按钮未关闭下拉")
        open(fixture.pids[1], "market")
        w.buildingChoice:Open()
        click(r.flagMenuBtn)
        expect(r.navigation:IsVisible() and not w.panel:IsVisible() and not w.buildingChoice:IsOpen(), "菜单与建筑浮层不互斥")
        click(r.navButtons.buildings)
        click(r.topBarSettingsBtn)
        expect(r.settingsOverlay:IsVisible() and not w.panel:IsVisible(), "设置与建筑不互斥")
        click(r.navButtons.buildings)
        expect(w.panel:IsVisible() and not r.settingsOverlay:IsVisible(), "打开建筑未关闭设置")
        w.provinceChoice:Open()
        click(r.navButtons.self)
        expect(r.selfPanel:IsVisible() and not w.panel:IsVisible() and not w.provinceChoice:IsOpen(), "自身与建筑不互斥")
        click(r.navButtons.buildings)
        expect(not r.selfPanel:IsVisible() and w.panel:IsVisible(), "重新打开建筑未关闭自身")
        open(fixture.pids[2])
        expect(w.provinceId == fixture.pids[2] and not w.provinceChoice:IsOpen() and not w.buildingChoice:IsOpen(), "重开仍留旧下拉/省份")
    end)
    case("02 Dropdown展开真实scrollOffset_不重置/关闭后延迟刷新", function()
        resetBuildings()
        local w = widgets()
        local options = w.provinceChoice.props.options
        local privateBefore = livingPerson(fixture.rulerId).personal.gold
        local goldBefore = GS.factions[fixture.fid].gold
        w.provinceChoice:Open()
        w.provinceChoice:OnWheel(0, -3)
        local offset = w.provinceChoice.scrollOffset_
        expect(offset > 0, "真实省份下拉没有滚动，不可用假scrollOffset字段")
        local p = GS.provinces[fixture.pids[2]]
        local originalName = p.name
        p.name = originalName .. " [integration]"
        for _ = 1, 3 do
            w.lastRefresh, w.lastChoices = -math.huge, -math.huge
            Panel.refresh(GameUI.refs, GS, true)
            GameUI.update(GS, Time)
        end
        expect(w.provinceChoice:IsOpen() and w.provinceChoice.scrollOffset_ == offset, "展开期间滚动位置重置")
        expect(w.provinceChoice.props.options == options, "展开期间重建选项表")
        expect(GS.playerCharacterId == fixture.rulerId and w.provinceId == fixture.pids[1], "自动刷新错误执行选择回调")
        near(GS.factions[fixture.fid].gold, goldBefore, "展开/刷新不应扣公库")
        near(livingPerson(fixture.rulerId).personal.gold, privateBefore, "展开/刷新不应扣私库")
        w.provinceChoice:Close()
        Panel.refresh(GameUI.refs, GS, true)
        expect(w.provinceChoice.props.options ~= options, "关闭后省份变化未补刷新")
        expect(w.provinceChoice.props.options[2].label:find("[integration]", 1, true), "关闭后未显示最新省名")
        p.name = originalName
        Panel.refresh(GameUI.refs, GS, true)
        w.buildingChoice:Open()
        local buildingOptions, buildingOffset = w.buildingChoice.props.options, w.buildingChoice.scrollOffset_
        w.lastRefresh = -math.huge
        Panel.refresh(GameUI.refs, GS, true)
        expect(w.buildingChoice:IsOpen() and w.buildingChoice.props.options == buildingOptions
            and w.buildingChoice.scrollOffset_ == buildingOffset, "建筑下拉展开刷新重置")
        w.buildingChoice:Close()
        print("[BuildingIntegration] NOTE 建筑下拉实际6项；headless无溢出滚动，正向滚动断言由真实省份下拉覆盖")
    end)
    case("03 20行分页身份复用/尾页隐藏/当前省选择", function()
        resetBuildings()
        local w = widgets()
        local refs = {}
        for i, row in ipairs(w.rows) do refs[i] = { row = row, button = row.button, title = row.title, summary = row.summary } end
        local bodyChildren = w.body:GetNumChildren()
        local total, pages = #w.provinces, math.ceil(#w.provinces / 20)
        expect(w.page == 1 and w.buttons.previous:IsDisabled(), "首页页码/上页权限错误")
        click(w.buttons.next)
        expect(w.page == 2 and w.rows[1].provinceId == fixture.pids[21], "下一页未绑定第21省")
        click(w.rows[1].button)
        expect(w.provinceId == fixture.pids[21] and w.provinceChoice:GetValue() == fixture.pids[21], "复用行按钮捕获旧省")
        near(select(2, w.scroll:GetScroll()), 0, "点省份行未回顶部")
        for _ = 3, pages do click(w.buttons.next) end
        expect(w.page == pages and w.buttons.next:IsDisabled(), "尾页边界错误")
        local remainder = total - (pages - 1) * 20
        for i, row in ipairs(w.rows) do
            expect(row == refs[i].row and row.button == refs[i].button and row.title == refs[i].title
                and row.summary == refs[i].summary, "分页重建第" .. i .. "行实例")
            expect(row.button:IsVisible() == (i <= remainder), "尾页第" .. i .. "行隐藏状态错误")
            expect((row.provinceId ~= nil) == (i <= remainder), "尾页隐藏行保留旧省ID")
        end
        expect(w.body:GetNumChildren() == bodyChildren and #w.rows == 20, "翻页增加了UI实例")
        w.buttons.next.props.onClick(w.buttons.next, nil)
        expect(w.page == pages, "过期下一页回调越界")
        for _ = 2, pages do click(w.buttons.previous) end
        expect(w.page == 1 and w.rows[1].provinceId == fixture.pids[1], "回首页未恢复原省行")
        expect(w.pageLabel:GetText() == string.format("1 / %d页 · %d省", pages, total), "页码标签未同步")
    end)
    case("04 单省建造真实扣公库/队列/重复点击/私库不能代扣", function()
        resetBuildings(1000)
        local w, p1, p2 = widgets(), fixture.pids[1], fixture.pids[2]
        local privateBefore = livingPerson(fixture.rulerId).personal.gold
        expect(not w.buttons.build:IsDisabled(), "合法单省建造被禁用")
        click(w.buttons.build)
        local state, def = Buildings.get(GS, p1), Catalog.get("market")
        equal(state.queue, { kind = "build", buildingId = "market", months = def.months, progress = 0,
            lastMonth = month(Time.getState()), payerId = fixture.fid, payerAccountId = "national:" .. key(fixture.fid),
            cost = def.cost, ownerId = fixture.fid }, "single.queue")
        expect(not state.buildings.market, "点击就免费建成")
        near(GS.factions[fixture.fid].gold, 1000 - def.cost, "单省建造扣款")
        near(GS.buildingState.accounts[key(fixture.fid)].construction, def.cost, "单省建造支出账")
        expect(w.buttons.build:IsDisabled(), "施工位占用后建造按钮未禁用")
        local before = readOnlySnapshot()
        click(w.buttons.build)
        w.buttons.build.props.onClick(w.buttons.build, nil)
        assertUnchanged(before, "同省重复建造")
        open(p2, "market")
        GS.factions[fixture.fid].gold = 0
        livingPerson(fixture.rulerId).personal.gold = 999
        click(w.buttons.build)
        expect(not Buildings.get(GS, p2).queue, "无公款仍施工")
        near(GS.factions[fixture.fid].gold, 0, "公库不足错误负余额")
        near(livingPerson(fixture.rulerId).personal.gold, 999, "从私库代扣")
        expect(w.feedback:GetText():find("公库不足", 1, true), "公库不足反馈缺失")
        livingPerson(fixture.rulerId).personal.gold = privateBefore
    end)
    case("05 真维修按钮报价/预付/保持损坏/共用施工位", function()
        resetBuildings(1000)
        local state = Buildings.get(GS, fixture.pids[1])
        state.buildings.market = { level = 1, condition = 50, active = true }
        refresh()
        local w = widgets()
        expect(not w.buttons.repair:IsDisabled(), "损坏建筑维修按钮禁用")
        expect(w.info:GetText():find("当前修复：15金 / 2个月", 1, true), "UI维修报价不符实际公式")
        click(w.buttons.repair)
        equal(state.queue, { kind = "repair", buildingId = "market", months = 2, progress = 0, amount = 50,
            cost = 15, payerId = fixture.fid, payerAccountId = "national:" .. key(fixture.fid),
            ownerId = fixture.fid, lastMonth = month(Time.getState()) }, "repair.queue")
        near(GS.factions[fixture.fid].gold, 985, "维修未预付15金")
        near(state.buildings.market.condition, 50, "维修点击就恢复完整度")
        near(GS.buildingState.accounts[key(fixture.fid)].repairs, 15, "维修支出账")
        expect(w.buttons.repair:IsDisabled() and w.buttons.build:IsDisabled(), "维修与建设未共用施工位")
        local before = readOnlySnapshot()
        w.buttons.repair.props.onClick(w.buttons.repair, nil)
        assertUnchanged(before, "重复维修")
    end)
    case("06 批量真实预算/300上限/100储备/跳过占领交战已有队列", function()
        resetBuildings(245)
        local ids, fid = fixture.pids, fixture.fid
        Buildings.get(GS, ids[1]).buildings.market = { level = 1, condition = 100, active = true }
        Buildings.get(GS, ids[2]).queue = { kind = "build", buildingId = "granary", months = 2, progress = 0,
            lastMonth = month(Time.getState()), payerId = fid, ownerId = fid, cost = 50 }
        local originalOccupation, originalBattle = GS.provinces[ids[3]].occupiedBy, GS.battles[ids[4]]
        GS.provinces[ids[3]].occupiedBy, GS.battles[ids[4]] = fixture.otherFid, {}
        local ok, err = xpcall(function()
            click(widgets().buttons.batchBuild)
            near(GS.factions[fid].gold, 125, "245公库批量应花120并留125")
            near(GS.buildingState.accounts[key(fid)].construction, 120, "批量支出账")
            expect(not Buildings.get(GS, ids[1]).queue and Buildings.get(GS, ids[2]).queue.buildingId == "granary", "已有建筑/施工被覆盖")
            expect(not Buildings.get(GS, ids[3]).queue and not Buildings.get(GS, ids[4]).queue, "敌占/交战省被施工")
            expect(Buildings.get(GS, ids[5]).queue.buildingId == "market" and Buildings.get(GS, ids[6]).queue.buildingId == "market", "合法省排序批量未生效")
            expect(not Buildings.get(GS, ids[7]).queue, "有限批量预算越界")
            expect(widgets().feedback:GetText():find("开工2省", 1, true), "实际批量反馈数量错误")
        end, debug.traceback)
        GS.provinces[ids[3]].occupiedBy, GS.battles[ids[4]] = originalOccupation, originalBattle
        assert(ok, err)
        resetBuildings(1000)
        click(widgets().buttons.batchBuild)
        near(GS.factions[fid].gold, 700, "批量300金上限")
        near(GS.buildingState.accounts[key(fid)].construction, 300, "300批量账")
        local count = 0
        for _, state in pairs(GS.buildingState.provinces) do if state.queue then count = count + 1 end end
        expect(count == 5, "60金建筑应仅5省开工")
        expect(not Buildings.get(GS, fixture.outsidePid).queue, "批量施工扩到辖区外")
    end)
    case("07 该省/全辖区auto真开关不扣款/敌占排除", function()
        resetBuildings()
        local w, fid, ids = widgets(), fixture.fid, fixture.pids
        local gold, private = GS.factions[fid].gold, livingPerson(fixture.rulerId).personal.gold
        click(w.buttons.maintenance)
        expect(Buildings.get(GS, ids[1]).autoMaintain == true, "该省维护开关未打开")
        expect(w.buttons.maintenance.props.text == "关闭该省自动维护", "维护按钮标签未同步")
        click(w.buttons.maintenance)
        expect(Buildings.get(GS, ids[1]).autoMaintain == false, "该省维护未关闭")
        local occupied = GS.provinces[ids[3]].occupiedBy
        GS.provinces[ids[3]].occupiedBy = fixture.otherFid
        local ok, err = xpcall(function()
            click(w.buttons.allOn)
            for _, pid in ipairs(ids) do expect(Buildings.get(GS, pid).autoMaintain == (pid ~= ids[3]), "全辖区开维护权限错误省" .. pid) end
            expect(not Buildings.get(GS, fixture.outsidePid).autoMaintain, "全辖区开关扩到外省")
            click(w.buttons.allOff)
            for _, pid in ipairs(ids) do expect(not Buildings.get(GS, pid).autoMaintain, "全辖区关维护遗漏省" .. pid) end
        end, debug.traceback)
        GS.provinces[ids[3]].occupiedBy = occupied
        assert(ok, err)
        near(GS.factions[fid].gold, gold, "维护开关扣公库")
        near(livingPerson(fixture.rulerId).personal.gold, private, "维护开关扣私库")
    end)
    case("07b auto实际分段预算/全国50上限/先付所有省维护/保留储备", function()
        resetBuildings(1000)
        local ids, fid, t = fixture.pids, fixture.fid, Time.getState()
        for i = 1, 7 do
            local state = Buildings.get(GS, ids[i])
            state.buildings.market = { level = 1, condition = 50, active = true }
            open(ids[i], "market")
            click(widgets().buttons.maintenance)
        end
        local stats = Buildings.processMonth(GS, t)
        near(stats.upkeep, 3.5, "7省正常维护")
        near(stats.repairs, 50, "全国自动修复应限50金")
        near(GS.factions[fid].gold, 946.5, "真实auto余额=1000-3.5-50")
        local ledger = GS.buildingState.accounts[key(fid)]
        near(ledger.upkeep, 3.5, "auto正常维护累计账")
        near(ledger.repairs, 50, "auto修复累计账")
        near(ledger.monthUpkeep, 3.5, "auto本月维护账")
        near(ledger.monthRepairs, 50, "auto本月修复账")
        for i = 1, 7 do
            local state = Buildings.get(GS, ids[i])
            near(state.buildings.market.condition, 50, "分段auto不能当月免费恢复省" .. ids[i])
            if i <= 5 then
                expect(state.queue and state.queue.kind == "repair" and state.queue.progress == 0, "未创建有预算auto队列")
                near(state.queue.cost, 10, "每省10金上限")
                near(state.queue.amount, 33, "60金集市在10预算下分段恢复33点")
                expect(state.queue.lastMonth == month(t) and state.queue.months == 1, "auto启动月份/工期")
            else expect(not state.queue and state.pauseReason ~= nil, "全国50金外仍自动修复") end
        end
        local before = readOnlySnapshot()
        expect(Buildings.processMonth(GS, t).duplicate, "auto同月去重失败")
        assertUnchanged(before, "auto同月重复不得再扣")
        resetBuildings(103)
        for i = 1, 7 do
            local state = Buildings.get(GS, ids[i])
            state.buildings.market = { level = 1, condition = 50, active = true }
            open(ids[i], "market")
            click(widgets().buttons.maintenance)
        end
        local limited = Buildings.processMonth(GS, Time.getState())
        near(limited.upkeep, 3.5, "不足储备时先付全部正常维护")
        near(limited.repairs, 0, "正常维护后不足100储备不得抢先auto")
        near(GS.factions[fid].gold, 99.5, "只付正常维护，auto不侵蚀储备")
        for i = 1, 7 do expect(not Buildings.get(GS, ids[i]).queue, "低储备auto创建队列") end
    end)
    case("07c 真收支行显示建筑维护-0.25，不四舍五入为—", function()
        resetBuildings(1000)
        local state = Buildings.get(GS, fixture.pids[1])
        state.buildings.granary = { level = 1, condition = 100, active = true }
        local stats = Buildings.processMonth(GS, Time.getState())
        near(stats.upkeep, 0.25, "仓廪真实维护0.25")
        GameUI.refreshEconomyPanel(GS)
        local found = false
        for _, row in ipairs(GameUI.refs.economyList.children) do
            local name = row:GetChildAt(1)
            if name and name.props.text == "建筑维护" then
                found = true
                expect(row:GetChildAt(2).props.text == "-0.25", "实际收支维护行0.25被隐藏/取整")
            end
        end
        expect(found, "真实经济面板缺建筑维护行")
    end)
    case("08 普通官职/查看外省/过期按钮六操作重新验权限", function()
        resetBuildings()
        local w = widgets()
        local ordinary = livingPerson(fixture.ordinaryId)
        -- 故意伪造标签以证它们不等于实际任命/财政授权；不改leaderId。
        ordinary.posts, ordinary.isRuler = { "丞相", "大将军" }, true
        expect(GS.setPlayerCharacter(ordinary.id), "不能显式切普通人物")
        local before = readOnlySnapshot()
        for _, name in ipairs({ "build", "batchBuild", "repair", "maintenance", "allOn", "allOff" }) do
            w.buttons[name].props.onClick(w.buttons[name], nil)
            assertUnchanged(before, "普通人物过期闭包" .. name)
        end
        refresh()
        for _, name in ipairs({ "build", "batchBuild", "repair", "maintenance", "allOn", "allOff" }) do
            expect(w.buttons[name]:IsDisabled(), "普通人物仍启用" .. name)
        end
        expect(Context.controlledFactionId(GS) == nil, "伪造职位标签获得全国公款权")
        expect(GS.inspectFaction(fixture.otherFid), "不能仅查看外国")
        refresh()
        expect(w.scope:GetText():find("仅查看：", 1, true), "外国查看误标管理辖区")
        expect(GS.playerCharacterId == ordinary.id and Context.controlledFactionId(GS) == nil, "查看国夺取命令权")
        ordinary.posts, ordinary.isRuler = nil, false
        expect(GS.setPlayerCharacter(fixture.rulerId), "不能切回国君")
        open(fixture.outsidePid, "market")
        expect(w.provinceId == fixture.outsidePid and w.provinceChoice:GetSelected().label:find("辖区外", 1, true), "外省未正确只读选择")
        expect(w.buttons.build:IsDisabled() and w.buttons.repair:IsDisabled() and w.buttons.maintenance:IsDisabled(), "外省单省操作启用")
        local outsideBefore = readOnlySnapshot()
        for _, name in ipairs({ "build", "repair", "maintenance" }) do w.buttons[name].props.onClick(w.buttons[name], nil) end
        assertUnchanged(outsideBefore, "外省单省闭包")
        for _, p in ipairs(w.provinces) do expect(p.id ~= fixture.outsidePid, "外省混入批量辖区") end
    end)
    case("09 省面板真入口读取最新省ID/不留原面板", function()
        resetBuildings()
        GameUI.hideBuildingsPanel()
        local r = GameUI.refs
        expect(r.rootPanel:FindById("provBuildingsBtn") == r.provBuildingsBtn, "省建筑入口不是真实例")
        for _, pid in ipairs({ fixture.pids[2], fixture.outsidePid }) do
            GameUI.hideBuildingsPanel()
            GameUI.showProvincePanel(pid, GS.provinces[pid])
            expect(r.provincePanel:IsVisible() and r.selectedProvinceId == pid, "省面板未选择当前省")
            click(r.provBuildingsBtn)
            expect(widgets().panel:IsVisible() and widgets().provinceId == pid and not r.provincePanel:IsVisible(), "省入口捕获旧省/未收起省面板")
        end
    end)
    case("10 公库/私库两项/普通人公库—/头像已删不反填", function()
        resetBuildings(1234)
        local r, ruler, ordinary = GameUI.refs, livingPerson(fixture.rulerId), livingPerson(fixture.ordinaryId)
        ruler.personal.gold, ordinary.personal.gold = 37.25, 19.75
        ruler.portraitKey, ordinary.portraitKey = "scholar", "wenwu"
        GameUI.openNavigation("self")
        GameUI.update(GS, Time)
        expect(r.topStats.gold.name:GetText() == "公库" and r.privateStats.name:GetText() == "私库", "不是公库/私库两项")
        expect(r.topStats.gold.value:GetText() == "1234" and r.privateStats.value:GetText() == "37.25", "君主公私库金额错误")
        expect(r.rootPanel:FindById("hudPrivateGold") == r.privateStats.value, "私库非实际HUD实例")
        -- 2026-11-29 头像素材已删：切换/刷新人物不能再冒出任何肖像控件。
        local function blank()
            for _, id in ipairs({ "navPortraitImage", "selfPortraitImage", "navPortrait", "selfPortrait", "selfChangePortraitBtn" }) do
                expect(r.rootPanel:FindById(id) == nil, "头像删除后仍有控件" .. id)
            end
        end
        blank()
        expect(GS.setPlayerCharacter(ordinary.id), "切普通人物失败")
        expect(GS.inspectFaction(fixture.otherFid), "只查看外国失败")
        for _ = 1, 3 do HUD.updatePortrait(r, GS); GameUI.update(GS, Time); blank() end
        expect(r.topStats.gold.value:GetText() == "—", "普通人物显示查看国公库")
        expect(r.privateStats.value:GetText() == "19.75", "私库不属于实际玩家人物")
        near(GS.factions[fixture.fid].gold, 1234, "身份/头像刷新影响公款")
        expect(ruler.portraitKey == "scholar" and ordinary.portraitKey == "wenwu", "留空错误删除旧portraitKey")
        expect(GS.setPlayerCharacter(ruler.id), "切回国君失败")
        GameUI.update(GS, Time); blank()
        GameUI.hideSelfPanel()
        click(r.privateStats.panel)
        expect(r.selfPanel:IsVisible(), "私库按钮未打开真实自身面板")
    end)
end

local function persistenceTests()
    case("11 Save.collect→cjson→ContinueGame两次保持队列/账/预算/科技", function()
        resetBuildings(2000)
        local f, ids = GS.factions[fixture.fid], fixture.pids
        local w = open(ids[1], "workshop")
        click(w.buttons.build)
        local repair = Buildings.get(GS, ids[2])
        repair.buildings.market = { level = 1, condition = 50, active = true }
        open(ids[2], "market")
        click(w.buttons.repair)
        click(w.buttons.maintenance)
        local build = Buildings.get(GS, ids[1])
        build.maintenanceLimit, build.reserve = 7, 123
        repair.maintenanceLimit, repair.reserve = 9, 145
        Buildings.get(GS, ids[3]).buildings.school = { level = 1, condition = 80, active = true }
        local damaged = Buildings.get(GS, ids[4])
        damaged.buildings.walls = { level = 1, condition = 0, active = false }
        damaged.autoMaintain, damaged.maintenanceLimit, damaged.reserve = false, 7, 167
        f.techs, f.research = {}, nil
        Tech.complete(GS, f, "barter")
        Tech.complete(GS, f, "slashburn")
        expect(Tech.startTech(GS, f, "market"), "真实科技前置/开研失败")
        f.research.fractionProgress = 0.37
        local t = Time.getState()
        local settlement = Buildings.processMonth(GS, t)
        expect(not settlement.duplicate and build.queue.progress == 0 and repair.queue.progress == 0, "开工当月提前施工")
        near(settlement.upkeep, 1.5, "现有集市/学舍真实维护费")
        expect(GS.buildingState.lastMonth == month(t), "状态缺lastMonth")
        local expected = copy(Save.collect(GS, t))
        expect(expected.buildingState ~= nil, "collect未保存建筑状态")
        equal(expected.factions[key(fixture.fid)].research, { id = "market", monthsLeft = 6, total = 6, fractionProgress = 0.37 }, "collect.research")
        equal(expected.factions[key(fixture.fid)].techs, { barter = true, slashburn = true }, "collect.techs")
        fixture.save = expected
        -- 无预先Time.init；独立普通month监听也必须在重复读档后保留。
        local witness = 0
        local function witnessMonth() witness = witness + 1 end
        Time.on("month", witnessMonth)
        for i = 1, 2 do
            ContinueGame(copy(expected))
            expect(GameUI.refs.buildingsWidgets ~= w, "ContinueGame没有按实际Loader重建UI")
            equal(GS.buildingState, expected.buildingState, "ContinueGame" .. i .. ".buildingState")
            equal(GS.factions[fixture.fid].techs, expected.factions[key(fixture.fid)].techs, "ContinueGame" .. i .. ".techs")
            equal(GS.factions[fixture.fid].research, expected.factions[key(fixture.fid)].research, "ContinueGame" .. i .. ".research")
            expect(GS.playerCharacterId == expected.playerCharacterId, "读档换了玩家人物")
            near(livingPerson(fixture.rulerId).personal.gold, expected.playerCharacterRecord.personal.gold, "读档私库")
            near(GS.factions[fixture.fid].gold, expected.factions[key(fixture.fid)].gold, "读档公库")
            equal(Time.getState(), expected.time, "ContinueGame" .. i .. ".time")
        end
        fixture.witness = function() return witness end
        fixture.witnessCallback = witnessMonth
        -- 同月调用不能改队列/完整度/开关/历史/账/lastStats，不能重复扣维护或修复。
        local before = readOnlySnapshot()
        expect(Buildings.processMonth(GS, Time.getState()).duplicate, "读档同月不去重")
        assertUnchanged(before, "读档同月process")
        equal(slotSnapshot(), slotsBefore, "两次ContinueGame不覆盖玩家槽")
    end)
    case("12 真实下一Time月仅一次全月监听/建筑与研究推进", function()
        expect(fixture.save ~= nil and fixture.witness ~= nil, "前序存档专项未完成，不能宣称自然月验证")
        local t, fid, ids = Time.getState(), fixture.fid, fixture.pids
        local nextMonth = month(t) + 1
        local beforeBuild, beforeRepair = Buildings.get(GS, ids[1]).queue.progress, Buildings.get(GS, ids[2]).queue.progress
        local originalProcess, originalTech, originalMonth = Buildings.processMonth, Tech.monthlyTick, OnNewMonth
        local buildingCalls, techCalls, monthCalls = 0, 0, 0
        ---@type table<string, any>
        local trace = {}
        Buildings.processMonth = function(g, ts)
            buildingCalls = buildingCalls + 1
            trace.goldBefore = g.factions[fid].gold
            trace.ledgerBefore = copy(g.buildingState.accounts[key(fid)])
            local result = originalProcess(g, ts)
            trace.goldAfter = g.factions[fid].gold
            trace.ledgerAfter = copy(g.buildingState.accounts[key(fid)])
            trace.result = result
            return result
        end
        Tech.monthlyTick = function(g) techCalls = techCalls + 1; return originalTech(g) end
        _G.OnNewMonth = function(ts) monthCalls = monthCalls + 1; return originalMonth(ts) end
        local ok, err = xpcall(function()
            Time.restore({ year = t.year, month = t.month, day = 30, hour = 23, speedIndex = 1, paused = false })
            local _, _, hoursPerSecond = Time.getSpeed()
            expect(hoursPerSecond > 0, "真实速度API缺小时速度")
            Time.update(1.01 / hoursPerSecond) -- 恰好跨一个小时，不用猜速度或直接调用OnNewMonth。
            Time.pause()
            expect(month(Time.getState()) == nextMonth and Time.getState().day == 1 and Time.getState().hour == 0, "真实时间未恰好跨月一小时")
            expect(monthCalls == 1 and buildingCalls == 1 and techCalls == 1 and fixture.witness() == 1,
                string.format("连续两次读档后监听重复：month=%d building=%d tech=%d witness=%d", monthCalls, buildingCalls, techCalls, fixture.witness()))
            expect(not trace.result.duplicate and GS.buildingState.lastMonth == nextMonth, "真实新月被误去重或lastMonth未推进")
            expect(Buildings.get(GS, ids[1]).queue.progress == beforeBuild + 1 and Buildings.get(GS, ids[2]).queue.progress == beforeRepair + 1, "真实月施工不是各一次")
            near(trace.goldBefore - trace.goldAfter, 1.5, "建筑阶段单次扣1.5金维护（不把随后经济收入冒充扣款结果）")
            near(trace.ledgerAfter.upkeep - trace.ledgerBefore.upkeep, 1.5, "真实月维护支出账重复")
            near(trace.ledgerAfter.construction, trace.ledgerBefore.construction, "真实新月重复收建设预付款")
            near(trace.ledgerAfter.repairs, trace.ledgerBefore.repairs, "真实新月重复收维修预付款")
            local r = GS.factions[fid].research
            expect(r and r.id == "market" and r.monthsLeft == 5 and r.total == 6, "真实科技基础月推进不是一次")
            near(r.fractionProgress, 0.45, "学舍80%运行新增0.08小数研究进度")
            equal(GS.factions[fid].techs, { barter = true, slashburn = true }, "真实月保留已研究")
            local before = readOnlySnapshot()
            expect(originalProcess(GS, Time.getState()).duplicate, "真实新月之后重复process不去重")
            assertUnchanged(before, "真实新月重复process")
        end, debug.traceback)
        Buildings.processMonth, Tech.monthlyTick, _G.OnNewMonth = originalProcess, originalTech, originalMonth
        Time.off("month", fixture.witnessCallback)
        Time.pause()
        assert(ok, err)
    end)
    case("13 旧档缺building/tech/research明确清前局", function()
        expect(fixture.save ~= nil, "缺新版存档fixture")
        local legacy = copy(fixture.save)
        legacy.buildingState = nil
        for _, f in pairs(legacy.factions) do f.techs, f.research = nil, nil end
        ContinueGame(legacy)
        expect(GS.buildingState ~= nil, "旧档未补建筑结构")
        expect(next(GS.buildingState.provinces) == nil and next(GS.buildingState.accounts) == nil
            and next(GS.buildingState.history) == nil, "旧档继承前局建筑/队列/账/历史")
        expect(GS.buildingState.lastMonth == nil and GS.buildingState.lastStats == nil, "旧档留前局月去重/统计")
        for fid, f in pairs(GS.factions) do
            expect(type(f.techs) == "table" and next(f.techs) == nil and f.research == nil, "旧档缺科技沿用前局国" .. fid)
        end
        near(Buildings.researchBonus(GS, fixture.fid), 0, "旧档继承前局学舍研究效果")
        expect(not Tech.isDone(GS.factions[fixture.fid], "barter"), "旧档仍完成前局科技")
    end)
    case("14 旧档显式空building/tech清前局/空研究不残留", function()
        expect(fixture.save ~= nil, "缺新版存档fixture")
        ContinueGame(copy(fixture.save)) -- 真正先恢复带施工/科技的局，不在空局自证清空。
        expect(Buildings.get(GS, fixture.pids[1]).queue ~= nil and GS.factions[fixture.fid].research ~= nil, "前局污染fixture未成立")
        local empty = copy(fixture.save)
        empty.buildingState = {}
        for _, f in pairs(empty.factions) do f.techs, f.research = {}, nil end
        ContinueGame(empty)
        expect(next(GS.buildingState.provinces) == nil and next(GS.buildingState.accounts) == nil
            and next(GS.buildingState.history) == nil and GS.buildingState.lastMonth == nil, "显式空建筑继承前局")
        for fid, f in pairs(GS.factions) do expect(next(f.techs) == nil and f.research == nil, "显式空科技/无在研继承前局国" .. fid) end
    end)
end

local function run()
    case("00 真实main开局和有跨页辖区", setup)
    if fixture.rulerId and fixture.ordinaryId and fixture.outsidePid then
        uiTests()
        persistenceTests()
    else
        failed = failed + 1
        failures[#failures + 1] = "SKIP 后续依赖fixture：真实开局条件未成立"
    end
    case("15 全程玩家10槽/最近槽/旧档迁移文件不变", function() equal(slotSnapshot(), slotsBefore, "playerSaveFiles") end)
    print(string.format("[BuildingIntegration] RESULT cases_pass=%d cases_fail=%d assertions=%d", passed, failed, assertions))
    print("[BuildingIntegration] NOT TESTED 手机触控/长局性能/完整战争链/私人产业与地区授权；headless不是像素截图验收")
    if failed == 0 then print("[BuildingIntegration] ALL PASS")
    else print("[BuildingIntegration] FAILED：保留失败，不改生产；不得以exit0当通过") end
end
function Start()
    slotsBefore = slotSnapshot()
    originalStart()
    SubscribeToEvent("Update", "HandleBuildingIntegration")
end
function HandleBuildingIntegration()
    frames = frames + 1
    if finished or frames < 18 then return end
    finished = true
    local ok, err = xpcall(run, debug.traceback)
    if not ok then print("[BuildingIntegration] FATAL " .. tostring(err)) end
    engine:Exit()
end
