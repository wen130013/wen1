-- 国旗权限抽屉真实触摸专项；唯一新增文件，不build、不写任何玩家存档。
-- SHOT_MODE=1；建议850x392（手机横屏）或900x700，正式专项建议>=1200帧。
-- NAV_DRAWER_SHOT=ruler|commoner|wanderer：>=160帧且布局稳定后驻留，不退出。
-- 沿用ConversationTouchProbe/NavigationValidation的真实UI输入，不以回调冒充点击。
-- 唯一直接调用旧onClick的用例是专门验证：身份撤权后，已保存的国家回调必须拒绝。
-- 在任何require前捕获专项环境，避免入口/运行沙箱随后重绑os.getenv丢失自定义变量。
local shot = os.getenv("NAV_DRAWER_SHOT")
local shotMode, shotLoad = os.getenv("SHOT_MODE"), os.getenv("SHOT_LOAD")
local shotEditor, shotSelect = os.getenv("SHOT_EDITOR"), os.getenv("SHOT_SELECT")
local UI = require("urhox-libs/UI")
local GameUI = require("ui.GameUI")
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local HUD = require("ui.NavigationHUD")
local Finance = require("systems.LocalFinance")
local Save = require("save.SaveManager")
local Time = require("core.TimeSystem")
require("main")
local gameStart, gameStop = Start, Stop

---@class NavigationProbeBox
---@field x number
---@field y number
---@field w number
---@field h number
---@class NavigationProbeEntry
---@field key string
---@field button Button
---@class NavigationProbeRefs
---@field navigation Widget
---@field navigationOpen boolean
---@field navMenuBox Widget
---@field navMenuScroll ScrollView
---@field navRow Widget
---@field navCloseBtn Button
---@field flagMenuBtn Button
---@field navigationEntries NavigationProbeEntry[]
---@field buildingsWidgets BuildingsPanelWidgets
---@field navButtons table<string, Button>

local frames, step, checks = 0, 0, 0
local elapsed, sinceStep, stableSamples = 0.0, 0.0, 0
local finished, shotReady, closeTracking, sawSlide = false, false, false, false
-- 不吞异常：进入每次测试调用前先置failed，只有正常返回才清；任何运行时错误都锁住后续步骤。
local failed = false
---@type fun(self: Widget, dt: number)?
local originalBaseUpdate = nil
---@type Widget?
local animationWidget = nil
local controlledAnimationTime = 0.0
---@type NavigationProbeBox
local lastBox = { x = 0, y = 0, w = 0, h = 0 }
---@type NavigationProbeBox
local fixedHeader = { x = 0, y = 0, w = 0, h = 0 }
---@type table<string, any>
local fixture = {}
---@type fun(self: Button, event: any)?
local oldArmyCallback = nil
local drag = { x = 0.0, y = 0.0, startY = 0.0, distance = 0.0, before = 0.0 }
local national = { "court", "policy", "diplomacy", "army", "tech", "commandery",
    "economy", "personRoster", "vassal", "assessment" }
local panelIds = { "selfPanel", "courtPanel", "diploOverlay", "armyPanel", "policyPanel",
    "techPanel", "buildingsPanel", "localFinancePanel", "commanderyPanel" }

local function restoreAnimationClock()
    if animationWidget and originalBaseUpdate then
        rawset(animationWidget, "BaseUpdate", originalBaseUpdate)
    end
    animationWidget, originalBaseUpdate = nil, nil
end

local function check(ok, message)
    if not ok then
        failed = true
        restoreAnimationClock()
        error("[NavigationDrawerProbe] " .. message, 2)
    end
    checks = checks + 1
end

---@return NavigationProbeRefs
local function refs()
    return GameUI.refs --[[@as NavigationProbeRefs]]
end

local function controlAnimationClock()
    restoreAnimationClock()
    local w = refs().navigation
    local baseUpdate = w.BaseUpdate --[[@as fun(widget: Widget, dt: number)]]
    animationWidget, originalBaseUpdate, controlledAnimationTime = w, baseUpdate, 0.0
    -- 仅拦截本测试树导航实例的动画推进，不改UI全局update、世界时间或生产文件。
    -- 软渲染dt可能一次跨过160ms：以受控小步保证仍执行原动画插值及原onComplete。
    rawset(w, "BaseUpdate", function(self, dt)
        local animationDt = math.min(dt, 1 / 120)
        controlledAnimationTime = controlledAnimationTime + animationDt
        baseUpdate(self, animationDt)
    end)
end

---@param id string
---@return Widget
local function widget(id)
    local panel = GameUI.refs[id] --[[@as Widget?]]
    if panel then return panel end
    local root = assert(UI.GetRoot(), "[NavigationDrawerProbe] 没有UI根")
    local found = assert(root:FindById(id), "[NavigationDrawerProbe] 找不到控件 " .. id)
    return found
end

---@param key string
---@return Button
local function entry(key)
    for _, e in ipairs(refs().navigationEntries) do
        if e.key == key then return e.button end
    end
    error("[NavigationDrawerProbe] navigationEntries缺少 " .. key)
end

---@param w Widget
---@return NavigationProbeBox
local function box(w)
    local b = w:GetAbsoluteLayoutForHitTest()
    local x, y, width, height = assert(b.x), assert(b.y), assert(b.w), assert(b.h)
    check(x == x and y == y and width > 0 and height > 0,
        "无效布局 " .. tostring(w.props.id))
    return { x = x, y = y, w = width, h = height }
end

---@param a NavigationProbeBox
---@param b NavigationProbeBox
local function sameBox(a, b)
    return math.abs(a.x - b.x) < 0.75 and math.abs(a.y - b.y) < 0.75
        and math.abs(a.w - b.w) < 0.75 and math.abs(a.h - b.h) < 0.75
end

---@param w Widget
local function touchArea(w)
    local b = box(w)
    local ratio = UI.GetScale() / graphics:GetDPR()
    check(b.w * ratio >= 47.5 and b.h * ratio >= 47.5,
        "不足48CSS触控区 " .. tostring(w.props.id))
    return b
end

---@param w Button
local function tap(w)
    check(w:IsVisible() and not w:IsDisabled(), "不能触摸隐藏/禁用按钮 " .. tostring(w.props.id))
    local b = touchArea(w)
    local scale = UI.GetScale()
    local x, y = (b.x + b.w / 2) * scale, (b.y + b.h / 2) * scale
    check(x >= 0 and y >= 0 and x <= graphics:GetWidth() and y <= graphics:GetHeight(),
        "点击中心不在真实画布 " .. tostring(w.props.id))
    UI.HandleTouchBegin(81, x, y, 1)
    UI.HandleTouchEnd(81, x, y)
    print("[NavigationDrawerProbe] TOUCH " .. tostring(w.props.id))
end

local function update()
    GameUI.update(GS, Time)
end

local function snapshot()
    -- collect只做内存快照，不调用save/load/listSlots；深复制避免后续变更污染before。
    return cjson.decode(cjson.encode(Save.collect(GS, Time.getState())))
end

local function sameData(a, b, path)
    if type(a) ~= type(b) then return false, path .. "类型改变" end
    if type(b) ~= "table" then return a == b, path .. "数值改变" end
    for k, v in pairs(b) do
        local ok, reason = sameData(a[k], v, path .. "." .. tostring(k))
        if not ok then return false, reason end
    end
    for k in pairs(a) do if b[k] == nil then return false, path .. "新增字段 " .. tostring(k) end end
    return true, path
end

local function equal(a, b, path)
    local ok, reason = sameData(a, b, path)
    check(ok, reason) -- 一次完整快照比较计一项，不拿字段数虚增路径覆盖。
end

local function noPanels()
    for _, id in ipairs(panelIds) do
        local p = GameUI.refs[id] --[[@as Widget?]]
        check(not p or not p:IsVisible(), "拖动误开面板 " .. id)
    end
end

local function access(key, expected)
    check(HUD.canOpen(GS, key) == expected, "canOpen(" .. key .. ")与身份不符")
    check(entry(key):IsVisible() == expected, "入口显隐与权限不符 " .. key)
end

local function nationalAccess(expected)
    for _, key in ipairs(national) do
        check(HUD.canOpen(GS, key) == expected, "国家权限不符 " .. key)
        -- economy仅为顶栏资源入口，不强求在抽屉另造按钮。
        if key ~= "economy" then access(key, expected) end
    end
end

local function geometry()
    local r, m = refs(), HUD.metrics()
    check(r.navigationOpen and r.navigation:IsVisible(), "国旗未打开真实抽屉")
    check(UI.GetRoot():FindById("navPageBtn") == nil, "仍有更多/返回分页按钮")
    local b, ratio = box(r.navMenuBox), UI.GetScale() / graphics:GetDPR()
    fixture.drawerWidth = b.w
    check(math.abs(b.w * ratio - 156) <= 1.5, "抽屉不是156CSS窄幅")
    check(b.x >= m.safe.left - 1 and b.y >= m.safe.top - 1
        and b.x + b.w <= m.width - m.safe.right + 1
        and b.y + b.h <= m.height - m.safe.bottom + 1, "抽屉超出安全区")
    check(r.navRow.props.flexDirection == "column", "正文不是一列纵向")
    local previous = { x = 0.0, y = 0.0, w = 0.0, h = 0.0 }
    local count = 0
    local ratio = UI.GetScale() / graphics:GetDPR()
    local viewport = box(r.navMenuScroll)
    for _, e in ipairs(r.navigationEntries) do
        check(e.button.parent == r.navRow, "条目未归于同一navRow " .. e.key)
        if e.button:IsVisible() then
            -- 单列顺序用同父Yoga局部几何，不能拿屏外控件上次Render留下的偏移比较。
            local localBox = e.button:GetLayout()
            local current = { x = assert(localBox.x), y = assert(localBox.y),
                w = assert(localBox.w), h = assert(localBox.h) }
            local hit, absolute = box(e.button), e.button:GetAbsoluteLayout()
            local _, sy = r.navMenuScroll:GetScroll()
            print(string.format("[NavigationDrawerGeometry] %s local=%.2f,%.2f %.2fx%.2f absolute=%.2f,%.2f hit=%.2f,%.2f scrollY=%.2f viewport=%.2f,%.2f %.2fx%.2f",
                e.key, current.x, current.y, current.w, current.h, absolute.x, absolute.y,
                hit.x, hit.y, sy, viewport.x, viewport.y, viewport.w, viewport.h))
            check(current.w * ratio >= 47.5 and current.h * ratio >= 47.5, "行不足48CSS " .. e.key)
            if count > 0 then
                -- Yoga/按钮实测相邻边界有约1CSS取整差；容差不超过2CSS，仍拒绝整行重叠。
                check(math.abs(previous.x - current.x) < 1
                    and current.y >= previous.y + previous.h - 2 * graphics:GetDPR() / UI.GetScale(),
                    "同父Yoga条目并排/重叠 " .. e.key)
            end
            previous, count = current, count + 1
        end
    end
    check(count > 0, "抽屉没有可用入口")
    local close = touchArea(r.navCloseBtn)
    check(close.x >= b.x - 1 and close.y >= b.y - 1
        and close.x + close.w <= b.x + b.w + 1 and close.y + close.h <= b.y + b.h + 1,
        "固定关闭按钮越过抽屉")
    local text = tostring(r.navCloseBtn.props.text or "")
    check(text:find("←", 1, true) ~= nil or text:find("‹", 1, true) ~= nil
        or text:find("◀", 1, true) ~= nil or text:find("<", 1, true) ~= nil,
        "关闭按钮不是左箭头")
end

-- navRow本身位于滚动内容树；其HitTest给出当前滚动基准，按钮局部Yoga坐标不含旧Render偏移。
local function rowBox(button)
    local row, b = box(refs().navRow), button:GetLayout()
    return { x = row.x + assert(b.x), y = row.y + assert(b.y), w = assert(b.w), h = assert(b.h) }
end

-- SetScroll只负责reveal，真实读取新命中坐标和tap必须留到下一稳定测试步。
local function reveal(key)
    local s, b = refs().navMenuScroll, rowBox(entry(key))
    local viewport = box(s)
    local sx, sy = s:GetScroll()
    local _, contentH = s:GetContentSize()
    -- 上一步真实拖动已验证惯性；reveal阶段停止剩余惯性，避免取坐标前又被带离目标行。
    s.state.velocityX, s.state.velocityY = 0, 0
    s:SetScroll(sx, math.max(0, math.min(math.max(0, contentH - viewport.h),
        sy + b.y + b.h / 2 - viewport.y - viewport.h / 2)))
    print("[NavigationDrawerProbe] REVEAL " .. key .. "，下一步再取坐标点击")
end

local function tapEntry(key)
    local b, viewport = box(entry(key)), box(refs().navMenuScroll)
    local intended = rowBox(entry(key))
    print(string.format("[NavigationDrawerTapGeometry] %s hitY=%.2f intendedY=%.2f viewportY=%.2f h=%.2f",
        key, b.y, intended.y, viewport.y, viewport.h))
    check(sameBox(b, intended), "屏内条目HitTest仍有陈旧Render偏移 " .. key)
    check(b.y >= viewport.y - 1 and b.y + b.h <= viewport.y + viewport.h + 1,
        "条目没有完整进入滚动视口 " .. key)
    tap(entry(key))
end

local function beginDrag()
    local r, scale = refs(), UI.GetScale()
    local viewport = box(r.navMenuScroll)
    local _, contentH = r.navMenuScroll:GetContentSize()
    check(contentH > viewport.h + 24, "需短视口测试真实滚动，建议850x392")
    local b = viewport
    -- 从真实可见条目起手，确保拖动不会在抬起时偷偷触发入口。
    for _, e in ipairs(r.navigationEntries) do
        if e.button:IsVisible() then
            local candidate = box(e.button)
            if candidate.y >= viewport.y and candidate.y + candidate.h <= viewport.y + viewport.h
                and candidate.y + candidate.h / 2 > viewport.y + viewport.h * 0.5 then b = candidate end
        end
    end
    check(b ~= viewport, "没有可从按钮起手拖动的行")
    local _, before = r.navMenuScroll:GetScroll()
    drag = { x = (b.x + b.w / 2) * scale, y = (b.y + b.h / 2) * scale,
        startY = (b.y + b.h / 2) * scale,
        distance = math.min(100 * graphics:GetDPR(), (b.y + b.h / 2 - viewport.y - 4) * scale * 0.8),
        before = before }
    fixedHeader = box(r.navCloseBtn)
    UI.HandleTouchBegin(82, drag.x, drag.y, 1)
end

local function moveDrag(portion)
    drag.y = drag.startY - drag.distance * portion
    UI.HandleTouchMove(82, drag.x, drag.y, 1)
    noPanels()
    check(refs().navigationOpen, "拖动导致抽屉关闭")
    check(sameBox(fixedHeader, box(refs().navCloseBtn)), "滚动移动了固定收起按钮")
end

local function bind(id)
    check(Context.bind(GS, id), "无法绑定测试身份 " .. tostring(id))
    -- 查看原国不应凭空获得全国权，也不能把有主角的普通人物称为旁观。
    check(Context.view(GS, fixture.fid), "恢复查看国家失败")
    update()
end

local function setup()
    Time.pause(); GS.paused = true
    local ruler = assert(Context.find(GS, GS.playerCharacterId), "真实开局没有主角")
    local f = assert(GS.factions[ruler.factionId])
    check(f.leaderId == ruler.id and Context.controlledFactionId(GS) == f.id,
        "必须从真实main全国在位者开局，不伪造国君")
    fixture.rulerId, fixture.fid = ruler.id, f.id
    fixture.viewFactionId, fixture.allyViewFactionId = GS.viewFactionId, GS.allyViewFactionId
    fixture.publicAccountId = GS.playerPublicAccountId
    for _, c in ipairs(f.characters or {}) do
        if c.id ~= ruler.id and c.alive ~= false and not c.training_ and (c.age or 0) >= 18 then
            local appointed = false
            for _, ap in pairs(GS.localFinanceState and GS.localFinanceState.appointments or {}) do
                if ap.actorId == c.id and ap.active ~= false then appointed = true end
            end
            if not appointed and not Context.isGovernor(GS, c) then fixture.commoner = c; break end
        end
    end
    check(fixture.commoner ~= nil, "缺成年普通人物夹具")
    fixture.personal = cjson.decode(cjson.encode(fixture.commoner.personal))
    for _, p in pairs(GS.provinces) do
        if p.ownerId == f.id and not p.isOcean and not p.isWasteland
            and (not p.occupiedBy or p.occupiedBy == f.id) and not GS.battles[p.id] then
            fixture.pid = p.id; break
        end
    end
    check(fixture.pid ~= nil, "缺有效地方辖区夹具")
    fixture.wanderers = GS.wanderers
    local id = 900000001
    while Context.find(GS, id) do id = id + 1 end
    fixture.wanderer = { id = id, name = "抽屉行旅夹具", alive = true, age = 28, gender = "男",
        isWanderer = true, factionId = nil, personal = { gold = 0, provinceId = fixture.pid, history = {} } }
    fixture.wandererList = {}
    for _, c in ipairs(GS.wanderers or {}) do table.insert(fixture.wandererList, c) end
    table.insert(fixture.wandererList, fixture.wanderer)
    oldArmyCallback = assert(entry("army").props.onClick)
    GameUI.hideNavigationMenu()
    print("[NavigationDrawerProbe] 真实开局已暂停；夹具只修改独立进程内存，无拨款/存档写入")
end

local function localFixture()
    bind(fixture.rulerId)
    fixture.financeBefore = GS.localFinanceState and cjson.decode(cjson.encode(GS.localFinanceState))
    fixture.buildingsBefore = GS.buildingState and cjson.decode(cjson.encode(GS.buildingState))
    fixture.localStarted = true
    check(Finance.appoint(GS, fixture.rulerId, fixture.commoner.id, fixture.pid), "零余额地方任命失败")
    local accountId = string.format("local:%.0f:%.0f", fixture.fid, fixture.pid)
    check(Finance.resolve(GS, accountId).gold >= 0, "地方公库余额非法")
    -- 任命保留已有公共余额，不调用transfer/credit、不向人物或机构发放测试资产。
    bind(fixture.commoner.id)
    check(Finance.select(GS, fixture.commoner.id, accountId), "有效地方账户选择失败")
    update()
end

local function pureInvalidCases()
    local c, p = fixture.commoner, GS.provinces[fixture.pid]
    local oldTraining, oldAlive, oldOccupied = c.training_, c.alive, p.occupiedBy
    for _, condition in ipairs({ "training", "dead", "occupied" }) do
        c.training_, c.alive, p.occupiedBy = oldTraining, oldAlive, oldOccupied
        if condition == "training" then c.training_ = true
        elseif condition == "dead" then c.alive = false
        else p.occupiedBy = fixture.fid == 1 and 2 or 1 end
        local before = snapshot()
        local buildings, finance = HUD.canOpen(GS, "buildings"), HUD.canOpen(GS, "localFinance")
        local after = snapshot()
        -- 同帧复原，不让main.update的正常reconcile污染纯函数测试。
        c.training_, c.alive, p.occupiedBy = oldTraining, oldAlive, oldOccupied
        check(not buildings and not finance, "无效地方权限仍开放 " .. condition)
        equal(after, before, "canOpen只读." .. condition)
    end
    print("[NavigationDrawerProbe] canOpen历练/死亡/敌占均拒绝，Save.collect前后完全一致")
end

local function restore()
    if not fixture.rulerId then return end
    GS.wanderers = fixture.wanderers
    if fixture.localStarted then
        GS.localFinanceState, GS.buildingState = fixture.financeBefore, fixture.buildingsBefore
        fixture.commoner.personal = fixture.personal
    end
    check(Context.bind(GS, fixture.rulerId), "恢复原人物失败")
    GS.viewFactionId, GS.allyViewFactionId = fixture.viewFactionId, fixture.allyViewFactionId
    GS.playerPublicAccountId = fixture.publicAccountId
    fixture.rulerId = nil
end

local function runStep()
    local r = refs()
    if step == 1 then
        setup()
        if shot == "commoner" then bind(fixture.commoner.id)
        elseif shot == "wanderer" then GS.wanderers = fixture.wandererList; bind(fixture.wanderer.id) end
        tap(r.flagMenuBtn)
    elseif step == 2 then
        geometry()
        if shot then
            access("self", true)
            nationalAccess(shot == "ruler")
            access("wanderer", shot == "wanderer")
            shotReady = true
            return
        end
        nationalAccess(true); access("self", true); access("wanderer", false)
        local before = snapshot()
        for _, e in ipairs(r.navigationEntries) do HUD.canOpen(GS, e.key) end
        equal(snapshot(), before, "在位canOpen只读")
        beginDrag()
    elseif step == 3 then moveDrag(0.5)
    elseif step == 4 then
        moveDrag(1)
        local _, y = r.navMenuScroll:GetScroll()
        check(y > drag.before + 1 and y > 0, "真实TouchMove没有上拖滚动")
    elseif step == 5 then
        UI.HandleTouchEnd(82, drag.x, drag.y)
        noPanels(); check(r.navigationOpen, "上拖抬起误触入口")
    elseif step == 6 then reveal("buildings")
    elseif step == 7 then tapEntry("buildings")
    elseif step == 8 then
        check(not r.navigationOpen and not r.navigation:IsVisible(), "点建筑未收侧栏")
        check(widget("buildingsPanel"):IsVisible(), "真实建筑入口没有打开旧面板")
        local b = box(r.buildingsWidgets.box)
        check(b.w > fixture.drawerWidth, "建筑仍缩在侧栏，不是旧中间面板")
        local m = HUD.metrics()
        check(math.abs(b.x + b.w / 2 - (m.safe.left + m.contentW / 2)) < 3, "建筑面板没有居中")
        tap(r.flagMenuBtn)
    elseif step == 9 then
        geometry(); closeTracking, sawSlide = true, false
        controlAnimationClock()
        tap(r.navCloseBtn)
        check(not r.navigationOpen and r.navigation:IsVisible(), "关闭应立即撤open状态、保持动画可见")
    elseif step == 10 then
        check(sawSlide, "关闭未观察到可见期间的左向动画位移")
        check(not r.navigationOpen and not r.navigation:IsVisible(), "关闭动画结束未hidden")
        closeTracking = false
        restoreAnimationClock()
        tap(r.flagMenuBtn)
    elseif step == 11 then
        controlAnimationClock()
        tap(r.navCloseBtn)
        check(not r.navigationOpen and r.navigation:IsVisible(), "快速关闭没有启动动画")
        tap(r.flagMenuBtn)
        check(r.navigationOpen and r.navigation:IsVisible(), "关闭期间重新点旗没有重开")
    elseif step == 12 then
        check(r.navigationOpen and r.navigation:IsVisible(), "旧动画完成错误hide新抽屉")
        check(math.abs(r.navigation:GetRenderProp("translateX") or 0) < 0.1, "快速重开动画未回到原位")
        restoreAnimationClock()
        geometry(); reveal("army")
    elseif step == 13 then tapEntry("army")
    elseif step == 14 then
        check(widget("armyPanel"):IsVisible(), "国家军队入口未打开")
        bind(fixture.commoner.id)
        check(not widget("armyPanel"):IsVisible(), "切普通人物后update没有撤掉旧国家面板")
        check(Context.getPerson(GS) == fixture.commoner and Context.controlledFactionId(GS) == nil,
            "普通人物被当旁观或借查看国家获得国政权")
        -- 不是触摸代用品：专测绕过按钮显隐的过期闭包是否仍被上层guard拒绝。
        local callback = assert(oldArmyCallback)
        callback(entry("army"), nil)
        check(not widget("armyPanel"):IsVisible(), "旧国家按钮回调换人后仍能打开")
        tap(r.flagMenuBtn)
    elseif step == 15 then
        geometry(); nationalAccess(false); access("self", true); access("wanderer", false)
        access("buildings", false); access("localFinance", false)
        reveal("self")
    elseif step == 16 then tapEntry("self")
    elseif step == 17 then
        check(widget("selfPanel"):IsVisible() and not r.navigationOpen, "普通人物自身入口打不开")
        bind(nil); tap(r.flagMenuBtn)
    elseif step == 18 then
        check(Context.getPerson(GS) == nil, "旁观仍有当前人物")
        nationalAccess(false); access("self", true); access("wanderer", false)
        access("buildings", false); access("localFinance", false)
        reveal("self")
    elseif step == 19 then tapEntry("self")
    elseif step == 20 then
        check(widget("selfPanel"):IsVisible(), "旁观不能打开人物选择旧面板")
        GS.wanderers = fixture.wandererList
        bind(fixture.wanderer.id); tap(r.flagMenuBtn)
    elseif step == 21 then
        geometry(); nationalAccess(false); access("self", true); access("wanderer", true)
        check(tostring(entry("wanderer").props.text or ""):find("行旅", 1, true) ~= nil, "活侠客入口没有显示行旅")
        access("buildings", false); access("localFinance", false)
        GameUI.hideNavigationMenu(); localFixture(); tap(r.flagMenuBtn)
    elseif step == 22 then
        geometry(); nationalAccess(false); access("self", true); access("wanderer", false)
        access("buildings", true); access("localFinance", true)
        pureInvalidCases(); reveal("buildings")
    elseif step == 23 then tapEntry("buildings")
    elseif step == 24 then
        check(widget("buildingsPanel"):IsVisible() and not r.navigationOpen, "地方建筑真实入口打不开")
        tap(r.flagMenuBtn)
    elseif step == 25 then reveal("localFinance")
    elseif step == 26 then tapEntry("localFinance")
    elseif step == 27 then
        check(widget("localFinancePanel"):IsVisible() and not widget("buildingsPanel"):IsVisible()
            and not r.navigationOpen, "地方财政未沿旧面板打开/互斥/收侧栏")
        GameUI.hideLocalFinancePanel(); GameUI.hideNavigationMenu()
        bind(fixture.rulerId)
        GameUI.openNavigation("economy")
    elseif step == 28 then
        check(widget("economyPanel"):IsVisible(), "在位者未打开economy旧面板")
        bind(fixture.commoner.id)
        check(not widget("economyPanel"):IsVisible(), "economy换普通人物后未撤权关闭")
        bind(fixture.rulerId)
        local opened = false
        for _, f in pairs(GS.factions) do
            local c = Context.actualGovernor(GS, f.id)
            if c and c.id ~= fixture.rulerId then fixture.otherGovernor = c.id; opened = true; break end
        end
        check(opened, "缺第二位有效全国代理，不能测试全国权A换B")
        GameUI.showPersonRoster()
    elseif step == 29 then
        check(widget("personRosterPanel"):IsVisible(), "全国A未打开人物总览")
        bind(fixture.otherGovernor)
        check(Context.controlledFactionId(GS) ~= nil, "全国B夹具没有实际国政权")
        check(not widget("personRosterPanel"):IsVisible(), "全国A换全国B仍保留旧人物总览")
        GameUI.hideNavigationMenu(); restore(); update()
        finished = true
        print(string.format("[NavigationDrawerProbe] ALL PASS checks=%d frames=%d；156CSS/48CSS/安全区/单列/真实上拖/旧中间建筑/动画收回/快速重开/四身份/地方权限/纯函数无写入/旧回调拒绝", checks, frames))
        print("[NavigationDrawerProbe] 独立世界内存夹具已恢复；未build、未写存档；非手机硬件触摸/性能验收")
    end
end

local function advanceProbe(eventData)
    frames = frames + 1
    local dt = eventData:GetFloat("TimeStep")
    elapsed, sinceStep = elapsed + dt, sinceStep + dt
    if closeTracking and refs().navigation:IsVisible() then
        local tx = refs().navigation:GetRenderProp("translateX")
        if type(tx) == "number" and tx < -0.1 then sawSlide = true end
    end
    if frames % 12 ~= 0 then return end
    -- 关闭/重开专项的完成由原动画受控时钟判定，不依赖软渲染某一帧的巨大dt。
    if animationWidget and animationWidget:HasActiveTransitions() then return end
    if step > 0 and refs().navigationOpen then
        local current = box(refs().navMenuBox)
        stableSamples = sameBox(lastBox, current) and stableSamples + 1 or 0
        lastBox = current
        if stableSamples < 1 then return end
    end
    if shotReady then
        if frames >= 160 and elapsed >= 0.2 then
            check(refs().navigationOpen and refs().navigation:IsVisible(), "截图驻留丢失抽屉")
            if shot == "wanderer" then
                check(tostring(entry("wanderer").props.text or ""):find("行旅", 1, true) ~= nil, "截图侠客不是行旅")
            end
            finished = true
            print(string.format("[NavigationDrawerShot] READY %s frame=%d；稳定驻留，不engineExit", shot, frames))
        end
        return
    end
    if sinceStep < 0.2 then return end
    step = step + 1
    sinceStep, stableSamples = 0.0, 0
    print(string.format("[NavigationDrawerProbe] STEP %d frame=%d", step, frames))
    -- 不pcall吞断言、不engineExit：失败交给运行器报告，成功保持可渲染。
    runStep()
end

---@param _eventType string
---@param eventData UpdateEventData
function HandleNavigationDrawerProbe(_eventType, eventData)
    if finished or failed then
        if failed then restoreAnimationClock() end
        return
    end
    failed = true
    advanceProbe(eventData) -- 错误直接向引擎传播；未正常返回则failed保持true，绝不推进下一步。
    failed = false
end

function Start()
    failed = true
    check(shotMode == "1", "必须SHOT_MODE=1启动真实main")
    check(not shotLoad and not shotEditor and not shotSelect,
        "不能叠加读档/编辑器/选国入口")
    check(shot == nil or shot == "ruler" or shot == "commoner" or shot == "wanderer", "非法NAV_DRAWER_SHOT")
    gameStart()
    Time.pause(); GS.paused = true
    SubscribeToEvent("Update", "HandleNavigationDrawerProbe")
    failed = false
    print("[NavigationDrawerProbe] 新源码真实入口已运行；shot=" .. tostring(shot) .. "；只读存档快照，所有点击使用命中布局*scale")
end

function Stop()
    restoreAnimationClock()
    UI.HandleTouchCancel(81); UI.HandleTouchCancel(82)
    restore()
    if gameStop then gameStop() end
end
