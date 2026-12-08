-- C06：身份/迁移纯规则 + 真实main、UI回调、内存JSON读档和国家AI验证。
-- 不调用save/load文件接口，不覆盖任何玩家存档；多次恢复前清时间监听器隔离既存重复注册问题。
local Context = require("core.PlayerContext")
local Succ = require("systems.PersonSuccession")
local Family = require("systems.FamilySystem")
local GS = require("core.GameState")
local CS = require("systems.CharacterSystem")
local GameUI = require("ui.GameUI")
local Time = require("core.TimeSystem")
local Save = require("save.SaveManager")
local AI = require("ai.AIManager")
local Events = require("systems.EventSystem")
require("main")
local gameStart = Start
local frame, finished = 0, false

local function jsonCopy(t)
    return cjson.decode(cjson.encode(t))
end

local function rules()
    -- 新政治权限须已知真实年龄；不要求生产把nil年龄默认为成年。
    local ruler = { id = 11, factionId = 1, name = "君主", alive = true, age = 40 }
    local officer = { id = 12, factionId = 1, name = "兼任官员", alive = true, age = 30,
        isRuler = true, posts = { chancellor = true, generalissimo = true } }
    local foreign = { id = 21, factionId = 2, alive = true, age = 40 }
    local gs = { playerFactionId = 1, factions = {
        [1] = { id = 1, alive = true, leaderId = 11, gold = 999, capitalId = 7, characters = { ruler, officer } },
        [2] = { id = 2, alive = true, leaderId = 21, characters = { foreign } },
    }, provinces = { [7] = { name = "都城" } } }
    Context.restore(gs)
    assert(gs.playerCharacterId == 11 and gs.playerFactionId == 1, "旧档未迁移原国君")
    assert(ruler.personal.gold == 0 and gs.factions[1].gold == 999, "个人资产串国库")
    assert(Context.view(gs, 2))
    assert(gs.playerCharacterId == 11 and gs.playerFactionId == 1 and gs.viewFactionId == 2, "查看夺权")
    assert(not Context.canAct(gs, "征召", 2), "看外国能征召")
    assert(Context.bind(gs, 12))
    assert(gs.playerFactionId == nil and not Context.canAct(gs, "调军", 1), "普通官员标签授全国权")
    assert(Context.bind(gs, 11))
    gs.factions[1].leaderId = 12
    Context.sync(gs)
    assert(gs.playerCharacterId == 11 and gs.playerFactionId == nil, "离任自动接新君")
    gs.factions[1].leaderId = 11
    ruler.alive = false
    table.remove(gs.factions[1].characters, 1)
    Context.sync(gs)
    assert(gs.playerCharacterId == nil and gs.playerFactionId == nil and Context.getPerson(gs) == nil
        and not Context.canAct(gs, "外交", 1), "无正式亡档记录未旁观或仍授控制")
    assert(not gs.familyState or next(gs.familyState.deceased or {}) == nil, "单独dead记录伪造亡档")
    assert(not gs.successionState or next(gs.successionState.estates or {}) == nil, "单独dead记录伪造遗产")
    assert(gs.factions[1].leaderId == 11 and officer.personal.gold == 0 and gs.factions[1].gold == 999,
        "无正式死亡事实盲绑新君或发资产")
    assert(Context.bind(gs, nil))
    gs.playerFactionId = 1 -- 模拟新档残留兼容字段，版本标记必须保护明确旁观。
    Context.restore(gs)
    assert(gs.playerCharacterId == nil and gs.playerFactionId == nil, "新版旁观变国君")
    gs.playerCharacterId, gs.playerCharacterRecord = 999, { id = 999, factionId = 1, alive = true }
    Context.restore(gs)
    -- restore仅兼容字段；显式走真实接续process后，失效ID旁观而非按国君补绑定。
    Succ.process(gs, Time.getState())
    assert(gs.playerCharacterId == nil and gs.playerFactionId == nil and Context.getPerson(gs) == nil,
        "失效人物未转旁观或自动重绑新君")
    assert(next(gs.successionState.estates) == nil and next(gs.successionState.playerReceipts) == nil,
        "失效ID无正式亡档却造遗产/接续收据")
    assert(not Context.canAct(gs, "研究", 1), "脱离世界记录能控制")
    assert(officer.personal.gold == 0 and gs.factions[1].gold == 999, "失效ID凭记录新增个人/国库资产")
    print("[PlayerContextTest] PASS 旧档一次迁移/查看隔离/离任死亡撤权/新版旁观/失效记录")
end

local function snapshot()
    return jsonCopy(Save.collect(GS, Time.getState()))
end

local function restore(data)
    Time.init() -- 本专项不把既存监听器重复注册问题混入身份结论。
    ContinueGame(jsonCopy(data))
    Time.pause()
end

local function callbacksAndAI(fid, officer, rulerId)
    local cb = GameUI.refs.callbacks
    local Policy = require("systems.PolicySystem")
    local original, calls = Policy.setAxis, 0
    Policy.setAxis = function() calls = calls + 1; return true end
    assert(GS.setPlayerCharacter(officer.id))
    GameUI.refreshSettings()
    assert(not GameUI.refs.settingsSpectateBtn.props.disabled, "普通人物被误当旁观、不能结束扮演")
    cb.onPolicyAxis("test", "test")
    assert(calls == 0, "普通角色真实政策回调越权")
    assert(GS.setPlayerCharacter(rulerId))
    cb.onPolicyAxis("test", "test")
    assert(calls == 1, "国君真实政策入口误拦")
    Policy.setAxis = original
    GS.pendingPeace = { proposerId = fid, targetId = fid == 1 and 2 or 1 }
    local pending = GS.pendingPeace
    cb.onAcceptPeace(); cb.onRejectPeace()
    assert(GS.pendingPeace == pending, "替外国响应和谈")
    GS.pendingPeace = nil
    assert(GS.setPlayerCharacter(officer.id))
    local originalAI, seen = AI.processAI, {}
    AI.processAI = function(gs, id)
        seen[id] = (seen[id] or 0) + 1
        return originalAI(gs, id)
    end
    -- 本组只验证权限与国家AI；使用保留的同步业务接口，不把异步request当完成。
    require("systems.MonthlyTick").onNewMonth(Time.getState())
    AI.processAI = originalAI
    assert(seen[fid] == 1 and GS.playerFactionId == nil, "普通人物所属国未由国家AI执行")
    assert(GS.setPlayerCharacter(rulerId))
    print("[PlayerContextTest] PASS 真实政策执行边界/外国和谈拒绝/所属国国家AI实际执行")
end

local function armyCallbacks(fid)
    local from
    for id, p in pairs(GS.provinces) do
        if p.ownerId == fid and not p.isWasteland then from = id; break end
    end
    assert(from, "没有玩家领土")
    local enemyId
    for id, f in pairs(GS.factions) do if id ~= fid and f.alive then enemyId = id; break end end
    assert(enemyId, "没有外国")
    local army = { factionId = enemyId, from = from, to = from, size = 50, morale = 80,
        progress = 0, totalHours = 100, realElapsed = 0, unitMix = { light_inf = 1 } }
    GS.armies[#GS.armies + 1] = army
    GameUI.showUnitPanel(army, "army")
    local buttons = GameUI.refs.unitArmyBtns.children
    buttons[1].children[1].props.onClick()
    buttons[2].children[1].props.onClick()
    assert(not army.forced and army.morale == 80, "敌军急行军越权")
    local present = false
    for _, a in ipairs(GS.armies) do if a == army then present = true end end
    assert(present, "玩家停止敌军")
    army.factionId = fid
    buttons[1].children[1].props.onClick()
    assert(army.forced, "国君急行军误拦")
    for i = #GS.armies, 1, -1 do if GS.armies[i] == army then table.remove(GS.armies, i) end end
    GameUI.hideUnitPanel()
    print("[PlayerContextTest] PASS 真实敌军按钮拒绝/本国军队按钮允许（含隐藏按钮直接回调）")
end

local function eventCallback(fid, rulerId)
    local foreign
    for id, f in pairs(GS.factions) do if id ~= fid and f.alive then foreign = f; break end end
    assert(foreign, "没有外国事件目标")
    Events.reset()
    assert(GS.setPlayerCharacter(foreign.leaderId))
    Events.forcePending("harvest_good", foreign.id, foreign)
    assert(#Events.getPendingList() == 1, "事件fixture未入队")
    GameUI.openEventIndex_ = 1
    assert(GS.setPlayerCharacter(rulerId))
    local beforeGold, beforeFood = foreign.gold, foreign.food
    GameUI.onEventChoose(1)
    assert(#Events.getPendingList() == 1 and foreign.gold == beforeGold and foreign.food == beforeFood,
        "旧外国事件窗口可由新国君结算")
    assert(GS.setPlayerCharacter(foreign.leaderId))
    GameUI.onEventChoose(1)
    assert(#Events.getPendingList() == 0, "原事件国君不能结算")
    assert(GS.setPlayerCharacter(rulerId))
    print("[PlayerContextTest] PASS 旧事件窗口逐目标权限/合法事件结算")
end

local function gameTests()
    local fid = GS.playerFactionId
    assert(fid and GS.playerCharacterId == GS.factions[fid].leaderId, "真实默认开局未绑定国君")
    local rulerId, officer = GS.playerCharacterId, nil
    for _, c in ipairs(GS.factions[fid].characters) do
        if c.id ~= rulerId and c.alive ~= false then officer = c; break end
    end
    assert(officer, "真实开局没有普通人物")
    local leader = GS.factions[fid].leaderId
    GS.factions[fid].leaderId = nil -- 模拟新成立国家尚未创建君主人物的入口边界。
    local switched = GS.setViewFaction(fid)
    assert(not switched and GS.playerCharacterId == rulerId and GS.playerFactionId == fid,
        "无君主国家误成功切换并注销当前人物")
    GS.factions[fid].leaderId = leader
    print("[PlayerContextTest] PASS 无君主人物的国家明确拒绝切换、保留当前人物")
    local foreign
    for id in pairs(GS.factions) do if id ~= fid then foreign = id; break end end
    assert(GS.inspectFaction(foreign))
    GameUI.showSelfPanel()
    GameUI.update(GS, Time.getState())
    assert(Context.getPerson(GS).id == rulerId, "查看改主角")
    local choices = GameUI.refs.selfCharacterChoice
    choices:Open()
    choices.scrollOffset_ = 9
    GameUI.refs.selfChoiceSignature = nil
    require("ui.panels.SelfPanel").refreshChoices(GameUI.refs, GS)
    assert(choices.scrollOffset_ == 9, "打开角色列表时刷新重置滚动")
    choices:Close()
    callbacksAndAI(fid, officer, rulerId)
    armyCallbacks(fid)
    eventCallback(fid, rulerId)

    assert(GS.setPlayerCharacter(officer.id))
    officer.personal.gold = 17.25
    officer.personal.provinceId = GS.factions[fid].capitalId
    officer.personal.history = { { kind = "test", text = "仅验证序列化的构造履历" } }
    assert(GS.inspectFaction(foreign))
    -- 保留原四项的三阶段诊断；Loader金额始终精确比较已解码快照，不取整。
    ---@param stage string
    ---@param gold number|nil
    ---@param character table|nil
    local function restoreDiagnostic(stage, gold, character)
        local personal = character and character.personal or {}
        local history = personal.history or {}
        local tail = history[#history]
        local function precise(value)
            return type(value) == "number" and string.format("%.17g", value) or tostring(value)
        end
        print(string.format("[PlayerContextTest][RestoreDiagnostic] %s national=%s private=%s province=%s history=%d tail=%s",
            stage, precise(gold), precise(personal.gold), precise(personal.provinceId), #history,
            type(tail) == "table" and tostring(tail.text) or tostring(tail)))
    end
    local liveNationalGold = GS.factions[fid].gold
    restoreDiagnostic("live-before", liveNationalGold, officer)
    local data = snapshot()
    local nationalGold = data.factions[tostring(fid)].gold
    restoreDiagnostic("decoded", nationalGold, Context.find(data, officer.id))
    -- 仅JSON序列化允许1e-9尾差；Loader及后续死亡/失效ID仍须精确等于decoded本金。
    assert(math.abs(liveNationalGold - nationalGold) < 1e-9, "JSON国库舍入差超过序列化容差")
    restore(data)
    local person = Context.getPerson(GS)
    assert(person and person.id == officer.id and GS.playerFactionId == nil and GS.viewFactionId == foreign
        and GS.allyViewFactionId == foreign, "真实读档丢普通身份/实际盟友查看国")
    restoreDiagnostic("after-loader", GS.factions[fid].gold, person)
    assert(person.personal.gold == 17.25 and person.personal.provinceId == officer.personal.provinceId
        and #person.personal.history == 1 and GS.factions[fid].gold == nationalGold, "真实读档个人状态串国库")
    assert(person == Context.find(GS, officer.id), "读档沿用备份副本而非当前人物")
    assert(CS.getById(GS, person.id) == person, "跨局人物索引残留")
    local old = jsonCopy(data)
    old.playerContextVersion, old.playerCharacterId, old.playerCharacterRecord, old.viewFactionId = nil, nil, nil, nil
    old.playerFactionId = fid
    restore(old)
    assert(GS.playerCharacterId == rulerId and GS.playerFactionId == fid, "真实旧档未兼容")
    assert(GS.setPlayerCharacter(nil))
    local spectator = snapshot()
    restore(spectator)
    assert(GS.playerCharacterId == nil and GS.playerFactionId == nil, "JSON旁观被自动变君主")
    GameUI.showSelfPanel()
    GameUI.update(GS, Time.getState())
    assert(not GameUI.refs.navButtons.self.props.disabled, "旁观不能进入人物选择")
    assert(GS.setPlayerCharacter(officer.id))
    local dead = Context.getPerson(GS)
    dead.alive = false
    local list = GS.factions[fid].characters
    for i = #list, 1, -1 do if list[i].id == dead.id then table.remove(list, i) end end
    Context.sync(GS)
    local deathData = snapshot()
    restore(deathData)
    assert(GS.playerCharacterId == nil and Context.getPerson(GS) == nil and GS.playerFactionId == nil,
        "无正式亡档死者存读档未旁观或盲绑新君")
    assert(not GS.familyState.deceased[string.format("%.0f", dead.id)]
        and not GS.successionState.estates[string.format("%.0f", dead.id)], "无正式死亡事实伪造亡档/遗产")
    for _, receipt in pairs(GS.successionState.estates) do
        assert(receipt.personId ~= dead.id, "单独死记录伪造死亡key遗产")
    end
    assert(GS.factions[fid].leaderId == rulerId and GS.factions[fid].gold == nationalGold,
        "无正式死亡事实改变王位/国库")
    assert(not Context.canAct(GS, "征召", fid), "读档死者仍有权")
    local invalid = jsonCopy(data)
    invalid.playerCharacterId = 987654321
    invalid.playerCharacterRecord = { id = invalid.playerCharacterId, factionId = fid, alive = true }
    invalid.playerFactionId = fid
    restore(invalid)
    assert(GS.playerCharacterId == nil and GS.playerFactionId == nil and Context.getPerson(GS) == nil,
        "新版失效ID未转旁观或自动接君主")
    assert(not Context.canAct(GS, "征召", fid), "失效ID读档后仍有全国权")
    assert(not GS.familyState.deceased["987654321"], "失效ID伪造正式亡档")
    for _, receipt in pairs(GS.successionState.estates) do
        assert(receipt.personId ~= 987654321, "失效ID伪造遗产")
    end
    assert(Context.find(GS, officer.id).personal.gold == 17.25 and GS.factions[fid].gold == nationalGold
        and GS.factions[fid].leaderId == rulerId, "失效记录新增私产/国库/盲换王位")

    -- 另验证正式archive才走真实人物接续：死普通人无合法后代转旁观，
    -- 私钱清源入未分配estate；不能拿无证据record当正式亡故替代此链。
    restore(data)
    local archived = Context.find(GS, officer.id)
    archived.parentId, archived.motherId, archived.childIds = nil, nil, nil
    assert(#Succ.candidates(GS, archived.id) == 0, "正式无后代死亡fixture实际有后代")
    Family.archive(GS, archived, Time.getState())
    local currentList = GS.factions[fid].characters
    for i = #currentList, 1, -1 do if currentList[i].id == archived.id then table.remove(currentList, i) end end
    Succ.process(GS, Time.getState())
    local deathKey = string.format("%.0f:%.0f", archived.id, archived.deathMonth)
    local inherited = GS.successionState.estates[deathKey]
    assert(GS.playerCharacterId == nil and GS.playerFactionId == nil and not Context.canAct(GS, "征召", fid),
        "正式无后代死亡未旁观/仍授全国权")
    assert(inherited and inherited.status == "unallocated" and archived.personal.gold == 0
        and inherited.remainingGold == 17.25, "正式死亡私产未清源/未分配遗产不闭合")
    assert(GS.factions[fid].gold == nationalGold and GS.factions[fid].leaderId == rulerId,
        "正式普通人死亡盲换王位或串国库")
    print("[PlayerContextTest] PASS 真实JSON→ContinueGame：个人资产/位置/构造履历、旧档、旁观、死亡、失效ID")
end

function Start()
    rules()
    gameStart()
    SubscribeToEvent("Update", "HandlePlayerContextValidation")
end

function HandlePlayerContextValidation()
    if finished then return end
    frame = frame + 1
    if frame < 15 then return end
    finished = true
    local ok, err = pcall(gameTests)
    if ok then print("[PlayerContextTest] ALL PASS")
    else print("[PlayerContextTest] FAIL " .. tostring(err)) end
    engine:Exit()
end
