-- 个人后代预选与已发生的接续/遗产只读记录；不授王位、公职或公库，不新增金币。
-- 使用PersonSuccession的当前世界谱系候选，不认同姓、不在界面复制继承资格规则。
local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Context = require("core.PlayerContext")
local Family = require("systems.FamilySystem")
local Succession = require("systems.PersonSuccession")
local M = {}

---@class PersonSuccessionWidgets
---@field panel Panel
---@field summary Label
---@field candidatesLine Label
---@field preferenceLine Label
---@field resultLine Label
---@field estateLine Label
---@field feedback Label
---@field choice Dropdown
---@field buttons table<string, Button>
---@field labels Label[]
---@field heirId number|nil
---@field world table|nil
---@field actorId number|nil
---@field signature string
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
    return c and (c.name or "未名") or (id and ("人物" .. tostring(id)) or "无")
end

---@param gs table
---@param c table
---@return string
local function candidateLabel(gs, c)
    local f = gs.factions and gs.factions[c.factionId]
    return (c.name or "未名") .. " · " .. tostring(c.age or 0) .. "岁 · " .. (f and (f.name or tostring(f.id)) or "无地")
        .. ((c.age or 0) < 18 and "（未达家庭成年；预选本身不授国政）" or "")
end

---@param refs table
---@return boolean
function M.isChoiceOpen(refs)
    local w = refs.successionWidgets --[[@as PersonSuccessionWidgets?]]
    return w ~= nil and w.choice:IsOpen()
end

---@param refs table
function M.closeChoices(refs)
    local w = refs.successionWidgets --[[@as PersonSuccessionWidgets?]]
    if w then w.choice:Close() end
end

---@param refs table
---@return boolean
local function anyChoiceOpen(refs)
    return M.isChoiceOpen(refs)
        or (refs.selfCharacterChoice and refs.selfCharacterChoice:IsOpen())
        or (refs.selfViewChoice and refs.selfViewChoice:IsOpen())
        or (refs.familyWidgets and refs.familyWidgets.target:IsOpen())
        or require("ui.panels.ProfessionPanel").isChoiceOpen(refs) or false
end

---@param w PersonSuccessionWidgets
---@param text string
---@param warning boolean|nil
local function feedback(w, text, warning)
    w.feedback:SetText(text)
    w.feedback:SetFontColor(Skin.color(warning and "textWarn" or "gold") or { 232, 226, 210, 255 })
    print("[PersonSuccessionPanel] " .. text)
end

---@param ctx table
---@return Panel
function M.create(ctx)
    local refs = ctx.refs
    local summary = label("个人后代接续", "personSuccessionSummary")
    local candidatesLine = label("", "personSuccessionCandidates")
    local preferenceLine = label("", "personSuccessionPreference")
    local resultLine = label("", "personSuccessionResult")
    local estateLine = label("", "personSuccessionEstate")
    local result = label("", "personSuccessionFeedback")
    local explanation = label("这里预选的是你死亡后继续扮演的真实活后代，不是立储或任命。幼年/跨国后代保留自己的身份；王位由国家继承另算，县令等任命公职不世袭，公库不进个人遗产。没有合法活后代时转旁观，世界与原时钟继续，不删除人物、军队或国家。")
    local choice = UI.Dropdown { id = "personSuccessionChoice", width = "100%", height = HUD.touchSize(48),
        itemHeight = HUD.touchSize(48), options = {}, placeholder = "选择当前人物的真实活后代（只预选，不切换）", maxVisibleItems = 6 }
    local panel = UI.Panel { id = "personSuccessionPanel", width = "100%", padding = 10, gap = 8, flexShrink = 0,
        backgroundColor = Skin.color("panelBgSoft"), borderWidth = 1,
        borderColor = Skin.color("panelBorder"), borderRadius = 6 }
    ---@type PersonSuccessionWidgets
    local w = { panel = panel, summary = summary, candidatesLine = candidatesLine, preferenceLine = preferenceLine,
        resultLine = resultLine, estateLine = estateLine, feedback = result, choice = choice, buttons = {},
        labels = { summary, candidatesLine, preferenceLine, resultLine, estateLine, result, explanation },
        signature = "", updating = false, lastRefresh = -math.huge }
    refs.successionWidgets = w
    local function refresh()
        w.lastRefresh = -math.huge
        M.refresh(refs, refs.gameState)
    end
    choice.props.onChange = function(_, id)
        if w.updating then return end
        local gs = refs.gameState
        if not gs or w.world ~= gs or w.actorId ~= gs.playerCharacterId then refresh(); return end
        w.heirId = tonumber(id)
        refresh()
    end
    local function perform(clear)
        local gs = refs.gameState
        if not gs then return end
        if w.world ~= gs or w.actorId ~= gs.playerCharacterId then
            refresh(); feedback(w, "人物或世界已改变，请重新查看当前人物后代", true); return
        end
        local actor = Context.find(gs, gs.playerCharacterId)
        if not actor or actor.alive == false then
            refresh(); feedback(w, "当前为旁观或亡故档案，不能预选后代", true); return
        end
        if not clear and not w.heirId then feedback(w, "请先选择一个真实活后代", true); return end
        local heirId = w.heirId
        if clear then heirId = nil end
        local ok, reason = Succession.prefer(gs, actor.id, heirId)
        refresh()
        feedback(w, reason or (ok and (clear and "已清预选，死亡时按有效谱系顺序接续" or "已预选个人后代；不授王位、公职或公库") or "此后代目前不能预选"), not ok)
    end
    local function button(key, text, clear)
        local props = Skin.button("normal", { width = "100%", height = HUD.touchSize(48), fontSize = 12, radius = 6 })
        props.id, props.text, props.onClick = "succession_" .. key, text, function() perform(clear) end
        local b = UI.Button(props)
        w.buttons[key] = b
        return b
    end
    summary:SetFontColor(Skin.color("gold") or { 226, 192, 120, 255 })
    for _, child in ipairs({ summary, candidatesLine, preferenceLine, choice,
        button("prefer", "确认个人后代预选", false), button("clear", "清除预选，恢复谱系顺序", true),
        result, explanation, resultLine, estateLine }) do panel:AddChild(child) end
    return panel
end

---@param refs table
---@param gs table
function M.refresh(refs, gs)
    local w = refs.successionWidgets --[[@as PersonSuccessionWidgets?]]
    if not w or not gs then return end
    local now = os.clock()
    local samePerson = w.world == gs and w.actorId == gs.playerCharacterId
    if samePerson and now - w.lastRefresh < 0.4 then return end
    if not samePerson then
        M.closeChoices(refs)
        w.world, w.actorId = gs, gs.playerCharacterId
        w.heirId, w.signature = nil, ""
        w.feedback:SetText("")
    end
    w.lastRefresh = now
    Succession.ensure(gs)
    local actor = Context.find(gs, gs.playerCharacterId)
    local current = actor and actor.alive ~= false and actor or nil
    local record = actor or Context.getPerson(gs)
    local candidates = current and Succession.candidates(gs, current.id) or {}
    local preferred = current and current.personal and current.personal.preferredSuccessorId
    local options, signature, chosenValid, preferredValid = {}, {}, false, false
    for _, heir in ipairs(candidates) do
        local text = candidateLabel(gs, heir)
        options[#options + 1] = { value = heir.id, label = text }
        signature[#signature + 1] = tostring(heir.id) .. "=" .. text
        if heir.id == w.heirId then chosenValid = true end
        if heir.id == preferred then preferredValid = true end
    end
    if not samePerson then w.heirId = preferredValid and preferred or nil; chosenValid = preferredValid end
    if not anyChoiceOpen(refs) then
        if not chosenValid then w.heirId = nil end
        local text = table.concat(signature, "|")
        w.updating = true
        if w.signature ~= text then w.choice:SetOptions(options); w.signature = text end
        w.choice:SetValue(w.heirId)
        w.updating = false
    end
    w.choice:SetDisabled(not current or #candidates == 0)
    w.buttons.prefer:SetDisabled(not current or not chosenValid)
    w.buttons.clear:SetDisabled(not current or preferred == nil)
    w.summary:SetText("个人后代接续 · " .. (record and (record.name or "未名") or "当前旁观"))
    local default = candidates[1]
    w.candidatesLine:SetText(current and (#candidates > 0 and ("当前合法活后代 " .. tostring(#candidates)
        .. " 人 · 默认接续：" .. candidateLabel(gs, default)) or "当前没有合法活后代；死亡后转旁观，原世界继续")
        or "当前旁观或亡故档案：只读接续记录，不代任何人物预选")
    w.preferenceLine:SetText(preferred and ("已存预选：" .. personName(gs, preferred)
        .. (preferredValid and "（当前有效）" or "（当前失效，死亡时重新校验）")) or "未设预选：死亡时按当前有效谱系顺序接续，不自动绑定新国君")
    -- receipt只显示过去已发生事实；estate.remaining是当前唯一待分配余额，已转统计不再入账。
    local s = gs.successionState
    local receipts, estateRecords = {}, {}
    for _, receipt in pairs(s.playerReceipts or {}) do receipts[#receipts + 1] = receipt end
    table.sort(receipts, function(a, b)
        if (a.month or a.deathMonth or 0) ~= (b.month or b.deathMonth or 0) then
            return (a.month or a.deathMonth or 0) > (b.month or b.deathMonth or 0)
        end
        return (a.personId or 0) > (b.personId or 0)
    end)
    local receiptLines = { "个人接续结果（只读，不重绑人物）：" }
    for i = 1, math.min(3, #receipts) do
        local receipt = receipts[i]
        receiptLines[#receiptLines + 1] = "[月序 " .. tostring(receipt.month or receipt.deathMonth or "?") .. "] "
            .. personName(gs, receipt.personId) .. "亡故 → "
            .. (receipt.status == "spectating" and "无合法活后代，转旁观；世界继续"
                or (personName(gs, receipt.heirId) .. "接续个人身份，不等于承接王位"))
    end
    if #receipts == 0 then receiptLines[#receiptLines + 1] = "尚无已发生接续记录" end
    w.resultLine:SetText(table.concat(receiptLines, "\n"))
    for _, estate in pairs(s.estates or {}) do
        local remains = (estate.remainingGold or 0) > 0 or (estate.remainingGoods and (estate.remainingGoods.grain or 0) > 0)
        local related = gs.playerCharacterId ~= nil and (estate.personId == gs.playerCharacterId
            or estate.heirId == gs.playerCharacterId or estate.recipientId == gs.playerCharacterId)
        if related or remains then estateRecords[#estateRecords + 1] = estate end
    end
    table.sort(estateRecords, function(a, b)
        local aPending = (a.remainingGold or 0) > 0 or (a.remainingGoods and (a.remainingGoods.grain or 0) > 0) or false
        local bPending = (b.remainingGold or 0) > 0 or (b.remainingGoods and (b.remainingGoods.grain or 0) > 0) or false
        if aPending ~= bPending then return aPending end
        if (a.deathMonth or 0) ~= (b.deathMonth or 0) then return (a.deathMonth or 0) > (b.deathMonth or 0) end
        return (a.personId or 0) > (b.personId or 0)
    end)
    local estateLines = { "私人遗产台账（当前相关及未分配；最多显示最近6条）：" }
    for i = 1, math.min(6, #estateRecords) do
        local estate = estateRecords[i]
        estateLines[#estateLines + 1] = string.format("%s · %s · 接续人 %s%s\n待分配 %.2f 金 / %.2f 粮 · 累计已转 %.2f 金 / %.2f 粮（已转非现余额）",
            personName(gs, estate.personId), estate.status == "allocated" and "已分配" or "未分配保留",
            personName(gs, estate.heirId), estate.recipientId and (" · 实际收款人 " .. personName(gs, estate.recipientId)) or "",
            estate.remainingGold or 0, estate.remainingGoods and estate.remainingGoods.grain or 0,
            estate.transferredGold or 0, estate.transferredGoods and estate.transferredGoods.grain or 0)
    end
    if #estateRecords == 0 then estateLines[#estateLines + 1] = "暂无当前相关或未分配遗产记录" end
    if #estateRecords > 6 then estateLines[#estateLines + 1] = "其余 " .. tostring(#estateRecords - 6) .. " 条仍保留于真实台账，本页未展开" end
    estateLines[#estateLines + 1] = "遗产源私库/私粮已清零后只入一次台账；公库、公职不继承，未赚托管退原付款源。"
    w.estateLine:SetText(table.concat(estateLines, "\n"))
end

---@param refs table
---@param metrics table
function M.layout(refs, metrics)
    local w = refs.successionWidgets --[[@as PersonSuccessionWidgets?]]
    if not w then return end
    local f, touch = metrics.factor, HUD.touchSize(48)
    w.panel:SetStyle({ padding = 10 * f, gap = 8 * f })
    for _, line in ipairs(w.labels) do line:SetFontSize(12 * f) end
    w.choice:SetStyle({ height = touch, itemHeight = touch, fontSize = 12 * f })
    for _, b in pairs(w.buttons) do b:SetStyle({ height = touch, fontSize = 12 * f }) end
end

return M
