-- 建筑页面：名称/队列/维护状态；只复用20行总览，不为全地图预建控件。
-- 查看国家与命令权限分离；按钮点击时重新取当前玩家人物ID，规则与扣款交给系统。
local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Finance = require("systems.LocalFinance")
local Definitions = require("data.Buildings")
local Buildings = require("systems.BuildingSystem")
local M = {}
local PAGE_SIZE = 20

---@class BuildingsOverviewRow
---@field button Button
---@field title Label
---@field summary Label
---@field provinceId number|nil

---@class BuildingsPanelWidgets
---@field panel Panel
---@field box Panel
---@field body Panel
---@field scroll ScrollView
---@field title Label
---@field scope Label
---@field info Label
---@field description Label
---@field summary Label
---@field effects Label
---@field permission Label
---@field feedback Label
---@field overviewTitle Label
---@field pageLabel Label
---@field provinceChoice Dropdown
---@field buildingChoice Dropdown
---@field buttons table<string, Button>
---@field rows BuildingsOverviewRow[]
---@field provinces table[]
---@field provinceId number|nil
---@field buildingId string|nil
---@field page number
---@field updating boolean
---@field lastRefresh number
---@field lastChoices number
---@field choicesSignature string
---@field world table|nil
---@field actorId number|nil
---@field scopeId string|nil

---@param text string
---@param id string|nil
---@return Label
local function label(text, id)
    return UI.Label { id = id, text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

---@param id string|nil
---@return table|nil
local function definition(id)
    for _, def in ipairs(Definitions.list) do if def.id == id then return def end end
    return nil
end

---@param gs table
---@return string
local function scopeId(gs)
    local account = Finance.current(gs, gs.playerCharacterId)
    return account and account.id or ("view:" .. tostring(gs.viewFactionId))
end

---@param gs table
---@param pid number|nil
---@return table|nil
local function province(gs, pid)
    return pid and gs.provinces and gs.provinces[pid] or nil
end

---@param w BuildingsPanelWidgets
---@param text string
---@param warning boolean|nil
local function feedback(w, text, warning)
    w.feedback:SetText(text)
    w.feedback:SetFontColor(Skin.color(warning and "textWarn" or "gold") or { 232, 226, 210, 255 })
    print("[BuildingsPanel] " .. text)
end

---@param ctx table
---@return Panel
function M.create(ctx)
    local refs, gameUI = ctx.refs, ctx.GameUI
    local touch = HUD.touchSize(48)
    local title, scope = label("建筑", "buildingsTitle"), label("")
    local info, description, summary = label(""), label(""), label("", "buildingsSummary")
    local effects, permission, result = label(""), label(""), label("", "buildingsFeedback")
    local overviewTitle, pageLabel = label("辖区总览（每页20省，点省份查看）"), label("")
    local provinceChoice = UI.Dropdown { id = "buildingsProvinceChoice", width = "100%",
        height = touch, itemHeight = touch, maxVisibleItems = 6, options = {}, placeholder = "选择省份" }
    local options = {}
    for _, def in ipairs(Definitions.list) do
        options[#options + 1] = { value = def.id, label = def.name .. " · " .. def.category }
    end
    local buildingChoice = UI.Dropdown { id = "buildingsBuildingChoice", width = "100%",
        height = touch, itemHeight = touch, maxVisibleItems = 6, options = options,
        value = options[1] and options[1].value, placeholder = "选择建筑" }
    local body = UI.Panel { width = "100%", gap = 8 }
    local scroll = UI.ScrollView { width = "100%", flexGrow = 1, flexBasis = 0, flexShrink = 1,
        scrollY = true, scrollX = false, children = { body } }
    local box = UI.Panel { id = "buildingsPanelBox", width = "96%", height = "96%", padding = 12, gap = 8,
        backgroundColor = Skin.color("panelBg"), borderWidth = 1,
        borderColor = Skin.color("panelBorder"), borderRadius = 8, pointerEvents = "auto", onClick = function() end }
    local panel = UI.Panel { id = "buildingsPanel", position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 70 }, pointerEvents = "auto",
        justifyContent = "center", alignItems = "center", children = { box },
        onClick = function() gameUI.hideBuildingsPanel() end }
    ---@type BuildingsPanelWidgets
    local w = { panel = panel, box = box, body = body, scroll = scroll, title = title, scope = scope,
        info = info, description = description, summary = summary, effects = effects, permission = permission,
        feedback = result, overviewTitle = overviewTitle, pageLabel = pageLabel,
        provinceChoice = provinceChoice, buildingChoice = buildingChoice, buttons = {}, rows = {}, provinces = {},
        buildingId = options[1] and options[1].value, page = 1, updating = false,
        lastRefresh = -math.huge, lastChoices = -math.huge, choicesSignature = "" }
    refs.buildingsWidgets, refs.buildingsPanel = w, panel

    local function refresh()
        w.lastRefresh = -math.huge
        M.refresh(refs, refs.gameState)
    end
    provinceChoice.props.onChange = function(_, id)
        if w.updating then return end
        w.provinceId = tonumber(id)
        refresh()
    end
    buildingChoice.props.onChange = function(_, id)
        if w.updating then return end
        w.buildingId = id
        refresh()
    end

    local function perform(key)
        local gs = refs.gameState
        if not gs then return end
        -- 真实闭包绝不沿用打开时的角色、所查看国家或旧province对象。
        local actorId = gs.playerCharacterId
        local pid, defid = w.provinceId, w.buildingId
        local isBatch = key == "batchBuild" or key == "allOn" or key == "allOff"
        if (key == "build" or key == "upgrade" or key == "repair" or key == "batchBuild") and not defid then
            feedback(w, "请先选择建筑", true); return
        end
        if not isBatch and not pid then feedback(w, "请先选择有效省份", true); return end
        if isBatch then
            local scope = Finance.scope(gs, actorId)
            if #scope == 0 then feedback(w, "当前公库没有可管理的建筑辖区", true); refresh(); return end
        else
            local allowed, reason = Finance.authorize(gs, actorId, pid)
            if not allowed then feedback(w, reason or "当前人物不能管理此省", true); refresh(); return end
        end
        if key == "batchBuild" then
            local r = Buildings.batchBuild(gs, actorId, defid)
            feedback(w, string.format("一键建设：开工%d省，跳过%d省，支出%s金%s", r.started or 0, r.skipped or 0,
                tostring(r.cost or 0), r.reason and ("；" .. r.reason) or ""), (r.started or 0) == 0)
        elseif key == "allOn" or key == "allOff" then
            local ok, reason = Buildings.batchMaintenance(gs, actorId, key == "allOn")
            feedback(w, reason or (ok and "全辖区自动维护指令已执行" or "未能设置自动维护"), not ok)
        else
            local ok, reason
            if key == "build" then ok, reason = Buildings.build(gs, actorId, pid, defid)
            elseif key == "upgrade" then ok, reason = Buildings.upgrade(gs, actorId, pid, defid)
            elseif key == "repair" then ok, reason = Buildings.repair(gs, actorId, pid, defid)
            else
                local state = Buildings.get(gs, pid)
                ok, reason = Buildings.setMaintenance(gs, actorId, pid, not state.autoMaintain)
            end
            feedback(w, reason or (ok and "指令已执行" or "当前不能执行此指令"), not ok)
        end
        refresh()
    end
    local function button(key, text, fn)
        local props = Skin.button("normal", { height = touch, fontSize = 12, radius = 6 })
        props.id, props.text, props.onClick = "buildings_" .. key, text, fn
        props.flexShrink, props.paddingHorizontal = 0, 4
        local b = UI.Button(props)
        w.buttons[key] = b
        return b
    end
    local close = button("close", "关闭", function() gameUI.hideBuildingsPanel() end)
    close:SetStyle({ width = HUD.touchSize(72) })
    title:SetStyle({ width = "auto", flexGrow = 1, flexBasis = 0, flexShrink = 1, fontFamily = "gufeng", fontSize = 18 })
    title:SetFontColor(Skin.color("gold") or { 226, 192, 120, 255 })
    box:AddChild(UI.Panel { width = "100%", flexDirection = "row", alignItems = "center", gap = 8, flexShrink = 0,
        children = { title, close } })
    box:AddChild(scroll)
    body:AddChild(scope)
    body:AddChild(label("省份（查看不授管理权）"))
    body:AddChild(provinceChoice)
    body:AddChild(summary)
    body:AddChild(effects)
    body:AddChild(label("所选建筑"))
    body:AddChild(buildingChoice)
    body:AddChild(info)
    body:AddChild(description)
    body:AddChild(permission)
    local actions = UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 8,
        children = {
            button("build", "该省建造", function() perform("build") end),
            -- 2026-10-26：升级（集市/水利/衙署三种有等级的才能升）
            button("upgrade", "升级所选", function() perform("upgrade") end),
            button("batchBuild", "一键全辖区建造", function() perform("batchBuild") end),
            button("repair", "修复所选", function() perform("repair") end),
            button("maintenance", "开启该省自动维护", function() perform("maintenance") end),
            button("allOn", "全辖区开维护", function() perform("allOn") end),
            button("allOff", "全辖区关维护", function() perform("allOff") end),
        } }
    body:AddChild(actions)
    body:AddChild(result)
    body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    body:AddChild(overviewTitle)
    local previous = button("previous", "上一页", function()
        w.page = math.max(1, w.page - 1)
        refresh()
    end)
    local nextPage = button("next", "下一页", function()
        w.page = math.min(math.max(1, math.ceil(#w.provinces / PAGE_SIZE)), w.page + 1)
        refresh()
    end)
    pageLabel:SetStyle({ width = "auto", flexGrow = 1, flexBasis = 0, flexShrink = 1, textAlign = "center" })
    body:AddChild(UI.Panel { width = "100%", flexDirection = "row", alignItems = "center", gap = 8,
        children = { previous, pageLabel, nextPage } })
    for i = 1, PAGE_SIZE do
        local rowTitle, rowSummary = label(""), label("")
        local rowProps = Skin.button("secondary", { width = "100%", fontSize = 12, radius = 6 })
        rowProps.id, rowProps.height, rowProps.minHeight = "buildingsOverview_" .. i, "auto", touch
        rowProps.padding, rowProps.flexShrink, rowProps.text = 8, 0, ""
        local rowButton = UI.Button(rowProps)
        rowButton:AddChild(UI.Panel { width = "100%", gap = 4, pointerEvents = "none", children = { rowTitle, rowSummary } })
        ---@type BuildingsOverviewRow
        local row = { button = rowButton, title = rowTitle, summary = rowSummary }
        rowButton.props.onClick = function()
            if not row.provinceId then return end
            w.provinceId = row.provinceId
            w.updating = true
            provinceChoice:SetValue(w.provinceId)
            w.updating = false
            refresh()
            scroll:ScrollToTop()
        end
        w.rows[i] = row
        body:AddChild(rowButton)
        rowButton:Hide()
    end
    panel:Hide()
    print("[BuildingsPanel] 已创建名称页面与20行复用总览")
    return panel
end

---@param refs table
---@param gs table
---@param force boolean|nil
function M.refresh(refs, gs, force)
    ---@type BuildingsPanelWidgets|nil
    local w = refs.buildingsWidgets
    if not w or not gs or not w.panel:IsVisible() then return end
    local identityChanged = w.world ~= gs or w.actorId ~= gs.playerCharacterId
    if identityChanged then
        -- 主体已变，关闭旧身份浮层；正常刷新/force仍不打断同身份下拉滚动。
        if w.provinceChoice:IsOpen() then w.provinceChoice:Close() end
        if w.buildingChoice:IsOpen() then w.buildingChoice:Close() end
        w.lastRefresh = -math.huge
    end
    -- 展开时不SetOptions、不重置滚动偏移；关闭后再补最新领土/人物变化。
    if w.provinceChoice:IsOpen() or w.buildingChoice:IsOpen() then return end
    local now = os.clock()
    if not force and now - w.lastRefresh < 0.4 then return end
    w.lastRefresh = now
    local fid = scopeId(gs)
    local changed = identityChanged or w.scopeId ~= fid
    if changed then
        w.page, w.lastChoices = 1, -math.huge
        if not force then w.provinceId = nil end
    end
    w.world, w.actorId, w.scopeId = gs, gs.playerCharacterId, fid
    if force or changed or now - w.lastChoices >= 1 then
        w.lastChoices = now
        local account = Finance.current(gs, gs.playerCharacterId)
        -- 当前公共账户决定可操作辖区；无账户时只查看原查看国，不授命令权。
        local viewFactionId = tonumber(gs.viewFactionId)
        local rawProvinces = account and Finance.scope(gs, gs.playerCharacterId)
            or Buildings.listProvinces(gs, viewFactionId)
        local provinces = {}
        for _, p in ipairs(rawProvinces) do
            local id = tonumber(p.id)
            if id and province(gs, id) then provinces[#provinces + 1] = p end
        end
        local choices, signature, found = {}, {}, false
        for _, p in ipairs(provinces) do
            local id = tonumber(p.id)
            choices[#choices + 1] = { value = id, label = tostring(id) .. " · " .. (p.name or "未名") }
            signature[#signature + 1] = tostring(id) .. "=" .. (p.name or "")
            if id == w.provinceId then found = true end
        end
        -- 地图省面板可查看外省，不把外省误加入全辖区批量范围。
        local selected = province(gs, w.provinceId)
        if selected and not found then
            choices[#choices + 1] = { value = w.provinceId, label = tostring(w.provinceId) .. " · " .. (selected.name or "未名") .. "（辖区外）" }
            signature[#signature + 1] = "outside=" .. tostring(w.provinceId)
        elseif not selected then
            w.provinceId = provinces[1] and tonumber(provinces[1].id) or nil
        end
        w.provinces = provinces
        local sig = table.concat(signature, ";")
        w.updating = true
        if sig ~= w.choicesSignature then
            w.choicesSignature = sig
            w.provinceChoice:SetOptions(choices)
        end
        w.provinceChoice:SetValue(w.provinceId)
        w.updating = false
    end
    local account = Finance.current(gs, gs.playerCharacterId)
    local managed = Finance.scope(gs, gs.playerCharacterId)
    local faction = gs.viewFactionId and gs.factions[gs.viewFactionId]
    w.scope:SetText(account and ("管理公库：" .. (account.name or account.id) .. " · " .. tostring(account.gold or 0)
        .. "金；辖区" .. tostring(#managed) .. "省。地方账户省不会由国库暗付；切账户请点顶栏公库。")
        or ("仅查看：" .. (faction and (faction.fullName or faction.name) or "全地图") .. "；无有效公库授权，不能建设或维护。"))
    local selectedPid = w.provinceId
    local selected, def = province(gs, selectedPid), definition(w.buildingId)
    local allowed, reason = false, "请先选择有效省份"
    if selectedPid then allowed, reason = Finance.authorize(gs, gs.playerCharacterId, selectedPid) end
    local state = selectedPid and selected and Buildings.get(gs, selectedPid)
    local existing = state and state.buildings and def and state.buildings[def.id]
    w.summary:SetText(selectedPid and selected and ((selected.name or "未名") .. "：\n" .. Buildings.summary(gs, selectedPid)) or "此查看范围暂无可选省份")
    -- 2026-10-26：显示槽位占用（地形决定能建几座）
    if selectedPid and selected then
        local slots, used = Buildings.slotUsage(gs, selectedPid)
        local ter = selected.terrain or "?"
        w.summary:SetText(string.format("%s（%s）　设施 %d / %d 槽\n%s",
            selected.name or "未名", ter, used, slots,
            Buildings.summary(gs, selectedPid)))
    end
    if selectedPid and selected then
        local e = Buildings.effects(gs, selectedPid)
        w.effects:SetText(string.format("当前运行效果：月金+%.2f，粮+%.2f；守方防御+%.0f%%，研究+%.0f%%；月维护%.2f金。",
            e.gold or 0, e.food or 0, (e.defense or 0) * 100, (e.research or 0) * 100, e.upkeep or 0))
    else w.effects:SetText("") end
    if def then
        local repairText = "尚未建成，不能修复"
        if existing then
            local missing = math.max(0, 100 - (existing.condition or 100))
            -- 对齐 BuildingSystem.repairQuote；只报价，不更改建筑或扣款。
            local cost = math.ceil(def.cost * missing / 200)
            local months = math.max(1, math.ceil(def.months * missing / 100))
            repairText = missing > 0 and string.format("当前修复：%d金 / %d个月", cost, months) or "建筑完好，无需修复"
        end
        -- 2026-10-26：等级信息（仅集市/水利/衙署三种有 levels）
        local lvText = ""
        if def.levels and selectedPid then
            local li = Buildings.levelInfo(gs, selectedPid, def.id)
            if li then
                lvText = string.format("\n等级：%d / %d（%s）", li.level, li.maxLevel, li.name)
                if li.canUpgrade then
                    lvText = lvText .. string.format("　升级 → %s：%d金 / %d个月",
                        li.nextName or def.name, li.nextCost or 0, li.nextMonths or 0)
                else
                    lvText = lvText .. "　（已满级）"
                end
            else
                lvText = string.format("\n等级：1 / %d（尚未建造）", #def.levels)
            end
        end
        w.info:SetText(string.format("%s · %s\n建造%s金 / %d个月；满运行月维护%s金。\n满完整度效果：月金+%s、粮+%s，守方防御+%.0f%%、研究+%.0f%%。\n%s%s",
            def.name, def.category, tostring(def.cost), def.months, tostring(def.upkeep),
            tostring(def.gold), tostring(def.food), def.defense * 100, def.research * 100,
            repairText, lvText))
        w.description:SetText(def.description .. "\n效果随完整度和运转变化；维护/修复以公库支付，不使用私库。")
    else w.info:SetText("请选择建筑"); w.description:SetText("") end
    w.permission:SetText((allowed and "可管理此省" or ("只读：" .. (reason or "当前无省份管理权限")))
        .. string.format("\n一键建造单次最多300金，保留%s金；自动修复每省每月最多%s金、全国最多50金，并保留储备。\n开关只控制自动修复；正常维护仍每月实付。已有队列/敌占/资金不足等省会跳过，一键不是无限持续建造。",
            tostring(state and state.reserve or Definitions.reserve), tostring(state and state.maintenanceLimit or Definitions.maintenanceLimit)))
    w.buttons.build:SetDisabled(not allowed or not def or existing ~= nil or (state and state.queue ~= nil))
    w.buttons.repair:SetDisabled(not allowed or not existing or (existing and (existing.condition or 100) >= 100)
        or (state and state.queue ~= nil))
    -- 2026-10-26：升级按钮 —— 必须已建成、有 levels、未满级、无施工队列
    if w.buttons.upgrade then
        local canUp = false
        if allowed and def and def.levels and existing and not (state and state.queue) then
            local cur = math.floor(existing.level or 1)
            canUp = cur < #def.levels
        end
        w.buttons.upgrade:SetDisabled(not canUp)
    end
    w.buttons.maintenance:SetText(state and state.autoMaintain and "关闭该省自动维护" or "开启该省自动维护")
    w.buttons.maintenance:SetDisabled(not allowed)
    local batchAllowed = account ~= nil and #managed > 0
    w.buttons.batchBuild:SetDisabled(not batchAllowed or not def)
    w.buttons.allOn:SetDisabled(not batchAllowed)
    w.buttons.allOff:SetDisabled(not batchAllowed)
    local totalPages = math.max(1, math.ceil(#w.provinces / PAGE_SIZE))
    w.page = math.max(1, math.min(w.page, totalPages))
    w.pageLabel:SetText(string.format("%d / %d页 · %d省", w.page, totalPages, #w.provinces))
    w.buttons.previous:SetDisabled(w.page <= 1)
    w.buttons.next:SetDisabled(w.page >= totalPages)
    for i, row in ipairs(w.rows) do
        local p = w.provinces[(w.page - 1) * PAGE_SIZE + i]
        row.provinceId = p and tonumber(p.id) or nil
        row.button:SetVisible(p ~= nil)
        if p then
            row.title:SetText(tostring(p.id) .. " · " .. (p.name or "未名") .. (row.provinceId == w.provinceId and "（已选）" or ""))
            row.summary:SetText(Buildings.summary(gs, tonumber(p.id)))
        end
    end
end

---@param refs table
---@param pid number|nil
function M.show(refs, pid)
    ---@type BuildingsPanelWidgets|nil
    local w = refs.buildingsWidgets
    if not w then return end
    w.provinceChoice:Close()
    w.buildingChoice:Close()
    w.provinceId = pid and tonumber(pid) or nil
    w.lastChoices, w.lastRefresh = -math.huge, -math.huge
    w.feedback:SetText("")
    w.panel:Show()
    M.refresh(refs, refs.gameState, true)
    w.scroll:ScrollToTop()
end

---@param refs table
function M.hide(refs)
    ---@type BuildingsPanelWidgets|nil
    local w = refs.buildingsWidgets
    if not w then return end
    w.provinceChoice:Close()
    w.buildingChoice:Close()
    w.panel:Hide()
end

---@param refs table
---@param m table
function M.layout(refs, m)
    ---@type BuildingsPanelWidgets|nil
    local w = refs.buildingsWidgets
    if not w then return end
    local f, width = m.factor, m.contentW - 12 * m.factor
    w.box:SetStyle({ width = width, maxWidth = width, height = math.max(0, m.contentH - 12 * f), padding = 12 * f, gap = 8 * f })
    w.body:SetStyle({ gap = 8 * f })
    w.title:SetFontSize(18 * f)
    for _, l in ipairs({ w.scope, w.info, w.description, w.summary, w.effects, w.permission, w.feedback, w.overviewTitle, w.pageLabel }) do
        l:SetFontSize(12 * f)
    end
    for _, choice in ipairs({ w.provinceChoice, w.buildingChoice }) do
        choice:SetStyle({ height = 48 * f, fontSize = 12 * f })
    end
    local actionWidth = (width - 24 * f - 8 * f) / 2
    for key, b in pairs(w.buttons) do
        b:SetStyle({ height = 48 * f, fontSize = 12 * f, width = actionWidth })
        if key == "close" then b:SetWidth(72 * f)
        elseif key == "previous" or key == "next" then b:SetWidth(80 * f) end
    end
    for _, row in ipairs(w.rows) do
        row.button:SetStyle({ height = "auto", minHeight = 48 * f, padding = 8 * f })
        row.title:SetFontSize(12 * f)
        row.summary:SetFontSize(11 * f)
    end
end

return M
