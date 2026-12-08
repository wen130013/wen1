-- 国旗菜单 / 整行地图折叠 / 肖像 / 消息簿的原生触摸验收，不写玩家存档。
local UI = require("urhox-libs/UI")
local GameUI = require("ui.GameUI")
local GameState = require("core.GameState")
local CharacterSystem = require("systems.CharacterSystem")
local NavigationHUD = require("ui.NavigationHUD")
local SaveManager = require("save.SaveManager")
local TimeSystem = require("core.TimeSystem")
local EventSystem = require("systems.EventSystem")
require("main")
local gameStart = Start
local step, frames = 0, 0
-- 可选截图驻留：只暂停专项推进，保留引擎渲染；未设置时走原完整测试。
local menuShot = os.getenv("NAV_MENU_SHOT")
local menuShotReady = false

local function widget(id)
    local w = UI.GetRoot():FindById(id)
    assert(w, "找不到控件：" .. id)
    return w
end

local function tap(id, leftEdge)
    local l = widget(id):GetAbsoluteLayout()
    local scale = UI.GetScale()
    local x, y = (l.x + (leftEdge and 8 or l.w / 2)) * scale, (l.y + l.h / 2) * scale
    UI.HandleTouchBegin(41, x, y, 1)
    UI.HandleTouchEnd(41, x, y)
    print("[NavTest] 手指点击 " .. id)
end

local function target(id)
    local l = widget(id):GetAbsoluteLayout()
    local ratio = UI.GetScale() / graphics:GetDPR()
    local minimumHeight = id == "mapModeHeader" and 43.5 or 47.5
    assert(l.w * ratio >= 47.5 and l.h * ratio >= minimumHeight, id .. " 点击区太小")
    local m = NavigationHUD.metrics()
    assert(l.x >= m.safe.left - 1 and l.x + l.w <= m.width - m.safe.right + 1, id .. " 横向越界")
    assert(l.y >= m.safe.top - 1 and l.y + l.h <= m.height - m.safe.bottom + 1, id .. " 纵向越界")
    print(string.format("[NavTest] %s 触控区 %.1fx%.1f", id, l.w * ratio, l.h * ratio))
end

local function timeFeedback()
    local group = widget("hudTimeGroup")
    local ratio = UI.GetScale()
    local function move(id)
        local l = widget(id):GetAbsoluteLayout()
        local x, y = (l.x + l.w / 2) * ratio, (l.y + l.h / 2) * ratio
        UI.HandleMouseMove(x, y)
        assert(group.state.hovered, "悬停未点亮整个时间区：" .. id)
        return x, y
    end
    move("hudPauseBtn"); move("topDateBtn")
    local x, y = move("topSpeedBtn")
    UI.HandleTouchBegin(42, x, y, 1)
    assert(group.state.pressed, "点速度未点亮整个时间区")
    UI.HandleTouchCancel(42)
    assert(not group.state.pressed, "取消触摸后时间区仍按下")
    local paused = GameState.paused
    tap("topSpeedBtn")
    assert(GameState.paused == paused, "速度点击误触暂停")
    assert(GameUI.refs.speedMenu:IsVisible(), "速度菜单未开")
    GameUI.toggleSpeedMenu()
    tap("topDateBtn")
    assert(GameState.paused ~= paused, "日期点击未切换暂停")
    tap("hudPauseBtn")
    assert(GameState.paused == paused, "暂停图标没有共用日期操作")
    UI.HandleMouseMove(0, UI.GetScreenHeight() / 2)
    assert(not group.state.hovered, "移出后仍高亮")
    print("[NavTest] 时间整体悬停、按下、取消、速度独立点击通过")
end

-- 新菜单专项先于历史肖像/地图等用例运行；旧专项失败不掩盖本轮导航结论。
local menuStep, menuDone = 0, false
local function compactMenuValidation()
    menuStep = menuStep + 1
    local r, m = GameUI.refs, NavigationHUD.metrics()
    local function menuTap(id)
        local l = widget(id):GetAbsoluteLayoutForHitTest()
        local scale = UI.GetScale()
        local x, y = (l.x + l.w / 2) * scale, (l.y + l.h / 2) * scale
        UI.HandleTouchBegin(44, x, y, 1)
        UI.HandleTouchEnd(44, x, y)
        print("[NavMenuTest] 手指点击 " .. id)
    end
    local function menuBounds(title)
        local box = widget("navMenuBox"):GetAbsoluteLayout()
        local ratio = UI.GetScale() / graphics:GetDPR()
        assert(box.w * ratio <= 381, "国旗菜单仍占满屏宽")
        assert(box.x >= m.safe.left - 1 and box.x + box.w <= m.width - m.safe.right + 1, "菜单横向越过安全区")
        assert(box.y >= m.safe.top - 1 and box.y + box.h <= m.height - m.safe.bottom + 1, "菜单纵向越过安全区")
        assert(r.navMenuTitle:GetText() == title, "菜单标题被人物刷新覆盖")
        target("navPageBtn"); target("navCloseBtn")
    end
    local function commonPage()
        menuBounds("政务")
        assert(r.navRow:IsVisible() and not r.navMoreRow:IsVisible(), "国旗重开未回常用页")
        assert(#r.navRow.children == 6, "常用页不是六入口")
        local a = widget("topSelfBtn"):GetAbsoluteLayout()
        local b = widget("topCourtBtn"):GetAbsoluteLayout()
        local c = widget("topPolicyBtn"):GetAbsoluteLayout()
        assert(math.abs(a.y - b.y) < 1 and b.x > a.x and c.y > a.y and math.abs(c.x - a.x) < 1,
            "六常用入口未按两列排列")
    end
    if menuStep == 1 then
        commonPage()
        if menuShot == "common" then
            menuShotReady = true
            print("[NavMenuShot] READY common：政务页已稳定，驻留等待截图")
            return
        end
        tap("navPageBtn")
    elseif menuStep == 2 then
        menuBounds("更多")
        assert(not r.navRow:IsVisible() and r.navMoreRow:IsVisible(), "更多页没有切换正文")
        if menuShot == "more" then
            menuShotReady = true
            print("[NavMenuShot] READY more：更多页已稳定，驻留等待截图")
            return
        end
        for _, id in ipairs({ "topBuildingsBtn", "topLocalFinanceBtn", "topCommanderyBtn" }) do
            assert(r.navMoreRow:FindById(id), "更多页丢失原入口：" .. id)
        end
        local extras = require("ui.UISlots").list("topbar.extra")
        assert(#r.navMoreRow.children == 3 + #extras, "更多页丢失或重复 extra")
        for _, entry in ipairs(extras) do
            assert(r.navMoreRow:FindById("slotbtn_" .. tostring(entry.id)), "更多页丢失 extra：" .. tostring(entry.id))
        end
        local before = widget("navMenuHeader"):GetAbsoluteLayout()
        r.navMenuScroll:ScrollToBottom()
        UI.Layout()
        local after = widget("navMenuHeader"):GetAbsoluteLayout()
        assert(before.x == after.x and before.y == after.y, "滚正文时标题/切页/收起跟着滚动")
        menuBounds("更多")
        r.navMenuScroll:ScrollToTop()
        UI.Layout()
        tap("topBuildingsBtn")
    elseif menuStep == 3 then
        assert(not r.navigation:IsVisible() and r.buildingsPanel:IsVisible(), "更多页建筑入口未走真实回调")
        tap("flagMenuBtn")
    elseif menuStep == 4 then
        commonPage(); tap("navPageBtn")
    elseif menuStep == 5 then tap("topLocalFinanceBtn")
    elseif menuStep == 6 then
        assert(not r.navigation:IsVisible() and r.localFinancePanel:IsVisible(), "更多页财政入口未走真实回调")
        assert(not r.buildingsPanel:IsVisible(), "财政未互斥关闭建筑")
        tap("flagMenuBtn")
    elseif menuStep == 7 then commonPage(); tap("navPageBtn")
    elseif menuStep == 8 then
        -- 短视口第三入口可滚入视区，不通过减小48CSS按钮来塞满。
        r.navMenuScroll:ScrollToTop(); UI.Layout()
        local scroll = widget("navMenuScroll"):GetAbsoluteLayout()
        local original = widget("topCommanderyBtn"):GetAbsoluteLayout()
        r.navMenuScroll:SetScroll(0, math.max(0, original.y + original.h - scroll.y - scroll.h))
        local l = widget("topCommanderyBtn"):GetAbsoluteLayoutForHitTest()
        assert(l.y >= scroll.y - 1 and l.y + l.h <= scroll.y + scroll.h + 1, "更多页郡守入口不能完整滚入正文")
        menuTap("topCommanderyBtn")
    elseif menuStep == 9 then
        assert(not r.navigation:IsVisible() and r.commanderyPanel:IsVisible(), "更多页郡守入口未走真实回调")
        assert(not r.localFinancePanel:IsVisible(), "郡守未互斥关闭财政")
        tap("flagMenuBtn")
    elseif menuStep == 10 then commonPage(); tap("navPageBtn")
    elseif menuStep == 11 then tap("navCloseBtn")
    elseif menuStep == 12 then
        assert(not r.navigation:IsVisible(), "更多页固定收起失效")
        tap("flagMenuBtn")
    elseif menuStep == 13 then
        commonPage()
        local box = widget("navMenuBox"):GetAbsoluteLayout()
        local x, y = box.x + box.w / 2, m.height - m.safe.bottom - 2
        if y <= box.y + box.h then x, y = m.width - m.safe.right - 2, box.y + box.h / 2 end
        assert(x > box.x + box.w or y > box.y + box.h, "没有可点击的菜单外侧")
        local scale = UI.GetScale()
        UI.HandleTouchBegin(43, x * scale, y * scale, 1)
        UI.HandleTouchEnd(43, x * scale, y * scale)
        assert(not r.navigation:IsVisible(), "点击紧凑菜单外侧未收起")
    elseif menuStep == 14 then tap("flagMenuBtn")
    elseif menuStep == 15 then
        commonPage()
        print("[NavMenuTest] PASS：380CSS限宽、安全区、常用六入口两列、更多完整、真实建筑/财政/郡守回调、互斥、固定控制、外侧收起")
        menuDone = true
    end
end

function HandleNavigationValidation()
    frames = frames + 1
    if menuShotReady then return end
    if frames % 12 ~= 0 then return end
    if step == 1 and not menuDone then
        local ok, err = pcall(compactMenuValidation)
        if not ok then print("[NavMenuTest] FAIL：" .. tostring(err)); engine:Exit() end
        return
    end
    step = step + 1
    local ok, err = pcall(function()
        if step == 1 then
            assert(not widget("mainNavigation"):IsVisible(), "菜单不应常驻")
            local m = NavigationHUD.metrics()
            assert(m.bottom == m.safe.bottom, "底部仍预留导航条")
            timeFeedback()
            local r = GameUI.refs
            local flag = r.topFlagSlot:GetAbsoluteLayout()
            local arrow = r.flagMenuIndicator:GetAbsoluteLayout()
            assert(arrow.y >= flag.y + flag.h - 1, "箭头不在国旗下方")
            assert(math.abs((arrow.x + arrow.w / 2) - (flag.x + flag.w / 2)) < 2, "国旗箭头未居中")
            target("flagMenuBtn"); tap("flagMenuBtn")
        elseif step == 2 then
            assert(widget("mainNavigation"):IsVisible(), "点旗未开菜单")
            for _, id in ipairs({ "topSelfBtn", "topCourtBtn", "topPolicyBtn", "topDiplomacyBtn", "topArmyBtn", "topTechBtn" }) do target(id) end
            tap("topSelfBtn")
        elseif step == 3 then
            assert(not widget("mainNavigation"):IsVisible(), "选择功能后菜单未收起")
            -- 2026-11-29 头像已删：人物面板只留文字资料，不再有肖像控件与更换入口。
            target("selfCloseBtn")
            assert(widget("selfPortrait") == nil and widget("selfPortraitImage") == nil, "人物面板仍有肖像控件")
            assert(widget("selfChangePortraitBtn") == nil and widget("portraitChoice_scholar") == nil, "仍有更换肖像入口")
            assert(widget("navPortrait") == nil and widget("navPortraitImage") == nil, "导航仍有小肖像")
        elseif step == 4 then tap("selfCloseBtn")
        elseif step == 5 then tap("flagMenuBtn")
        elseif step == 6 then tap("topCourtBtn")
        elseif step == 7 then
            local r, m = GameUI.refs, NavigationHUD.metrics()
            local box = r.courtPanel:FindById("courtPanelBox"):GetAbsoluteLayout()
            assert(box.y >= m.top - 1, "朝廷盖住顶栏")
            assert(box.w > m.contentW * 0.95, "朝廷仍锁在窄框")
            tap("flagMenuBtn")
        elseif step == 8 then tap("topDiplomacyBtn")
        elseif step == 9 then assert(GameUI.isDiplomacyVisible(), "外交未开"); tap("flagMenuBtn")
        elseif step == 10 then tap("topArmyBtn")
        elseif step == 11 then
            assert(not GameUI.isDiplomacyVisible(), "外交未互斥关")
            GameUI.hideArmyPanel()
            target("mapModeHeader"); tap("mapModeHeader", true)
        elseif step == 12 then
            assert(GameUI.refs.mapModeFolded, "标题左端点击未收起")
            local folded = GameUI.refs.mapModePanel:GetAbsoluteLayout()
            local ratio = UI.GetScale() / graphics:GetDPR()
            assert(folded.h * ratio < 55, "收起仍是大空框")
            tap("mapModeHeader", true)
        elseif step == 13 then
            assert(not GameUI.refs.mapModeFolded, "整行点击未展开")
            for _, id in ipairs({ "political", "region", "war", "ally", "resource", "terrain" }) do target("mapMode_" .. id) end
            local f = GameState.factions[GameState.playerFactionId]
            EventSystem.forcePending("harvest_good", f.id, f)
            GameState.addMessage("验收消息", "system", true)
            GameState.addMessage("验收消息", "system", true)
            GameUI.updatePendingEvent(EventSystem.getPendingList(), false)
        elseif step == 14 then
            print("[NavTest] 待办数 " .. #(GameUI.pendingList_ or {}) .. "，汇总可见 " .. tostring(widget("eventSummaryBtn"):IsVisible()))
            target("eventSummaryBtn"); tap("eventSummaryBtn")
        elseif step == 15 then
            target("inboxCloseBtn"); tap("pendingEvent_1")
        elseif step == 16 then
            target("eventCloseBtn"); assert(GameUI.isEventDialogVisible(), "待办不能打开")
            tap("eventCloseBtn")
        elseif step == 17 then tap("noticeSummaryBtn")
        elseif step == 18 then target("inboxMarkAllBtn"); tap("inboxMarkAllBtn")
        elseif step == 19 then
            for _, msg in ipairs(GameState.messages) do if msg.notify then assert(msg.read, "已读未清") end end
            assert(#(GameUI.pendingList_ or {}) > 0, "清消息错误丢弃待办")
            tap("inboxCloseBtn")
        elseif step == 20 then
            print("[NavTest] PASS：国旗菜单、原六入口、左对齐、头像已删只留文字、整行折叠、六模式触控、消息已读不丢待办")
            step = -100000
        end
    end)
    if not ok then print("[NavTest] FAIL：" .. tostring(err)); engine:Exit() end
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleNavigationValidation")
end
