-- 职业真实main集成：实际自身面板/按钮/下拉→内存Save→两次ContinueGame/各自然下一月。
-- SHOT_MODE=1必需；不运行build，不覆盖任何玩家槽，不在测试预清Time监听。
-- 只透明包裹观察真实系统，不伪造付款/课程/经济/军令的返回值。
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local Prof = require("systems.ProfessionSystem")
local PersonAI = require("systems.PersonAI")
local Finance = require("systems.LocalFinance")
local Buildings = require("systems.BuildingSystem")
local Catalog = require("data.Buildings")
local Military = require("systems.MilitarySystem")
local Time = require("core.TimeSystem")
local GameUI = require("ui.GameUI")
local UILib = require("urhox-libs/UI")
local Panel = require("ui.panels.ProfessionPanel")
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
local function key(id) return string.format("%.0f", id) end
local function localId(pid) return "local:" .. key(fixture.fid) .. ":" .. key(pid) end
local function month(t) return math.floor(t.year * 12 + t.month) end
local function expect(ok, message)
    assertions = assertions + 1
    assert(ok, message)
end
local function near(actual, expected, message)
    expect(type(actual) == "number" and type(expected) == "number" and math.abs(actual - expected) < 1e-6,
        message .. "; actual=" .. tostring(actual) .. " expected=" .. tostring(expected))
end
local function equal(actual, expected, path)
    if type(expected) ~= "table" then
        if type(expected) == "number" then near(actual, expected, path)
        else expect(actual == expected, path .. ": " .. tostring(actual) .. " ~= " .. tostring(expected)) end
        return
    end
    expect(type(actual) == "table", path .. "不是表")
    for k, v in pairs(expected) do equal(actual[k], v, path .. "." .. tostring(k)) end
    for k in pairs(actual) do expect(expected[k] ~= nil, path .. "多字段" .. tostring(k)) end
end
local function case(name, fn)
    local before = assertions
    local ok, err = xpcall(fn, debug.traceback)
    if ok then passed = passed + 1; print(string.format("[ProfessionIntegration] PASS %s (%d assertions)", name, assertions - before))
    else failed = failed + 1; failures[#failures + 1] = name .. ": " .. tostring(err); print("[ProfessionIntegration] FAIL " .. failures[#failures]) end
end
-- 不调用Save.listSlots/load/save（可能迁移旧槽/写最近槽）；文件存在/内容仅FILE_READ。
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
---@return ProfessionPanelWidgets
local function widgets()
    return assert(GameUI.refs.professionWidgets, "职业控件未接真实UI树") --[[@as ProfessionPanelWidgets]]
end
local function refresh()
    widgets().lastRefresh = -math.huge
    Panel.refresh(GameUI.refs, GS)
    GameUI.update(GS, Time)
end
---@param button Button
local function click(button)
    expect(button and type(button.props.onClick) == "function", "真实按钮不存在")
    button:OnClick(nil)
end
---@param dropdown Dropdown
local function choose(dropdown, value)
    local selected
    for _, option in ipairs(dropdown.props.options or {}) do
        if option.value == value then selected = option; break end
    end
    expect(selected ~= nil, "真实下拉缺选项" .. tostring(value))
    dropdown:Open(); dropdown:SelectOption(selected)
    expect(dropdown:GetValue() == value and not dropdown:IsOpen(), "真实下拉选择未生效或未关闭")
end
local function person(id) return assert(Family.live(GS, id), "现世界人物不在活表" .. tostring(id)) end
local function task(id) return Family.task(GS, person(id)) end
local function bind(id)
    expect(GS.setPlayerCharacter(id), "不能显式切当前真实人物")
    GameUI.showSelfPanel(); refresh()
end
local function stateSnapshot()
    local national, personal = {}, {}
    for fid, f in pairs(GS.factions) do national[key(fid)] = { gold = f.gold, food = f.food } end
    for _, c in ipairs(Family.people(GS, true)) do personal[key(c.id)] = copy(c.personal) end
    return { family = copy(GS.familyState), localFinance = copy(GS.localFinanceState),
        buildings = copy(GS.buildingState), national = national, personal = personal,
        selected = GS.playerPublicAccountId, actor = GS.playerCharacterId }
end
local function restoreSeed()
    expect(fixture.seed ~= nil, "缺真实main内存seed")
    ContinueGame(copy(fixture.seed)) -- 不预清Time；每次按真实Loader恢复新持久根。
    Time.pause(); GameUI.showSelfPanel(); refresh()
end
local function setup()
    expect(os.getenv("SHOT_MODE") == "1", "必须真实main SHOT_MODE=1")
    expect(not os.getenv("SHOT_LOAD") and not os.getenv("SHOT_EDITOR") and not os.getenv("SHOT_SELECT"), "不允许其他main测试入口")
    Time.pause(); Family.ensure(GS); Prof.ensure(GS)
    local best, bestProvinces, bestPeople
    for _, f in pairs(GS.factions) do
        local ruler = f.leaderId and Family.live(GS, f.leaderId)
        if f.alive ~= false and ruler and (ruler.age or 0) >= 18 then
            local ps, adults = Buildings.listProvinces(GS, f.id), {}
            for _, c in ipairs(Family.people(GS)) do
                local home = Family.household(GS, c)
                if c.factionId == f.id and c.id ~= ruler.id and (c.age or 0) >= 18 and not c.training_
                    and home and #home.members == 1 and Family.cost(GS, home) == 0.5 then adults[#adults + 1] = c end
            end
            if #ps > 20 and #adults >= 2 and (not bestProvinces or #ps > #bestProvinces) then
                best, bestProvinces, bestPeople = f, ps, adults
            end
        end
    end
    expect(best and bestProvinces and bestPeople, "真实世界缺>20省且2位成年人物国，不能伪造分页fixture")
    fixture.fid, fixture.rulerId = best.id, best.leaderId
    fixture.teacherId, fixture.studentId = bestPeople[1].id, bestPeople[2].id
    fixture.p1, fixture.p2 = bestProvinces[1].id, bestProvinces[2].id
    fixture.pids = {}
    for _, p in ipairs(bestProvinces) do fixture.pids[#fixture.pids + 1] = p.id end
    for _, id in ipairs({ fixture.teacherId, fixture.studentId }) do
        local c = person(id)
        c.posts, c.isRuler, c.training_ = nil, false, nil
        c.personal.provinceId, c.personal.gold, c.personal.stress = fixture.p1, 50, 0
        c.personal.personality.responsibility = 50 -- 排除同一fixture的额外自愿存家庭，不替换任何结算规则。
    end
    person(fixture.teacherId).learning, person(fixture.studentId).learning = 8, 3
    person(fixture.rulerId).personal.gold = 37.25
    best.gold = 2000
    bind(fixture.rulerId)
    fixture.seed = copy(Save.collect(GS, Time.getState()))
    expect(fixture.seed.familyState ~= nil and fixture.seed.localFinanceState ~= nil, "seed未收集持久根")
    print(string.format("[ProfessionIntegration] FIXTURE 真人国%d/君%d/先生%d/学生%d/省%d/%d；不改静态地图、不赠生产资本",
        fixture.fid, fixture.rulerId, fixture.teacherId, fixture.studentId, fixture.p1, fixture.p2))
end
local function prepareCourse()
    bind(fixture.teacherId)
    choose(widgets().roleChoice, "scholar"); click(widgets().buttons.choose)
    expect(person(fixture.teacherId).personal.profession == "scholar", "真实志向按钮未保存scholar")
    click(widgets().buttons.teach)
    expect(not task(fixture.teacherId), "发布空邀请占先生主task")
    bind(fixture.studentId)
    choose(widgets().targetChoice, fixture.studentId)
    choose(widgets().teacherChoice, fixture.teacherId)
    local private = person(fixture.studentId).personal.gold
    expect(not widgets().buttons.studyCourse:IsDisabled(), "真实合法报名按钮disabled")
    click(widgets().buttons.studyCourse)
    near(person(fixture.studentId).personal.gold, private - 6, "真实按钮没预付6金")
    expect(task(fixture.studentId) and task(fixture.studentId).kind == "student", "按钮未开学生实际主task")
    expect(task(fixture.teacherId) and task(fixture.teacherId).kind == "teach", "报名未创建双向先生主task")
end
local function uiTests()
    case("01 真实自身/职业树/触摸布局/两钱栏", function()
        local r, w = GameUI.refs, widgets()
        expect(r.rootPanel:FindById("professionPanel") == w.panel, "职业不是当前UI树实例")
        expect(r.rootPanel:FindById("profession_choose") == w.buttons.choose, "志向按钮不是实际UI实例")
        expect(r.selfPanel:IsVisible(), "真实self未显示")
        for _, name in ipairs({ "choose", "studyCourse", "teach", "withdrawTeach", "govern", "inspect", "authorizeInspect", "guard", "rally", "trade", "budget", "cancel" }) do
            expect(w.buttons[name] and type(w.buttons[name].props.onClick) == "function", "缺实际职业操作" .. name)
        end
        expect(r.topStats.gold.name:GetText() == "公库" and r.privateStats.name:GetText() == "私库", "不是公私两钱栏")
        near(person(fixture.rulerId).personal.gold, 37.25, "打开职业面板影响私库")
        UILib.Layout()
        local layout = w.panel:GetAbsoluteLayout()
        expect(layout.w > 0 and layout.h > 0, "职业自然内容布局为零")
        -- 本case与refresh在同一Update回调；Layout只重排Yoga，真实ScrollView的
        -- 内容范围在UpdateContentSize里更新。先完成该正常更新再用clamped SetScroll，
        -- 不用SetScrollDirect越界跳转，也不假定职业是self最后一个区块。
        r.selfScroll:UpdateContentSize()
        r.selfScroll:ScrollToTop(); UILib.Layout()
        -- GetAbsoluteLayout是NVG原始渲染坐标，不含祖先scroll translate；
        -- 可见/点击位置须用库明确的GetAbsoluteLayoutForHitTest。
        local initialCancel = w.buttons.cancel:GetAbsoluteLayoutForHitTest()
        local viewport = r.selfScroll:GetAbsoluteLayoutForHitTest()
        local _, startScroll = r.selfScroll:GetScroll()
        r.selfScroll:SetScroll(0, startScroll + math.max(0, initialCancel.y - viewport.y - 8))
        UILib.Layout()
        local cancel = w.buttons.cancel:GetAbsoluteLayoutForHitTest()
        local view = r.selfScroll:GetAbsoluteLayoutForHitTest()
        expect(cancel.y >= view.y - 1 and cancel.y + cancel.h <= view.y + view.h + 1,
            string.format("小屏自然滚动不能到职业取消按钮；cancel y=%.2f h=%.2f/view y=%.2f h=%.2f/scroll=%.2f/contentH=%.2f（职业后仍有家族区）",
                cancel.y, cancel.h, view.y, view.h, select(2, r.selfScroll:GetScroll()), select(2, r.selfScroll:GetContentSize())))
        expect(GameUI.isPointOverPanel(view.x + view.w / 2, view.y + view.h / 2), "self职业滚动区raw地图guard未屏蔽框内")
        local box = r.selfPanelBox:GetAbsoluteLayoutForHitTest()
        local centerX, centerY = box.x + box.w / 2, box.y + box.h / 2
        expect(GameUI.isPointOverPanel(centerX, centerY), "self黑框中心raw地图guard漏报")
        expect(box.x > 2 and box.x + box.w + 2 < UILib.GetWidth(), "self黑框外负例坐标不在视口内")
        expect(not GameUI.isPointOverPanel(box.x - 2, centerY), "self地图guard误吞黑框左侧（不能判全屏overlay）")
        expect(not GameUI.isPointOverPanel(box.x + box.w + 2, centerY), "self地图guard误吞黑框右侧（不能判全屏overlay）")
        -- 只验证地图raw guard范围；不声称模态overlay的真实UI点击应透过。
        GameUI.hideSelfPanel()
        expect(not GameUI.isPointOverPanel(centerX, centerY), "关闭self后raw地图guard仍吞原黑框中心")
        GameUI.showSelfPanel(); refresh()
        r.selfScroll:ScrollToTop()
    end)
    case("02 ordinary/merchant/scholar明确按钮和门槛", function()
        bind(fixture.studentId)
        choose(widgets().roleChoice, "scholar")
        local gold = person(fixture.studentId).personal.gold
        click(widgets().buttons.choose)
        expect(person(fixture.studentId).personal.profession ~= "scholar", "学识3真实按钮仍选儒生")
        near(person(fixture.studentId).personal.gold, gold, "志向拒绝仍扣私库")
        choose(widgets().roleChoice, "merchant"); click(widgets().buttons.choose)
        expect(person(fixture.studentId).personal.profession == "merchant", "商人志向没保存")
        near(person(fixture.studentId).personal.gold, gold, "商人赠送本金/扣款")
        choose(widgets().roleChoice, "ordinary"); click(widgets().buttons.choose)
        expect(person(fixture.studentId).personal.profession == "ordinary", "普通主键不ordinary")
    end)
    case("03 空授业邀请不付/选先生不付/报名双向task/取消返原payer", function()
        restoreSeed(); prepareCourse()
        local studentId = person(fixture.studentId).personal.taskId
        local before = person(fixture.studentId).personal.gold
        click(widgets().buttons.studyCourse)
        near(person(fixture.studentId).personal.gold, before, "重复真实报名双扣6")
        expect(person(fixture.studentId).personal.taskId == studentId, "重复报名覆盖task")
        expect(widgets().buttons.cancel and not widgets().buttons.cancel:IsDisabled(), "已有task取消按钮disabled")
        click(widgets().buttons.cancel)
        near(person(fixture.studentId).personal.gold, before + 6, "未授业取消不返原6金")
        expect(not task(fixture.studentId), "取消仍占本人task")
        local after = person(fixture.studentId).personal.gold
        widgets().buttons.cancel.props.onClick(widgets().buttons.cancel, nil)
        near(person(fixture.studentId).personal.gold, after, "过期取消二次退款")
    end)
    case("04 职业下拉Open保留真实scrollOffset_/关闭后补刷/换人收起", function()
        restoreSeed(); bind(fixture.rulerId)
        local w = widgets()
        expect(#w.provinceChoice.props.options > 6, "真实省份职业下拉不足滚动条")
        local options = w.provinceChoice.props.options
        w.provinceChoice:Open(); w.provinceChoice:OnWheel(0, -3)
        local offset = w.provinceChoice.scrollOffset_
        expect(offset > 0, "真实职业下拉未滚动；不能用假scrollOffset")
        local p = GS.provinces[fixture.p2]
        local name = p.name
        p.name = name .. " [profession-fixture]"
        for _ = 1, 3 do refresh() end
        expect(w.provinceChoice:IsOpen() and w.provinceChoice.scrollOffset_ == offset, "Open下拉刷新重置滚动")
        expect(w.provinceChoice.props.options == options, "Open下拉重建options")
        near(GS.factions[fixture.fid].gold, 2000, "下拉刷新影响公库")
        w.provinceChoice:Close(); refresh()
        expect(w.provinceChoice.props.options ~= options, "关闭后没补刷新最新选项")
        p.name = name; refresh()
        w.provinceChoice:Open()
        bind(fixture.studentId)
        expect(not w.provinceChoice:IsOpen(), "换人物仍留旧职业下拉")
        widgets().roleChoice:Open(); GameUI.hideSelfPanel()
        expect(not widgets().roleChoice:IsOpen(), "关闭self未收职业下拉")
        GameUI.showSelfPanel(); refresh()
    end)
    case("05 地方真实任命/选账/按钮6金预付锁local不借全国", function()
        restoreSeed(); bind(fixture.rulerId)
        expect(Finance.appoint(GS, fixture.rulerId, fixture.studentId, fixture.p1), "实际财政任命失败")
        expect(Finance.transfer(GS, fixture.rulerId, fixture.p1, 500), "实际国库拨local失败")
        local nation = GS.factions[fixture.fid].gold
        bind(fixture.studentId)
        expect(Finance.select(GS, fixture.studentId, localId(fixture.p1)), "不能显式选择当前local")
        refresh(); choose(widgets().provinceChoice, fixture.p1)
        local before = person(fixture.studentId).personal.gold
        expect(widgets().funds:GetText():find("500.00", 1, true), "职业资金说明未读真实local.gold")
        click(widgets().buttons.govern)
        expect(task(fixture.studentId) and task(fixture.studentId).kind == "govern", "地方按钮未开实际任务")
        near(Finance.resolve(GS, localId(fixture.p1)).gold, 494, "地方6工资未托管")
        near(GS.factions[fixture.fid].gold, nation, "地方按钮偷取全国")
        near(person(fixture.studentId).personal.gold, before, "地方工资瞬间送本人")
        expect(Context.controlledFactionId(GS) == nil and GS.playerPublicAccountId == localId(fixture.p1), "县令获得全国权/改选账")
        click(widgets().buttons.cancel)
        near(Finance.resolve(GS, localId(fixture.p1)).gold, 500, "取消工资不返原local")
    end)
    case("06 中央有职不等授权/国君明确授职责不替其start", function()
        restoreSeed(); person(fixture.studentId).posts = { minister = true }
        bind(fixture.studentId); choose(widgets().provinceChoice, fixture.p1)
        expect(widgets().buttons.inspect:IsDisabled(), "只有官职标签仍巡查")
        local before = GS.factions[fixture.fid].gold
        widgets().buttons.inspect.props.onClick(widgets().buttons.inspect, nil)
        near(GS.factions[fixture.fid].gold, before, "非法巡查仍收工资")
        expect(not task(fixture.studentId), "未授权创建巡查任务")
        bind(fixture.rulerId); choose(widgets().provinceChoice, fixture.p1)
        choose(widgets().inspectActorChoice, fixture.studentId)
        click(widgets().buttons.authorizeInspect)
        expect(not task(fixture.studentId), "授职责替玩家官员自动start")
        near(GS.factions[fixture.fid].gold, before, "仅授职责预扣工资")
        bind(fixture.studentId); choose(widgets().provinceChoice, fixture.p1)
        click(widgets().buttons.inspect)
        expect(task(fixture.studentId) and task(fixture.studentId).kind == "inspect", "明确授权后未start巡查")
        near(GS.factions[fixture.fid].gold, before - 6, "巡查按钮国庫6未预付")
        click(widgets().buttons.cancel)
        near(GS.factions[fixture.fid].gold, before, "巡查取消未返原国库")
    end)
    case("07 实际统帅按钮guard/rally与普通官职无全国兵权", function()
        restoreSeed(); bind(fixture.studentId)
        local actor, f = person(fixture.studentId), GS.factions[fixture.fid]
        actor.posts = { generalissimo = true }
        refresh()
        expect(widgets().buttons.guard:IsDisabled(), "大将军标签没有真实省委托却可guard")
        f.provinceCommanders = f.provinceCommanders or {}
        f.provinceCommanders[fixture.p1] = actor.id
        GS.provinces[fixture.p1].garrison = 1000
        refresh(); choose(widgets().provinceChoice, fixture.p1)
        click(widgets().buttons.guard)
        expect(task(actor.id) and task(actor.id).kind == "guard" and Prof.isReservedProvince(GS, f.id, fixture.p1), "真实按钮未guard/reserved")
        expect(Context.controlledFactionId(GS) == nil, "有限guard获得全国兵权")
        click(widgets().buttons.cancel)
        expect(not Prof.isReservedProvince(GS, f.id, fixture.p1), "取消仍占源")
    end)
    case("08 已训练/当前玩家不被NPC代职业与过期按钮重验", function()
        restoreSeed(); bind(fixture.studentId)
        local c = person(fixture.studentId)
        c.training_ = 3
        refresh()
        local before = c.personal.gold
        widgets().buttons.trade.props.onClick(widgets().buttons.trade, nil)
        widgets().buttons.studyCourse.props.onClick(widgets().buttons.studyCourse, nil)
        expect(not c.personal.taskId, "训练并行开职业主task")
        near(c.personal.gold, before, "training拒绝仍扣款")
        c.training_ = nil
        local oldButtons = widgets().buttons
        bind(fixture.teacherId)
        local teacherBefore, studentBefore = person(fixture.teacherId).personal.gold, c.personal.gold
        oldButtons.trade.props.onClick(oldButtons.trade, nil)
        near(person(fixture.teacherId).personal.gold, teacherBefore, "换人过期回调错误扣当前人物")
        near(c.personal.gold, studentBefore, "换人过期回调仍扣原人物")
        expect(not task(fixture.teacherId), "过期回调替新人物start")
    end)
end
local function persistenceTests()
    case("09 内存collect/两次ContinueGame各下一真实月/旧监听保留", function()
        restoreSeed(); prepareCourse()
        local teacherId, studentId = fixture.teacherId, fixture.studentId
        local witness = 0
        local function witnessMonth() witness = witness + 1 end
        Time.on("month", witnessMonth)
        local rawAI, rawProf, rawActions, rawMonth = PersonAI.processMonth, Prof.settle, Actions.settle, OnNewMonth
        local aiCalls, profCalls, actionCalls, monthCalls = 0, 0, 0, 0
        PersonAI.processMonth = function(g, t) aiCalls = aiCalls + 1; return rawAI(g, t) end
        Prof.settle = function(g, t) profCalls = profCalls + 1; return rawProf(g, t) end
        Actions.settle = function(g, t) actionCalls = actionCalls + 1; return rawActions(g, t) end
        _G.OnNewMonth = function(t) monthCalls = monthCalls + 1; return rawMonth(t) end
        local ok, err = xpcall(function()
            local current = Time.getState()
            Actions.settle(GS, current) -- 先标本月消费，报名同月不发授业工资。
            local studentTaskId, teacherTaskId = person(studentId).personal.taskId, person(teacherId).personal.taskId
            local saved = copy(Save.collect(GS, current))
            expect(saved.familyState.professions ~= nil, "collect未收职业根")
            for round = 1, 2 do
                local oldW = widgets()
                ContinueGame(copy(saved)) -- 不Time.init，不清别的模块监听。
                expect(widgets() ~= oldW, "真实Loader没重建职业UI")
                equal(GS.familyState.professions, saved.familyState.professions, "ContinueGame" .. round .. ".professions")
                equal(Time.getState(), saved.time, "ContinueGame" .. round .. ".time")
                expect(person(studentId).personal.taskId == studentTaskId and person(teacherId).personal.taskId == teacherTaskId, "真实读档丢双向task")
                local snapshot = stateSnapshot()
                expect(Actions.settle(GS, Time.getState()).duplicate, "读档同月家庭重复消费")
                Prof.settle(GS, Time.getState())
                equal(stateSnapshot(), snapshot, "读档同月不能重复工资/消费/记录")
                aiCalls, profCalls, actionCalls, monthCalls = 0, 0, 0, 0
                local paidBefore, teacherBefore = person(studentId).personal.gold, person(teacherId).personal.gold
                local progress = task(studentId).progress
                local t, witnessBefore = Time.getState(), witness
                Time.restore({ year = t.year, month = t.month, day = 30, hour = 23, speedIndex = 1, paused = false })
                local _, _, speed = Time.getSpeed()
                Time.update(1.01 / speed); Time.pause()
                expect(month(Time.getState()) == month(t) + 1 and Time.getState().day == 1 and Time.getState().hour == 0, "不是恰好自然跨一月")
                expect(monthCalls == 1 and aiCalls == 1 and actionCalls == 1 and profCalls == 1 and witness == witnessBefore + 1,
                    string.format("读档%d监听次数 month=%d ai=%d actions=%d prof=%d witnessDelta=%d", round, monthCalls, aiCalls, actionCalls, profCalls, witness - witnessBefore))
                expect(task(studentId).progress == progress + 1, "自然月student不是一次进度")
                near(person(teacherId).personal.gold, teacherBefore + 1 - 0.5, "真实自然月先生单次工资后生活")
                near(person(studentId).personal.gold, paidBefore - 0.5, "真实自然月学生学费重复/生活次数错")
                near(person(studentId).learning, 3, "两真实月不足6提前学识")
                expect(GS.playerCharacterId == studentId, "NPC替玩家换职业/身份")
                equal(slotSnapshot(), slotsBefore, "ContinueGame" .. round .. ".十槽")
                saved = copy(Save.collect(GS, Time.getState())) -- 第二次读档接第一真实月后，不回退进度。
            end
            fixture.savedCourse = saved
        end, debug.traceback)
        PersonAI.processMonth, Prof.settle, Actions.settle, _G.OnNewMonth = rawAI, rawProf, rawActions, rawMonth
        Time.off("month", witnessMonth); Time.pause()
        assert(ok, err)
    end)
    case("10 旧档缺职业根清前局/明确空根不遗留课程与退款", function()
        expect(fixture.savedCourse ~= nil, "新职业存档fixture没完成")
        local legacy = copy(fixture.savedCourse)
        legacy.familyState.professions = nil
        -- 旧档没有职业task；保留其他原家庭数据，不把孤立新task伪称旧档合法课。
        for id, t in pairs(legacy.familyState.tasks) do
            if t.kind == "teach" or t.kind == "student" then legacy.familyState.tasks[id] = nil end
        end
        for _, f in pairs(legacy.factions) do
            for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
                for _, c in ipairs(list) do
                    if c.id == fixture.teacherId or c.id == fixture.studentId then c.personal.taskId = nil end
                end
            end
        end
        if legacy.playerCharacterRecord then legacy.playerCharacterRecord.personal.taskId = nil end
        ContinueGame(copy(fixture.savedCourse))
        local expectedPrivate = {}
        for _, id in ipairs({ fixture.studentId, fixture.teacherId }) do
            expectedPrivate[key(id)] = { gold = person(id).personal.gold, goods = copy(person(id).personal.goods) }
        end
        local expectedNational = {}
        for fid, f in pairs(GS.factions) do expectedNational[key(fid)] = { gold = f.gold, food = f.food } end
        local expectedLocal = {}
        for id, account in pairs(GS.localFinanceState.accounts) do expectedLocal[id] = account.gold end
        local function expectFresh(label)
            -- Loader恢复新family根，Prof根是首次UI/职业/月结触及时lazy补齐；
            -- 显式触发真实ensure后验证清空，不把尚未ensure的nil误报前局残留。
            local s = Prof.ensure(GS)
            for _, name in ipairs({ "courses", "offers", "duties", "audits", "refunds", "transactions", "consumption", "commandReceipts" }) do
                expect(type(s[name]) == "table" and next(s[name]) == nil, label .. "沿前局职业" .. name)
            end
            expect(s.lastSettlement == nil and s.nextCourseId == 1, label .. "沿前局月结/课程序号")
            expect(not task(fixture.studentId) and not task(fixture.teacherId), label .. "沿前局双向task")
            for _, id in ipairs({ fixture.studentId, fixture.teacherId }) do
                equal({ gold = person(id).personal.gold, goods = person(id).personal.goods }, expectedPrivate[key(id)], label .. "私产" .. key(id))
            end
            local national, localFunds = {}, {}
            for fid, f in pairs(GS.factions) do national[key(fid)] = { gold = f.gold, food = f.food } end
            for id, account in pairs(GS.localFinanceState.accounts) do localFunds[id] = account.gold end
            equal(national, expectedNational, label .. "全国金粮")
            equal(localFunds, expectedLocal, label .. "地方公库")
        end
        ContinueGame(legacy)
        expectFresh("缺职业根旧档")
        local empty = copy(legacy); empty.familyState.professions = {}
        ContinueGame(copy(fixture.savedCourse))
        expect(task(fixture.studentId) ~= nil, "前局污染fixture未成立")
        ContinueGame(empty)
        expectFresh("明确空职业根旧档")
    end)
end
local function run()
    case("00 真实main与真人fixture", setup)
    if fixture.seed then uiTests(); persistenceTests()
    else failed = failed + 1; failures[#failures + 1] = "后续SKIP：main fixture没成立" end
    case("11 全程十槽/最近槽/旧档迁移文件仅只读无变化", function() equal(slotSnapshot(), slotsBefore, "玩家存档") end)
    print(string.format("[ProfessionIntegration] RESULT cases_pass=%d cases_fail=%d assertions=%d", passed, failed, assertions))
    print("[ProfessionIntegration] NOT TESTED 手机/完整长局/第三批estate继承；本次不构建、不写产物、不覆盖玩家槽")
    if failed == 0 then print("[ProfessionIntegration] ALL PASS")
    else print("[ProfessionIntegration] FAILED：保留原断言失败，exit0不是通过") end
end
function Start()
    slotsBefore = slotSnapshot()
    originalStart()
    SubscribeToEvent("Update", "HandleProfessionIntegration")
end
function HandleProfessionIntegration()
    frames = frames + 1
    if finished or frames < 18 then return end
    finished = true
    local ok, err = xpcall(run, debug.traceback)
    if not ok then print("[ProfessionIntegration] FATAL " .. tostring(err)) end
    engine:Exit()
end
