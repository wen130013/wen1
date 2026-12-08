-- 正式人物交流面板；只使用 ConversationSession（假数据演示入口已删除，2026-11-29）。
local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local NavigationHUD = require("ui.NavigationHUD")
local M = {}

---@class ConversationWidgets
---@field panel Modal
---@field model any
---@field buttons table<string, Button>
---@field confirm Button
---@field cancel Button
---@field resume Button
---@field leave Button
---@field closeButton Button
---@field scroll ScrollView
---@field actionScroll ScrollView
---@field feedback Label
---@field content Panel
---@field refresh fun()
---@field open fun(targetId?: number): boolean?, string?
---@field close fun()
---@field sync fun()

---@param ctx table
---@return Modal
function M.create(ctx)
    local owner = ctx.refs
    local key = "personConversationWidgets"
    local prefix = "personConversation"
    ---@type any
    local model = require("systems.ConversationSession").new({
        world = function() return owner.gameState end,
        current = function()
            if not ctx.isCurrent() then return false end
            local widget = owner[key]
            local root = widget and widget.panel
            local active = UI.GetRoot()
            while root do
                if root == active then return true end
                root = root.parent
            end
            return false
        end,
        onChanged = function()
            if owner.familyWidgets then owner.familyWidgets.lastRefresh = -math.huge end
        end,
    })
    local texts = {}
    local function label(text, dim, region)
        local item = UI.Label { text = text, width = "100%", fontSize = dim and 11 or 13,
            whiteSpace = "normal", flexShrink = 0, fontFamily = "sans",
            fontColor = Skin.color(dim and "textDim" or "text") }
        texts[#texts + 1] = { widget = item, size = dim and 11 or 13, region = region }
        return item
    end
    local allButtons = {}
    local function button(id, text)
        local props = Skin.button("normal", { height = NavigationHUD.touchSize(48),
            fontSize = 12, radius = 4, fontFamily = "sans" })
        props.id, props.text, props.width = id, text, "100%"
        local item = UI.Button(props)
        allButtons[#allButtons + 1] = item
        return item
    end
    local summary = label("", false, "left")
    local history = label("", false, "left")
    local feedback = label("", false, "right")
    local phaseLabel = label("", true, "right")
    local notice = label("真实人物 · 使用个人钱包，不动国库", true, "left")
    local options = UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 8 }
    local confirm = button(prefix .. "Confirm", "确认资助1金")
    local cancel = button(prefix .. "Cancel", "取消")
    local resume = button(prefix .. "Continue", "继续交谈")
    local leave = button(prefix .. "Leave", "告辞")
    local close = button(prefix .. "Close", "关闭")
    local confirmArea = UI.Panel { width = "100%", flexDirection = "row", gap = 8, children = { cancel, confirm } }
    local resultArea = UI.Panel { width = "100%", flexDirection = "row", gap = 8, children = { resume, leave } }
    local utility = UI.Panel { width = "100%", flexDirection = "row", gap = 8, children = { close } }
    for _, item in ipairs({ confirm, cancel, resume, leave, close }) do
        item:SetStyle({ width = "auto", flexGrow = 1, flexBasis = 0, minWidth = 0 })
    end
    ---@type table<string, Button>
    local buttons = {}
    ---@type table<string, Label>
    local reasons = {}
    local cells = {}
    for _, option in ipairs(model:options()) do
        local b = button(prefix .. "Option_" .. option.id, option.label)
        local reason = label("", true, "cell")
        buttons[option.id], reasons[option.id] = b, reason
        local cell = UI.Panel { width = "48%", gap = 3, children = { b, reason } }
        cells[#cells + 1] = cell
        options:AddChild(cell)
    end
    -- 历史单独滚动；确认、取消、继续、告辞永远不进入历史滚动流。
    local scroll = UI.ScrollView { id = prefix .. "Scroll", width = "100%", height = 180,
        flexShrink = 1, scrollY = true, children = { history } }
    local actionScroll = UI.ScrollView { id = prefix .. "ActionsScroll", width = "100%", height = 180,
        flexShrink = 1, scrollY = true, children = {
            UI.Panel { width = "100%", gap = 8, children = { feedback, options } },
        } }
    local infoScroll = UI.ScrollView { id = prefix .. "InfoScroll", width = "100%", height = 100,
        flexShrink = 0, scrollY = true, children = {
            UI.Panel { width = "100%", gap = 4, children = { notice, summary } },
        } }
    local left = UI.Panel { id = prefix .. "Story", width = "55%", minWidth = 0, gap = 6,
        children = { infoScroll, UI.Divider { color = Skin.color("divider"), thickness = 1 }, scroll } }
    local right = UI.Panel { id = prefix .. "Actions", width = "45%", minWidth = 0, gap = 6,
        children = { phaseLabel, actionScroll, confirmArea, resultArea, utility } }
    local content = UI.Panel { id = prefix .. "Content", width = "100%", flexDirection = "row", gap = 12,
        children = { left, right } }
    local modal = UI.Modal {
        id = prefix .. "Panel", title = "人物交流", size = "fullscreen",
        backgroundColor = Skin.color("panelBg"), borderColor = Skin.color("panelBorder"),
        titleTextColor = Skin.color("gold"), titleFontSize = 16, borderRadius = 6,
        closeOnOverlay = false, closeOnEscape = true, showCloseButton = false,
        contentPadding = 12, headerHeight = 40,
        onClose = function() model:close() end,
    }
    modal:AddContent(content)
    ---@type ConversationWidgets
    local w = { panel = modal, model = model, buttons = buttons, confirm = confirm, cancel = cancel,
        resume = resume, leave = leave, closeButton = close,
        scroll = scroll, actionScroll = actionScroll, feedback = feedback, content = content }
    owner[key] = w
    local geometry = ""
    ---@type any
    local pendingBottom = nil
    local function layout(force)
        local width, height = UI.GetWidth() or 800, UI.GetHeight() or 600
        local scale = math.max(0.01, UI.GetScale())
        local f = math.max(1, graphics:GetDPR()) / scale
        local signature = table.concat({ width, height, scale, graphics:GetDPR(), model.phase }, ":")
        if not force and signature == geometry then return end
        geometry = signature
        local stacked = width < height and width / f < 580
        local innerW = math.max(120, width * 0.9 - 24)
        local gap = 8 * f
        local innerH = math.max(100, height * 0.9 - 40 * f - 24)
        local leftW = stacked and innerW or (innerW - gap) * 0.55
        local rightW = stacked and innerW or (innerW - gap) * 0.45
        local leftH = stacked and innerH * 0.42 or innerH
        local rightH = stacked and innerH - leftH - gap or innerH
        modal.props.headerHeight = 40 * f
        modal.props.titleFontSize = 16 * f
        content:SetStyle({ flexDirection = stacked and "column" or "row", height = innerH, gap = gap })
        left:SetStyle({ width = leftW, height = leftH, gap = 4 * f })
        right:SetStyle({ width = rightW, height = rightH, gap = 5 * f })
        options:SetStyle({ gap = 6 * f })
        for _, cell in ipairs(cells) do cell:SetWidth(math.max(40, (rightW - 6 * f) / 2)) end
        for _, item in ipairs(allButtons) do
            item:SetStyle({ height = NavigationHUD.touchSize(48), fontSize = 12 * f })
        end
        for _, entry in ipairs(texts) do
            local textW = entry.region == "left" and leftW or rightW
            if entry.region == "cell" then textW = (rightW - 6 * f) / 2 end
            local size = entry.size * f
            entry.widget:SetStyle({ fontSize = size })
            local measuredSize = UI.Theme.FontSize(size)
            local measured = UI.MeasureTextFit(entry.widget:GetText(), { width = math.max(30, textW - 12),
                fontSize = measuredSize, fontFace = "sans", multiline = true, minFontSize = measuredSize })
            entry.widget:SetHeight(math.ceil(math.max(measuredSize * 1.25, measured.height or 0) + 3 * f))
        end
        local infoH = math.min(notice.props.height + summary.props.height + 4 * f, leftH * 0.5)
        infoScroll:SetHeight(infoH)
        scroll:SetHeight(math.max(30, leftH - infoH - 9 * f))
        local stageH = (model.phase == "CONFIRMING" or model.phase == "RESULT") and NavigationHUD.touchSize(48) + 5 * f or 0
        actionScroll:SetHeight(math.max(30, rightH - phaseLabel.props.height - NavigationHUD.touchSize(48) - stageH - 15 * f))
        -- 只重排几何，不开关模型、不换token、不滚回顶部；ScrollView按新内容范围自行夹紧。
    end
    local function refresh()
        pendingBottom = nil
        local state = model.phase
        summary:SetText(model:summary())
        history:SetText(table.concat(model.history, "\n\n"))
        -- 已写入历史的结果不再在右侧重复打印整份账目。
        feedback:SetText(state == "RESULT" and "本次交流已完成，详情见左侧记录。" or model.feedback)
        feedback:SetVisible(feedback:GetText() ~= "")
        local phases = { READY = "请选择交流", CONFIRMING = "确认资助", APPLYING = "执行中", RESULT = "交流结果", CLOSED = "已关闭" }
        phaseLabel:SetText(phases[state] or state)
        options:SetVisible(state == "READY")
        confirmArea:SetVisible(state == "CONFIRMING")
        resultArea:SetVisible(state == "RESULT")
        local token = model:token()
        local function dispatch(action, id)
            if not model:valid(token) then return end
            local ok = false
            if action == "choose" then ok = model:choose(id, token)
            elseif action == "confirm" then ok = model:confirm(token)
            elseif action == "cancel" then ok = model:cancel(token)
            elseif action == "continue" then ok = model:continue(token)
            elseif action == "close" then model:close(); ok = true end
            if model.phase == "CLOSED" then modal:Close()
            elseif ok or model.revision ~= token.revision then
                w.refresh()
                if ok and model.phase == "RESULT" then pendingBottom = model:token() end
                actionScroll:ScrollToTop()
            end
        end
        for _, option in ipairs(model:options()) do
            local b, reason = buttons[option.id], reasons[option.id]
            b:SetDisabled(not option.enabled)
            reason:SetText(option.reason)
            reason:SetVisible(option.reason ~= "")
            b.props.onClick = function() dispatch("choose", option.id) end
        end
        confirm.props.onClick = function() dispatch("confirm") end
        cancel.props.onClick = function() dispatch("cancel") end
        resume.props.onClick = function() dispatch("continue") end
        leave.props.onClick = function() dispatch("close") end
        close.props.onClick = function() dispatch("close") end
        layout(true)
    end
    w.refresh = refresh
    w.open = function(targetId)
        local wasOpen, session = modal:IsOpen(), model.session
        local ok, reason = model:open(targetId)
        if not ok then return false, reason end
        if wasOpen and session == model.session then layout(false); return true end
        refresh()
        scroll:ScrollToTop(); actionScroll:ScrollToTop()
        modal:Open()
        print("[ConversationPanel] 正式人物分栏：独立记录与固定操作，使用个人事务")
        return true
    end
    w.close = function() pendingBottom = nil; model:close(); modal:Close() end
    w.sync = function()
        if not modal:IsOpen() then pendingBottom = nil; return end
        local changed = model:sync()
        if model.phase == "CLOSED" then pendingBottom = nil; modal:Close(); return
        elseif changed then refresh() end
        layout(false)
        if not pendingBottom then return end
        if model.phase ~= "RESULT" or not model:valid(pendingBottom) then pendingBottom = nil; return end
        -- Modal子树在渲染时才布局；等新文字高度、视口和滚动范围一致后只追底一次。
        local textLayout, viewport = history:GetLayout(), scroll:GetLayout()
        local _, contentHeight = scroll:GetContentSize()
        if math.abs(textLayout.h - history.props.height) < 1
            and math.abs(contentHeight - textLayout.h) < 1
            and math.abs(viewport.h - scroll.props.height) < 1 then
            scroll:ScrollToBottom()
            pendingBottom = nil
        end
    end
    return modal
end

return M
