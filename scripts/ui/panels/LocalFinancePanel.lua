-- 地方财政：账户与任命分开；只挂现有GameUI树，不初始化UI、不回require上层。
-- 国君任免/拨款，县令只管理明授公库；当前人物与权限在每次点击时重读。
local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Context = require("core.PlayerContext")
local Finance = require("systems.LocalFinance")
local M = {}
local PAGE_SIZE = 20

---@class LocalFinanceOverviewRow
---@field button Button
---@field title Label
---@field summary Label
---@field provinceId number|nil

---@class LocalFinancePanelWidgets
---@field panel Panel
---@field box Panel
---@field body Panel
---@field scroll ScrollView
---@field title Label
---@field accountInfo Label
---@field summary Label
---@field permission Label
---@field feedback Label
---@field overviewTitle Label
---@field pageLabel Label
---@field accountChoice Dropdown
---@field provinceChoice Dropdown
---@field actorChoice Dropdown
---@field buttons table<string, Button>
---@field rows LocalFinanceOverviewRow[]
---@field provinces table[]
---@field provinceId number|nil
---@field candidateId number|nil
---@field page number
---@field updating boolean
---@field lastRefresh number
---@field lastChoices number
---@field choicesSignature string
---@field accountSignature string
---@field actorSignature string
---@field world table|nil
---@field actorId number|nil
---@field accountId string|nil

---@param text string
---@param id string|nil
---@return Label
local function label(text, id)
    return UI.Label { id = id, text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

---@param id string
---@param touch number
---@param placeholder string
---@return Dropdown
local function choice(id, touch, placeholder)
    return UI.Dropdown { id = id, width = "100%", height = touch, itemHeight = touch,
        maxVisibleItems = 6, options = {}, placeholder = placeholder, fontFamily = "gufeng",
        triggerBgColor = Skin.color("panelBgSoft"), borderColor = Skin.color("panelBorder"),
        hoverBorderColor = Skin.color("gold"), openBorderColor = Skin.color("gold"),
        arrowColor = Skin.color("gold"), popupBgColor = Skin.color("panelBgSoft"),
        popupBorderColor = Skin.color("panelBorder"), itemSelectedTextColor = Skin.color("gold"),
        itemHoverBgColor = Skin.color("rowHover") }
end

---@param value number|nil
---@return string
local function money(value)
    return string.format("%.2f", value or 0):gsub("%.?0+$", "")
end

---@param gs table
---@param pid number|nil
---@return table|nil
local function province(gs, pid)
    return pid and gs.provinces and gs.provinces[pid] or nil
end

---@param accounts table[]
---@param pid number|nil
---@return table|nil
local function localAccount(accounts, pid)
    for _, a in ipairs(accounts) do
        if a.kind == "local" and a.provinceId == pid then return a end
    end
    return nil
end

---@param gs table
---@param accounts table[]
---@param pid number|nil
---@return table|nil
local function localAccountForView(gs, accounts, pid)
    local available = localAccount(accounts, pid)
    if available then return available end
    local p = province(gs, pid)
    local actor = Context.find(gs, gs.playerCharacterId)
    local record = pid and Finance.appointment(gs, pid)
    -- 敌占暂停不会销户；本人有效任命或真国君可看余额，但resolve不授命令权。
    if p and actor and actor.alive ~= false and actor.factionId == p.ownerId
        and (Context.controlledFactionId(gs) == p.ownerId or (record and record.actorId == actor.id)) then
        local fid = tonumber(p.ownerId)
        if fid and pid then return Finance.resolve(gs, string.format("local:%.0f:%.0f", fid, pid)) end
    end
    return nil
end

---@param gs table
---@param accounts table[]
---@param pid number
---@return string
local function provinceSummary(gs, accounts, pid)
    local p = province(gs, pid)
    if not p then return "省份不存在，不能操作" end
    local record = Finance.appointment(gs, pid)
    local holder = record and Context.find(gs, record.actorId)
    local a = localAccountForView(gs, accounts, pid)
    local status = record and (record.active == false and "县令：任命已撤销" or
        ("县令：" .. (holder and holder.alive ~= false and (holder.name or "未名") or "任命已失效"))) or "县令：空缺"
    local balance = a and ("地方公库：" .. money(a.gold) .. "金") or "地方公库：—（尚未设立或当前无权查看）"
    if p.occupiedBy and p.occupiedBy ~= p.ownerId then status = status .. "；敌占期间暂停管理" end
    if gs.battles and gs.battles[pid] then status = status .. "；交战中不能建设" end
    return status .. "\n" .. balance
end

---@param gs table
---@param accounts table[]
---@return table[]
local function visibleProvinces(gs, accounts)
    local result, seen = {}, {}
    local rulerId = Context.controlledFactionId(gs)
    local function add(p)
        local id = p and tonumber(p.id)
        if id and not seen[id] then seen[id] = true; result[#result + 1] = p end
    end
    if rulerId then
        -- 国君可任命自己所有的省，不能只列当前国库scope而藏起已有地方账户省。
        for _, p in pairs(gs.provinces or {}) do if p.ownerId == rulerId then add(p) end end
    else
        -- 多处兼任可逐账户查看；不是把所属国领土全部当作授权辖区。
        for _, a in ipairs(accounts) do if a.kind == "local" then add(province(gs, a.provinceId)) end end
        for _, p in ipairs(Finance.scope(gs, gs.playerCharacterId)) do add(p) end
    end
    table.sort(result, function(a, b) return (tonumber(a.id) or 0) < (tonumber(b.id) or 0) end)
    return result
end

---@param w LocalFinancePanelWidgets
---@param text string
---@param warning boolean|nil
local function feedback(w, text, warning)
    w.feedback:SetText(text)
    w.feedback:SetFontColor(Skin.color(warning and "textWarn" or "gold") or { 232, 226, 210, 255 })
    print("[LocalFinancePanel] " .. text)
end

---@param ctx table
---@return Panel
function M.create(ctx)
    local refs, gameUI = ctx.refs, ctx.GameUI
    local touch = HUD.touchSize(48)
    local title = label("地方财政", "localFinanceTitle")
    local accountInfo = label("", "localFinanceAccountInfo")
    local summary = label("", "localFinanceSummary")
    local permission = label("", "localFinancePermission")
    local result = label("", "localFinanceFeedback")
    local overviewTitle, pageLabel = label("省份公库与县令（每页20省）"), label("", "localFinancePage")
    local accountChoice = choice("localFinanceAccountChoice", touch, "没有获授权的公库")
    local provinceChoice = choice("localFinanceProvinceChoice", touch, "选择省份查看")
    local actorChoice = choice("localFinanceActorChoice", touch, "选择本国存活成年人")
    local body = UI.Panel { width = "100%", gap = 8 }
    local scroll = UI.ScrollView { width = "100%", flexGrow = 1, flexBasis = 0, flexShrink = 1,
        scrollY = true, scrollX = false, children = { body } }
    local box = UI.Panel { id = "localFinancePanelBox", width = "96%", height = "96%", padding = 12, gap = 8,
        backgroundColor = Skin.color("panelBg"), borderWidth = 1, borderColor = Skin.color("panelBorder"),
        borderRadius = 8, pointerEvents = "auto", onClick = function() end }
    local panel = UI.Panel { id = "localFinancePanel", position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 70 }, pointerEvents = "auto", justifyContent = "center", alignItems = "center",
        children = { box }, onClick = function() gameUI.hideLocalFinancePanel() end }
    ---@type LocalFinancePanelWidgets
    local w = { panel = panel, box = box, body = body, scroll = scroll, title = title,
        accountInfo = accountInfo, summary = summary, permission = permission, feedback = result,
        overviewTitle = overviewTitle, pageLabel = pageLabel, accountChoice = accountChoice,
        provinceChoice = provinceChoice, actorChoice = actorChoice, buttons = {}, rows = {}, provinces = {},
        page = 1, updating = false, lastRefresh = -math.huge, lastChoices = -math.huge,
        choicesSignature = "", accountSignature = "", actorSignature = "" }
    refs.localFinanceWidgets, refs.localFinancePanel = w, panel
    local function refresh()
        M.refresh(refs, refs.gameState, true)
        if gameUI.update and refs.gameState then gameUI.update(refs.gameState) end
    end
    accountChoice.props.onChange = function(_, id)
        if w.updating then return end
        local gs = refs.gameState
        if not gs then return end
        local ok, reason = Finance.select(gs, gs.playerCharacterId, id)
        feedback(w, reason or (ok and "管理账户已切换；私库不变" or "账户无效或未授权"), not ok)
        if ok then
            local a = Finance.current(gs, gs.playerCharacterId)
            w.provinceId = a and a.kind == "local" and a.provinceId or nil
            w.page = 1
        end
        refresh()
    end
    provinceChoice.props.onChange = function(_, id)
        if w.updating then return end
        w.provinceId = tonumber(id)
        refresh()
    end
    actorChoice.props.onChange = function(_, id)
        if w.updating then return end
        w.candidateId = tonumber(id)
        refresh()
    end
    local function perform(key)
        local gs = refs.gameState
        if not gs then return end
        -- 不缓存打开时的君主或授权；实际操作再次交由财政core校验。
        local actorId, pid = gs.playerCharacterId, w.provinceId
        if key == "buildings" then
            local a = Finance.current(gs, actorId)
            local scope = Finance.scope(gs, actorId)
            if not a or #scope == 0 then
                feedback(w, "当前账户没有可管理建筑辖区；请先取得任命或切换公库", true); refresh(); return
            end
            local target = a.kind == "local" and a.provinceId or nil
            for _, p in ipairs(scope) do if tonumber(p.id) == pid then target = pid; break end end
            gameUI.openNavigation("buildings", target)
            return
        end
        local rulerId = Context.controlledFactionId(gs)
        local allowed, reason = Context.canAct(gs, "地方财政任免与拨款", rulerId)
        if not allowed then feedback(w, reason or "只有真正国君可以任免与拨款", true); refresh(); return end
        local p = province(gs, pid)
        if not pid or not p or p.ownerId ~= rulerId then
            feedback(w, "请先选择本国有效省份；查看外省不授任免或取款权", true); refresh(); return
        end
        local ok, message
        if key == "assign" then
            if not w.candidateId then feedback(w, "请先选择本国存活成年人", true); return end
            ok, message = Finance.appoint(gs, actorId, w.candidateId, pid)
        elseif key == "dismiss" then
            ok, message = Finance.dismiss(gs, actorId, pid)
        else
            local amounts = { grant100 = 100, grant300 = 300, remit50 = -50 }
            local amount = amounts[key]
            if not amount then return end
            ok, message = Finance.transfer(gs, actorId, pid, amount)
            if ok and not message then
                message = amount > 0 and ("国库拨款" .. money(amount) .. "金到地方公库")
                    or ("地方公库上缴" .. money(-amount) .. "金到国库")
            end
        end
        feedback(w, message or (ok and "指令已执行" or "当前无法执行"), not ok)
        refresh()
    end
    local function button(key, text, fn)
        local props = Skin.button("normal", { height = touch, fontSize = 12, radius = 6 })
        props.id, props.text, props.onClick = "localFinance_" .. key, text, fn
        props.flexShrink, props.paddingHorizontal = 0, 4
        local b = UI.Button(props)
        w.buttons[key] = b
        return b
    end
    local close = button("close", "关闭", function() gameUI.hideLocalFinancePanel() end)
    close:SetWidth(HUD.touchSize(72))
    title:SetStyle({ width = "auto", flexGrow = 1, flexBasis = 0, flexShrink = 1, fontFamily = "gufeng", fontSize = 18 })
    title:SetFontColor(Skin.color("gold") or { 226, 192, 120, 255 })
    box:AddChild(UI.Panel { width = "100%", flexDirection = "row", alignItems = "center", gap = 8, flexShrink = 0,
        children = { title, close } })
    box:AddChild(scroll)
    body:AddChild(label("当前管理公库（可兼任多处，切换不移动金钱）"))
    body:AddChild(accountChoice)
    body:AddChild(accountInfo)
    body:AddChild(button("buildings", "进入当前账户建筑辖区", function() perform("buildings") end))
    body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    body:AddChild(label("省份与县令（查看省份不会偷偷切换付款账户）"))
    body:AddChild(provinceChoice)
    body:AddChild(summary)
    body:AddChild(label("任命对象：本国活成年人，可任本人，也可与其他职务兼任"))
    body:AddChild(actorChoice)
    body:AddChild(UI.Panel { id = "localFinanceActions", width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 8,
        children = {
            button("assign", "任命为该省县令", function() perform("assign") end),
            button("dismiss", "罢免该省县令", function() perform("dismiss") end),
            button("grant100", "国库拨100金", function() perform("grant100") end),
            button("grant300", "国库拨300金", function() perform("grant300") end),
            button("remit50", "地方上缴50金", function() perform("remit50") end),
        } })
    body:AddChild(permission)
    body:AddChild(result)
    body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    body:AddChild(overviewTitle)
    local previous = button("previous", "上一页", function() w.page = math.max(1, w.page - 1); refresh() end)
    local nextPage = button("next", "下一页", function()
        w.page = math.min(math.max(1, math.ceil(#w.provinces / PAGE_SIZE)), w.page + 1); refresh()
    end)
    pageLabel:SetStyle({ width = "auto", flexGrow = 1, flexBasis = 0, flexShrink = 1, textAlign = "center" })
    body:AddChild(UI.Panel { width = "100%", flexDirection = "row", alignItems = "center", gap = 8,
        children = { previous, pageLabel, nextPage } })
    for i = 1, PAGE_SIZE do
        local rowTitle, rowSummary = label(""), label("")
        local props = Skin.button("secondary", { width = "100%", fontSize = 12, radius = 6 })
        props.id, props.height, props.minHeight = "localFinanceOverview_" .. i, "auto", touch
        props.padding, props.flexShrink, props.text = 8, 0, ""
        local rowButton = UI.Button(props)
        rowButton:AddChild(UI.Panel { width = "100%", gap = 4, pointerEvents = "none", children = { rowTitle, rowSummary } })
        ---@type LocalFinanceOverviewRow
        local row = { button = rowButton, title = rowTitle, summary = rowSummary }
        rowButton.props.onClick = function()
            if not row.provinceId then return end
            w.provinceId = row.provinceId
            refresh()
            scroll:ScrollToTop()
        end
        w.rows[i] = row
        body:AddChild(rowButton)
        rowButton:Hide()
    end
    panel:Hide()
    print("[LocalFinancePanel] 已创建账户/任免/守恒转账入口和20行复用总览")
    return panel
end

---@param refs table
---@param gs table|nil
---@param force boolean|nil
function M.refresh(refs, gs, force)
    ---@type LocalFinancePanelWidgets|nil
    local w = refs.localFinanceWidgets
    if not w or not gs or not w.panel:IsVisible() then return end
    local actorId = gs.playerCharacterId
    local identityChanged = w.world ~= gs or w.actorId ~= actorId
    if identityChanged then
        -- 换人物/读新世界时旧浮层不属于新主体，必须先关闭；普通同身份刷新不动滚动。
        M.closeChoices(refs)
        w.lastRefresh = -math.huge
    end
    -- 不在任何一个下拉展开时SetOptions/SetValue；保持浮层滚动和程序回填guard。
    if w.accountChoice:IsOpen() or w.provinceChoice:IsOpen() or w.actorChoice:IsOpen() then return end
    local now = os.clock()
    if not force and now - w.lastRefresh < 0.4 then return end
    w.lastRefresh = now
    local current = Finance.current(gs, actorId)
    local accounts = Finance.available(gs, actorId)
    local accountId = current and current.id or nil
    local changed = identityChanged or w.accountId ~= accountId
    if changed then
        w.page, w.lastChoices = 1, -math.huge
        if not force then
            if identityChanged then w.provinceId = current and current.kind == "local" and current.provinceId or nil
            elseif current and current.kind == "local" then w.provinceId = current.provinceId end
            -- 同一人物原账户暂停/关闭时保留所看省，明确说明撤权，不暗换国库。
        end
        w.candidateId = nil
        if identityChanged then w.feedback:SetText("") end
    end
    w.world, w.actorId, w.accountId = gs, actorId, accountId
    local rulerId = Context.controlledFactionId(gs)
    if force or changed or now - w.lastChoices >= 1 then
        w.lastChoices = now
        local provinces = visibleProvinces(gs, accounts)
        local choices, signature, found = {}, {}, false
        for _, p in ipairs(provinces) do
            local id = tonumber(p.id)
            choices[#choices + 1] = { value = id, label = tostring(id) .. " · " .. (p.name or "未名") }
            signature[#signature + 1] = tostring(id) .. "=" .. (p.name or "")
            if id == w.provinceId then found = true end
        end
        local selected = province(gs, w.provinceId)
        if selected and not found then
            choices[#choices + 1] = { value = w.provinceId, label = tostring(w.provinceId) .. " · " .. (selected.name or "未名") .. "（无当前授权）" }
            signature[#signature + 1] = "outside=" .. tostring(w.provinceId)
        elseif not selected then w.provinceId = provinces[1] and tonumber(provinces[1].id) or nil end
        w.provinces = provinces
        local accountOptions, accountSig = {}, {}
        for _, a in ipairs(accounts) do
            accountOptions[#accountOptions + 1] = { value = a.id, label = (a.name or a.id) .. (a.kind == "national" and " · 国库" or " · 地方公库") }
            accountSig[#accountSig + 1] = a.id .. "=" .. (a.name or "")
        end
        local actorOptions, actorSig, seen = {}, {}, {}
        local f = rulerId and gs.factions and gs.factions[rulerId]
        if f then
            for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
                for _, c in ipairs(list) do
                    if c.id and c.alive ~= false and c.factionId == rulerId and (tonumber(c.age) or 0) >= 18 and not seen[c.id] then
                        seen[c.id] = true
                        actorOptions[#actorOptions + 1] = { value = c.id, label = (c.name or "未名") .. " · " .. tostring(c.age) .. "岁"
                            .. (c.id == actorId and "（本人）" or "") .. (c.training_ and "（外出历练，不可任命）" or ""), disabled = c.training_ ~= nil and c.training_ ~= false }
                    end
                end
            end
        end
        table.sort(actorOptions, function(a, b) return a.value < b.value end)
        local candidateFound = false
        for _, opt in ipairs(actorOptions) do
            actorSig[#actorSig + 1] = tostring(opt.value) .. "=" .. opt.label
            if opt.value == w.candidateId then candidateFound = true end
        end
        if not candidateFound then w.candidateId = nil end
        w.updating = true
        local sig = table.concat(signature, ";")
        if sig ~= w.choicesSignature then w.choicesSignature = sig; w.provinceChoice:SetOptions(choices) end
        local asig = table.concat(accountSig, ";")
        if asig ~= w.accountSignature then w.accountSignature = asig; w.accountChoice:SetOptions(accountOptions) end
        local csig = table.concat(actorSig, ";")
        if csig ~= w.actorSignature then w.actorSignature = csig; w.actorChoice:SetOptions(actorOptions) end
        w.provinceChoice:SetValue(w.provinceId)
        w.accountChoice:SetValue(accountId)
        w.actorChoice:SetValue(w.candidateId)
        w.updating = false
        w.accountChoice:SetDisabled(#accounts == 0)
        w.actorChoice:SetDisabled(not rulerId or #actorOptions == 0)
    end
    local scope = Finance.scope(gs, actorId)
    w.accountInfo:SetText(current and ((current.name or current.id) .. "：" .. money(current.gold) .. "金\n当前建筑辖区" .. tostring(#scope) .. "省。国库与地方公库分别支付，不能跨账户暗扣。")
        or "公库：—。当前无有效公共账户，或原选择账户已暂停/关闭。无权使用时不暗换其他账户；可在上方重新选择有效公库。")
    local pid = w.provinceId
    local p = province(gs, pid)
    local account = localAccount(accounts, pid)
    local appointment = pid and Finance.appointment(gs, pid)
    w.summary:SetText(p and ((p.name or "未名") .. "（省" .. tostring(pid) .. "）\n" .. provinceSummary(gs, accounts, pid)) or "当前没有可查看的授权省份。国君任命后，地方公库初值为0，需实际拨款。")
    local canManage, why = false, "未选择有效省份"
    if pid then canManage, why = Finance.authorize(gs, actorId, pid) end
    local actor = Context.find(gs, actorId)
    local candidate = Context.find(gs, w.candidateId)
    local ownsProvince = rulerId and actor and not actor.training_ and p and p.ownerId == rulerId and not p.isWasteland and not p.isOcean
    local localAllowed = ownsProvince and not (p.occupiedBy and p.occupiedBy ~= rulerId)
    local candidateAllowed = candidate and candidate.alive ~= false and not candidate.training_
        and candidate.factionId == rulerId and (tonumber(candidate.age) or 0) >= 18
    local nationalGold = 0
    for _, a in ipairs(accounts) do if a.kind == "national" then nationalGold = a.gold or 0; break end end
    w.buttons.assign:SetDisabled(not localAllowed or not candidateAllowed or (appointment and appointment.actorId == w.candidateId))
    w.buttons.dismiss:SetDisabled(not ownsProvince or not appointment or appointment.active == false)
    w.buttons.grant100:SetDisabled(not localAllowed or not account or nationalGold < 100)
    w.buttons.grant300:SetDisabled(not localAllowed or not account or nationalGold < 300)
    w.buttons.remit50:SetDisabled(not localAllowed or not account or (account.gold or 0) < 50)
    w.buttons.buildings:SetDisabled(not current or #scope == 0)
    w.permission:SetText((rulerId and "只有真正国君可任免及拨款/上缴；拨款始终从该国国库同额支出。" or "本人物仅可使用明授地方公库；任免、拨款与上缴均无权。")
        .. "\n" .. (canManage and "所选省属于当前管理账户，可以进入建筑管理。" or ("所选省只读：" .. (why or "无当前账户权限")))
        .. "\n新地方账户初值0；本批省税仍归全国，不另发地方税或凭空送钱。离任/死亡不带走公款，敌占暂停、失地撤权；公款不进私库或遗产。")
    local pages = math.max(1, math.ceil(#w.provinces / PAGE_SIZE))
    w.page = math.max(1, math.min(w.page, pages))
    w.pageLabel:SetText(string.format("%d / %d页 · %d省", w.page, pages, #w.provinces))
    w.buttons.previous:SetDisabled(w.page <= 1)
    w.buttons.next:SetDisabled(w.page >= pages)
    for i, row in ipairs(w.rows) do
        local rp = w.provinces[(w.page - 1) * PAGE_SIZE + i]
        row.provinceId = rp and tonumber(rp.id) or nil
        row.button:SetVisible(rp ~= nil)
        if rp and row.provinceId then
            row.title:SetText(tostring(rp.id) .. " · " .. (rp.name or "未名") .. (row.provinceId == pid and "（已选）" or ""))
            row.summary:SetText(provinceSummary(gs, accounts, row.provinceId))
        end
    end
end

---@param refs table
---@param pid number|nil
function M.show(refs, pid)
    ---@type LocalFinancePanelWidgets|nil
    local w = refs.localFinanceWidgets
    if not w then return end
    M.closeChoices(refs)
    local gs = refs.gameState
    local account = gs and Finance.current(gs, gs.playerCharacterId)
    local previousPid = gs and w.world == gs and w.actorId == gs.playerCharacterId and w.provinceId or nil
    w.provinceId = pid and tonumber(pid)
        or (account and account.kind == "local" and tonumber(account.provinceId) or nil) or previousPid
    w.lastChoices, w.lastRefresh = -math.huge, -math.huge
    w.feedback:SetText("")
    w.panel:Show()
    M.refresh(refs, refs.gameState, true)
    w.scroll:ScrollToTop()
end

---@param refs table
function M.closeChoices(refs)
    ---@type LocalFinancePanelWidgets|nil
    local w = refs.localFinanceWidgets
    if not w then return end
    for _, dropdown in ipairs({ w.accountChoice, w.provinceChoice, w.actorChoice }) do
        if dropdown:IsOpen() then dropdown:Close() end
    end
end

---@param refs table
function M.hide(refs)
    ---@type LocalFinancePanelWidgets|nil
    local w = refs.localFinanceWidgets
    if not w then return end
    M.closeChoices(refs)
    w.panel:Hide()
end

---@param refs table
---@param m table
function M.layout(refs, m)
    ---@type LocalFinancePanelWidgets|nil
    local w = refs.localFinanceWidgets
    if not w then return end
    local f, width = m.factor, m.contentW - 12 * m.factor
    w.box:SetStyle({ width = width, maxWidth = width, height = math.max(0, m.contentH - 12 * f), padding = 12 * f, gap = 8 * f })
    w.body:SetStyle({ gap = 8 * f })
    w.title:SetFontSize(18 * f)
    for _, l in ipairs(w.body.children) do
        if l.className == "Label" then
            local text = l --[[@as Label]]
            text:SetFontSize(12 * f)
        end
    end
    w.pageLabel:SetFontSize(12 * f)
    for _, dropdown in ipairs({ w.accountChoice, w.provinceChoice, w.actorChoice }) do
        dropdown:SetStyle({ height = 48 * f, fontSize = 12 * f })
    end
    local actions = w.body:FindById("localFinanceActions")
    if actions then actions:SetStyle({ gap = 8 * f }) end
    for key, b in pairs(w.buttons) do
        b:SetStyle({ height = 48 * f, fontSize = 12 * f, width = (width - 32 * f) / 2 })
        if key == "close" then b:SetWidth(72 * f)
        elseif key == "previous" or key == "next" then b:SetWidth(80 * f)
        elseif key == "buildings" then b:SetStyle({ width = "100%" }) end
    end
    for _, row in ipairs(w.rows) do
        row.button:SetStyle({ height = "auto", minHeight = 48 * f, padding = 8 * f })
        row.title:SetFontSize(12 * f)
        row.summary:SetFontSize(11 * f)
    end
end

return M
