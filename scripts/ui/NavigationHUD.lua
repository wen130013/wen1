-- 国旗展开窄幅竖向抽屉；功能按当前人物的实际权限显示。
-- 触控区按 DPR / UI 缩放换算，保持手机上至少 48 个逻辑像素。
local UI = require("urhox-libs/UI")
local CharacterSystem = require("systems.CharacterSystem")
local Resources = require("data.Resources")
local Context = require("core.PlayerContext")

---@class NavigationHUD
local M = {}

--- 人物与官制模块是否启用（模组 100007）。
---   模块级缓存：只在界面构建时读一次，模组切换需要重启界面才生效。
---@type boolean|nil
local peopleOn_ = nil
---@return boolean
local function isPeopleOn()
    if peopleOn_ ~= nil then return peopleOn_ end
    local okF, Features = pcall(require, "core.Features")
    if okF and type(Features) == "table" and type(Features.on) == "function" then
        peopleOn_ = Features.on("people") == true
    else
        peopleOn_ = true
    end
    return peopleOn_
end
M.isPeopleOn = isPeopleOn

local C = {
    surface = { 27, 25, 23, 252 }, idle = { 37, 34, 30, 255 },
    active = { 78, 61, 34, 255 }, pressed = { 95, 74, 40, 255 },
    line = { 121, 101, 65, 200 }, gold = { 230, 199, 137, 255 },
    text = { 240, 232, 211, 255 }, muted = { 174, 165, 146, 255 },
}

-- 2026-11-29 用户要求：人物头像不显示，素材已删除，人物面板与导航只保留文字。
function M.touchSize(cssPixels)
    return math.ceil(cssPixels * graphics:GetDPR() / math.max(0.01, UI.GetScale()))
end

function M.metrics()
    local w, h = UI.GetWidth(), UI.GetHeight()
    local f = math.max(1, graphics:GetDPR()) / math.max(0.01, UI.GetScale())
    local safe = UI.GetSafeAreaInsets()
    local narrow = (w - safe.left - safe.right) / f < 580
    local top = safe.top + (narrow and 100 or 52) * f
    return {
        width = w, height = h, factor = f, safe = safe, narrow = narrow,
        top = top, left = safe.left, right = safe.right, bottom = safe.bottom,
        contentW = w - safe.left - safe.right, contentH = h - top - safe.bottom, gutter = 8 * f,
    }
end

local function button(id, text, fn)
    return UI.Button {
        id = id, text = text, height = 48, padding = 0, fontSize = 12, fontFamily = "gufeng",
        textColor = C.text, backgroundColor = C.idle, hoverBackgroundColor = C.active,
        pressedBackgroundColor = C.pressed, borderRadius = 6, borderWidth = 1, borderColor = C.line,
        glowShadow = false, flexShrink = 0, onClick = fn,
    }
end

local CLEAR = { 0, 0, 0, 0 }
local nationalEntries = {
    court = true, policy = true, diplomacy = true, army = true, tech = true,
    commandery = true, assessment = true, vassal = true, personRoster = true, economy = true,
}
local motionSerial = 0

-- 只读任期和机构原始数据；Finance.available/appointment 会 reconcile，不能用来画菜单。
local function hasLocalAccount(gs, actor)
    if not actor or actor.alive == false or actor.training_ or type(actor.age) ~= "number"
        or actor.age ~= actor.age or actor.age < 18 or actor.age >= math.huge then return false end
    local fid = actor.factionId
    local faction = fid and gs.factions and gs.factions[fid]
    local state = gs.localFinanceState
    if not faction or faction.alive == false or type(state) ~= "table" then return false end
    for _, ap in pairs(state.appointments or {}) do
        if type(ap) == "table" and ap.active ~= false and ap.actorId == actor.id and ap.factionId == fid then
            local pid = ap.provinceId
            local province = pid and gs.provinces and gs.provinces[pid]
            local accountId = ap.accountId
            if accountId == nil and type(fid) == "number" and type(pid) == "number" then
                accountId = string.format("local:%.0f:%.0f", fid, pid)
            end
            local account = accountId and state.accounts and state.accounts[accountId]
            if province and not province.isOcean and not province.isWasteland and province.ownerId == fid
                and (not province.occupiedBy or province.occupiedBy == fid)
                and type(account) == "table" and account.kind == "local" and not account.closed
                and account.factionId == fid and account.provinceId == pid then return true end
        end
    end
    return false
end

-- 每次刷新只生成一次能力快照；不跨帧缓存人物／任命，点击时重新生成。
local function accessSnapshot(gs)
    if not gs then return {} end
    local actor = Context.find(gs, gs.playerCharacterId)
    local live = actor ~= nil and actor.alive ~= false
    local national = Context.controlledFactionId(gs) ~= nil
    return { national = national, localAccount = not national and hasLocalAccount(gs, actor),
        live = live, wanderer = live and actor.isWanderer == true, sandbox = gs.sandboxMode == true }
end

--- 该入口所属的玩法模块是否启用（模组体系）。
---   ⚠️ 语义与"权限"不同：
---     · 权限不足 = 你没有这个官职 → 入口本可显示（现在也隐藏）
---     · **模块未安装 = 这个玩法根本不存在 → 入口必须彻底消失**
---   用户 2026-11-13："现在经济很多东西都没有了，那它应该直接不出现，
---   而不是显示什么无效；等安装那个模组再让这个出现。"
---@param key string
---@return boolean available
local function moduleAvailable(key)
    -- 人物与官制：朝廷/郡守刺史/考课/地方财政 全部依赖人物系统。
    --   ⚠️ "self"（人物面板）不在列表里 —— 无人物模式下它退化为「国家概况」，
    --      玩家仍然需要一个入口看自己国家的基本信息，不能整个撤掉。
    local PEOPLE_KEYS = {
        court = true, personRoster = true,
        commandery = true, assessment = true, localFinance = true,
    }
    if PEOPLE_KEYS[key] then
        local ok, Features = pcall(require, "core.Features")
        if ok and type(Features) == "table" and type(Features.on) == "function" then
            return Features.on("people")
        end
    end
    -- 科技：研究入口
    if key == "tech" then
        local ok, Features = pcall(require, "core.Features")
        if ok and type(Features) == "table" and type(Features.on) == "function" then
            return Features.on("tech")
        end
    end
    -- 2026-11-14：游侠并入「人物与官制」—— 关掉人物时「行旅」入口也一起消失。
    if key == "wanderer" then
        local ok, Features = pcall(require, "core.Features")
        if ok and type(Features) == "table" and type(Features.on) == "function" then
            return Features.on("people")
        end
    end
    -- 2026-11-14：政策/变法（模组 100008）—— 关掉后「政策」入口消失
    if key == "policy" then
        local ok, Features = pcall(require, "core.Features")
        if ok and type(Features) == "table" and type(Features.on) == "function" then
            return Features.on("policy")
        end
    end
    -- 2026-11-14：建筑与营造（模组 100009）—— 关掉后「建筑」入口消失
    if key == "buildings" then
        local ok, Features = pcall(require, "core.Features")
        if ok and type(Features) == "table" and type(Features.on) == "function" then
            return Features.on("buildings")
        end
    end
    return true
end

local function allowedBy(access, key, extra)
    if key == "self" or key == "settings" or key == "speed" then return true end
    if nationalEntries[key] then return access.national == true end
    if key == "localFinance" or key == "buildings" then return access.national == true or access.localAccount == true end
    if key == "wanderer" then return access.wanderer == true end
    if key == "sandbox" then return access.sandbox == true end
    return extra == true
end

--- 入口是否应显示 = 模块存在 且 有权限。
---@param access table
---@param key string
---@param extra boolean
---@return boolean
local function visibleBy(access, key, extra)
    if not moduleAvailable(key) then return false end
    return allowedBy(access, key, extra)
end

---@param gs table|nil
---@param key string
---@return boolean
function M.canOpen(gs, key)
    if key == "self" or key == "settings" or key == "speed" then return true end
    if not gs then return false end
    local extra = false
    -- 未识别的模组插槽保留原兼容性；未知普通面板不能借查看国获得权限。
    for _, entry in ipairs(require("ui.UISlots").list("topbar.extra")) do
        if tostring(entry.id) == key then extra = true; break end
    end
    return visibleBy(accessSnapshot(gs), key, extra)
end

function M.updateAccess(refs, gs)
    local access = accessSnapshot(gs)
    for _, entry in ipairs(refs.navigationEntries or {}) do
        local allowed = visibleBy(access, entry.key, entry.extra)
        if entry.allowed ~= allowed then
            entry.allowed = allowed
            entry.button:SetVisible(allowed)
            print("[Navigation] 入口 " .. entry.key .. (allowed and " 显示" or " 隐藏"))
        end
    end
end

local function belongsToRoot(widget)
    local root = UI.GetRoot()
    local current = widget
    while current do
        if current == root then return true end
        current = current.parent
    end
    return false
end

-- 只约束156 CSS窄栏，导航本身没有覆盖地图的透明全屏命中层。
local function layoutMenu(refs, m)
    local f, touch = m.factor, M.touchSize(48)
    local boxW = math.max(0, math.min(156 * f, m.contentW))
    local boxH = math.max(0, m.height - m.bottom - m.top)
    refs.navigationWidth = boxW
    refs.navigation:SetStyle({ top = m.top, left = m.left, bottom = m.bottom, width = boxW })
    refs.navMenuBox:SetStyle({ width = "100%", height = "100%", paddingTop = 32 * f,
        paddingBottom = 24 * f, paddingHorizontal = 12 * f, gap = 4 * f })
    refs.navMenuHeader:SetStyle({ width = "100%", height = touch, minHeight = touch })
    refs.navMenuTitle:SetFontSize(15 * f)
    refs.navCloseBtn:SetFontSize(28 * f)
    refs.navRow:SetStyle({ gap = 0 })
    for _, entry in ipairs(refs.navigationEntries) do
        entry.button:SetStyle({ width = "100%", height = touch, minHeight = touch, fontSize = 13 * f })
    end
    -- ScrollView 自行收敛有效滚动范围；重排不 ScrollToTop，不重建列表。
    refs.navMenuScroll:SetStyle({ maxHeight = math.max(0, boxH - touch - 60 * f) })
end

function M.open(refs)
    if not refs.navigation or not belongsToRoot(refs.navigation) then return false end
    M.updateAccess(refs, refs.gameState)
    M.layout(refs)
    layoutMenu(refs, M.metrics())
    if refs.navigationOpen then return true end
    local navigation = refs.navigation
    local from = navigation:IsVisible() and (navigation:GetRenderProp("translateX") or 0) or -refs.navigationWidth
    motionSerial = motionSerial + 1
    refs.navigationMotionId = motionSerial
    refs.navigationOpen = true
    navigation:StopAnimation()
    navigation:SetStyle({ pointerEvents = "auto", translateX = 0 })
    navigation:Show()
    refs.flagMenuIndicator:SetText("▲")
    navigation:Animate({ keyframes = { [0] = { translateX = from }, [1] = { translateX = 0 } },
        duration = 0.20, easing = "easeOut", fillMode = "both" })
    return true
end

function M.close(refs, animated)
    local navigation = refs.navigation
    if not navigation then return end
    local from = navigation:GetRenderProp("translateX") or 0
    motionSerial = motionSerial + 1
    local id = motionSerial
    refs.navigationMotionId = id
    refs.navigationOpen = false
    refs.flagMenuIndicator:SetText("▼")
    navigation:StopAnimation()
    -- UI.findWidgetAt 对 none 跳过整个子树，收回时子按钮也不会再命中。
    navigation:SetStyle({ pointerEvents = "none", translateX = -(refs.navigationWidth or 156) })
    if animated == false or not navigation:IsVisible() then navigation:Hide(); return end
    navigation:Animate({ keyframes = { [0] = { translateX = from },
            [1] = { translateX = -(refs.navigationWidth or 156) } },
        duration = 0.16, easing = "easeIn", fillMode = "both",
        onComplete = function()
            if refs.navigation == navigation and refs.navigationMotionId == id and not refs.navigationOpen then
                navigation:Hide()
            end
        end })
end

function M.create(refs, callbacks, openPanel)
    -- refs 可能被换局复用；必须保留这一次创建的真实控件，而非拿 refs 的新树冒充旧树。
    ---@type Widget|nil
    local anchor = nil
    local function currentTree()
        return anchor ~= nil and refs.topBar == anchor and belongsToRoot(anchor)
    end
    local dispatchPanel = openPanel
    openPanel = function(key)
        if not currentTree() or not M.canOpen(refs.gameState, key) then
            print("[Navigation] 拒绝入口 " .. tostring(key) .. "（旧界面或当前无权限）")
            return
        end
        dispatchPanel(key)
    end
    refs.navButtons, refs.navLabels, refs.topStats = {}, {}, {}
    refs.navigationEntries = {}
    refs.topFlagFactionId = nil
    refs.topFlagSlot = UI.Panel { width = 40, height = 40, pointerEvents = "none",
        justifyContent = "center", alignItems = "center" }
    refs.topNation = UI.Label { text = "观战", fontFamily = "gufeng", fontSize = 12, fontColor = C.gold }
    refs.flagMenuIndicator = UI.Label { text = "▼", fontSize = 8, fontColor = C.gold }
    refs.flagMenuBtn = button("flagMenuBtn", "", function()
        if not currentTree() then return end
        callbacks.onMenuToggle()
    end)
    refs.flagMenuBtn:SetStyle({ width = 60, backgroundColor = C.surface, borderWidth = 0 })
    refs.flagMenuBtn:AddChild(UI.Panel { pointerEvents = "none", width = "100%", height = "100%",
        flexDirection = "column", alignItems = "center", justifyContent = "center",
        children = { refs.topFlagSlot, refs.topNation, refs.flagMenuIndicator } })

    -- 2026-11-13：资源格不再用位图图标，改纯汉字（见下方 RES_LABEL）。
    -- Label 字号为 pt；先换算到 CSS 像素，重排时再乘 DPR / UI scale。
    local fontUnit = math.max(0.01, UI.Theme.FontSize(1))
    refs.hudResources = UI.Panel { flexDirection = "row", alignItems = "center", gap = 4 }
    -- 资源格名称：2026-11-13 起**直接用汉字**，不再显示图标。
    --   用户："这几个不要用图标用汉字"。图标 16×16 缩放在手机上模糊，
    --   而且"公库"旁边多一个图标显得挤（用户反馈"前面还有一个按钮"）。
    ---@type table<string, string>
    local RES_LABEL = {
        pop = "人口", gold = "公库", food = "粮草",
        army = "兵力", prestige = "名声",
    }
    for _, d in ipairs(Resources.list()) do
        if d.show then
            local color = { d.color[1] or 200, d.color[2] or 200, d.color[3] or 200, d.color[4] or 255 }
            local value = UI.Label { text = "0", fontSize = 12 / fontUnit, fontColor = color,
                height = 20, flexGrow = 1, flexBasis = 0, flexShrink = 1, minWidth = 0,
                maxLines = 1, whiteSpace = "nowrap", autoFitText = false }
            local name = UI.Label { text = RES_LABEL[d.id] or d.name,
                fontSize = 11 / fontUnit, fontColor = C.muted, height = 20, flexShrink = 0,
                maxLines = 1, whiteSpace = "nowrap", autoFitText = false }
            name:Show()
            -- 资源格点击目标（2026-11-13）：
            --   · 公库 → 经济面板（收支明细）。**不能**指向「地方财政」——
            --     那属于人物与官制模块，关掉人物后面板不存在，点了没反应。
            --   · 兵力 → 军队面板（看/调部队）。两者不能都开经济（用户反馈"点开一样"）。
            --   · 其余资源 → 经济面板（能看出从哪来、花到哪去）。
            ---@type table<string, string>
            local RES_PANEL = { gold = "economy", army = "army" }
            local targetPanel = RES_PANEL[d.id] or "economy"
            local item = button("hudResource_" .. d.id, "", function()
                openPanel(targetPanel)
            end)
            item:SetStyle({ width = d.id == "gold" and 96 or 74, borderWidth = 0,
                backgroundColor = CLEAR, borderRadius = 0,
                hoverBackgroundColor = { 230, 199, 137, 16 }, pressedBackgroundColor = { 230, 199, 137, 30 } })
            local content = UI.Panel { pointerEvents = "none", width = "100%", height = "100%",
                paddingHorizontal = 4, flexDirection = "row", alignItems = "center", gap = 3,
                children = { name, value } }
            item:AddChild(content)
            refs.topStats[d.id] = { panel = item, value = value, name = name, content = content,
                defaultName = d.name, defaultColor = color }
            refs.hudResources:AddChild(item)
            if d.id == "gold" then
                -- 私金不是资源注册表项：只能从当前扮演人物的 personal.gold 读取。
                local privateValue = UI.Label { id = "hudPrivateGold", text = "—", fontSize = 12 / fontUnit,
                    fontColor = C.gold, height = 20, flexGrow = 1, flexBasis = 0, flexShrink = 1, minWidth = 0,
                    maxLines = 1, whiteSpace = "nowrap", autoFitText = false }
                local privateName = UI.Label { text = "私金", fontSize = 11 / fontUnit,
                    fontColor = C.muted, height = 20, flexShrink = 0,
                    maxLines = 1, whiteSpace = "nowrap", autoFitText = false }
                privateName:Show()
                local privateItem = button("hudPrivateStats", "", function() openPanel("self") end)
                privateItem:SetStyle({ width = 74, borderWidth = 0, backgroundColor = CLEAR, borderRadius = 0,
                    hoverBackgroundColor = { 230, 199, 137, 16 }, pressedBackgroundColor = { 230, 199, 137, 30 } })
                local privateContent = UI.Panel { pointerEvents = "none", width = "100%", height = "100%",
                    paddingHorizontal = 4, flexDirection = "row", alignItems = "center", gap = 3,
                    children = { privateName, privateValue } }
                privateItem:AddChild(privateContent)
                refs.privateStats = { panel = privateItem, value = privateValue, name = privateName,
                    content = privateContent }
                refs.hudResources:AddChild(privateItem)
            end
        end
    end
    refs.hudResourceScroll = UI.ScrollView { height = 48, flexGrow = 1, flexBasis = 0, flexShrink = 1,
        scrollX = true, scrollY = false, showScrollbar = false, children = { refs.hudResources } }
    refs.pauseIcon = UI.Label { text = "Ⅱ", fontFamily = "sans", fontSize = 19, fontColor = C.gold }
    refs.pauseBtn = UI.Panel { id = "hudPauseBtn", width = 32, height = 48, pointerEvents = "none",
        alignItems = "center", justifyContent = "center", children = { refs.pauseIcon } }
    refs.topDate = UI.Label { id = "topDateBtn", text = "历日", width = 150, height = 48,
        fontSize = 11, fontFamily = "gufeng", fontColor = C.text, textAlign = "center", verticalAlign = "middle",
        pointerEvents = "none", maxLines = 1 }
    refs.speedBar = UI.Label { id = "topSpeedBtn", text = "速度 3/7", width = 66, height = 48,
        fontSize = 10, fontFamily = "gufeng", fontColor = C.text, textAlign = "center", verticalAlign = "middle",
        pointerEvents = "auto", onClick = function() openPanel("speed") end,
        onPointerCancel = function(event)
            if currentTree() then refs.hudTimeGroup:OnPointerCancel(event) end
        end }
    -- 暂停、历日和速度共享同一背景与反馈；速度点击不冒泡到暂停操作。
    refs.hudTimeGroup = UI.Button {
        id = "hudTimeGroup", height = 48, padding = 0, flexDirection = "row", alignItems = "center", flexShrink = 0,
        backgroundColor = C.surface, hoverBackgroundColor = C.active, pressedBackgroundColor = C.pressed,
        borderLeftWidth = 1, borderLeftColor = C.line, borderRadius = 6, glowShadow = false,
        onClick = function() if currentTree() and callbacks.onPauseToggle then callbacks.onPauseToggle() end end,
        children = { refs.pauseBtn, refs.topDate, refs.speedBar },
    }
    -- 顶栏「设置」入口（2026-10-05 用户："这个设置请放在名声的右边但是要距离它远一点"）：
    --   资源区是 flexGrow=1 → 名声靠左、按钮靠右，中间自然留白 = 离名声远。
    --   留白也保证名声数字将来变大（50 → 50万）时不会顶到按钮。
    refs.topBarSettingsBtn = button("topSettingsBtn", "设置", function() openPanel("settings") end)
    refs.topBarSettingsBtn:SetStyle({ flexShrink = 0 })
    refs.topBar = UI.Panel {
        id = "navigationTopBar", position = "absolute", top = 0, left = 0, right = 0, height = 56,
        flexDirection = "row", alignItems = "center", gap = 6, paddingHorizontal = 8,
        backgroundGradient = { direction = "to-bottom", from = { 44, 37, 28, 255 }, to = C.surface },
        borderBottomWidth = 1, borderBottomColor = C.line,
        children = { refs.flagMenuBtn, refs.hudResourceScroll, refs.topBarSettingsBtn, refs.hudTimeGroup },
    }

    anchor = refs.topBar
    -- 无人物模式（模组 100007 关闭）：没有"人物"可看，这一项退化为「国家概况」。
    local selfLabel = isPeopleOn() and "人物" or "国家"
    local definitions = {
        { key = "self", label = selfLabel, id = "topSelfBtn" },
        { key = "court", label = "朝廷", id = "topCourtBtn" },
        { key = "policy", label = "政策", id = "topPolicyBtn" },
        { key = "diplomacy", label = "外交", id = "topDiplomacyBtn" },
        { key = "army", label = "军队", id = "topArmyBtn" },
        { key = "tech", label = "研究", id = "topTechBtn" },
        { key = "buildings", label = "建筑", id = "topBuildingsBtn" },
        { key = "localFinance", label = "地方财政", id = "topLocalFinanceBtn" },
        { key = "commandery", label = "郡守刺史", id = "topCommanderyBtn" },
    }
    -- 可关闭模块：关掉后连导航入口一起撤掉（入口没了才算真的关干净）。
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function" then
            local kept = {}
            for _, d in ipairs(definitions) do
                if d.key ~= "tech" or Features.on("tech") then kept[#kept + 1] = d end
            end
            definitions = kept
        end
    end
    local function menuButton(id, text, fn)
        local btn = button(id, text, fn)
        -- 统一样式（2026-11-30 用户："这些行看起来都像按钮"）：
        --   整行一个透明底按钮，悬停/按下整行点亮。
        --   原来的 24 透明度几乎看不见，提到 60/96 才能看出"这是一行按钮"。
        btn:SetStyle({ width = "100%", borderWidth = 0, borderRadius = 3, backgroundColor = CLEAR,
            hoverBackgroundColor = { 230, 199, 137, 60 }, pressedBackgroundColor = { 230, 199, 137, 96 } })
        return btn
    end
    -- 2026-11-30 用户："去黄字" —— 导航行不再有行首金色单字，只留文字本身。
    --   （原 NAV_GLYPHS 固定名单 + UISlots 插槽项没有 icon，导致「封国」前面空一格。）
    refs.navRow = UI.Panel { id = "navCommonRow", width = "100%", flexDirection = "column", gap = 0 }
    for _, d in ipairs(definitions) do
        local label = UI.Label { text = d.label, fontSize = 13, fontFamily = "gufeng", fontColor = C.text, maxLines = 1 }
        refs.navLabels[d.key] = label
        local btn = menuButton(d.id, "", function()
            if refs.navigationOpen then openPanel(d.key) end
        end)
        btn:AddChild(UI.Panel { pointerEvents = "none", width = "100%", height = "100%", paddingHorizontal = 10,
            flexDirection = "row", alignItems = "center", gap = 6,
            children = { label } })
        refs.navButtons[d.key] = btn
        refs.navigationEntries[#refs.navigationEntries + 1] = { key = d.key, button = btn }
        refs.navRow:AddChild(btn)
    end
    for _, e in ipairs(require("ui.UISlots").list("topbar.extra")) do
        local key = tostring(e.id)
        local btn = menuButton("slotbtn_" .. key, key == "wanderer" and "行旅" or tostring(e.label), function()
            if not currentTree() or not refs.navigationOpen or not M.canOpen(refs.gameState, key) then
                print("[Navigation] 拒绝插槽 " .. key .. "（旧界面或当前无权限）")
                return
            end
            callbacks.onMenuClose()
            if e.panel then require("ui.UIPanelHost").open(e.panel)
            elseif type(e.onOpen) == "function" then e.onOpen() end
        end)
        refs.navigationEntries[#refs.navigationEntries + 1] = { key = key, button = btn, extra = true }
        refs.navRow:AddChild(btn)
    end
    -- 设置保留顶栏唯一入口，不在菜单里重复注册 topSettingsBtn。
    -- 标题行（2026-11-30 用户："导航这一整行也像按钮，和其它行一样整行点亮"）：
    --   整行做成和列表项同一个 menuButton —— 视觉上是"同一类按钮"，
    --   不再是原来的常驻渐变实心块。
    refs.navMenuTitle = UI.Label { id = "navMenuTitle", text = "导航", fontSize = 15, fontFamily = "gufeng",
        fontColor = C.text, flexGrow = 1, flexShrink = 1, maxLines = 1 }
    refs.navCloseBtn = UI.Label { id = "navCloseLabel", text = "‹", fontSize = 20, fontFamily = "gufeng",
        fontColor = C.text, maxLines = 1 }
    refs.navMenuHeader = menuButton("navCloseBtn", "", function()
        if currentTree() then M.close(refs, true) end
    end)
    refs.navMenuHeader:AddChild(UI.Panel {
        pointerEvents = "none", width = "100%", height = "100%", paddingHorizontal = 10,
        flexDirection = "row", alignItems = "center", gap = 6,
        children = { refs.navMenuTitle, refs.navCloseBtn },
    })
    refs.navMenuHeader.props.tooltip = "收起导航"
    -- A 方案：只留一条极淡分隔线区分标题区，不影响"同一类按钮"的观感。
    refs.navMenuDivider = UI.Panel { width = "100%", height = 1, flexShrink = 0,
        backgroundColor = { 121, 101, 65, 90 } }
    refs.navMenuBody = UI.Panel { width = "100%", children = { refs.navRow } }
    refs.navMenuScroll = UI.ScrollView { id = "navMenuScroll", width = "100%", flexGrow = 1,
        flexBasis = 0, flexShrink = 1, minHeight = 0, scrollY = true, bounces = false,
        children = { refs.navMenuBody } }
    refs.navMenuBox = UI.Panel {
        id = "navMenuBox", width = "100%", height = "100%", padding = 8, gap = 4, overflow = "hidden", flexShrink = 0,
        -- 2026-11-13：背景改为**程序化绘制**，不再用位图九宫格拉伸。
        --   原实现 backgroundImage = Skin.BUTTON_IMAGE + backgroundSlice ——
        --   位图被拉伸到任意面板高度时会糊、边框粗细不均。
        --   现在用渐变 + 描边 + 圆角，任意尺寸都清晰，且不占贴图内存。
        backgroundGradient = { direction = "to-bottom",
            from = { 40, 35, 29, 252 }, to = { 22, 20, 18, 252 } },
        borderWidth = 1, borderColor = C.line, borderRadius = 6,
        pointerEvents = "auto",
        children = { refs.navMenuHeader, refs.navMenuDivider, refs.navMenuScroll },
    }
    refs.navigation = UI.Panel {
        id = "mainNavigation", position = "absolute", top = 56, left = 0, bottom = 0, width = 156,
        pointerEvents = "none", children = { refs.navMenuBox },
    }
    refs.navigationOpen = false
    refs.navigation:Hide()
    M.updateAccess(refs, refs.gameState)
    print("[Navigation] 156CSS国旗抽屉已创建：单列权限入口／固定左箭头，无翻页")
    return refs.topBar, refs.navigation
end

function M.layout(refs)
    local m = M.metrics()
    local f, safe = m.factor, m.safe
    local signature = table.concat({ m.width, m.height, f, safe.left, safe.top, safe.right, safe.bottom }, ":")
    if refs.navigationLayoutSignature == signature then return m, false end
    refs.navigationLayoutSignature, refs.navigationMetrics = signature, m
    refs.topBar:SetStyle({ height = m.top, paddingTop = safe.top, paddingLeft = safe.left + 6 * f, paddingRight = safe.right + 6 * f, gap = 6 * f })
    refs.flagMenuBtn:SetStyle({ width = 60 * f, height = 48 * f, position = m.narrow and "absolute" or "relative",
        left = m.narrow and (safe.left + 6 * f) or 0, top = m.narrow and safe.top or 0 })
    refs.topFlagSlot:SetStyle({ width = 40 * f, height = 34 * f })
    refs.topNation:SetFontSize(11 * f)
    refs.flagMenuIndicator:SetStyle({ width = 24 * f, height = 10 * f, fontSize = 7 * f, textAlign = "center" })
    refs.hudResourceScroll:SetStyle({ position = m.narrow and "absolute" or "relative",
        left = m.narrow and (safe.left + 6 * f) or 0, top = m.narrow and (safe.top + 50 * f) or 0,
        width = m.narrow and (m.contentW - 12 * f) or "auto", height = 48 * f })
    -- 资源区不足时横向滚动，不按屏宽压缩字号／触控区。
    local fontUnit = math.max(0.01, UI.Theme.FontSize(1))
    refs.hudResources:SetStyle({ gap = 4 * f })
    local function fitStat(st, money)
        -- 保留已实测的动态宽度；身份和值刷新后由 fitResourceValues 重算。
        st.panel:SetStyle({ minWidth = (money and 96 or 74) * f, height = 48 * f })
        st.content:SetStyle({ paddingHorizontal = 4 * f, gap = 3 * f })
        st.value:SetStyle({ fontSize = 12 * f / fontUnit, height = 20 * f,
            maxLines = 1, whiteSpace = "nowrap" })
        -- 只重排，不恢复 name 显隐；GameUI 按当前身份接管动态短标识。
        st.name:SetStyle({ fontSize = 11 * f / fontUnit, height = 20 * f })
        st.resourceFitSignature = nil
    end
    for id, st in pairs(refs.topStats) do fitStat(st, id == "gold") end
    if refs.privateStats then fitStat(refs.privateStats, true) end
    refs.hudTimeGroup:SetStyle({ position = m.narrow and "absolute" or "relative", height = 48 * f,
        left = m.narrow and (safe.left + 66 * f) or 0, top = m.narrow and safe.top or 0,
        paddingLeft = 0 })
    -- 时间组紧凑化（2026-10-05 用户："他们能够更紧凑一点吗但是要保证哪怕过很久这个也不会超出多少
    --   要不要把字变得小然后并且变得紧凑"）：暂停 32→26、日期 150→118、速度 66→48，字各降 1 号。
    --   纪元变大时由 updateTopBarDateFit()（NavigationHUD）按实测宽度缩字号，不溢出。
    refs.pauseBtn:SetStyle({ width = 26 * f, height = 48 * f })
    refs.pauseIcon:SetFontSize(15 * f)
    refs.topDate:SetStyle({ width = (m.narrow and math.max(78, math.min(100, m.contentW / f - 210)) or 140) * f,
        height = 48 * f, fontSize = (m.narrow and 8 or 9) * f })
    refs.speedBar:SetStyle({ width = 42 * f, height = 48 * f, fontSize = 8 * f })
    if refs.topBarSettingsBtn then refs.topBarSettingsBtn:SetStyle({ width = 56 * f, height = 48 * f, fontSize = 12 * f }) end
    layoutMenu(refs, m)
    for key in pairs(refs.navButtons) do
        refs.navLabels[key]:SetFontSize(13 * f)
    end
    print(string.format("[Navigation] 视口 %.0fx%.0f，国旗菜单收起时底部预留为 0", m.width / f, m.height / f))
    return m, true
end

-- GameUI 写完本帧资源值／身份标识后调用；数字完整显示，空间不足交给横滚。
function M.fitResourceValues(refs)
    local f = (refs.navigationMetrics and refs.navigationMetrics.factor) or M.metrics().factor
    local fontVersion = UI.GetFontVersion()
    local function horizontalPadding(props)
        return (tonumber(props.paddingLeft) or 0) + (tonumber(props.paddingRight) or 0)
    end
    local function measureLabel(label)
        local props = label.props
        local text = label:GetText() or ""
        if text == "" then return horizontalPadding(props), true end
        local size = UI.Theme.FontSize(props.fontSize)
        local result = UI.MeasureTextFit(text, {
            fontSize = size, minFontSize = size,
            fontFace = UI.Theme.FontFace(props.fontFamily, props.fontWeight),
            letterSpacing = props.letterSpacing or 0, width = 1e9, height = 1e9,
        })
        local width = result and result.width or 0
        -- DWP 字体／NVG 尚未就绪时不缓存 0 宽，下一帧重试。
        return math.ceil(width + horizontalPadding(props) + 4 * f), width > 0
    end
    local function fitStat(st, money)
        if not st.panel:IsVisible() then return end
        local vp, np, cp, pp = st.value.props, st.name.props, st.content.props, st.panel.props
        local nameVisible = st.name:IsVisible()
        local gap = tonumber(cp.gap) or 0
        local padding = horizontalPadding(cp) + horizontalPadding(pp)
        local signature = table.concat({
            st.value:GetText() or "", st.name:GetText() or "", tostring(nameVisible),
            f, fontVersion, UI.GetScale(), UI.Theme.FontSize(vp.fontSize), UI.Theme.FontSize(np.fontSize),
            UI.Theme.FontFace(vp.fontFamily, vp.fontWeight), UI.Theme.FontFace(np.fontFamily, np.fontWeight),
            vp.letterSpacing or 0, np.letterSpacing or 0, horizontalPadding(vp), horizontalPadding(np),
            gap, padding,
        }, "\31")
        if st.resourceFitSignature == signature then return end
        local valueWidth, valueReady = measureLabel(st.value)
        local nameWidth, nameReady = 0, true
        if nameVisible then nameWidth, nameReady = measureLabel(st.name) end
        local count = 1 + (nameVisible and 1 or 0)
        local width = math.ceil(math.max((money and 96 or 74) * f,
            padding + nameWidth + valueWidth + gap * (count - 1)))
        -- 显式固定文本盒的自然宽度，不能让 flexBasis=0 再把末位数字挤掉。
        st.value:SetStyle({ width = valueWidth, minWidth = valueWidth, flexBasis = valueWidth,
            flexGrow = 0, flexShrink = 0 })
        if nameVisible then st.name:SetStyle({ width = nameWidth, minWidth = nameWidth, flexShrink = 0 }) end
        st.panel:SetStyle({ width = width })
        st.resourceFitSignature = valueReady and nameReady and signature or nil
    end
    for id, st in pairs(refs.topStats or {}) do fitStat(st, id == "gold") end
    if refs.privateStats then fitStat(refs.privateStats, true) end
end

-- 日期文本自适应：可用宽度不够时缩字号（下限 7），保证"过很久"（前770年 → 前7700年）
-- 也不会溢出被截断（2026-10-05 用户："要保证哪怕过很久这个也不会超出多少"）。
-- ⚠️ 不能全局开 UI.defaultAutoFitText —— 那会影响所有文字（它默认只在 i18n 时开）。
function M.fitDateText(refs)
    local lbl = refs.topDate
    if not lbl then return end
    local text = lbl:GetText() or ""
    if text == "" then return end
    local box = lbl:GetAbsoluteLayout()
    if not box or box.w <= 0 then return end
    local f = (refs.navigationMetrics and refs.navigationMetrics.factor) or 1
    local family = "gufeng"
    -- ⚠️ 从**布局当前字号**起算，只缩不放（写死 11 会把布局设的 10 号顶回去）
    local size = (lbl.props and lbl.props.fontSize) or 9 * f
    -- 🔴 2026-11-16 修（用户："日期和速度重叠了"）：
    --   原来下限是 7 号（7*f）。中文日期最长是「前770年 冬 12月 30日」，
    --   在窄屏下 7 号仍然放不下 → 文本溢出 label 边界，直接压到右边的「速度 x/7」。
    --   现在把下限降到 5 号（5*f），让它在极端情况下靠字小而不是靠溢出解决。
    --   ⚠️ 不要用"截断文本"的办法：GameUI 每帧都会 SetText(完整日期)，
    --      截断会被立刻覆盖，等于没修。
    local floor = 5 * f
    local avail = box.w - 18 * f
    local function widthAt(sz)
        local r = UI.MeasureTextFit(text, { fontSize = sz, fontFace = family, width = 1e9, height = 1e9 })
        return (r and r.width) or 0
    end
    while size > floor and widthAt(size) > avail do
        size = size - 1 * f
    end
    lbl:SetFontSize(size)
end

-- 只更新「人物」入口的文字，不再显示任何头像（2026-11-29 用户要求删除头像素材）。
function M.updatePortrait(refs, gs)
    if gs.playerContextVersion == nil then
        CharacterSystem.ensureInit(gs)
        Context.restore(gs)
    end
    local current = Context.find(gs, gs.playerCharacterId)
    local character = current and current.alive ~= false and current or nil
    local signature = table.concat({ tostring(gs.playerCharacterId), tostring(character and character.alive),
        tostring(character and character.factionId) }, ":")
    if refs.navSelfLabelSignature ~= signature then
        refs.navSelfLabelSignature = signature
        -- 无人物模式：这一项是「国家概况」，不随"有没有主角"变字。
        local selfText
        if not isPeopleOn() then
            selfText = "国家"
        else
            selfText = character and "人物" or "选人"
        end
        refs.navLabels.self:SetText(selfText)
        refs.navButtons.self:SetDisabled(false) -- 旁观也可打开人物选择，不自动绑定任何人。
    end
end

function M.updateActive(refs)
    local panels = { self = refs.selfPanel, court = refs.courtPanel, diplomacy = refs.diploOverlay,
        policy = refs.policyPanel, army = refs.armyPanel, tech = refs.techPanel, buildings = refs.buildingsPanel,
        localFinance = refs.localFinancePanel, commandery = refs.commanderyPanel, assessment = refs.assessmentPanel,
        vassal = refs.vassalPanel, personRoster = refs.personRosterPanel, wanderer = refs.wandererPanel,
        sandbox = refs.sandboxPanel }
    local active = ""
    for key, panel in pairs(panels) do if panel and panel:IsVisible() then active = key end end
    if refs.navigationActive == active then return end
    refs.navigationActive = active
    for _, entry in ipairs(refs.navigationEntries) do
        entry.button:SetStyle({ backgroundColor = entry.key == active and { 230, 199, 137, 34 } or CLEAR })
    end
end

return M
