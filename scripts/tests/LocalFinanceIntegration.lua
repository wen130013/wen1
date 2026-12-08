-- 地方财政真实main/UI/内存存读档集成专项。以BuildingIntegration为脚手架。
-- SHOT_MODE=1 UrhoXRuntime tests/LocalFinanceIntegration.lua -tapcode_dir=/workspace
-- -tool_mode -graphicsheadless -nosound。全程不调用玩家槽save/load/listSlots/迁移API。
-- Button:OnClick与Dropdown:SelectOption走真实回调；仅权限负例直调过期按钮闭包。
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local Time = require("core.TimeSystem")
local GameUI = require("ui.GameUI")
local UILib = require("urhox-libs/UI")
local Finance = require("systems.LocalFinance")
local Panel = require("ui.panels.LocalFinancePanel")
local BuildingPanel = require("ui.panels.BuildingsPanel")
local Buildings = require("systems.BuildingSystem")
local Characters = require("systems.CharacterSystem")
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
local function nationalId() return "national:" .. key(fixture.fid) end
local function localId(pid) return "local:" .. key(fixture.fid) .. ":" .. key(pid) end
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
    for k, v in pairs(expected) do equal(actual[k], v, path .. "." .. tostring(k)) end
    for k in pairs(actual) do expect(expected[k] ~= nil, path .. "出现额外字段" .. tostring(k)) end
end
local function case(name, fn)
    local before = assertions
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        passed = passed + 1
        print(string.format("[LocalFinanceIntegration] PASS %s (%d assertions)", name, assertions - before))
    else
        failed = failed + 1
        failures[#failures + 1] = name .. ": " .. tostring(err)
        print("[LocalFinanceIntegration] FAIL " .. failures[#failures])
    end
end

-- 只读十槽、最近槽和迁移文件；不以listSlots间接触发迁移/写入。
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
local function person(id) return assert(Context.find(GS, id), "真人ID不在当前世界" .. tostring(id)) end
---@return LocalFinancePanelWidgets
local function widgets()
    local w = GameUI.refs.localFinanceWidgets --[[@as LocalFinancePanelWidgets?]]
    assert(w, "真实LocalFinancePanel尚未创建")
    return w
end
---@return BuildingsPanelWidgets
local function buildingWidgets()
    local w = GameUI.refs.buildingsWidgets --[[@as BuildingsPanelWidgets?]]
    assert(w, "真实BuildingsPanel尚未创建")
    return w
end
local function refresh()
    GameUI.refreshLocalFinancePanel(GS, true)
    BuildingPanel.refresh(GameUI.refs, GS, true)
    GameUI.update(GS, Time)
end
---@param button Button
local function click(button)
    expect(button and type(button.props.onClick) == "function", "真实Button闭包不存在")
    button:OnClick(nil)
end
---@param dropdown Dropdown
local function selectValue(dropdown, value)
    local option
    for _, candidate in ipairs(dropdown.props.options or {}) do
        if candidate.value == value then option = candidate; break end
    end
    expect(option ~= nil, "真实Dropdown缺选项" .. tostring(value))
    expect(not dropdown.props.disabled, "合法Dropdown被disabled")
    dropdown:Open()
    expect(dropdown:IsOpen(), "真实Dropdown未展开")
    if not option then error("Dropdown选项丢失") end
    dropdown:SelectOption(option)
    expect(dropdown:GetValue() == value and not dropdown:IsOpen(), "Dropdown回调选择未生效或未关闭")
end
local function open(pid)
    -- showLocalFinancePanel是低层show，导航才负责互斥；测试主动打开前收起此前建筑。
    -- 否则两者并存，再点击财政→建筑会被openNavigation按已开状态toggle关闭。
    GameUI.hideBuildingsPanel()
    GameUI.showLocalFinancePanel(pid)
    return widgets()
end
local function account(id)
    return assert(Finance.resolve(GS, id), "真实公库不存在" .. tostring(id))
end
local function balance(pid) return account(localId(pid)).gold end
local function selectAccount(id)
    open()
    selectValue(widgets().accountChoice, id)
    expect(Finance.current(GS, GS.playerCharacterId).id == id and GS.playerPublicAccountId == id,
        "真实账户选择未落核心/当前公库字段")
end
local function appoint(pid, actorId)
    local w = open(pid)
    selectValue(w.actorChoice, actorId)
    expect(not w.buttons.assign:IsDisabled(), "合法县令任命被禁用")
    click(w.buttons.assign)
    local a = Finance.appointment(GS, pid)
    expect(a and a.active ~= false and a.actorId == actorId and a.factionId == fixture.fid
        and a.provinceId == pid and a.title == "县令", "真实任命未落正确真人/省份/县令")
    return a
end
local function grant(pid, amount)
    local w = open(pid)
    local button = w.buttons[amount == 100 and "grant100" or amount == 300 and "grant300" or "remit50"]
    expect(amount == 100 or amount == 300 or amount == -50, "测试拨款仅用真实UI三按钮")
    expect(not button:IsDisabled(), "合法拨款/上缴按钮disabled")
    local public, private, gold = balance(pid), person(GS.playerCharacterId).personal.gold, GS.factions[fixture.fid].gold
    click(button)
    near(balance(pid), public + amount, "地方同额拨款/上缴")
    near(GS.factions[fixture.fid].gold, gold - amount, "中央同额拨款/上缴")
    near(person(GS.playerCharacterId).personal.gold, private, "拨款/上缴错误影响私库")
end
local function reset(gold)
    expect(GS.setPlayerCharacter(fixture.rulerId), "不能恢复真实国君")
    GS.localFinanceState, GS.playerPublicAccountId, GS.buildingState = nil, nil, nil
    Finance.ensure(GS)
    Buildings.ensure(GS)
    -- 预建本fixture无建筑的空状态，避免只读面板懒查询get补空表被误判为非法施工。
    -- 不创建建筑/队列/预算；后续严格对完整buildingState逐字段比较。
    for _, pid in ipairs(fixture.pids) do Buildings.get(GS, pid) end
    Buildings.get(GS, fixture.outsidePid)
    GS.factions[fixture.fid].gold = gold or 2000
    person(fixture.rulerId).personal.gold, person(fixture.actorId).personal.gold = 37.25, 19.75
    GameUI.hideBuildingsPanel()
    open(fixture.pids[1])
    selectAccount(nationalId())
end
local function snapshot()
    local public, private = {}, {}
    for fid, f in pairs(GS.factions) do public[key(fid)] = f.gold end
    for _, id in ipairs({ fixture.rulerId, fixture.actorId }) do private[key(id)] = person(id).personal.gold end
    return { finance = copy(GS.localFinanceState), buildings = copy(GS.buildingState),
        public = public, private = private }
end
local function unchanged(before, text) equal(snapshot(), before, text) end
local function scopeIds(actorId)
    local out = {}
    for _, p in ipairs(Finance.scope(GS, actorId)) do out[#out + 1] = p.id end
    table.sort(out)
    return out
end

local function setup()
    Time.pause()
    expect(os.getenv("SHOT_MODE") == "1", "必须真实main SHOT_MODE=1")
    expect(not os.getenv("SHOT_LOAD") and not os.getenv("SHOT_EDITOR") and not os.getenv("SHOT_SELECT"), "不能调用其他main入口")
    local ruler = person(GS.playerCharacterId)
    fixture.initialFid = ruler.factionId
    fixture.initialCount = #Buildings.listProvinces(GS, ruler.factionId)
    local best, provinces
    -- 首选现世界百越；不改ownerId、不造27省，不硬编码真人或国家ID。
    for _, f in pairs(GS.factions) do
        local ps = Buildings.listProvinces(GS, f.id)
        if f.alive ~= false and f.leaderId and person(f.leaderId).alive ~= false and #ps > 20
            and (not provinces or #ps > #provinces) then best, provinces = f, ps end
    end
    expect(best and provinces and #provinces > 20, "实际世界没有跨20省分页真人国君")
    expect(GS.setPlayerCharacter(assert(best, "真实大辖区国家缺失").leaderId), "不能显式扮演现世界大辖区国君")
    best, provinces = assert(best), assert(provinces)
    fixture.fid, fixture.rulerId, fixture.pids = best.id, best.leaderId, {}
    for _, p in ipairs(provinces) do
        expect(GS.provinces[p.id] == p and p.ownerId == best.id, "fixture并非现世界真实正式领土")
        fixture.pids[#fixture.pids + 1] = p.id
    end
    for _, c in ipairs(best.characters or {}) do
        if c.id ~= best.leaderId and c.alive ~= false and c.factionId == best.id
            and (c.age or 0) >= 18 and c.gender == "男" then fixture.actorId = c.id; break end
    end
    expect(fixture.actorId ~= nil, "现世界没有真实可任成年人物")
    for fid, f in pairs(GS.factions) do
        if fid ~= best.id and f.alive ~= false and #Buildings.listProvinces(GS, fid) > 0 then
            fixture.otherFid, fixture.outsidePid = fid, Buildings.listProvinces(GS, fid)[1].id
            break
        end
    end
    expect(fixture.outsidePid ~= nil, "现世界无真实外省")
    fixture.centralPost = Characters.POSTS[1].id
    expect(Characters.appoint(GS, fixture.fid, fixture.centralPost, fixture.actorId), "真实人物无法兼已有中央职务")
    reset()
    print(string.format("[LocalFinanceIntegration] FIXTURE 原main国%d/%d省；显式切现世界%s国%d/真人国君%d/真人县令%d/%d省，不改地图归属",
        fixture.initialFid, fixture.initialCount, best.name or "未名", best.id, best.leaderId, fixture.actorId, #provinces))
end

local function uiTests()
    case("01 真导航与互斥/固定框地图遮挡/close关闭全部Dropdown", function()
        reset()
        local r, w = GameUI.refs, widgets()
        expect(r.rootPanel:FindById("topLocalFinanceBtn") == r.navButtons.localFinance, "财政入口不是实际导航Button")
        expect(r.rootPanel:FindById("localFinancePanel") == w.panel and r.localFinancePanel == w.panel, "财政面板不在真实UI树")
        expect(r.rootPanel:FindById("localFinancePanelBox") == w.box, "财政遮挡box不存在")
        for _, name in ipairs({ "accountChoice", "provinceChoice", "actorChoice" }) do
            expect(r.rootPanel:FindById("localFinance" .. name:gsub("^%l", string.upper)) == w[name], "下拉不是实际UI实例" .. name)
        end
        expect(#w.rows == 20 and r.rootPanel:FindById("localFinanceOverview_20") == w.rows[20].button, "不是20行固定实例池")
        GameUI.hideLocalFinancePanel()
        click(r.flagMenuBtn)
        click(r.navButtons.localFinance)
        expect(w.panel:IsVisible() and not r.navigation:IsVisible() and r.navigationActive == "localFinance", "政务→财政导航未互斥/高亮")
        UILib.Layout()
        local box = w.box:GetAbsoluteLayout()
        expect(box.w > 0 and box.h > 0 and GameUI.isPointOverPanel(box.x + box.w / 2, box.y + box.h / 2), "财政box中心地图点击穿透")
        for _, dropdown in ipairs({ w.accountChoice, w.provinceChoice, w.actorChoice }) do
            dropdown:Open()
            expect(dropdown:IsOpen(), "有选项真实Dropdown未展开")
            click(w.buttons.close)
            expect(not w.panel:IsVisible(), "关闭财政未隐藏面板")
            for _, d in ipairs({ w.accountChoice, w.provinceChoice, w.actorChoice }) do expect(not d:IsOpen(), "财政close留展开下拉") end
            open(fixture.pids[1])
        end
        w.provinceChoice:Open()
        click(r.flagMenuBtn)
        expect(r.navigation:IsVisible() and not w.panel:IsVisible() and not w.provinceChoice:IsOpen(), "国旗与财政不互斥")
        click(r.navButtons.localFinance)
        click(r.topBarSettingsBtn)
        expect(r.settingsOverlay:IsVisible() and not w.panel:IsVisible(), "设置与财政不互斥")
        click(r.navButtons.localFinance)
        expect(w.panel:IsVisible() and not r.settingsOverlay:IsVisible(), "财政未关闭设置")
        w.actorChoice:Open()
        click(r.navButtons.self)
        expect(r.selfPanel:IsVisible() and not w.panel:IsVisible() and not w.actorChoice:IsOpen(), "自身面板留下财政下拉")
        click(r.navButtons.localFinance)
        expect(w.panel:IsVisible() and not r.selfPanel:IsVisible(), "财政未关闭自身")
        -- 判box而非全屏overlay，框外仍应允许地图点击；关闭后也不留旧遮挡。
        local spareX, spareY = box.x / 2, box.y + box.h / 2
        expect(spareX < box.x and not GameUI.isPointOverPanel(spareX, spareY), "财政overlay吞框外地图")
        GameUI.hideLocalFinancePanel()
        GameUI.showProvincePanel(fixture.pids[1], GS.provinces[fixture.pids[1]])
        UILib.Layout()
        local provinceButton = r.provBuildingsBtn:GetAbsoluteLayout()
        expect(provinceButton.w > 0 and provinceButton.h > 0
            and GameUI.isPointOverPanel(provinceButton.x + provinceButton.w / 2, provinceButton.y + provinceButton.h / 2), "省面板建筑按钮地图穿透")
        expect(not GameUI.isPointOverPanel(UILib.GetWidth() - 2, UILib.GetHeight() / 2), "小省面板误吞整个地图")
        click(r.provBuildingsBtn)
        expect(buildingWidgets().panel:IsVisible() and buildingWidgets().provinceId == fixture.pids[1] and not r.provincePanel:IsVisible(), "省面板真实入口未进入当前省建筑")
        open(fixture.pids[1])
    end)
    case("02 20省分页控件复用/尾页清ID/真实行Button选择当前省", function()
        reset()
        local w, refs = widgets(), {}
        for i, row in ipairs(w.rows) do refs[i] = { row = row, button = row.button, title = row.title, summary = row.summary } end
        local children, total = w.body:GetNumChildren(), #w.provinces
        expect(total == #fixture.pids and total > 20 and w.page == 1 and w.buttons.previous:IsDisabled(), "现世界财政分页范围错误")
        click(w.buttons.next)
        expect(w.page == 2 and w.rows[1].provinceId == fixture.pids[21], "下一页未绑定真实第21省")
        click(w.rows[1].button)
        expect(w.provinceId == fixture.pids[21] and w.provinceChoice:GetValue() == fixture.pids[21], "行回调捕获旧省份")
        near(select(2, w.scroll:GetScroll()), 0, "选择省行不回顶部")
        local pages = math.ceil(total / 20)
        for _ = 3, pages do click(w.buttons.next) end
        expect(w.page == pages and w.buttons.next:IsDisabled(), "尾页不disabled")
        local remainder = total - (pages - 1) * 20
        for i, row in ipairs(w.rows) do
            expect(row == refs[i].row and row.button == refs[i].button and row.title == refs[i].title and row.summary == refs[i].summary, "翻页重建控件" .. i)
            expect(row.button:IsVisible() == (i <= remainder) and (row.provinceId ~= nil) == (i <= remainder), "尾页留旧行/旧省ID" .. i)
        end
        expect(w.body:GetNumChildren() == children, "翻页不断追加UI")
        w.buttons.next.props.onClick(w.buttons.next, nil)
        expect(w.page == pages, "旧下一页闭包越界")
        for _ = 2, pages do click(w.buttons.previous) end
        expect(w.page == 1 and w.rows[1].provinceId == fixture.pids[1], "回首页仍旧ID")
        expect(w.pageLabel:GetText() == string.format("1 / %d页 · %d省", pages, total), "财政页码未同步")
    end)
    case("03 任本人/真人兼职/同省一有效县令/替换不重置地方余额", function()
        reset(2000)
        local p1, p2 = fixture.pids[1], fixture.pids[2]
        local before, private = GS.factions[fixture.fid].gold, person(fixture.actorId).personal.gold
        local original, calls = Finance.appoint, 0
        Finance.appoint = function(g, authorityId, actorId, pid)
            calls = calls + 1
            expect(g == GS and authorityId == GS.playerCharacterId, "UI任命缓存了旧国君ID")
            return original(g, authorityId, actorId, pid)
        end
        local ok, err = xpcall(function()
            appoint(p1, fixture.rulerId)
            near(balance(p1), 0, "首次地方余额不为0")
            near(GS.factions[fixture.fid].gold, before, "任命偷拨国库")
            local first = Finance.appointment(GS, p1)
            expect(first.id ~= nil and first.provinceIds and first.provinceIds[1] == p1, "任命缺稳定ID/扩展provinceIds")
            grant(p1, 100)
            appoint(p1, fixture.actorId)
            expect(Finance.appointment(GS, p1).actorId == fixture.actorId, "同省替换未生效")
            near(balance(p1), 100, "换县令重建地方账户吞/复制资金")
            appoint(p2, fixture.actorId)
            expect(calls == 3, "真实Button未调用Finance.appoint三次")
            expect(person(fixture.actorId).posts[fixture.centralPost] == true, "县令任命顶掉真人既有中央兼职")
            near(person(fixture.actorId).personal.gold, private, "任命赠送私人金钱")
            local current = Finance.current(GS, fixture.rulerId)
            expect(current.id == nationalId() and current.kind == "national" and current.factionId == fixture.fid,
                "国库视图不是national稳定账户")
            near(current.gold, GS.factions[fixture.fid].gold, "国库账户重复资产不随真实余额")
        end, debug.traceback)
        Finance.appoint = original
        assert(ok, err)
    end)
    case("04 真拨100/300/上缴50守恒且不暗设留税/资金不足拒绝", function()
        reset(1000)
        local pid = fixture.pids[1]
        appoint(pid, fixture.actorId)
        local original, calls = Finance.transfer, 0
        Finance.transfer = function(g, authorityId, target, amount)
            calls = calls + 1
            expect(g == GS and authorityId == GS.playerCharacterId and target == pid, "转账UI不是实际当前国君/所选省")
            return original(g, authorityId, target, amount)
        end
        local ok, err = xpcall(function()
            grant(pid, 100); grant(pid, 300); grant(pid, -50)
            expect(calls == 3, "真实Button未调用transfer三次")
            near(balance(pid), 350, "地方拨款终值")
            near(GS.factions[fixture.fid].gold, 650, "中央守恒終值")
            near(balance(pid) + GS.factions[fixture.fid].gold, 1000, "拨款/上缴双计总资产")
            GS.factions[fixture.fid].gold = 0
            refresh()
            expect(widgets().buttons.grant100:IsDisabled() and widgets().buttons.grant300:IsDisabled(), "无国库仍可拨款")
            local before = snapshot()
            widgets().buttons.grant100.props.onClick(widgets().buttons.grant100, nil)
            unchanged(before, "无国库过期拨款闭包")
        end, debug.traceback)
        Finance.transfer = original
        assert(ok, err)
    end)
    case("05 三Dropdown展开刷新保options/scrollOffset_/不误回调", function()
        reset()
        for i = 1, 7 do appoint(fixture.pids[i], fixture.actorId) end
        open(fixture.pids[1]); UILib.Layout()
        local w = widgets()
        for _, name in ipairs({ "provinceChoice", "accountChoice", "actorChoice" }) do
            local dropdown = w[name] --[[@as Dropdown]]
            local options = dropdown.props.options
            dropdown:Open(); dropdown:OnWheel(0, -3)
            local offset, selected, candidate, pid = dropdown.scrollOffset_, GS.playerPublicAccountId, w.candidateId, w.provinceId
            if name ~= "actorChoice" then expect(offset > 0, "真实长Dropdown没有可滚动溢出" .. name) end
            local before = snapshot()
            for _ = 1, 3 do
                w.lastRefresh, w.lastChoices = -math.huge, -math.huge
                GameUI.refreshLocalFinancePanel(GS, true); GameUI.update(GS, Time)
            end
            expect(dropdown:IsOpen() and dropdown.props.options == options and dropdown.scrollOffset_ == offset, "展开刷新清真实滚动/选项" .. name)
            expect(GS.playerPublicAccountId == selected and w.candidateId == candidate and w.provinceId == pid, "刷新误触发选择回调" .. name)
            unchanged(before, "下拉刷新不应付款/任命" .. name)
            dropdown:Close(); refresh()
        end
        -- 打开时省名变化延后补刷新，不能为了最新文案吞掉当前滚动位置。
        local p, oldName = GS.provinces[fixture.pids[2]], GS.provinces[fixture.pids[2]].name
        w.provinceChoice:Open(); w.provinceChoice:OnWheel(0, -3)
        local oldOptions, offset = w.provinceChoice.props.options, w.provinceChoice.scrollOffset_
        p.name = oldName .. " [finance integration]"
        Panel.refresh(GameUI.refs, GS, true)
        expect(w.provinceChoice.props.options == oldOptions and w.provinceChoice.scrollOffset_ == offset, "省名变化展开时重建下拉")
        w.provinceChoice:Close(); Panel.refresh(GameUI.refs, GS, true)
        local found = false
        for _, option in ipairs(w.provinceChoice.props.options or {}) do if option.value == p.id then found = option.label:find("[finance integration]", 1, true) ~= nil end end
        p.name = oldName; refresh()
        expect(found, "关闭下拉后未补真实省名刷新")
        -- 身份切换时旧三个Dropdown必须收起，避免仍可从旧国君列表下任免/转账。
        for _, name in ipairs({ "accountChoice", "provinceChoice", "actorChoice" }) do
            expect(GS.setPlayerCharacter(fixture.rulerId)); open(fixture.pids[1])
            local dropdown = w[name] --[[@as Dropdown]]
            dropdown:Open()
            expect(dropdown:IsOpen(), "换人关闭fixture未真实展开" .. name)
            expect(GS.setPlayerCharacter(fixture.actorId)); GameUI.update(GS, Time)
            expect(not w.accountChoice:IsOpen() and not w.provinceChoice:IsOpen() and not w.actorChoice:IsOpen(),
                "换身份仍保留旧Dropdown" .. name)
            expect(Context.controlledFactionId(GS) == nil, "Dropdown换身份授全国权")
        end
    end)
    case("06 县令多任真账户选择/顶栏仍公私两钱/非gold国家资源不授地方权", function()
        reset()
        local p1, p2 = fixture.pids[1], fixture.pids[2]
        appoint(p1, fixture.actorId); appoint(p2, fixture.actorId)
        grant(p1, 300); grant(p2, 100)
        expect(GS.setPlayerCharacter(fixture.actorId), "无法显式扮演真实县令")
        selectAccount(localId(p1)); refresh()
        expect(Context.controlledFactionId(GS) == nil and GS.playerFactionId == nil, "县令获得playerFactionId全国权")
        equal(scopeIds(fixture.actorId), { p1 }, "县令当前scope仅一省")
        local r = GameUI.refs
        expect(r.topStats.gold.name:GetText() == "公库" and r.privateStats.name:GetText() == "私库", "新增第三钱栏或两栏名失真")
        expect(r.rootPanel:FindById("hudResource_gold") == r.topStats.gold.panel, "gold不是实际HUD点击入口")
        expect(r.topStats.gold.value:GetText() == "300" and r.privateStats.value:GetText() == "19.75", "县令公私库没有本人/当前账户")
        local before = snapshot()
        selectAccount(localId(p2)); refresh()
        expect(r.topStats.gold.value:GetText() == "100" and r.privateStats.value:GetText() == "19.75", "切兼任公库未刷新或动私库")
        equal(snapshot().buildings, before.buildings, "切换账户不改施工")
        equal(snapshot().public, before.public, "切换账户不搬中央资金")
        equal(snapshot().private, before.private, "切换账户不搬私人资金")
        near(balance(p1), 300, "切换公库不搬第一县余额")
        near(balance(p2), 100, "切换公库不搬第二县余额")
        equal(scopeIds(fixture.actorId), { p2 }, "切账户scope仍旧省/全部兼职省")
        local allowed = Finance.authorize(GS, fixture.actorId, p1)
        expect(not allowed, "选第二县公库仍准许第一县暗扣")
        expect(not Finance.select(GS, fixture.actorId, nationalId()), "县令可选全国国库")
        for _, a in ipairs(Finance.available(GS, fixture.actorId)) do expect(a.kind == "local", "县令available混入national") end
        GameUI.hideLocalFinancePanel(); click(r.topStats.gold.panel)
        expect(widgets().panel:IsVisible() and not r.economyPanel:IsVisible(), "地方gold点击错误打开全国经济权限面板")
        for resource, stat in pairs(r.topStats) do
            if resource ~= "gold" then
                GameUI.hideLocalFinancePanel(); click(stat.panel)
                expect(not widgets().panel:IsVisible() and Context.controlledFactionId(GS) == nil,
                    "非gold资源假冒地方财政入口/全国权" .. resource)
            end
        end
    end)
    case("07 建筑入口/单省建修维护只对应选定scope与payerAccountId", function()
        reset(2000)
        local p1, p2, p3 = fixture.pids[1], fixture.pids[2], fixture.pids[3]
        appoint(p1, fixture.actorId); appoint(p2, fixture.actorId)
        grant(p1, 300); grant(p2, 100)
        expect(GS.setPlayerCharacter(fixture.actorId), "扮县令失败")
        selectAccount(localId(p1))
        local r, w = GameUI.refs, widgets()
        click(w.buttons.buildings)
        local bw = buildingWidgets()
        expect(bw.panel:IsVisible() and not w.panel:IsVisible() and #bw.provinces == 1 and bw.provinces[1].id == p1, "财政→建筑仍列全国/全部兼职范围")
        expect(bw.provinceId == p1, "财政进入建筑没有使用当前账户县")
        selectValue(bw.buildingChoice, "market")
        expect(not bw.buttons.build:IsDisabled(), "有地方预算却不能合法建设")
        UILib.Layout()
        local buildingBox = bw.box:GetAbsoluteLayout()
        expect(GameUI.isPointOverPanel(buildingBox.x + buildingBox.w / 2, buildingBox.y + buildingBox.h / 2), "地方建筑box地图点击穿透")
        local national, private = GS.factions[fixture.fid].gold, person(fixture.actorId).personal.gold
        click(bw.buttons.build)
        local q = Buildings.get(GS, p1).queue
        expect(q and q.kind == "build" and q.progress == 0 and q.payerAccountId == localId(p1), "建设队列缺原稳定payerAccountId")
        near(q.cost, 60, "地方集市报价"); near(balance(p1), 240, "地方建设应付60")
        near(balance(p2), 100, "地方建设偷扣另一县")
        near(GS.factions[fixture.fid].gold, national, "地方建设偷扣nation")
        near(person(fixture.actorId).personal.gold, private, "地方建设偷扣private")
        click(bw.buttons.maintenance)
        expect(Buildings.get(GS, p1).autoMaintain, "地方单省自动维护未授权")
        selectAccount(localId(p2)); click(widgets().buttons.buildings)
        expect(#buildingWidgets().provinces == 1 and buildingWidgets().provinces[1].id == p2, "换公库建筑仍旧省列表")
        Buildings.get(GS, p2).buildings.market = { level = 1, condition = 50, active = true }
        BuildingPanel.refresh(r, GS, true)
        click(buildingWidgets().buttons.repair)
        expect(Buildings.get(GS, p2).queue.payerAccountId == localId(p2), "修复没稳定地方付款账户")
        near(balance(p2), 85, "地方修复实付15")
        GameUI.showBuildingsPanel(p3); BuildingPanel.refresh(r, GS, true)
        local before = snapshot()
        for _, name in ipairs({ "build", "repair", "maintenance" }) do
            expect(buildingWidgets().buttons[name]:IsDisabled(), "无scope省仍可" .. name)
            buildingWidgets().buttons[name].props.onClick(buildingWidgets().buttons[name], nil)
        end
        unchanged(before, "辖区外旧Button重新验scope")
        expect(Context.controlledFactionId(GS) == nil and GS.playerFactionId == nil, "地方建筑入口授全国权")
    end)
    case("08 县令批量只当前scope/余额不足不nation或private代扣", function()
        reset(2000)
        local p1, p2 = fixture.pids[1], fixture.pids[2]
        appoint(p1, fixture.actorId); appoint(p2, fixture.actorId)
        grant(p1, 100); grant(p2, 300)
        expect(GS.setPlayerCharacter(fixture.actorId))
        selectAccount(localId(p1)); click(widgets().buttons.buildings)
        local bw = buildingWidgets()
        selectValue(bw.buildingChoice, "school") -- 100金学舍，无地方储备可供批量，单省可足额预付。
        local before = snapshot()
        click(bw.buttons.batchBuild)
        unchanged(before, "100地方储备不能跨县/国库批量消费")
        click(bw.buttons.build)
        near(balance(p1), 0, "单省足额预付100")
        expect(Buildings.get(GS, p1).queue.payerAccountId == localId(p1), "学舍队列不是选中地方账户")
        GameUI.showBuildingsPanel(p2); BuildingPanel.refresh(GameUI.refs, GS, true)
        selectValue(bw.buildingChoice, "market")
        local refused = snapshot()
        bw.buttons.build.props.onClick(bw.buttons.build, nil)
        unchanged(refused, "选空第一县账户不能暗扣第二县")
        selectAccount(localId(p2)); click(widgets().buttons.buildings)
        bw = buildingWidgets(); selectValue(bw.buildingChoice, "market")
        local gold = GS.factions[fixture.fid].gold
        click(bw.buttons.batchBuild)
        expect(Buildings.get(GS, p2).queue and Buildings.get(GS, p2).queue.payerAccountId == localId(p2), "地方有预算批量没有实际执行")
        near(balance(p2), 240, "地方单省scope批量实付60")
        near(GS.factions[fixture.fid].gold, gold, "地方批量代扣national")
        click(bw.buttons.allOn)
        expect(Buildings.get(GS, p2).autoMaintain and not Buildings.get(GS, p1).autoMaintain, "全scope维护扩大到全部兼职县")
        click(bw.buttons.allOff)
        expect(not Buildings.get(GS, p2).autoMaintain, "scope维护关闭无效")
    end)
    case("08b 正常维护不fallback/多个地方账户仍共享全国50修复上限", function()
        reset(3000)
        for i = 1, 7 do
            local pid = fixture.pids[i]
            appoint(pid, fixture.actorId); grant(pid, 300)
        end
        local national = GS.factions[fixture.fid].gold
        expect(GS.setPlayerCharacter(fixture.actorId))
        for i = 1, 7 do
            local pid = fixture.pids[i]
            selectAccount(localId(pid)); click(widgets().buttons.buildings)
            Buildings.get(GS, pid).buildings.market = { level = 1, condition = 50, active = true }
            BuildingPanel.refresh(GameUI.refs, GS, true)
            click(buildingWidgets().buttons.maintenance)
        end
        local stats = Buildings.processMonth(GS, Time.getState())
        near(stats.upkeep, 3.5, "七县先付各0.5正常维护")
        near(stats.repairs, 50, "七个地方账户不得各复制全国50预算")
        near(GS.factions[fixture.fid].gold, national, "地方自动修复偷扣national")
        for i = 1, 7 do
            local state, pid = Buildings.get(GS, fixture.pids[i]), fixture.pids[i]
            near(balance(pid), i <= 5 and 289.5 or 299.5, "第" .. i .. "县实付维护及修复")
            if i <= 5 then
                expect(state.queue and state.queue.kind == "repair" and state.queue.payerAccountId == localId(pid), "自动修复付款不是本县稳定账户")
                near(state.queue.cost, 10, "本县自动修复10上限")
            else expect(not state.queue, "全国50外仍开修复") end
        end
        reset(2000)
        local pid = fixture.pids[1]
        appoint(pid, fixture.actorId)
        Buildings.get(GS, pid).buildings.granary = { level = 1, condition = 100, active = true }
        person(fixture.actorId).personal.gold = 999
        local gold = GS.factions[fixture.fid].gold
        local noFunds = Buildings.processMonth(GS, Time.getState())
        near(noFunds.upkeep, 0, "空地方公库维护应停止")
        near(balance(pid), 0, "地方不足不能负债")
        near(GS.factions[fixture.fid].gold, gold, "地方正常维护暗扣national")
        near(person(fixture.actorId).personal.gold, 999, "地方正常维护暗扣private")
        local granary = Buildings.get(GS, pid).buildings.granary
        expect(granary.active == false and granary.condition == 99, "没付维护仍免费运行")
    end)
    case("09 换人过期任免拨款闭包重验/离任留公款/未任者无权", function()
        reset()
        local p1 = fixture.pids[1]
        appoint(p1, fixture.actorId); grant(p1, 100)
        expect(GS.setPlayerCharacter(fixture.actorId)); selectAccount(localId(p1))
        click(widgets().buttons.buildings)
        selectValue(buildingWidgets().buildingChoice, "market"); click(buildingWidgets().buttons.build)
        local oldQueue = copy(Buildings.get(GS, p1).queue)
        expect(oldQueue and oldQueue.payerAccountId == localId(p1), "离任fixture未真实地方预付队列")
        expect(GS.setPlayerCharacter(fixture.rulerId)); open(p1)
        local w, oldButtons = widgets(), {}
        for _, name in ipairs({ "assign", "dismiss", "grant100", "grant300", "remit50" }) do oldButtons[name] = w.buttons[name] end
        expect(GS.setPlayerCharacter(fixture.actorId))
        refresh() -- 先完成合法人物/账户显示同步，之后才比较旧国君闭包是否擅自改变资金/任命。
        local before = snapshot()
        for name, button in pairs(oldButtons) do button.props.onClick(button, nil); unchanged(before, "县令旧国君闭包" .. name) end
        refresh()
        for name, button in pairs(oldButtons) do expect(button:IsDisabled(), "县令仍启用国君操作" .. name) end
        expect(GS.setPlayerCharacter(fixture.rulerId)); open(p1)
        click(w.buttons.dismiss)
        local a = Finance.appointment(GS, p1)
        expect(not a or a.active == false, "罢免后仍有效任命")
        near(balance(p1), 40, "罢免搬走县公款或重复退已付队列")
        equal(Buildings.get(GS, p1).queue, oldQueue, "离任预付队列仍属原稳定公共账户")
        near(person(fixture.actorId).personal.gold, 19.75, "离任公款进私库")
        expect(person(fixture.actorId).posts[fixture.centralPost] == true, "罢县令误卸中央兼职")
        expect(GS.setPlayerCharacter(fixture.actorId)); refresh()
        expect(Finance.current(GS, fixture.actorId) == nil and #Finance.available(GS, fixture.actorId) == 0, "离任仍取地方公库")
        expect(not Finance.authorize(GS, fixture.actorId, p1), "离任仍授权建设")
        GameUI.showBuildingsPanel(p1); BuildingPanel.refresh(GameUI.refs, GS, true)
        local denied = snapshot()
        buildingWidgets().buttons.build.props.onClick(buildingWidgets().buttons.build, nil)
        unchanged(denied, "离任旧建筑闭包")
        GameUI.update(GS, Time)
        expect(GameUI.refs.topStats.gold.value:GetText() == "—", "未任官员仍显示公库")
    end)
    case("10 敌占/正式割让即刻拒权限，不等月结/队列退款原稳定公库", function()
        reset(2000)
        local pid = fixture.pids[1]
        appoint(pid, fixture.actorId); grant(pid, 300)
        expect(GS.setPlayerCharacter(fixture.actorId)); selectAccount(localId(pid)); click(widgets().buttons.buildings)
        selectValue(buildingWidgets().buildingChoice, "market"); click(buildingWidgets().buttons.build)
        local q = Buildings.get(GS, pid).queue
        expect(q and q.payerAccountId == localId(pid), "退款fixture没有真实已付队列")
        if GS.playerCharacterId == fixture.rulerId then
            selectAccount(localId(pid))
        end
        local national, other, private = GS.factions[fixture.fid].gold, GS.factions[fixture.otherFid].gold, person(fixture.actorId).personal.gold
        local p, occupied, owner = GS.provinces[pid], GS.provinces[pid].occupiedBy, GS.provinces[pid].ownerId
        local ok, err = xpcall(function()
            p.occupiedBy = fixture.otherFid
            expect(not Finance.authorize(GS, fixture.actorId, pid) and not Buildings.canManage(GS, fixture.actorId, pid), "敌占须即时拒绝，不等month")
            near(account(localId(pid)).gold, 240, "敌占只读原公库余额不能搬运资金")
            local before = snapshot()
            buildingWidgets().buttons.maintenance.props.onClick(buildingWidgets().buttons.maintenance, nil)
            unchanged(before, "敌占过期维护")
            p.occupiedBy = occupied
            expect(Finance.authorize(GS, fixture.actorId, pid), "解除敌占有效任命不能恢复使用")
            p.ownerId = fixture.otherFid
            expect(not Finance.authorize(GS, fixture.actorId, pid) and not Buildings.canManage(GS, fixture.actorId, pid), "正式割让即时失权")
            expect(not Buildings.get(GS, pid).queue, "正式割让即时reconcile未取消原付款队列")
            -- 销户：残款240及未施工60守恒退原nation；稳定closed机构不消失，不退新owner/私库。
            local financeState = assert(GS.localFinanceState) --[[@as table]]
            local stored = assert(financeState.accounts[localId(pid)], "割让删除稳定原付款机构")
            expect(stored.closed == true and stored.refundAccountId == nationalId(), "销户丢原公共退款去向")
            near(stored.gold, 0, "销户归还后仍复制地方余额")
            near(GS.factions[fixture.fid].gold, national + 300, "地方销户残款及未施工款未退原国库")
            near(GS.factions[fixture.otherFid].gold, other, "旧地方退款送给新owner")
            near(person(fixture.actorId).personal.gold, private, "退款进入个人遗产/钱包")
            expect(not Finance.authorize(GS, fixture.actorId, pid), "退款后旧县令恢复权限")
            local afterRefund = GS.factions[fixture.fid].gold
            Buildings.processMonth(GS, Time.getState())
            near(GS.factions[fixture.fid].gold, afterRefund, "月结重复退款原国库")
        end, debug.traceback)
        p.occupiedBy, p.ownerId = occupied, owner
        assert(ok, err)
    end)
end

local function persistenceTests()
    case("11 Save.collect→cjson→ContinueGame连续两次，无预清监听", function()
        reset(2000)
        local p1, p2 = fixture.pids[1], fixture.pids[2]
        appoint(p1, fixture.actorId); appoint(p2, fixture.actorId)
        grant(p1, 300); grant(p2, 300)
        expect(GS.setPlayerCharacter(fixture.actorId)); selectAccount(localId(p1))
        click(widgets().buttons.buildings)
        selectValue(buildingWidgets().buildingChoice, "workshop"); click(buildingWidgets().buttons.build)
        Buildings.get(GS, p1).buildings.granary = { level = 1, condition = 100, active = true }
        selectAccount(localId(p2)); click(widgets().buttons.buildings)
        selectValue(buildingWidgets().buildingChoice, "market")
        Buildings.get(GS, p2).buildings.market = { level = 1, condition = 50, active = true }
        BuildingPanel.refresh(GameUI.refs, GS, true)
        click(buildingWidgets().buttons.repair); click(buildingWidgets().buttons.maintenance)
        local settlement = Buildings.processMonth(GS, Time.getState())
        near(settlement.upkeep, 0.75, "地方首月真实仓廪/集市维护0.75")
        near(balance(p1), 209.75, "地方一已付90建设及0.25维护")
        near(balance(p2), 284.5, "地方二已付15修复及0.5维护")
        expect(Buildings.get(GS, p1).queue.progress == 0 and Buildings.get(GS, p2).queue.progress == 0, "下单月提前施工")
        local expected = copy(Save.collect(GS, Time.getState()))
        expect(expected.localFinanceState and expected.playerPublicAccountId == localId(p2), "真实collect丢地方状态/选中公库")
        fixture.save = expected
        local witness = 0
        local function witnessMonth() witness = witness + 1 end
        Time.on("month", witnessMonth)
        local old = widgets()
        for i = 1, 2 do
            ContinueGame(copy(expected)) -- 不Time.init、不清监听、不写槽。
            expect(GameUI.refs.localFinanceWidgets ~= old, "实际ContinueGame未重建UI")
            old = widgets()
            equal(GS.localFinanceState, expected.localFinanceState, "ContinueGame" .. i .. ".localFinanceState")
            equal(GS.buildingState, expected.buildingState, "ContinueGame" .. i .. ".buildingState")
            expect(GS.playerCharacterId == fixture.actorId and GS.playerPublicAccountId == localId(p2), "读档改玩家/丢当前公库")
            expect(Context.controlledFactionId(GS) == nil and GS.playerFactionId == nil, "读县令档盲绑新君/授全国权")
            near(Finance.current(GS, fixture.actorId).gold, 284.5, "读档当前地方余额")
            near(GS.factions[fixture.fid].gold, expected.factions[key(fixture.fid)].gold, "读档复制中央款")
            near(person(fixture.actorId).personal.gold, expected.playerCharacterRecord.personal.gold, "读档复制私库")
            equal(scopeIds(fixture.actorId), { p2 }, "读档选中scope")
            equal(Time.getState(), expected.time, "ContinueGame" .. i .. ".time")
        end
        fixture.witness, fixture.witnessCallback = function() return witness end, witnessMonth
        local before = snapshot()
        expect(Buildings.processMonth(GS, Time.getState()).duplicate, "读档同月维护不幂等")
        unchanged(before, "读档同月不能重复扣地方维护")
        equal(slotSnapshot(), slotsBefore, "连续读档不写十槽")
    end)
    case("12 下一自然Time月只一次回调/地方施工与维护/省税不双计", function()
        expect(fixture.save and fixture.witness, "前序持久专项未完成，不能自证自然月")
        local t, p1, p2, fid = Time.getState(), fixture.pids[1], fixture.pids[2], fixture.fid
        local nextMonth = month(t) + 1
        local originalProcess, originalMonth, originalTech = Buildings.processMonth, OnNewMonth, Tech.monthlyTick
        local buildingCalls, monthCalls, techCalls = 0, 0, 0
        ---@type table<string, any>
        local trace = {}
        Buildings.processMonth = function(g, ts)
            buildingCalls = buildingCalls + 1
            trace.nationalBefore, trace.firstBefore, trace.secondBefore = g.factions[fid].gold, balance(p1), balance(p2)
            local result = originalProcess(g, ts)
            trace.nationalAfter, trace.firstAfter, trace.secondAfter, trace.result = g.factions[fid].gold, balance(p1), balance(p2), result
            return result
        end
        _G.OnNewMonth = function(ts) monthCalls = monthCalls + 1; return originalMonth(ts) end
        Tech.monthlyTick = function(g) techCalls = techCalls + 1; return originalTech(g) end
        local ok, err = xpcall(function()
            Time.restore({ year = t.year, month = t.month, day = 30, hour = 23, speedIndex = 1, paused = false })
            local _, _, hoursPerSecond = Time.getSpeed()
            expect(hoursPerSecond > 0, "实际时钟速度无效")
            Time.update(1.01 / hoursPerSecond)
            Time.pause()
            expect(month(Time.getState()) == nextMonth and Time.getState().day == 1 and Time.getState().hour == 0, "真实时钟未恰跨一小时入新月")
            expect(monthCalls == 1 and buildingCalls == 1 and techCalls == 1 and fixture.witness() == 1,
                string.format("两次读档后重复监听 month=%d buildings=%d tech=%d witness=%d", monthCalls, buildingCalls, techCalls, fixture.witness()))
            expect(not trace.result.duplicate and GS.buildingState.lastMonth == nextMonth, "自然新月被误去重")
            expect(Buildings.get(GS, p1).queue.progress == 1 and Buildings.get(GS, p2).queue.progress == 1, "施工自然月不是各推进一次")
            near(trace.firstBefore - trace.firstAfter, 0.25, "第一个公库维护0.25重复/漏扣")
            near(trace.secondBefore - trace.secondAfter, 0.5, "第二个公库维护0.5重复/漏扣")
            near(trace.nationalAfter, trace.nationalBefore, "地方维护阶段暗扣national")
            near(balance(p1), trace.firstAfter, "税仍全国口径时地方收到额外/重复税")
            near(balance(p2), trace.secondAfter, "税仍全国口径时第二县重复收入")
            local before = snapshot()
            expect(originalProcess(GS, Time.getState()).duplicate, "自然月后重复process不幂等")
            unchanged(before, "新月重复不得二次扣维护/重复推进")
        end, debug.traceback)
        Buildings.processMonth, _G.OnNewMonth, Tech.monthlyTick = originalProcess, originalMonth, originalTech
        Time.off("month", fixture.witnessCallback)
        Time.pause()
        assert(ok, err)
    end)
    case("13 旧档缺localFinance/选中账户明确清前局不残权", function()
        expect(fixture.save, "缺真实新版财政档")
        local legacy = copy(fixture.save)
        legacy.localFinanceState, legacy.playerPublicAccountId = nil, nil
        ContinueGame(legacy)
        expect(Finance.current(GS, fixture.actorId) == nil and #Finance.available(GS, fixture.actorId) == 0, "旧档残留前局县令公库权")
        expect(not Finance.appointment(GS, fixture.pids[1]) and not Finance.appointment(GS, fixture.pids[2]), "旧档继承前局任命")
        expect(not Finance.authorize(GS, fixture.actorId, fixture.pids[2]) and GS.playerPublicAccountId == nil, "旧档仍选前局账户/授权")
        expect(GS.playerCharacterId == fixture.actorId and GS.playerFactionId == nil, "旧档县令无任命却改绑国君")
    end)
end
local function run()
    case("00 真实main/当前世界真人/跨页真实百越fixture", setup)
    if fixture.rulerId and fixture.actorId and fixture.outsidePid then uiTests(); persistenceTests()
    else
        failed = failed + 1
        failures[#failures + 1] = "SKIP 后续：真实fixture未成立，不宣称通过"
    end
    case("14 全程十槽/最近槽/迁移文件只读前后不变", function() equal(slotSnapshot(), slotsBefore, "playerSaveFiles") end)
    print(string.format("[LocalFinanceIntegration] RESULT cases_pass=%d cases_fail=%d assertions=%d", passed, failed, assertions))
    print("[LocalFinanceIntegration] NOT TESTED 手机触控/长期性能/完整战争/职业AI与后代接续；本文件只财政集成")
    if failed == 0 then print("[LocalFinanceIntegration] ALL PASS")
    else print("[LocalFinanceIntegration] FAILED：保留实际失败，不修改生产或放宽断言；exit0不是PASS") end
end
function Start()
    slotsBefore = slotSnapshot()
    originalStart()
    SubscribeToEvent("Update", "HandleLocalFinanceIntegration")
end
function HandleLocalFinanceIntegration()
    frames = frames + 1
    if finished or frames < 18 then return end
    finished = true
    local ok, err = xpcall(run, debug.traceback)
    if not ok then print("[LocalFinanceIntegration] FATAL " .. tostring(err)) end
    engine:Exit()
end
