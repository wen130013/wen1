-- 正式人物交流真实集成专项。独立进程 SHOT_MODE=1；仅内存fixture/JSON，不写玩家存档槽。
-- 参考 ConversationIntegration / FamilyIntegration / PersonSuccessionIntegration 的main装配与读档路径。
-- 断言直接交给validate；不pcall吞错、不engine:Exit，由外部validate控制退出。
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local Family = require("systems.FamilySystem")
local Succ = require("systems.PersonSuccession")
local CS = require("systems.CharacterSystem")
local Time = require("core.TimeSystem")
local GameUI = require("ui.GameUI")
local UI = require("urhox-libs/UI")
local FamilyPanel = require("ui.panels.FamilyPanel")
local CourtPanel = require("ui.panels.CourtPanel")
local Save = require("save.SaveManager")
require("main")
local originalStart = Start
local frames, done, checks = 0, false, 0
---@type table<string, any>
local fixture = {}
---@type table<string, any>
local slotsBefore = {}

local function expect(ok, why)
    checks = checks + 1
    assert(ok, "[PersonConversationIntegration] " .. (why or "断言失败"))
end
local function near(actual, expected, why)
    expect(type(actual) == "number" and math.abs(actual - expected) < 1e-6,
        (why or "数值不符") .. " actual=" .. tostring(actual) .. " expected=" .. tostring(expected))
end
local function copy(value) return cjson.decode(cjson.encode(value)) end
local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function equal(actual, expected, why) expect(same(actual, expected), why) end
local function case(name, fn)
    local before = checks
    fn() -- 故意不捕获断言；不得以exit0或单条日志冒充通过。
    print(string.format("[PersonConversationIntegration] PASS %s checks=%d", name, checks - before))
end
local function slotSnapshot()
    local paths = { "save.json", "save_last.txt", "saves/legacy_migrated.flag" }
    for i = 1, 10 do paths[#paths + 1] = "saves/slot_" .. i .. ".json" end
    local out = {}
    for _, path in ipairs(paths) do
        if fileSystem:FileExists(path) then
            local file = File(path, FILE_READ)
            expect(file and file:IsOpen(), "无法只读存档槽 " .. path)
            out[path] = { size = file.size, text = file:ReadString() }
            file:Dispose()
        else out[path] = false end
    end
    return out
end
local function person(id) return assert(Family.live(GS, id), "真实活人不在当前名单 " .. tostring(id)) end
---@return table<string, any>
local function relation(from, to)
    local relations = GS.familyState.relations --[[@as table<string, any>]]
    return assert(relations[Family.key(from) .. ":" .. Family.key(to)], "fixture关系行缺失") --[[@as table<string, any>]]
end
---@return ConversationWidgets
local function widgets()
    return assert(GameUI.refs.personConversationWidgets, "正式会话未挂当前UI") --[[@as ConversationWidgets]]
end
---@param button Button
local function capture(button)
    local fn = assert(button.props.onClick, "真实控件缺onClick") --[[@as function]]
    return function() fn(button, nil) end -- 调用真实UI回调，不绕过事务/版本校验。
end
---@param button Button
local function click(button) capture(button)() end
local function national()
    local out = {}
    for id, f in pairs(GS.factions) do out[Family.key(id)] = { gold = f.gold, food = f.food } end
    return copy(out)
end
local function assets()
    local people = {}
    for _, c in ipairs(Family.people(GS, true)) do people[Family.key(c.id)] = copy(c.personal or {}) end
    return { people = people, family = copy(GS.familyState), national = national(),
        actor = GS.playerCharacterId, controlled = GS.playerFactionId, view = GS.viewFactionId,
        localFinance = copy(GS.localFinanceState or {}), succession = copy(GS.successionState or {}) }
end
---@param w ConversationWidgets
local function display(w)
    local x, y = w.scroll:GetScroll()
    return { open = w.panel:IsOpen(), phase = w.model.phase, pending = w.model.pending,
        feedback = w.feedback:GetText(), modelFeedback = w.model.feedback,
        history = copy(w.model.history), session = w.model.session, revision = w.model.revision,
        playerGold = w.model.playerGold, targetGold = w.model.targetGold,
        opinion = w.model.opinion, ownOpinion = w.model.ownOpinion, x = x, y = y }
end
local function staleNoEffect(callbacks, why)
    local w = widgets()
    w.scroll:SetScrollDirect(0, 37) -- 不依赖真实布局；旧回调不能偷偷ScrollToTop。
    local before, shown = assets(), display(w)
    for _, fn in ipairs(callbacks) do
        fn()
        equal(assets(), before, why .. "：旧回调改变资产/履历/关系")
        equal(display(w), shown, why .. "：旧回调改变当前反馈/开关/滚动/阶段")
    end
end
local function open(id)
    local ok, reason = GameUI.showConversation(id)
    expect(ok == true, "showConversation拒绝合法真人 " .. tostring(reason))
    local w = widgets()
    expect(w.panel:IsOpen() and w.model.phase == "READY", "正式会话未进入READY")
    expect(w.panel.parent == GameUI.refs.rootPanel, "正式会话不是根层Modal")
    expect(w.model.binding.target == person(id) and w.model.binding.actor == person(GS.playerCharacterId),
        "会话未绑定当前实际人物对象")
    return w
end
local function reopen(id) widgets().close(); return open(id or fixture.a) end
local function confirming(id)
    local w = reopen(id)
    click(w.buttons.support)
    expect(w.model.phase == "CONFIRMING" and w.panel:IsOpen(), "资助没有进入确认")
    return w
end
local function bind(id)
    local epoch = Context.getBindingEpoch(GS)
    expect(GS.setPlayerCharacter(id), "不能绑定真实人物 " .. tostring(id))
    expect(Context.getBindingEpoch(GS) > epoch, "bind没有增加运行时epoch")
end
local function setup()
    expect(os.getenv("SHOT_MODE") == "1", "必须使用真实main SHOT_MODE=1（不加载现有存档槽）")
    Time.pause()
    Family.ensure(GS, Time.getState())
    Succ.ensure(GS)
    -- 不新造人物、不把异地NPC搬来凑数：直接找开局真实生成的同国同地成年活人。
    ---@type table<string, table[]>
    local groups = {}
    ---@type table[]
    local best = {}
    for _, c in ipairs(Family.people(GS)) do
        local p = c.personal
        local f = GS.factions[c.factionId]
        if f and f.alive ~= false and c.alive ~= false and (c.age or 0) >= 18 and not c.training_
            and p and p.provinceId and GS.provinces[p.provinceId] then
            local key = Family.key(c.factionId) .. ":" .. Family.key(p.provinceId)
            groups[key] = groups[key] or {}
            groups[key][#groups[key] + 1] = c
            if #groups[key] > #best then best = groups[key] end
        end
    end
    expect(#best >= 3, "真实开局缺actor+两名同国成年同地NPC；最大合资格组=" .. #best .. "，未伪造人物/年龄/地点")
    table.sort(best, function(a, b)
        local ar, br = a.id == GS.factions[a.factionId].leaderId, b.id == GS.factions[b.factionId].leaderId
        if ar ~= br then return not ar end
        return a.id < b.id
    end)
    local actor, a, b = best[1], best[2], best[3]
    fixture.actor, fixture.a, fixture.b, fixture.fid = actor.id, a.id, b.id, actor.factionId
    fixture.pid, fixture.ruler = actor.personal.provinceId, GS.factions[actor.factionId].leaderId
    print(string.format("[PersonConversationIntegration] FIXTURE independent-process ONLY actor=%s A=%s B=%s nation=%s province=%s; actor.gold=5 targets.gold=0 stress=20; directional relations/month markers controlled; NO slot writes",
        tostring(actor.id), tostring(a.id), tostring(b.id), tostring(fixture.fid), tostring(fixture.pid)))
    actor.personal.gold = 5
    for _, target in ipairs({ a, b }) do
        target.personal.gold, target.personal.stress = 0, 20
        GS.familyState.relations[Family.key(target.id) .. ":" .. Family.key(actor.id)] = { affection = 0, care = 0 }
        GS.familyState.relations[Family.key(actor.id) .. ":" .. Family.key(target.id)] = { affection = 7, care = 0 }
    end
    bind(actor.id)
    GameUI.showSelfPanel()
    GameUI.update(GS, Time)
    fixture.national = national()
    fixture.seed = copy(Save.collect(GS, Time.getState()))
end
local function entryCases()
    local w = widgets()
    expect(GameUI.refs.rootPanel:FindById("personConversationPanel") == w.panel, "正式会话不在当前实际树")
    expect(GameUI.refs.courtDetailPanel.parent == GameUI.refs.rootPanel, "人物详情仍受朝廷父层显隐限制")
    CourtPanel.openCharDetail(GS, person(fixture.a))
    local entry = assert(GameUI.refs.courtDetailPanel:FindById("personConversationOpen"), "Court人物详情缺正式交流入口") --[[@as Button]]
    click(entry)
    expect(w.panel:IsOpen() and w.model.binding.targetId == fixture.a, "Court真实回调没有打开指定人物")
    click(w.closeButton)
    local oldCourt = capture(entry)
    CourtPanel.openCharDetail(GS, person(fixture.b))
    CourtPanel.openCharDetail(GS, person(fixture.a))
    staleNoEffect({ oldCourt }, "Court详情入口A-B-A")
    local currentEntry = assert(GameUI.refs.courtDetailPanel:FindById("personConversationOpen")) --[[@as Button]]
    click(currentEntry)
    expect(w.panel:IsOpen() and w.model.binding.targetId == fixture.a, "Court新入口被旧token误伤")
    click(w.closeButton)
    local fw = assert(GameUI.refs.familyWidgets) --[[@as FamilyPanelWidgets]]
    fw.lastRefresh = -math.huge
    FamilyPanel.refresh(GameUI.refs, GS)
    ---@type DropdownOption
    local option = { label = "", value = nil }
    for _, value in ipairs(fw.target.props.options or {}) do if value.value == fixture.b then option = value end end
    expect(option.value == fixture.b, "Family真实目标列表缺同国成年B")
    fw.target:Open()
    fw.target:SelectOption(option)
    expect(fw.targetId == fixture.b and not fw.target:IsOpen(), "Family真实下拉未选中B")
    fw.lastRefresh = -math.huge
    FamilyPanel.refresh(GameUI.refs, GS) -- 确保交流按钮经真实refresh绑定。
    expect(not fw.buttons.conversation:IsDisabled(), "Family正式入口错误置灰")
    click(fw.buttons.conversation)
    expect(w.panel:IsOpen() and w.model.binding.targetId == fixture.b, "Family实际回调没有打开B")
    expect(w.resetButton == nil, "重置测试按钮已删除却仍存在")
    click(w.closeButton)
    local oldFamily = capture(fw.buttons.conversation)
    for _, id in ipairs({ fixture.a, fixture.b }) do
        for _, value in ipairs(fw.target.props.options or {}) do
            if value.value == id then fw.target:SelectOption(value) end
        end
        fw.lastRefresh = -math.huge
        FamilyPanel.refresh(GameUI.refs, GS)
    end
    expect(fw.targetId == fixture.b, "Family入口A-B-A夹具没有回到B")
    staleNoEffect({ oldFamily }, "Family目标B-A-B旧入口")
    click(fw.buttons.conversation)
    expect(w.panel:IsOpen() and w.model.binding.targetId == fixture.b, "Family新入口被旧token误伤")
    reopen(fixture.a)
end
local function rulesCases()
    local w = reopen(fixture.a)
    local before = assets()
    for _ = 1, 3 do w.sync(); w.refresh(); GameUI.update(GS, Time) end
    equal(assets(), before, "只读UI刷新写入真实资产/关系")
    for _, key in ipairs({ "greet", "news" }) do
        click(w.buttons[key])
        expect(w.model.phase == "RESULT", key .. "没有结果")
        equal(assets(), before, key .. "生成了资产/履历/关系事务")
        click(w.resume)
    end
    for _, key in ipairs({ "complain", "apologize" }) do
        expect(w.buttons[key]:IsDisabled(), key .. "无正式规则仍可点击")
        click(w.buttons[key])
        equal(assets(), before, key .. "调用禁用回调改变了世界")
    end
    local incoming, outgoing = Family.opinion(GS, fixture.a, fixture.actor), Family.opinion(GS, fixture.actor, fixture.a)
    local actor, target = person(fixture.actor), person(fixture.a)
    local ah, th = #actor.personal.history, #target.personal.history
    local oldCare = capture(w.buttons.care)
    click(w.buttons.care)
    near(relation(fixture.a, fixture.actor).care, 3, "关怀没有使用FamilyActions真实+3")
    near(Family.opinion(GS, fixture.a, fixture.actor), incoming + 3, "关怀反向好感错误")
    near(Family.opinion(GS, fixture.actor, fixture.a), outgoing, "关怀误改我对目标好感")
    near(target.personal.stress, 18, "真实关怀压力不是-2")
    expect(#actor.personal.history == ah + 1 and #target.personal.history == th + 1, "关怀双方真实履历没有各增一条")
    expect(relation(fixture.a, fixture.actor).lastCare == Family.month(), "关怀没有真实月标记")
    staleNoEffect({ oldCare }, "关怀连点")
    click(w.resume)
    expect(w.buttons.care:IsDisabled(), "同月关怀没有置灰")
    before = assets(); click(w.buttons.care); equal(assets(), before, "同月关怀绕过月限制")
    -- 只在独立进程fixture设累计11，测真实cap差值，而不是把+3硬加穿12。
    print("[PersonConversationIntegration] FIXTURE care=11,lastCare=nil for cap boundary ONLY")
    local r = relation(fixture.a, fixture.actor)
    r.care, r.lastCare = 11, nil
    w = reopen(fixture.a)
    incoming = Family.opinion(GS, fixture.a, fixture.actor)
    click(w.buttons.care)
    near(r.care, 12, "care累计未封顶12")
    near(Family.opinion(GS, fixture.a, fixture.actor), incoming + 1, "cap边缘关怀未按实际差值+1")
    click(w.resume)
    before = assets(); click(w.buttons.support)
    expect(w.model.phase == "CONFIRMING", "资助未等待确认")
    equal(assets(), before, "资助预览提前扣钱/写履历/好感")
    local oldConfirm = capture(w.confirm)
    click(w.cancel)
    expect(w.model.phase == "READY", "取消没有回READY")
    equal(assets(), before, "取消资助不是零变化")
    staleNoEffect({ oldConfirm }, "取消后旧确认")
    for round = 1, 2 do
        local own, their = actor.personal.gold, target.personal.gold
        incoming, outgoing = Family.opinion(GS, fixture.a, fixture.actor), Family.opinion(GS, fixture.actor, fixture.a)
        ah, th = #actor.personal.history, #target.personal.history
        click(w.buttons.support)
        oldConfirm = capture(w.confirm)
        local oldCancel = capture(w.cancel)
        click(w.confirm)
        expect(w.model.phase == "RESULT", "真实资助没有RESULT")
        near(actor.personal.gold, own - 1, "资助没有扣本人1金")
        near(target.personal.gold, their + 1, "资助没有同额给对方1金")
        near(actor.personal.gold + target.personal.gold, own + their, "资助不守恒")
        near(Family.opinion(GS, fixture.a, fixture.actor), incoming + (round == 1 and 6 or 0), "资助同对象同月+6去重错误")
        near(Family.opinion(GS, fixture.actor, fixture.a), outgoing, "资助误改正向好感")
        expect(relation(fixture.a, fixture.actor).lastSupport == Family.month(), "资助月标记缺失")
        expect(#actor.personal.history == ah + 1 and #target.personal.history == th + 1, "资助真实履历次数不符")
        staleNoEffect({ oldConfirm, oldConfirm, oldCancel }, "资助连点/旧取消")
        equal(national(), fixture.national, "资助/关怀动了国库")
        click(w.resume)
    end
    fixture.paid = copy(Save.collect(GS, Time.getState()))
end
local function staleCases()
    local w = confirming(fixture.a)
    local confirm, cancel, close = capture(w.confirm), capture(w.cancel), capture(w.closeButton)
    click(w.closeButton)
    w = confirming(fixture.a)
    staleNoEffect({ confirm, cancel, close }, "关闭重开")
    confirm, cancel, close = capture(w.confirm), capture(w.cancel), capture(w.closeButton)
    open(fixture.b)
    open(fixture.a)
    staleNoEffect({ confirm, cancel, close }, "目标A-B-A")
    w = confirming(fixture.a)
    confirm = capture(w.confirm)
    bind(fixture.b); bind(fixture.actor) -- 不经过UI.update/sync，特意覆盖同ID绕回。
    local before = assets()
    confirm()
    equal(assets(), before, "主角A-B-A旧确认扣款/写履历")
    w.sync()
    expect(w.model.phase == "CLOSED" and not w.panel:IsOpen(), "epoch失效后sync没有关闭")
    w = confirming(fixture.a)
    confirm = capture(w.confirm)
    local epoch = Context.getBindingEpoch(GS)
    Context.restore(GS)
    expect(Context.getBindingEpoch(GS) > epoch, "restore没有增加epoch")
    before = assets(); confirm(); equal(assets(), before, "同主角restore旧确认仍可转账")
    w.sync(); expect(not w.panel:IsOpen(), "restore失效后sync没关")
end
local function invalidCases()
    local actor, target = person(fixture.actor), person(fixture.a)
    local w = confirming(fixture.a)
    local confirm = capture(w.confirm)
    local balance = actor.personal.gold
    print("[PersonConversationIntegration] FIXTURE actor.gold=0 immediately before confirm ONLY")
    actor.personal.gold = 0
    local before = assets()
    confirm()
    equal(assets(), before, "确认前余额0仍转账/写履历")
    expect(w.model.phase == "READY" and w.feedback:IsVisible()
        and w.feedback:GetText():find("不足", 1, true), "余额不足拒绝反馈必须可见")
    actor.personal.gold = balance
    local function reject(name, change, restore)
        w = confirming(fixture.a)
        confirm = capture(w.confirm)
        change()
        before = assets()
        confirm()
        equal(assets(), before, name .. "确认转账/改履历")
        w.sync()
        expect(not w.panel:IsOpen() and w.model.phase == "CLOSED", name .. "失效sync未关闭")
        local ok, reason = GameUI.showConversation(fixture.a)
        expect(ok == false and type(reason) == "string" and #reason > 0, name .. "重新打开未明确拒绝")
        restore()
        w = reopen(fixture.a)
    end
    local wasAlive = target.alive
    reject("目标死亡", function() target.alive = false end, function() target.alive = wasAlive end)
    local list, index = {}, 0
    for _, values in ipairs({ GS.factions[fixture.fid].characters or {}, GS.factions[fixture.fid].consorts or {} }) do
        for i, c in ipairs(values) do if c == target then list, index = values, i end end
    end
    expect(index > 0, "目标不在真实人物名单")
    reject("目标移出名单", function() table.remove(list, index) end, function() table.insert(list, index, target) end)
    local pid = target.personal.provinceId
    local other = 0
    for id in pairs(GS.provinces) do if id ~= pid then other = id; break end end
    expect(other ~= 0, "缺异地省份fixture")
    reject("目标异地", function() target.personal.provinceId = other end, function() target.personal.provinceId = pid end)
    local training = target.training_
    reject("目标历练", function() target.training_ = 2 end, function() target.training_ = training end)
    local age, fid = target.age, target.factionId
    reject("目标未成年", function() target.age = 17 end, function() target.age = age end)
    reject("目标异国", function() target.factionId = -987654 end, function() target.factionId = fid end)
    -- 同ID新对象不是原会话的人；恢复后重建运行时索引，不遗留夹具。
    w = confirming(fixture.a); confirm = capture(w.confirm)
    list[index] = copy(target)
    Family.ensure(GS, Time.getState())
    before = assets(); confirm(); equal(assets(), before, "同ID目标对象替换旧确认仍结算")
    w.sync(); expect(not w.panel:IsOpen(), "目标对象替换sync没关")
    list[index] = target
    Family.ensure(GS, Time.getState())
    w = confirming(fixture.a); confirm = capture(w.confirm)
    local factions = GS.factions
    local swapped = {}; for id, f in pairs(factions) do swapped[id] = f end
    GS.factions = swapped
    before = assets(); confirm(); equal(assets(), before, "factions换表旧确认仍结算")
    w.sync(); expect(not w.panel:IsOpen(), "factions换表sync没关")
    GS.factions = factions
    Family.ensure(GS, Time.getState())
    -- 小数钱包不能被整数恒等校验误拒；仍应有限、非负且同额转账。
    print("[PersonConversationIntegration] FIXTURE decimal wallets actor=4.1 target=0.2 ONLY")
    actor.personal.gold, target.personal.gold = 4.1, 0.2
    w = confirming(fixture.a)
    click(w.confirm)
    expect(w.model.phase == "RESULT", "合法小数钱包被拒绝")
    near(actor.personal.gold, 3.1, "小数钱包扣款错误")
    near(target.personal.gold, 1.2, "小数钱包收款错误")
    near(actor.personal.gold + target.personal.gold, 4.3, "小数钱包转账不守恒")
    equal(national(), fixture.national, "无效回调或小数资助动国库")
end
local function loadCases()
    local saved = copy(fixture.paid)
    for round = 1, 2 do
        local old = confirming(fixture.a)
        local callbacks = { capture(old.confirm), capture(old.cancel), capture(old.closeButton), old.sync }
        local refs, epoch, actor = GameUI.refs, Context.getBindingEpoch(GS), person(fixture.actor)
        local expectedActor = saved.playerCharacterRecord.personal.gold
        local savedFaction = saved.factions[Family.key(fixture.fid)]
        local expectedTarget = 0
        for _, list in ipairs({ savedFaction.characters or {}, savedFaction.consorts or {} }) do
            for _, c in ipairs(list) do if c.id == fixture.a then expectedTarget = c.personal.gold end end
        end
        ContinueGame(copy(saved)) -- 真ContinueGame重建同ID人物/UI，绝不save/load/listSlots。
        Time.pause()
        expect(GameUI.refs ~= refs and widgets() ~= old, "ContinueGame没有重建正式UI所属")
        expect(person(fixture.actor) ~= actor and GS.playerCharacterId == fixture.actor, "读档没有恢复同ID新人物对象")
        expect(Context.getBindingEpoch(GS) > epoch, "读档未更新绑定epoch")
        near(person(fixture.actor).personal.gold, expectedActor, "读档丢真实已付余额")
        near(person(fixture.a).personal.gold, expectedTarget, "读档丢真实收款余额")
        equal(relation(fixture.a, fixture.actor), saved.familyState.relations[Family.key(fixture.a) .. ":" .. Family.key(fixture.actor)], "读档丢方向关系/月限")
        local w = confirming(fixture.a)
        staleNoEffect(callbacks, "第" .. round .. "次读档新窗打开")
        click(w.cancel)
        expect(w.buttons.care:IsDisabled(), "读档同月可再次关怀")
        local before = assets(); click(w.buttons.care); equal(assets(), before, "读档同月care绕过限制")
        local opinion = Family.opinion(GS, fixture.a, fixture.actor)
        local own, their = person(fixture.actor).personal.gold, person(fixture.a).personal.gold
        click(w.buttons.support); click(w.confirm)
        expect(w.model.phase == "RESULT", "读档后真实资助未执行")
        near(person(fixture.actor).personal.gold, own - 1, "读档后真实资助未扣1")
        near(person(fixture.a).personal.gold, their + 1, "读档后真实资助未收1")
        near(Family.opinion(GS, fixture.a, fixture.actor), opinion, "读档同月再次资助重复+6")
        click(w.closeButton)
        staleNoEffect(callbacks, "第" .. round .. "次读档新窗关闭")
        equal(national(), fixture.national, "读档/旧UI回调改国库")
        saved = copy(Save.collect(GS, Time.getState()))
    end
end
local function successionCase()
    -- 与已有继承专项相同：真实既有人物fixture谱系→archive→移出活表→process。
    -- 不新造后代，不杀国君；本病例结束用内存seed恢复。
    ContinueGame(copy(fixture.seed)); Time.pause()
    local actor, heir = person(fixture.actor), person(fixture.b)
    expect(actor.id ~= fixture.ruler, "接续fixture意外选到国君，拒绝混测王位")
    print("[PersonConversationIntegration] FIXTURE isolated genealogy: existing B becomes actor child; archive/remove/process; restore memory seed afterwards")
    actor.parentId, actor.motherId = nil, nil
    heir.parentId, heir.motherId = actor.id, nil
    heir.childIds = nil
    actor.childIds = { heir.id }
    actor.personal.gold, heir.personal.gold = 5, 2
    Family.ensure(GS, Time.getState()); CS.rebuildIndex(GS)
    expect(Succ.prefer(GS, actor.id, heir.id), "真实既有人物后代预选失败")
    local w = confirming(fixture.a)
    local confirm, cancel, close = capture(w.confirm), capture(w.cancel), capture(w.closeButton)
    Family.archive(GS, actor, Time.getState())
    for _, f in pairs(GS.factions) do
        for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
            for i = #list, 1, -1 do if list[i] == actor then table.remove(list, i) end end
        end
    end
    Family.ensure(GS, Time.getState()); CS.rebuildIndex(GS)
    Succ.process(GS, Time.getState())
    expect(GS.playerCharacterId == heir.id, "真实死亡没有接续既有后代")
    near(heir.personal.gold, 7, "真实接续遗产金额不符")
    near(actor.personal.gold, 0, "死者资产没有清零")
    local before = assets()
    confirm(); cancel(); close()
    equal(assets(), before, "死亡接续旧确认扣到继承人/目标")
    w.sync(); expect(not w.panel:IsOpen() and w.model.phase == "CLOSED", "死亡接续旧会话sync未关闭")
    open(fixture.a)
    staleNoEffect({ confirm, cancel, close }, "接续后新会话")
    equal(national(), fixture.national, "人物接续旧确认改国库")
    ContinueGame(copy(fixture.seed)); Time.pause()
end
local function finishShot()
    local mode = os.getenv("PERSON_CONVERSATION_SHOT")
    if mode == nil or mode == "" then widgets().close(); return end
    expect(mode == "CONFIRMING" or mode == "RESULT", "未知PERSON_CONVERSATION_SHOT模式")
    local w = confirming(fixture.a)
    if mode == "RESULT" then click(w.confirm) end
    expect(w.panel:IsOpen() and w.model.phase == mode, "截图未留下确定正式会话阶段")
    print("[PersonConversationIntegration] SHOT " .. mode .. " real-person actor=" .. fixture.actor .. " target=" .. fixture.a)
end
local function run()
    case("00 真实开局/现有NPC/个人fixture", setup)
    case("01 Court与Family真实入口/根层/无测试重置", entryCases)
    case("02 正式关怀资助/方向/月限/取消/连点/只读", rulesCases)
    case("03 重开/目标A-B-A/主角A-B-A/restore epoch", staleCases)
    case("04 即时拒绝/移表/死亡/异地/历练/换对象/小数钱包", invalidCases)
    case("05 内存JSON与两次真实ContinueGame旧UI隔离", loadCases)
    case("06 真实死亡接续旧确认不得扣继承人", successionCase)
    finishShot()
    equal(slotSnapshot(), slotsBefore, "玩家十槽/旧槽/最近/迁移标记有变化")
    print("[PersonConversationIntegration] NOT TESTED 手机真实输入/像素布局/长局；截图需外部validate，不调用engine Exit")
    print(string.format("[PersonConversationIntegration] ALL PASS checks=%d", checks))
end
function Start()
    expect(os.getenv("SHOT_MODE") == "1", "启动前必须设置SHOT_MODE=1，禁止误入用户存档路径")
    slotsBefore = slotSnapshot()
    originalStart()
    SubscribeToEvent("Update", "HandlePersonConversationIntegration")
end
function HandlePersonConversationIntegration()
    frames = frames + 1
    if frames == 60 and os.getenv("PERSON_CONVERSATION_SCROLL_BOTTOM") == "1" then
        local w = widgets()
        expect(w.model.phase == "RESULT" and w.panel:IsOpen(), "底部验证需要真实RESULT")
        w.scroll:ScrollToBottom()
        local _, y = w.scroll:GetScroll()
        expect(y > 0, "正式长结果未产生可滚动范围")
    elseif frames == 70 and os.getenv("PERSON_CONVERSATION_SCROLL_BOTTOM") == "1" then
        local w = widgets()
        local box = w.content:GetAbsoluteLayoutForHitTest()
        for _, button in ipairs({ w.resume, w.leave }) do
            local bounds = button:GetAbsoluteLayoutForHitTest()
            local parent = button.parent
            local inHistory = false
            while parent do
                if parent == w.scroll then inHistory = true end
                parent = parent.parent
            end
            expect(button:IsVisible() and not inHistory and bounds.h >= 40 and bounds.y >= box.y - 1
                and bounds.y + bounds.h <= box.y + box.h + 1, "正式结果按钮应固定在内容区而非历史滚动中")
        end
        ---@type Widget?
        local node = w.panel
        local root = UI.GetRoot()
        while node and node ~= root do node = node.parent end
        expect(node ~= nil and node == root, "底部验证不是当前UI树")
        print("[PersonConversationIntegration] SCROLL PASS 正式继续/告辞均在可视滚动区 checks=" .. checks)
    end
    if done or frames < 20 then return end
    done = true
    run()
end
