-- 自身面板里的职业、明确授业报名及有限履职；不初始化UI、不换根、不假授公款/全国兵权。
-- 所有点击重新读取当前世界与扮演人物，行动资格、托管、退款和真实成果统一交给ProfessionSystem。
local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Family = require("systems.FamilySystem")
local Finance = require("systems.LocalFinance")
local Prof = require("systems.ProfessionSystem")
local Config = require("data.FamilyConfig")
local Rules = require("data.Professions")
local Context = require("core.PlayerContext")
local M = {}
local ROLES = {
    { value = "ordinary", label = "普通人" },
    { value = "scholar", label = "儒生（须学识基础）" },
    { value = "merchant", label = "商人（无赠送本金）" },
}

---@class ProfessionPanelWidgets
---@field panel Panel
---@field summary Label
---@field task Label
---@field feedback Label
---@field funds Label
---@field courseLine Label
---@field scopeLine Label
---@field dutyLine Label
---@field guardLine Label
---@field tradeLine Label
---@field roleChoice Dropdown
---@field targetChoice Dropdown
---@field provinceChoice Dropdown
---@field teacherChoice Dropdown
---@field destinationChoice Dropdown
---@field inspectActorChoice Dropdown
---@field buttons table<string, Button>
---@field labels Label[]
---@field groups Panel[]
---@field signatures table<string, string>
---@field role string
---@field studentId number|nil
---@field provinceId number|nil
---@field teacherId number|nil
---@field destinationId number|nil
---@field inspectActorId number|nil
---@field world table|nil
---@field actorId number|nil
---@field updating boolean
---@field lastRefresh number

---@param text string
---@param id string|nil
---@return Label
local function label(text, id)
    return UI.Label { id = id, text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

---@param gs table
---@param id number|nil
---@return string
local function personName(gs, id)
    local c = id and Family.find(gs, id)
    return c and (c.name or "未名") or "未选择"
end

---@param gs table
---@param id number|nil
---@return string
local function provinceName(gs, id)
    local p = id and gs.provinces and gs.provinces[id]
    return p and (p.name or tostring(p.id)) or "未选择"
end

---@param gs table
---@param c table
---@param pid number|nil
---@return boolean
local function safeProvince(gs, c, pid)
    local p = pid and gs.provinces and gs.provinces[pid]
    return p ~= nil and p.ownerId == c.factionId and (p.occupiedBy or p.ownerId) == c.factionId
        and not p.isOcean and not p.isWasteland and not (gs.battles and gs.battles[pid])
end

---@param w ProfessionPanelWidgets
---@return Dropdown[]
local function choices(w)
    return { w.roleChoice, w.targetChoice, w.provinceChoice, w.teacherChoice, w.destinationChoice, w.inspectActorChoice }
end

---@param refs table
---@return boolean
function M.isChoiceOpen(refs)
    local w = refs.professionWidgets --[[@as ProfessionPanelWidgets?]]
    if not w then return false end
    for _, choice in ipairs(choices(w)) do if choice:IsOpen() then return true end end
    return false
end

---@param refs table
function M.closeChoices(refs)
    local w = refs.professionWidgets --[[@as ProfessionPanelWidgets?]]
    if w then for _, choice in ipairs(choices(w)) do choice:Close() end end
end

---@param refs table
---@return boolean
local function anyChoiceOpen(refs)
    return M.isChoiceOpen(refs)
        or (refs.selfCharacterChoice and refs.selfCharacterChoice:IsOpen())
        or (refs.selfViewChoice and refs.selfViewChoice:IsOpen())
        or (refs.familyWidgets and refs.familyWidgets.target:IsOpen())
        or require("ui.panels.PersonSuccessionPanel").isChoiceOpen(refs) or false
end

---@param w ProfessionPanelWidgets
---@param text string
---@param warning boolean|nil
local function feedback(w, text, warning)
    w.feedback:SetText(text)
    w.feedback:SetFontColor(Skin.color(warning and "textWarn" or "gold") or { 232, 226, 210, 255 })
    print("[ProfessionPanel] " .. text)
end

---@param w ProfessionPanelWidgets
---@param key string
---@param gs table
---@param actorId number
---@return string, table
local function actionSpec(w, key, gs, actorId)
    local account = Finance.current(gs, actorId)
    if key == "studyCourse" then
        return "student", { teacherId = w.teacherId, studentId = w.studentId, payerId = actorId }
    elseif key == "teach" then return "teach", { offerOnly = true }
    elseif key == "withdrawTeach" then return "teach", { offerOnly = true, withdraw = true }
    elseif key == "govern" then return "govern", { provinceId = w.provinceId, accountId = account and account.id }
    elseif key == "budget" then return "budget", { provinceId = w.provinceId, accountId = account and account.id }
    elseif key == "rally" then return "rally", { provinceId = w.provinceId, targetProvinceId = w.destinationId }
    end
    return key, { provinceId = w.provinceId }
end

---@param ctx table
---@return Panel
function M.create(ctx)
    local refs = ctx.refs
    local summary, task = label("职业与履职", "professionSummary"), label("", "professionTask")
    local result, funds = label("", "professionFeedback"), label("")
    local courseLine, scopeLine = label(""), label("")
    local dutyLine, guardLine, tradeLine = label(""), label(""), label("")
    local function dropdown(id, placeholder, options)
        return UI.Dropdown { id = id, width = "100%", height = HUD.touchSize(48), itemHeight = HUD.touchSize(48),
            options = options or {}, placeholder = placeholder, maxVisibleItems = 6 }
    end
    local roleChoice = dropdown("professionRoleChoice", "选择志向（不授公职）", ROLES)
    local targetChoice = dropdown("professionTargetChoice", "报名学生：本人或亲生未成年子女")
    local provinceChoice = dropdown("professionProvinceChoice", "选择本次履职/巡查省份")
    local teacherChoice = dropdown("professionTeacherChoice", "选择同地合资格儒生先生")
    local destinationChoice = dropdown("professionDestinationChoice", "集结目的地：己方安全省")
    local inspectActorChoice = dropdown("professionInspectActorChoice", "国君选择同地中央官员授巡查职责")
    local panel = UI.Panel { id = "professionPanel", width = "100%", padding = 10, gap = 8, flexShrink = 0,
        backgroundColor = Skin.color("panelBgSoft"), borderWidth = 1,
        borderColor = Skin.color("panelBorder"), borderRadius = 6 }
    ---@type ProfessionPanelWidgets
    local w = { panel = panel, summary = summary, task = task, feedback = result, funds = funds,
        courseLine = courseLine, scopeLine = scopeLine, dutyLine = dutyLine, guardLine = guardLine, tradeLine = tradeLine,
        roleChoice = roleChoice, targetChoice = targetChoice, provinceChoice = provinceChoice, teacherChoice = teacherChoice,
        destinationChoice = destinationChoice, inspectActorChoice = inspectActorChoice, buttons = {}, labels = {}, groups = {},
        signatures = {}, role = "ordinary", updating = false, lastRefresh = -math.huge }
    refs.professionWidgets = w

    local function refresh()
        w.lastRefresh = -math.huge
        M.refresh(refs, refs.gameState)
    end
    local function select(field, value)
        if w.updating then return end
        w[field] = value
        if field == "studentId" then w.teacherId = nil; w.signatures.teacher = nil end
        refresh()
    end
    roleChoice.props.onChange = function(_, value) select("role", value) end
    targetChoice.props.onChange = function(_, value) select("studentId", tonumber(value)) end
    provinceChoice.props.onChange = function(_, value) select("provinceId", tonumber(value)) end
    teacherChoice.props.onChange = function(_, value) select("teacherId", tonumber(value)) end
    destinationChoice.props.onChange = function(_, value) select("destinationId", tonumber(value)) end
    inspectActorChoice.props.onChange = function(_, value) select("inspectActorId", tonumber(value)) end

    local function perform(key)
        local gs = refs.gameState
        if not gs then return end
        -- 读档/换人后的旧回调不能沿用原角色、旧选择或原钱包；先刷新后请玩家重新选择。
        if w.world ~= gs or w.actorId ~= gs.playerCharacterId then
            refresh(); feedback(w, "扮演人物或世界已改变，请按当前人物重新选择行动", true); return
        end
        local actor = Family.live(gs, gs.playerCharacterId)
        if not actor then refresh(); feedback(w, "当前没有存活的扮演人物，不能执行职业行动", true); return end
        local ok, reason
        if key == "choose" then ok, reason = Prof.choose(gs, actor.id, w.role)
        elseif key == "cancel" then ok, reason = Prof.cancel(gs, actor.id)
        elseif key == "authorizeInspect" then
            if not w.provinceId or not w.inspectActorId then feedback(w, "请先选择巡查省份和中央官员", true); return end
            ok, reason = Prof.authorizeDuty(gs, actor.id, w.inspectActorId, w.provinceId)
        else
            local kind, spec = actionSpec(w, key, gs, actor.id)
            if key == "studyCourse" and (not w.studentId or not w.teacherId) then
                feedback(w, "请先选择报名学生和同地合资格先生", true); return
            end
            if key == "rally" and not w.destinationId then feedback(w, "请先选择己方安全集结目的省", true); return end
            if key ~= "teach" and key ~= "withdrawTeach" and key ~= "studyCourse" and not w.provinceId then
                feedback(w, "请先选择明确的任务省份", true); return
            end
            ok, reason = Prof.start(gs, actor.id, kind, spec)
        end
        refresh()
        feedback(w, reason or (ok and "行动已按真实资格与账户执行" or "此行动目前不合法"), not ok)
    end
    local function button(key, text)
        local props = Skin.button("normal", { width = "48%", height = HUD.touchSize(48), fontSize = 12, radius = 6 })
        props.id, props.text, props.onClick = "profession_" .. key, text, function() perform(key) end
        local b = UI.Button(props)
        w.buttons[key] = b
        return b
    end
    local function row(children)
        local group = UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 8, children = children }
        w.groups[#w.groups + 1] = group
        return group
    end
    local function add(child)
        panel:AddChild(child)
        return child
    end
    local function text(value)
        local line = label(value)
        w.labels[#w.labels + 1] = line
        add(line)
    end
    for _, line in ipairs({ summary, task, result, funds, courseLine, scopeLine, dutyLine, guardLine, tradeLine }) do
        w.labels[#w.labels + 1] = line
    end
    summary:SetFontColor(Skin.color("gold") or { 226, 192, 120, 255 })
    add(summary); add(funds); add(task); add(result)
    text("志向不等于公职；一人可兼任多职，但持续任务与历练共用本人时间。大儒须学识至少8、真实授业累计24月；空邀请不累计，学生不会自动成为儒生。")
    add(roleChoice)
    local choose = button("choose", "确认本人志向")
    choose:SetStyle({ width = "100%" }); add(choose)
    add(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    text("报名授业：成年本人或真实亲生6—17岁子女（未成年须父母本人明确付款）。当前人物私库预付每生6金，并留足家庭三月生活费；6月课程每月实付先生1金，结课学识+1（上限10）。选择先生不等于付款。")
    add(targetChoice); add(teacherChoice); add(courseLine)
    local study = button("studyCourse", "明确报名授业 · 私库6金")
    study:SetStyle({ width = "100%" }); add(study)
    add(row({ button("teach", "发布授业邀请"), button("withdrawTeach", "撤回授业邀请") }))
    text("邀请只表示本人愿意授业，不代任何学生报名、不扣学生钱、不占空课时间。真正报名才开课，每位先生最多3名学生；撤邀请不取消已有课程。")
    add(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    text("有限履职：先选择明确省份。公库沿当前正在管理的真实账户；县令仅本辖区，普通官职与上帝标签不授取款权或全国兵权。")
    add(provinceChoice); add(scopeLine)
    add(row({ button("govern", "地方履职 · 3月"), button("inspect", "受托财政巡查 · 3月") }))
    add(inspectActorChoice)
    local authorize = button("authorizeInspect", "国政代理授予所选官员本省巡查职责")
    authorize:SetStyle({ width = "100%" }); add(authorize); add(dutyLine)
    text("巡查须真实国政代理（国君或有效摄政）明确授职责，开始时国库预付工资6金并留100；完成后的本省原始金收入+5%有效6月，不叠加且撤权失效。地方履职工资由明确地方公库预付，建设/维护仍受有限预算。")
    add(destinationChoice)
    add(row({ button("guard", "受托驻军守备 · 3月"), button("rally", "受托驻军集结 · 3月") }))
    add(guardLine)
    text("将军只指挥已有省驻军委托的己方安全部队，源省须同地；集结生成真实行军，不瞬移，不获得全国兵权。任命将军仍在原朝廷操作。")
    add(row({ button("trade", "本地经营 · 3月"), button("budget", "国政有限拨款 · 3月") }))
    add(tradeLine)
    text("经营使用本人粮库存、私库及真实买卖双方账户，保留生活储备；不赠送本金、不复制金币。国君拨款仅已有地方账户、每月最多50金且国库留100，不创建县衙。")
    local cancel = button("cancel", "取消本人当前持续任务")
    cancel:SetStyle({ width = "100%" }); add(cancel)
    return panel
end

---@param w ProfessionPanelWidgets
---@param key string
---@param choice Dropdown
---@param options table[]
---@param selected any
---@return any
local function updateChoice(w, key, choice, options, selected)
    local signature, valid = {}, false
    for _, option in ipairs(options) do
        signature[#signature + 1] = tostring(option.value) .. "=" .. option.label
        if option.value == selected then valid = true end
    end
    if not valid then selected = nil end
    local text = table.concat(signature, "|")
    if w.signatures[key] ~= text then
        w.updating = true
        choice:SetOptions(options)
        choice:SetValue(selected)
        w.updating = false
        w.signatures[key] = text
    elseif choice:GetValue() ~= selected then
        w.updating = true; choice:SetValue(selected); w.updating = false
    end
    return selected
end

---@param refs table
---@param gs table
function M.refresh(refs, gs)
    local w = refs.professionWidgets --[[@as ProfessionPanelWidgets?]]
    if not w or not gs then return end
    local now = os.clock()
    local samePerson = w.world == gs and w.actorId == gs.playerCharacterId
    if samePerson and now - w.lastRefresh < 0.4 then return end
    if not samePerson then
        M.closeChoices(refs)
        w.world, w.actorId = gs, gs.playerCharacterId
        w.studentId, w.teacherId, w.provinceId, w.destinationId, w.inspectActorId = nil, nil, nil, nil, nil
        w.signatures = {}
        w.feedback:SetText("")
    end
    w.lastRefresh = now
    Prof.ensure(gs)
    local c = Family.find(gs, gs.playerCharacterId)
    local actor = c and Family.live(gs, c.id)
    if not actor then
        M.closeChoices(refs)
        w.summary:SetText(c and ("职业与履职 · " .. (c.name or "未名") .. "（已亡故，只读）") or "职业与履职 · 当前旁观")
        for _, line in ipairs({ w.task, w.funds, w.courseLine, w.scopeLine, w.dutyLine, w.guardLine, w.tradeLine }) do line:SetText("") end
        for _, choice in ipairs(choices(w)) do choice:SetDisabled(true) end
        for _, b in pairs(w.buttons) do b:SetDisabled(true) end
        return
    end
    if not samePerson then
        w.role = c.personal.profession or "ordinary"
        w.studentId = (c.age or 0) >= 6 and c.id or nil
        w.provinceId = c.personal.provinceId
    end
    local p = c.personal or {}
    local roles = Prof.roles(gs, c.id)
    local faction = gs.factions and gs.factions[c.factionId]
    local governor = Context.actualGovernor(gs, c.factionId)
    local political = ""
    if faction and faction.leaderId == c.id and (c.age or 0) < 16 then
        political = governor and ("\n国政状态：幼主（未满16），由" .. personName(gs, governor.id) .. "有效摄政；幼主标签不授实际国政操作")
            or "\n国政状态：幼主（未满16），当前无有效摄政，不能实际处理国政"
    elseif faction and faction.regentId == c.id and Context.isGovernor(gs, c) then
        political = "\n国政状态：有效摄政，代幼主处理已授权国政；公款不归个人"
    elseif Context.isGovernor(gs, c) then
        political = "\n国政状态：当前真实国政代理（政治16成年，家庭/职业成年仍18）"
    end
    w.summary:SetText("职业与履职 · " .. (c.name or "未名") .. "\n身份/职务：" .. table.concat(roles, "、")
        .. "\n所在地：" .. provinceName(gs, p.provinceId) .. " · 学识 " .. tostring(c.learning or 3)
        .. " · 实际授业累计 " .. tostring(p.teachingMonths or 0) .. " 月"
        .. " · 最近决定：" .. (p.reason or "暂无") .. political)
    local account = Finance.current(gs, c.id)
    w.funds:SetText(string.format("私库 %.2f 金 · 私有粮库存 %.2f\n当前公库：%s%s（公私分离，不继承公款）\n需要切公库时，点顶栏公库进入地方财政，选账后返回。",
        p.gold or 0, p.goods and p.goods.grain or 0,
        account and (account.name or account.id) or "无有效管理权",
        account and string.format(" · %.2f 金", account.gold or 0) or ""))
    local task = Family.task(gs, c)
    local statuses = { active = "进行中", complete = "已完成", cancelled = "已取消", paused = "暂停" }
    local taskDetail = ""
    if task then
        if task.provinceId then taskDetail = taskDetail .. " · " .. provinceName(gs, task.provinceId) end
        if task.targetProvinceId then taskDetail = taskDetail .. " → " .. provinceName(gs, task.targetProvinceId) end
        if task.remaining ~= nil then
            local payer = task.accountId and Finance.resolve(gs, task.accountId)
            taskDetail = taskDetail .. string.format("\n月薪 %.2f 金 · 未付工资托管 %.2f 金 · 原付款源：%s",
                task.wage or 0, task.remaining, payer and (payer.name or payer.id) or (task.kind == "work" and "原劳务预算" or task.accountId or "未登记"))
        end
    end
    w.task:SetText(task and string.format("持续任务：%s · %s · %s/%s 月%s",
        Prof.taskName(task.kind), statuses[task.status] or task.status or "未知",
        tostring(task.progress or 0), tostring(task.months or "?"), taskDetail)
        or (c.training_ and ("持续状态：历练中 · 剩余 " .. tostring(c.training_) .. " 月（共用本人时间）") or "持续任务：目前空闲"))
    local professionState = gs.familyState.professions
    local offer = professionState.offers[Family.key(c.id)]
    local offerActive = offer and offer.active and offer.factionId == c.factionId and offer.provinceId == p.provinceId
        and p.profession == "scholar" and not c.training_ and safeProvince(gs, c, p.provinceId)
    local students, teachers, provinces, destinations, officials = {}, {}, {}, {}, {}
    local people = Family.people(gs, false)
    local ruler = Context.isGovernor(gs, c)
    local seenProvince = {}
    local function addProvince(pid)
        if safeProvince(gs, c, pid) and not seenProvince[pid] then
            seenProvince[pid] = true
            provinces[#provinces + 1] = { value = pid, label = provinceName(gs, pid) }
        end
    end
    addProvince(p.provinceId)
    for _, candidate in ipairs(Finance.available(gs, c.id)) do
        if candidate.kind == "local" then addProvince(candidate.provinceId) end
    end
    if ruler then
        for _, province in pairs(gs.provinces or {}) do addProvince(province.id) end
    end
    for _, other in ipairs(people) do
        if other.alive ~= false and other.factionId == c.factionId and other.personal.provinceId == p.provinceId then
            if (other.id == c.id and (other.age or 0) >= 6)
                or ((c.age or 0) >= Config.adultAge and (other.age or 0) >= 6 and (other.age or 0) < Config.adultAge
                    and (other.parentId == c.id or other.motherId == c.id)) then
                students[#students + 1] = { value = other.id, label = (other.id == c.id and "本人：" or "亲生子女：")
                    .. (other.name or "未名") .. "（" .. tostring(other.age or 0) .. "岁）" }
            end
        end
        if ruler and other.alive ~= false and other.factionId == c.factionId and (other.age or 0) >= Config.adultAge
            and other.personal.provinceId == w.provinceId and other.posts and next(other.posts) and not other.training_ then
            officials[#officials + 1] = { value = other.id, label = (other.name or "未名") .. " · 中央官员" }
        end
    end
    local student = Family.live(gs, w.studentId)
    if student then
        for _, other in ipairs(people) do
            if other.id ~= student.id and other.alive ~= false and other.factionId == student.factionId
                and other.personal.provinceId == student.personal.provinceId and other.personal.profession == "scholar"
                and (other.age or 0) >= Config.adultAge and (other.learning or 3) >= 5 and (other.learning or 3) > (student.learning or 3)
                and not other.training_ then
                local mainTask = Family.task(gs, other)
                local invitation = professionState.offers[Family.key(other.id)]
                local course = mainTask and mainTask.kind == "teach" and professionState.courses[mainTask.courseId]
                local enrolled = 0
                for _, entry in pairs(course and course.students or {}) do
                    if entry.status == "active" then enrolled = enrolled + 1 end
                end
                if invitation and invitation.active and invitation.provinceId == student.personal.provinceId
                    and invitation.factionId == student.factionId
                    and (not mainTask or (mainTask.kind == "teach" and mainTask.status == "active" and course and course.status == "active"))
                    and enrolled < Rules.students and safeProvince(gs, student, student.personal.provinceId) then
                    teachers[#teachers + 1] = { value = other.id, label = (other.name or "未名") .. " · 学识 " .. tostring(other.learning or 3)
                        .. " · 学生 " .. tostring(enrolled) .. "/" .. tostring(Rules.students) }
                end
            end
        end
    end
    if faction then
        for pid, commanderId in pairs(faction.provinceCommanders or {}) do
            local id = tonumber(pid)
            if commanderId == c.id and p.provinceId == id then addProvince(id) end
        end
    end
    for _, province in pairs(gs.provinces or {}) do
        if safeProvince(gs, c, province.id) and province.id ~= w.provinceId then
            local legal = Prof.canStart(gs, c.id, "rally", { provinceId = w.provinceId, targetProvinceId = province.id })
            if legal then destinations[#destinations + 1] = { value = province.id, label = province.name or tostring(province.id) } end
        end
    end
    local function sorted(options)
        table.sort(options, function(a, b) return a.value < b.value end)
        return options
    end
    if not anyChoiceOpen(refs) then
        w.role = updateChoice(w, "role", w.roleChoice, ROLES, w.role) or "ordinary"
        w.studentId = updateChoice(w, "student", w.targetChoice, sorted(students), w.studentId)
        w.provinceId = updateChoice(w, "province", w.provinceChoice, sorted(provinces), w.provinceId)
        w.teacherId = updateChoice(w, "teacher", w.teacherChoice, sorted(teachers), w.teacherId)
        w.destinationId = updateChoice(w, "destination", w.destinationChoice, sorted(destinations), w.destinationId)
        w.inspectActorId = updateChoice(w, "official", w.inspectActorChoice, sorted(officials), w.inspectActorId)
    end
    for _, choice in ipairs(choices(w)) do choice:SetDisabled(false) end
    w.roleChoice:SetDisabled((c.age or 0) < Config.adultAge)
    w.inspectActorChoice:SetDisabled(not ruler)
    local function allowed(key)
        if key == "studyCourse" and (not w.studentId or not w.teacherId) then
            return false, "请先选择报名学生和同地合资格先生"
        end
        if key == "rally" and not w.destinationId then return false, "请先选择己方安全集结目的省" end
        if key ~= "teach" and key ~= "withdrawTeach" and key ~= "studyCourse" and not w.provinceId then
            return false, "请先选择明确的任务省份"
        end
        local kind, spec = actionSpec(w, key, gs, c.id)
        return Prof.canStart(gs, c.id, kind, spec)
    end
    local function setAllowed(key)
        local ok, reason = allowed(key)
        w.buttons[key]:SetDisabled(not ok)
        return ok and "可开始" or (reason or "目前不可开始")
    end
    local courseReason = setAllowed("studyCourse")
    local offerReason = setAllowed("teach")
    w.buttons.withdrawTeach:SetDisabled(not offer or not offer.active)
    local governReason, inspectReason = setAllowed("govern"), setAllowed("inspect")
    local guardReason, rallyReason = setAllowed("guard"), setAllowed("rally")
    local tradeReason, budgetReason = setAllowed("trade"), setAllowed("budget")
    w.buttons.choose:SetDisabled((c.age or 0) < Config.adultAge or task ~= nil or c.training_ ~= nil)
    w.buttons.cancel:SetDisabled(not task or task.status ~= "active")
    local officer = Family.live(gs, w.inspectActorId)
    w.buttons.authorizeInspect:SetDisabled(not ruler or c.training_ ~= nil or not officer or officer.factionId ~= c.factionId
        or (officer.age or 0) < Config.adultAge or officer.training_ ~= nil
        or officer.personal.provinceId ~= w.provinceId or not officer.posts or not next(officer.posts)
        or not safeProvince(gs, c, w.provinceId))
    local courseLines = {
        "报名学生：" .. personName(gs, w.studentId) .. " · 先生：" .. personName(gs, w.teacherId),
        "报名：" .. courseReason,
        "本人授业邀请：" .. (offerActive and "已发布" or "未发布或当前失效") .. " · 发布资格：" .. offerReason,
    }
    local related = {}
    local function courseEntries(course, onlyStudentId)
        local entries = {}
        for _, entry in pairs(course.students or {}) do
            if not onlyStudentId or entry.studentId == onlyStudentId then entries[#entries + 1] = entry end
        end
        table.sort(entries, function(a, b) return a.studentId < b.studentId end)
        for _, entry in ipairs(entries) do
            local receiptId = entry.taskId
            if not related[receiptId] then
                related[receiptId] = true
                courseLines[#courseLines + 1] = string.format("%s → %s · %s · %s/%s月 · 未付课费托管 %.2f金 · 原付款人 %s",
                    personName(gs, entry.studentId), personName(gs, course.teacherId), statuses[entry.status] or entry.status or "未知",
                    tostring(entry.progress or 0), tostring(Rules.courseMonths), entry.remaining or 0,
                    personName(gs, entry.payer and entry.payer.payerId))
            end
        end
    end
    if task and task.courseId then
        local course = professionState.courses[task.courseId]
        if course then courseEntries(course, task.kind == "student" and c.id or nil) end
    end
    local selectedStudent = Family.live(gs, w.studentId)
    local selectedTask = selectedStudent and Family.task(gs, selectedStudent)
    local selectedCourse = selectedTask and selectedTask.kind == "student" and professionState.courses[selectedTask.courseId]
    if selectedCourse then courseEntries(selectedCourse, selectedStudent.id) end
    w.courseLine:SetText(table.concat(courseLines, "\n"))
    w.scopeLine:SetText("任务省：" .. provinceName(gs, w.provinceId) .. "\n地方履职：" .. governReason .. "\n国君拨款：" .. budgetReason)
    local authorityId = w.inspectActorId or c.id
    local duty = w.provinceId and professionState.duties["duty:" .. Family.key(authorityId) .. ":" .. Family.key(w.provinceId)]
    local dutyDetail = duty and ("\n职责记录：" .. personName(gs, duty.actorId) .. " · 授权人 " .. personName(gs, duty.authorityId)
        .. " · " .. (duty.active == false and "已撤销" or "已登记（行动资格仍实时核验）")
        .. " · 有效至月序 " .. tostring(duty.expiresMonth or "?")) or "\n所选人物/省暂无巡查职责记录"
    local bonus = w.provinceId and Prof.auditBonus(gs, w.provinceId) or 0
    w.dutyLine:SetText("受托巡查：" .. inspectReason .. "\n授职责对象：" .. personName(gs, w.inspectActorId)
        .. "（授职责不是官职任命，不替本人开始巡查）" .. dutyDetail
        .. string.format("\n本省当前有效巡查收入增量 %.0f%%（原始金收入，非重复税款）", bonus * 100))
    w.guardLine:SetText("守备：" .. guardReason .. "\n集结：" .. rallyReason .. " · 目的省 " .. provinceName(gs, w.destinationId))
    w.tradeLine:SetText("本地经营：" .. tradeReason)
end

---@param refs table
---@param metrics table
function M.layout(refs, metrics)
    local w = refs.professionWidgets --[[@as ProfessionPanelWidgets?]]
    if not w then return end
    local f, touch = metrics.factor, HUD.touchSize(48)
    w.panel:SetStyle({ padding = 10 * f, gap = 8 * f })
    for _, line in ipairs(w.labels) do line:SetFontSize(12 * f) end
    for _, group in ipairs(w.groups) do group:SetStyle({ gap = 8 * f }) end
    for _, choice in ipairs(choices(w)) do choice:SetStyle({ height = touch, itemHeight = touch, fontSize = 12 * f }) end
    for _, b in pairs(w.buttons) do b:SetStyle({ height = touch, fontSize = 12 * f }) end
end

return M
