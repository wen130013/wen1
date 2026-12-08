-- 自身面板内的家庭资料与合法个人行动；不换根、不修改他人的钱包或国家命令。
local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local NavigationHUD = require("ui.NavigationHUD")
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local Config = require("data.FamilyConfig")
local Prof = require("systems.ProfessionSystem")
local Context = require("core.PlayerContext")
local M = {}

---@class FamilyPanelWidgets
---@field panel Panel
---@field summary Label
---@field kin Label
---@field funds Label
---@field personality Label
---@field task Label
---@field history Label
---@field targetLine Label
---@field proposalLine Label
---@field budgetLine Label
---@field target Dropdown
---@field buttons table<string, Button>
---@field lastRefresh number
---@field personId number|nil
---@field world table|nil
---@field targetId number|nil
---@field updating boolean
---@field choiceSignature string
---@field conversationOpen fun()
---@field conversationToken table

---@param text string
---@return Label
local function label(text)
    return UI.Label { text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

---@param gs table
---@param id number|nil
---@return string
local function name(gs, id)
    if not id then return "未有记载" end
    local c = Family.find(gs, id)
    if not c then return "人物" .. tostring(id) .. "（资料未明）" end
    return (c.name or "未名") .. (c.alive == false and "（已亡故）" or "")
end

---@param gs table
---@param c table
---@param id number
---@return string
local function relative(gs, c, id)
    local kin = Family.kinship(gs, c.id, id)
    local other = Family.find(gs, id)
    return kin .. "：" .. name(gs, id)
        .. (other and other.alive ~= false and (" · 对我好感 " .. Family.opinion(gs, id, c.id)) or "")
end

---@param ctx table
---@return Panel
function M.create(ctx)
    local refs = ctx.refs
    local summary, kin, funds = label("家庭与宗族"), label(""), label("")
    local personality, task, history = label(""), label(""), label("")
    local targetLine, proposalLine, budgetLine = label("请选择互动对象"), label(""), label("")
    local target = UI.Dropdown { id = "familyTargetChoice", width = "100%",
        height = NavigationHUD.touchSize(48), options = {}, maxVisibleItems = 6,
        placeholder = "选择同国成年人物（亲属优先）" }
    local panel = UI.Panel { id = "familyPanel", width = "100%", padding = 10, gap = 8,
        backgroundColor = Skin.color("panelBgSoft"), borderWidth = 1,
        borderColor = Skin.color("panelBorder"), borderRadius = 6 }
    ---@type FamilyPanelWidgets
    local w = { panel = panel, summary = summary, kin = kin, funds = funds, personality = personality,
        task = task, history = history, targetLine = targetLine, proposalLine = proposalLine,
        budgetLine = budgetLine, target = target, buttons = {}, lastRefresh = -math.huge,
        updating = false, choiceSignature = "", conversationToken = {} }
    refs.familyWidgets = w
    target.props.onChange = function(_, id)
        if w.updating then return end
        w.targetId = id
        w.lastRefresh = -math.huge
        M.refresh(refs, refs.gameState)
    end

    local function perform(action, needsTarget, politicalAuthority)
        local gs = refs.gameState
        if not gs then return end
        -- 不信任打开面板时的人物副本；旁观/死亡/换人后仍须重新校验当前世界。
        local actor = Family.live(gs, gs.playerCharacterId)
        if not actor then
            gs.addMessage("当前没有存活的扮演人物，不能执行家庭行动", "warning")
            return
        end
        if politicalAuthority then
            if not Context.isGovernor(gs, actor) then
                gs.addMessage("此公款授权须当前真实国政代理（政治成年16）", "warning")
                return
            end
        elseif (actor.age or 0) < Config.adultAge then
            gs.addMessage("当前家庭行动须为成年人物", "warning")
            return
        end
        if needsTarget then
            local selected = Family.live(gs, w.targetId)
            if not selected or selected.id == actor.id or selected.factionId ~= actor.factionId
                or (selected.age or 0) < Config.adultAge then
                gs.addMessage("请重新选择当前人物所属国的另一位成年存活人物", "warning")
                return
            end
        end
        local ok, reason = action(gs, actor.id, w.targetId)
        if not ok then gs.addMessage(reason or "此行动目前不合法", "warning") end
        w.lastRefresh = -math.huge
        M.refresh(refs, gs)
    end
    local function button(key, text, action)
        local props = Skin.button("normal", { width = "48%", height = NavigationHUD.touchSize(48), fontSize = 12, radius = 6 })
        local needsTarget = key == "care" or key == "support" or key == "mediate" or key == "marry"
        props.id, props.text, props.onClick = "family_" .. key, text, function() perform(action, needsTarget, key == "authorize") end
        local b = UI.Button(props)
        w.buttons[key] = b
        return b
    end
    local interactions = UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 8,
        children = {
            button("care", "关怀", function(gs, id, targetId) return Actions.care(gs, id, targetId) end),
            button("support", "资助1金", function(gs, id, targetId) return Actions.support(gs, id, targetId, 1) end),
            button("mediate", "调解", function(gs, id, targetId) return Actions.mediate(gs, id, targetId) end),
            button("marry", "提议婚配", function(gs, id, targetId) return Actions.proposeMarriage(gs, id, targetId) end),
        } }
    local talkProps = Skin.button("normal", { width = "100%", height = NavigationHUD.touchSize(48), fontSize = 12 })
    talkProps.id, talkProps.text = "family_conversation", "与当前对象交流"
    local talk = UI.Button(talkProps)
    w.buttons.conversation = talk
    w.conversationOpen = function()
        local gs = refs.gameState
        local epoch, actorId, targetId = Context.getBindingEpoch(gs), gs.playerCharacterId, w.targetId
        local factions = gs.factions
        local targetPerson = Context.find(gs, targetId)
        local token = {}
        w.conversationToken = token
        talk.props.onClick = function()
            if w.conversationToken ~= token or ctx.GameUI.refs ~= refs or refs.gameState ~= gs or gs.factions ~= factions
                or gs.playerCharacterId ~= actorId or Context.getBindingEpoch(gs) ~= epoch
                or w.targetId ~= targetId or Context.find(gs, targetId) ~= targetPerson then return end
            if targetId then ctx.GameUI.showConversation(targetId) end
        end
    end
    local personalActions = UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 8,
        children = {
            button("depositHome", "存家庭1金", function(gs, id) return Actions.deposit(gs, id, "household", 1) end),
            button("depositHouse", "存族库1金", function(gs, id) return Actions.deposit(gs, id, "house", 1) end),
            button("request", "向宗族求助", function(gs, id) return Actions.requestSupport(gs, id) end),
            button("work", "开始公开劳务", function(gs, id) return Actions.startWork(gs, id) end),
            button("study", "开始学习", function(gs, id) return Actions.startStudy(gs, id) end),
            button("rest", "开始休息", function(gs, id) return Actions.startRest(gs, id) end),
        } }
    local responses = UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 8,
        children = {
            button("accept", "同意婚配", function(gs, id) return Actions.respondMarriage(gs, id, true) end),
            button("reject", "拒绝婚配", function(gs, id) return Actions.respondMarriage(gs, id, false) end),
        } }
    local authorize = button("authorize", "国政代理授权公开劳务预算15金", function(gs, id) return Actions.authorizeWork(gs, id, 15) end)
    authorize:SetStyle({ width = "100%" })
    local goldColor = Skin.color("gold")
    if goldColor then summary:SetFontColor(goldColor) end
    panel:AddChild(summary)
    panel:AddChild(kin)
    panel:AddChild(funds)
    panel:AddChild(personality)
    panel:AddChild(task)
    panel:AddChild(history)
    panel:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    panel:AddChild(target)
    panel:AddChild(targetLine)
    panel:AddChild(talk)
    panel:AddChild(interactions)
    panel:AddChild(proposalLine)
    panel:AddChild(responses)
    panel:AddChild(personalActions)
    panel:AddChild(budgetLine)
    panel:AddChild(authorize)
    panel:AddChild(label("家庭与族库是共同资产，不等于国库；劳务须同省合法合同并托管足额预算，占用3个月。这里只能发起当前人物自己的行动。"))
    return panel
end

---@param refs table
---@param gs table
function M.refresh(refs, gs)
    local w = refs.familyWidgets --[[@as FamilyPanelWidgets?]]
    if not w or not gs then return end
    local now = os.clock()
    local samePerson = w.world == gs and w.personId == gs.playerCharacterId
    if samePerson and now - w.lastRefresh < 0.4 then return end
    w.lastRefresh = now
    if not samePerson then
        w.target:Close()
        w.targetId = nil
        w.choiceSignature = ""
        w.world, w.personId = gs, gs.playerCharacterId
    end
    Family.ensure(gs)
    local c = Family.find(gs, gs.playerCharacterId) or require("core.PlayerContext").getPerson(gs)
    local actor = c and Family.live(gs, c.id)
    if not c then
        w.summary:SetText("家庭与宗族 · 当前旁观")
        for _, line in ipairs({ w.kin, w.funds, w.personality, w.task, w.history, w.proposalLine, w.budgetLine }) do line:SetText("") end
        w.targetLine:SetText("选择扮演人物后才能查看其家庭并发起行动")
        w.target:SetDisabled(true)
        for _, b in pairs(w.buttons) do b:SetDisabled(true) end
        return
    end
    local home, house = Family.household(gs, c), Family.house(gs, c)
    local p = c.personal or {}
    local members = {}
    for _, id in ipairs(home and home.members or {}) do members[#members + 1] = name(gs, id) end
    w.summary:SetText("家庭 " .. (home and ("户主：" .. name(gs, home.headId)) or "未登记")
        .. "\n共同生活：" .. (#members > 0 and table.concat(members, "、") or "无现存成员")
        .. "\n宗族 " .. (house and ((house.name or house.id) .. " · 家主：" .. name(gs, house.headId)
            .. " · 宗族名望 " .. tostring(house.prestige or 0)) or "未登记")
        .. "（依据谱系，不按同姓认亲）")
    -- 一次全员索引兼容旧档缺childIds；亡故档案也参与亲子展示。
    local people = Family.people(gs, true)
    local lines = {
        c.parentId and relative(gs, c, c.parentId) or "父亲：未有记载",
        c.motherId and relative(gs, c, c.motherId) or "母亲：未有记载",
        c.spouseId and relative(gs, c, c.spouseId) or "配偶：未有记载",
    }
    for _, id in ipairs(c.formerSpouseIds or {}) do lines[#lines + 1] = "已故/前配偶：" .. name(gs, id) end
    local children, seen = {}, {}
    for _, id in ipairs(c.childIds or {}) do children[#children + 1] = id; seen[id] = true end
    for _, other in ipairs(people) do
        if (other.parentId == c.id or other.motherId == c.id) and not seen[other.id] then
            children[#children + 1] = other.id; seen[other.id] = true
        end
    end
    table.sort(children)
    for _, id in ipairs(children) do lines[#lines + 1] = relative(gs, c, id) end
    if #children == 0 then lines[#lines + 1] = "子女：未有记载" end
    w.kin:SetText(table.concat(lines, "\n"))
    local monthlyCost = home and Family.cost(gs, home) or 0
    w.funds:SetText(string.format("个人钱包 %.2f 金 · 家庭共同金 %.2f · 族库 %.2f\n压力 %.0f/100 · 生活保障 %.0f/100 · 家庭月需 %.2f 金 · 共同金可支撑 %.1f 月",
        p.gold or 0, home and home.gold or 0, house and house.gold or 0, p.stress or 0, p.living or 0,
        monthlyCost, monthlyCost > 0 and (home.gold or 0) / monthlyCost or 0))
    local traits = p.personality or {}
    w.personality:SetText(string.format("性格：责任 %.0f · 志向 %.0f · 节俭 %.0f · 信任 %.0f · 勇气 %.0f · 记仇 %.0f（0—100）",
        traits.responsibility or 50, traits.ambition or 50, traits.thrift or 50,
        traits.trust or 50, traits.courage or 50, traits.grudge or 50))
    local task = Family.task(gs, c)
    local statuses = { active = "进行中", complete = "已完成", cancelled = "已取消", paused = "暂停" }
    w.task:SetText(task and string.format("任务：%s · %s · 已推进 %s/%s 月 · 剩余 %s 月%s",
        Prof.taskName(task.kind), statuses[task.status] or task.status or "进行中", tostring(task.progress or 0),
        tostring(task.months or "?"), tostring(math.max(0, (task.months or 0) - (task.progress or 0))),
        task.kind == "work" and string.format(" · 月薪 %.2f 金 · 未付托管 %.2f 金", task.wage or 0, task.remaining or 0) or "")
        or (c.training_ and ("任务：历练中 · 剩余 " .. tostring(c.training_) .. " 月（与持续任务共用时间）") or "任务：目前空闲"))
    local records = { "最近决定：" .. (p.reason or "暂无") }
    local history = p.history or {}
    for i = math.max(1, #history - 2), #history do
        local entry = history[i]
        records[#records + 1] = type(entry) == "table" and ("[月序 " .. tostring(entry.month or "?") .. "] " .. (entry.text or "")) or tostring(entry)
    end
    w.history:SetText(table.concat(records, "\n"))

    -- SetOptions会重置滚动：任何自身下拉展开时都保持原选项；每秒缓存且内容未变不回填。
    local open = w.target:IsOpen() or (refs.selfCharacterChoice and refs.selfCharacterChoice:IsOpen())
        or (refs.selfViewChoice and refs.selfViewChoice:IsOpen())
        or require("ui.panels.ProfessionPanel").isChoiceOpen(refs)
        or require("ui.panels.PersonSuccessionPanel").isChoiceOpen(refs)
    if not open then
        local options, signature = {}, {}
        for _, other in ipairs(people) do
            if other.id ~= c.id and other.alive ~= false and other.factionId == c.factionId and (other.age or 0) >= Config.adultAge then
                local kinship, base = Family.kinship(gs, c.id, other.id)
                options[#options + 1] = { value = other.id, label = kinship .. " · " .. (other.name or "?") .. "（" .. tostring(other.age or 0) .. "岁）",
                    priority = (base > 0 or other.spouseId == c.id or c.spouseId == other.id) and 0 or 1 }
            end
        end
        table.sort(options, function(a, b) return a.priority == b.priority and a.value < b.value or a.priority < b.priority end)
        local selectedValid = false
        for _, option in ipairs(options) do
            signature[#signature + 1] = tostring(option.value) .. "=" .. option.label
            if option.value == w.targetId then selectedValid = true end
        end
        local text = table.concat(signature, "|")
        if text ~= w.choiceSignature then
            w.updating = true
            w.target:SetOptions(options)
            if not selectedValid then w.targetId = nil end
            w.target:SetValue(w.targetId)
            w.updating = false
            w.choiceSignature = text
        end
    end
    local target = Family.live(gs, w.targetId)
    local targetLegal = actor and (actor.age or 0) >= Config.adultAge and target and target.id ~= actor.id
        and target.factionId == actor.factionId and (target.age or 0) >= Config.adultAge
    if not actor then w.target:Close() end
    w.target:SetDisabled(not actor or (c.age or 0) < Config.adultAge)
    if target then
        local kinship = Family.kinship(gs, c.id, target.id)
        local location = gs.provinces and gs.provinces[target.personal.provinceId]
        w.targetLine:SetText(kinship .. " · " .. (target.name or "?") .. " · 所在 " .. (location and location.name or "未知")
            .. "\n我对其好感 " .. Family.opinion(gs, c.id, target.id) .. " · 其对我好感 " .. Family.opinion(gs, target.id, c.id))
    else w.targetLine:SetText("请选择同国成年人物；下拉只选目标，不切换扮演、不代替对方同意") end
    for _, b in pairs(w.buttons) do b:SetDisabled(not actor or (c.age or 0) < Config.adultAge) end
    for _, key in ipairs({ "care", "support", "mediate", "marry", "conversation" }) do w.buttons[key]:SetDisabled(not targetLegal) end
    w.conversationOpen()
    local proposal = actor and Actions.proposal(gs, actor)
    w.proposalLine:SetText(proposal and ("收到婚配提议：" .. name(gs, proposal.fromId) .. "；只有你亲自同意才缔结婚姻") or "目前没有待答复的婚配提议")
    w.buttons.accept:SetDisabled(not proposal)
    w.buttons.reject:SetDisabled(not proposal)
    for _, key in ipairs({ "work", "study", "rest", "mediate" }) do
        if (task and task.status == "active") or c.training_ then w.buttons[key]:SetDisabled(true) end
    end
    w.buttons.work:SetDisabled(not actor or (c.age or 0) < Config.adultAge or not Actions.hasWork(gs, c)
        or (task and task.status == "active") or c.training_ ~= nil)
    local f = gs.factions and gs.factions[c.factionId]
    local ruler = actor and Context.isGovernor(gs, actor)
    w.buttons.authorize:SetDisabled(not ruler)
    local program = actor and Actions.workProgram(gs, actor)
    w.budgetLine:SetText(string.format("本国国库 %.2f 金 · 本省公开劳务可用预算 %.2f 金\n下方15金是你主动授权的固定额度（仅真实国政代理：16岁起亲政国君或有效摄政；家庭互动仍18）；国库不足拒绝。NPC国政代理每季自主授权至多国库2%%且不超过15金，不足4.5金不拨款；绝无自动补钱。",
        f and f.gold or 0, program and program.balance or 0))
end

return M
