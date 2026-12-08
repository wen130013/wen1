-- 资源HUD专项：只新增本文件；不改生产、不build、不写玩家存档。
-- SHOT_MODE=1 启动真实main；RESOURCE_HUD_SHOT=ruler|commoner|wanderer|local 可驻留截图。
-- 截图建议>=280帧（保守320）；完整专项建议>=1200帧，850x392与900x700分别检查。
-- 每步至少12帧且0.2秒；首错向引擎传播并锁住后续，不pcall、不engineExit。
-- Finance.appoint不拨款；明确的测试余额只写独立进程内存，结束/Stop恢复，不保存/读档。
-- 参考NavigationDrawerProbe/ConversationIntegration；真实点击只用HitTest布局*UI.GetScale。
-- 唯一直接执行onClick的用例是撤权后的旧隐藏回调，绝不把它算作真实点击。
-- 财务查询原有reconcile/选择初始化保留；每个状态先update，再同帧比较点击前后Save快照。
local shot = os.getenv("RESOURCE_HUD_SHOT")
local shotMode, shotLoad = os.getenv("SHOT_MODE"), os.getenv("SHOT_LOAD")
local shotEditor, shotSelect = os.getenv("SHOT_EDITOR"), os.getenv("SHOT_SELECT")
local UI = require("urhox-libs/UI")
local GameUI = require("ui.GameUI")
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local HUD = require("ui.NavigationHUD")
local Finance = require("systems.LocalFinance")
local Resources = require("data.Resources")
local Economy = require("systems.EconomySystem")
local Save = require("save.SaveManager")
local Time = require("core.TimeSystem")
require("main")
local gameStart, gameStop = Start, Stop

---@class ResourceProbeBox
---@field x number
---@field y number
---@field w number
---@field h number
---@class ResourceProbeStat
---@field panel Button
---@field content Panel
---@field icon Panel
---@field name Label
---@field value Label
---@class ResourceProbeScroll : Widget
---@field state {velocityX: number, velocityY: number}
---@field GetScroll fun(self): number, number
---@field SetScroll fun(self, x: number, y: number)
---@field GetContentSize fun(self): number, number
---@class ResourceProbeRefs
---@field topStats table<string, ResourceProbeStat>
---@field privateStats ResourceProbeStat
---@field hudResourceScroll ResourceProbeScroll
---@field hudResources Panel
---@field topBar Panel
---@field popCacheT_ number|nil
---@field popCacheV_ number|nil
---@field localFinancePanel Widget
---@field selfPanel Widget
---@field economyPanel Widget

local frames, step, checks, lastStepFrame = 0, 0, 0, 0
local elapsed, sinceStep = 0.0, 0.0
local finished, failed, shotHolding = false, false, false
local originalScale = UI.GetScale
local scaleMock = false
local shotStartFrame, stableSamples = 0, 0
---@type ResourceProbeBox
local previousBox = { x = 0, y = 0, w = 0, h = 0 }
---@type table<string, any>
local fixture = {}
---@type table<string, any>
local nationalStyles = {}
---@type fun(self: Button, event: any)?
local oldResourceCallback = nil
---@type fun(self: Button, event: any)?
local oldPublicCallback = nil
local drag = { x = 0.0, startX = 0.0, y = 0.0, distance = 0.0, before = 0.0 }
local panelIds = { "localFinancePanel", "selfPanel", "economyPanel" }

local function restoreScale()
    if not scaleMock then return end
    UI.GetScale = originalScale
    scaleMock = false
    HUD.layout(GameUI.refs)
    HUD.fitResourceValues(GameUI.refs)
    UI.Layout()
end

local function check(ok, message)
    if not ok then
        failed = true
        restoreScale()
        error("[ResourceHUDProbe] " .. message, 2)
    end
    checks = checks + 1
end

---@return ResourceProbeRefs
local function refs()
    return GameUI.refs --[[@as ResourceProbeRefs]]
end

local function clone(value)
    return cjson.decode(cjson.encode(value))
end

local function same(a, b, path)
    if type(a) ~= type(b) then return false, path .. "类型改变" end
    if type(a) ~= "table" then return a == b, path .. "数值改变" end
    for k, v in pairs(a) do
        local ok, reason = same(v, b[k], path .. "." .. tostring(k))
        if not ok then return false, reason end
    end
    for k in pairs(b) do
        if a[k] == nil then return false, path .. "新增字段 " .. tostring(k) end
    end
    return true, path
end

local function equal(a, b, path)
    local ok, reason = same(a, b, path)
    check(ok, reason)
end

-- 只采关键钱袋，不逐帧复制整个世界；update前后仍必须证明没有偷偷写钱。
local function money()
    local result = { national = {}, personal = {}, localAccounts = {} }
    for fid, f in pairs(GS.factions) do
        result.national[tostring(fid)] = f.gold
        for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
            for _, c in ipairs(list) do
                result.personal[tostring(c.id)] = c.personal and c.personal.gold or 0
            end
        end
    end
    for _, c in ipairs(GS.wanderers or {}) do
        result.personal[tostring(c.id)] = c.personal and c.personal.gold or 0
    end
    for id, a in pairs(GS.localFinanceState and GS.localFinanceState.accounts or {}) do
        result.localAccounts[id] = a.gold
    end
    return result
end

local function update()
    local before = money()
    GameUI.update(GS, Time)
    equal(money(), before, "HUD.update不得写钱")
end

local function snapshot()
    -- 仅内存collect/deep copy；从不save/load/listSlots，也不抹掉gold、任期、流水或selections。
    local data = clone(Save.collect(GS, Time.getState()))
    data.saved_at = nil -- 现实分钟戳不是玩法状态，跨分钟不应制造假失败。
    -- Finance.current原有UI选择初始化：白名单仅这两项，不能屏蔽任何资产变动。
    data.playerPublicAccountId = nil
    if data.localFinanceState then data.localFinanceState.selectedActorId = nil end
    return data
end

local function noPanels()
    for _, id in ipairs(panelIds) do
        local p = GameUI.refs[id] --[[@as Widget?]]
        check(p ~= nil and not p:IsVisible(), "误开/遗留详情 " .. id)
    end
end

local function closePanels()
    GameUI.hideSelfPanel()
    GameUI.hideLocalFinancePanel()
    refs().economyPanel:Hide()
    GameUI.hideNavigationMenu()
end

---@param w Widget
---@return ResourceProbeBox
local function box(w)
    local b = w:GetAbsoluteLayoutForHitTest()
    local x, y, width, height = assert(b.x), assert(b.y), assert(b.w), assert(b.h)
    check(x == x and y == y and width > 0 and height > 0, "无效命中布局 " .. tostring(w.props.id))
    return { x = x, y = y, w = width, h = height }
end

---@param a ResourceProbeBox
---@param b ResourceProbeBox
local function sameBox(a, b)
    return math.abs(a.x - b.x) < 0.75 and math.abs(a.y - b.y) < 0.75
        and math.abs(a.w - b.w) < 0.75 and math.abs(a.h - b.h) < 0.75
end

---@param w Widget
local function shown(w)
    ---@type Widget?
    local current = w
    while current do
        if not current:IsVisible() or current.props.visibility == "hidden" then return false end
        current = current.parent
    end
    return true
end

---@param w Widget
local function touchArea(w)
    local b, ratio = box(w), UI.GetScale() / graphics:GetDPR()
    check(b.w * ratio >= 47.5 and b.h * ratio >= 47.5, "不足48CSS " .. tostring(w.props.id))
    return b
end

---@param w Button
local function tap(w)
    check(shown(w) and not w:IsDisabled(), "不能点击隐藏/禁用资源 " .. tostring(w.props.id))
    local b, viewport, scale = touchArea(w), box(refs().hudResourceScroll), UI.GetScale()
    local cx, cy = b.x + b.w / 2, b.y + b.h / 2
    check(cx > viewport.x + 1 and cx < viewport.x + viewport.w - 1
        and cy > viewport.y and cy < viewport.y + viewport.h, "点击中心被资源滚动视口裁掉")
    local x, y = cx * scale, cy * scale
    check(x >= 0 and x <= graphics:GetWidth() and y >= 0 and y <= graphics:GetHeight(), "点击中心不在真实画布")
    UI.HandleTouchBegin(91, x, y, 1)
    UI.HandleTouchEnd(91, x, y)
    print("[ResourceHUDProbe] TOUCH " .. tostring(w.props.id))
end

local function clickSnapshot(w, panelId)
    update() -- 本身份原有reconcile/选账先稳定；绝不把它混入点击快照基线。
    noPanels()
    local before = snapshot()
    tap(w)
    equal(snapshot(), before, "点击" .. panelId .. "存档快照")
    local p = GameUI.refs[panelId] --[[@as Widget?]]
    check(p ~= nil and shown(p), "真实触摸没有打开原面板 " .. panelId)
    for _, id in ipairs(panelIds) do
        if id ~= panelId then
            local other = GameUI.refs[id] --[[@as Widget?]]
            check(other ~= nil and not other:IsVisible(), "资源详情未互斥 " .. id)
        end
    end
end

-- SetScroll只负责reveal；下一步布局/Render稳定后才读取真实HitTest并点击。
---@param w Button
local function reveal(w)
    local s, b = refs().hudResourceScroll, box(w)
    local v, sx, sy = box(s), s:GetScroll()
    local contentW = s:GetContentSize()
    s.state.velocityX, s.state.velocityY = 0, 0
    s:SetScroll(math.max(0, math.min(math.max(0, contentW - v.w), sx + b.x + b.w / 2 - v.x - v.w / 2)), sy)
end

local function compact(n)
    local value = math.floor(n)
    if value >= 1e12 then return string.format("%.0f亿", value / 1e8) end
    if value >= 1e8 then return string.format("%.1f亿", value / 1e8) end
    if value >= 1e7 then return string.format("%.2f亿", value / 1e8) end
    if value >= 1e4 then return string.format("%.1f万", value / 1e4) end
    return tostring(value)
end

local function cash(n)
    if math.abs(n) >= 10000 then return compact(n) end
    return (string.format("%.2f", n):gsub("%.?0+$", ""))
end

---@param st ResourceProbeStat
local function textEquals(st, expected, label)
    check(st.value:GetText() == expected, label .. " actual=" .. st.value:GetText() .. " expected=" .. expected)
end

local function colorEquals(actual, expected, label)
    check(type(actual) == "table" and type(expected) == "table", label .. "缺颜色")
    for i = 1, 4 do check((actual[i] or 255) == (expected[i] or 255), label .. "颜色未恢复") end
end

---@param w Widget
local function transparent(w)
    local p = w.props
    check(type(p.backgroundColor) == "table" and p.backgroundColor[4] == 0,
        "资源格不是透明底 " .. tostring(p.id))
    check(not p.backgroundImage and not p.backgroundGradient, "资源格仍有背景图/渐变 " .. tostring(p.id))
    for _, key in ipairs({ "borderWidth", "borderTopWidth", "borderBottomWidth", "borderLeftWidth", "borderRightWidth" }) do
        check(p[key] == nil or p[key] == 0, "资源格仍有边框 " .. key)
    end
end

---@param label Label
local function textFits(label)
    local b, p = label:GetLayout(), label.props
    local font = UI.Theme.FontFace(p.fontFamily or "sans", p.fontWeight or "normal")
    local size = UI.Theme.FontSize(p.fontSize or 12)
    local measured = UI.MeasureTextFit(label:GetText(), { fontSize = size, fontFace = font,
        minFontSize = size, letterSpacing = p.letterSpacing, lineHeight = p.lineHeight or 1,
        width = 1e9, height = 1e9, multiline = false })
    local width = measured.width or 0
    local available = assert(b.w) - (p.paddingLeft or 0) - (p.paddingRight or 0)
    check(width > 0, "HUD数值字体未成功测量")
    check(width <= available + 0.75 * graphics:GetDPR() / UI.GetScale(),
        "文本完整宽度超过扣padding后的可用宽，禁止裁末字/缩字号 " .. label:GetText())
    check(p.maxLines == 1 and p.whiteSpace == "nowrap", "HUD数值允许折行")
end

---@param st ResourceProbeStat
---@param nameVisible boolean
---@param iconVisible boolean
local function singleRow(st, nameVisible, iconVisible)
    check(st.panel._className == "Button" and st.value._className == "Label"
        and st.name._className == "Label" and st.icon._className == "Panel" and st.content._className == "Panel",
        "topStats/privateStats控件契约改变")
    check(st.panel.parent == refs().hudResources and st.content.parent == st.panel,
        "资源控件不在原HUD树")
    check(st.icon.parent == st.content and st.value.parent == st.content and st.name.parent == st.content,
        "icon/name/value没有直接放进同一content")
    check(st.content.props.flexDirection == "row" and st.content.props.flexWrap ~= "wrap", "资源不是单行横排")
    check(st.name:IsVisible() == nameVisible, "名称Show/Hide不符，不能仅清空文字/用display伪隐藏")
    if not st.panel:IsVisible() then return end
    touchArea(st.panel)
    transparent(st.panel)
    local icon, value, content, panel = st.icon:GetLayout(), st.value:GetLayout(), st.content:GetLayout(), st.panel:GetLayout()
    local tolerance = 2 * graphics:GetDPR() / UI.GetScale()
    check(st.icon:IsVisible() == iconVisible and st.value:IsVisible(), "图标/数值显隐不符")
    if iconVisible then
        check(math.abs(assert(icon.y) + assert(icon.h) / 2 - assert(value.y) - assert(value.h) / 2) <= tolerance,
            "图标和数值不在同一水平行")
        check(assert(value.x) >= assert(icon.x) + assert(icon.w) - tolerance, "图标数值重叠")
    end
    check(assert(content.x) + assert(value.x) + assert(value.w) <= assert(panel.w) + tolerance,
        "数值超过本资源格，可能压到下一格")
    if nameVisible then
        local name = st.name:GetLayout()
        check(math.abs(assert(name.y) + assert(name.h) / 2 - value.y - value.h / 2) <= tolerance,
            "短名仍在数值上下方")
        check((not iconVisible or assert(name.x) >= icon.x + icon.w - tolerance)
            and value.x >= name.x + assert(name.w) - tolerance, "短名与图标/数值相互覆盖")
        textFits(st.name)
    end
    textFits(st.value)
end

local function geometry(mode)
    local r = refs()
    check(r.hudResourceScroll.props.scrollX == true and r.hudResourceScroll.props.scrollY == false,
        "资源栏不是横向滚动")
    check(r.hudResources.props.flexDirection == "row" and r.hudResources.props.flexWrap ~= "wrap", "资源栏允许换行")
    for _, d in ipairs(Resources.list()) do
        if d.show then
            local st = assert(r.topStats[d.id], "缺topStats." .. d.id)
            local location = mode == "wanderer" and (d.id == "pop" or d.id == "food")
            singleRow(st, d.id == "gold" or location, not location)
        end
    end
    singleRow(r.privateStats, true, true)
    -- 同父Yoga位置可核对屏外资源；不拿离屏控件旧Render偏移做相邻比较。
    local right, centerY, count = -math.huge, 0.0, 0
    for _, w in ipairs(r.hudResources.children) do
        if w:IsVisible() then
            local b = w:GetLayout()
            check(assert(b.x) >= right - 2 * graphics:GetDPR() / UI.GetScale(), "相邻资源按钮重叠")
            if count > 0 then check(math.abs(assert(b.y) + assert(b.h) / 2 - centerY) < 2, "资源按钮上下排列") end
            right, centerY, count = b.x + assert(b.w), b.y + b.h / 2, count + 1
        end
    end
    check(count > 0, "HUD无可见资源")
end

local function state(mode)
    local r, person = refs(), assert(Context.getPerson(GS))
    local national = Context.controlledFactionId(GS)
    local public = Finance.current(GS, person.id)
    check(r.privateStats.panel:IsVisible() and r.privateStats.name:IsVisible(), "当前人物私金未Show")
    check(r.privateStats.name:GetText() == "私金", "私金未使用短名")
    textEquals(r.privateStats, cash(person.personal.gold), "本人实际私金")
    if mode == "ruler" or mode == "local" then
        check(public ~= nil and r.topStats.gold.panel:IsVisible() and r.topStats.gold.name:IsVisible(), "有公库但金额/短名隐藏")
        check(public.kind == (mode == "ruler" and "national" or "local"), "夹具没有使用预期实际账户")
        check(r.topStats.gold.name:GetText() == (mode == "ruler" and "国库" or "地方"), "公库短名不是国库/地方")
        textEquals(r.topStats.gold, cash(public.gold), "真实公共账户余额")
        check(cash(public.gold) ~= cash(person.personal.gold), "公私测试余额相同，无法识别串账")
        local tooltip = tostring(r.topStats.gold.panel.props.tooltip or "")
        check(tooltip:find(public.name, 1, true) ~= nil, "公库tooltip丢失完整account.name")
    else
        check(public == nil and not r.topStats.gold.panel:IsVisible(), "无公库仍显示国家占位/第二份私金")
    end
    for _, d in ipairs(Resources.list()) do
        if d.show and d.id ~= "gold" then
            local st = r.topStats[d.id]
            local visible = mode == "ruler" or (mode == "wanderer" and (d.id == "pop" or d.id == "food"))
            check(st.panel:IsVisible() == visible, "非全国资源显隐错误 " .. d.id)
            if mode == "ruler" then
                check(national ~= nil, "国君没有实际全国权")
                local f = GS.factions[assert(national)] --[[@as table]]
                textEquals(st, compact(d.id == "pop" and Economy.getFactionPopulation(GS, national) or (Resources.get(f, d.id) or 0)), "全国" .. d.id)
                colorEquals(st.value.props.fontColor, d.color, d.id)
            end
        end
    end
    if mode == "wanderer" then
        local p = GS.provinces[person.personal.provinceId]
        local f = p and GS.factions[p.occupiedBy or p.ownerId]
        check(r.topStats.pop.name:GetText() == "所在" and r.topStats.food.name:GetText() == "身份", "行旅地点/身份标签错误")
        check(shown(r.topStats.pop.name) and shown(r.topStats.food.name), "行旅地点/身份标签不可见")
        textEquals(r.topStats.pop, f and f.name or "无主之地", "行旅实际所在国")
        textEquals(r.topStats.food, "布衣", "行旅身份")
    end
end

local function bind(id)
    closePanels()
    check(Context.bind(GS, id), "不能绑定夹具人物 " .. tostring(id))
    check(Context.view(GS, fixture.fid), "不能恢复查看国")
    update()
    refs().hudResourceScroll.state.velocityX, refs().hudResourceScroll.state.velocityY = 0, 0
    refs().hudResourceScroll:SetScroll(0, 0)
end

local function captureStyles()
    for id, st in pairs(refs().topStats) do
        nationalStyles[id] = { image = st.icon.props.backgroundImage, color = clone(st.value.props.fontColor),
            name = st.name:GetText(), nameVisible = st.name:IsVisible(), visible = st.panel:IsVisible() }
    end
end

local function restoredStyles()
    for id, st in pairs(refs().topStats) do
        local baseline = nationalStyles[id]
        check(st.icon.props.backgroundImage == baseline.image, "行旅→国君图标未恢复 " .. id)
        check(st.name:GetText() == baseline.name and st.name:IsVisible() == baseline.nameVisible,
            "行旅→国君名称/显隐残留 " .. id)
        check(st.panel:IsVisible() == baseline.visible, "行旅→国君整格显隐残留 " .. id)
        colorEquals(st.value.props.fontColor, baseline.color, id)
    end
    state("ruler") -- 不仅检查样式：不能留下所在国/布衣/旧私金字符串。
end

local function setup()
    Time.pause(); GS.paused = true
    local ruler = assert(Context.getPerson(GS), "真实main缺当前人物")
    local f = assert(GS.factions[ruler.factionId])
    check(Context.controlledFactionId(GS) == f.id, "必须从真实main在位全国人物开局")
    fixture.ruler, fixture.fid = ruler, f.id
    fixture.view, fixture.allyView, fixture.publicId = GS.viewFactionId, GS.allyViewFactionId, GS.playerPublicAccountId
    fixture.rulerGold, fixture.nationalGold = ruler.personal.gold, f.gold
    fixture.resources = {}
    for _, d in ipairs(Resources.list()) do
        if d.show and d.id ~= "gold" and not d.computed then fixture.resources[d.id] = Resources.get(f, d.id) end
    end
    for _, c in ipairs(f.characters or {}) do
        if c.id ~= ruler.id and c.alive ~= false and not c.training_ and (c.age or 0) >= 18
            and not Context.isGovernor(GS, c) then
            local appointed = false
            for _, ap in pairs(GS.localFinanceState and GS.localFinanceState.appointments or {}) do
                if ap.actorId == c.id and ap.active ~= false then appointed = true end
            end
            if not appointed then fixture.commoner = c; break end
        end
    end
    check(fixture.commoner ~= nil, "缺成年无地方任命人物")
    fixture.personal = clone(fixture.commoner.personal)
    for _, p in pairs(GS.provinces) do
        if p.ownerId == f.id and not p.isOcean and not p.isWasteland
            and (not p.occupiedBy or p.occupiedBy == f.id) and not GS.battles[p.id] then
            fixture.pid = p.id; break
        end
    end
    check(fixture.pid ~= nil, "缺真实可任命辖区")
    for _, other in pairs(GS.factions) do
        local c = Context.actualGovernor(GS, other.id)
        if c and other.id ~= f.id
            and compact(Economy.getFactionPopulation(GS, other.id)) ~= compact(Economy.getFactionPopulation(GS, f.id)) then
            fixture.other = c; fixture.otherGold = other.gold; break
        end
    end
    check(fixture.other ~= nil, "缺不同人口的第二全国人物，不能证明跨国缓存")
    fixture.wanderers = GS.wanderers
    local id = 900000101
    while Context.find(GS, id) do id = id + 1 end
    fixture.wanderer = { id = id, name = "资源行旅夹具", age = 28, gender = "男", alive = true,
        isWanderer = true, personal = { gold = 18.25, provinceId = fixture.pid, history = {} } }
    local list = {}
    for _, c in ipairs(GS.wanderers or {}) do list[#list + 1] = c end
    list[#list + 1] = fixture.wanderer
    GS.wanderers = list
    -- 明确隔离fixture，不调用credit/transfer或任何存档；保留原值并在restore中恢复。
    f.gold, ruler.personal.gold, fixture.commoner.personal.gold = 12345.67, 7.25, 23.5
    GS.factions[fixture.other.factionId].gold = 87654.32
    check(Finance.select(GS, ruler.id, "national:" .. tostring(f.id)), "国君选回实际国库失败")
    oldResourceCallback = assert(refs().topStats.food.panel.props.onClick)
    oldPublicCallback = assert(refs().topStats.gold.panel.props.onClick)
    closePanels(); update()
    -- 原经济明细首次查询会lazy建立郡县分组；预热同一路径，不删除commanderyState快照检查。
    local beforeWarmup = money()
    ---@type {refreshEconomyPanel: fun(gameState: table)}
    local economyUI = GameUI --[[@as {refreshEconomyPanel: fun(gameState: table)}]] -- 既有install接口。
    economyUI.refreshEconomyPanel(GS)
    equal(money(), beforeWarmup, "原经济面板预热不得写钱")
    noPanels()
    print("[ResourceHUDProbe] 原经济明细已预热；后续点击仍完整比较commanderyState")
    print("[ResourceHUDProbe] 真实main已暂停；独立进程内存钱袋fixture，不写任何玩家存档")
end

local function localFixture()
    bind(fixture.ruler.id)
    if not fixture.localStarted then
        fixture.financeBefore, fixture.buildingsBefore = clone(GS.localFinanceState), clone(GS.buildingState)
        fixture.localStarted = true
        local treasury, private = GS.factions[fixture.fid].gold, fixture.commoner.personal.gold
        check(Finance.appoint(GS, fixture.ruler.id, fixture.commoner.id, fixture.pid), "Finance.appoint真实地方任命失败")
        check(GS.factions[fixture.fid].gold == treasury and fixture.commoner.personal.gold == private,
            "零拨款任命移动公私资产")
        fixture.accountId = string.format("local:%.0f:%.0f", fixture.fid, fixture.pid)
        local account = assert(Finance.resolve(GS, fixture.accountId))
        fixture.localGold = account.gold
        account.gold = 4321.25 -- 仅本独立测试进程的显示夹具，非拨款，不存档；恢复financeBefore。
    end
    bind(fixture.commoner.id)
    check(Finance.select(GS, fixture.commoner.id, fixture.accountId), "地方人物不能选择真实授权账户")
    update()
end

local function staleCallbacks()
    update(); noPanels()
    check(not HUD.canOpen(GS, "economy"), "撤权后仍有国家经济入口权限")
    if Context.getPerson(GS).isWanderer then
        check(refs().topStats.food.panel:IsVisible()
            and refs().topStats.food.name:GetText() == "身份"
            and refs().topStats.food.value:GetText() == "布衣", "行旅复用格仍在展示国家资源")
    else
        check(not refs().topStats.food.panel:IsVisible(), "撤权后仍显示国家资源")
    end
    local before = snapshot()
    assert(oldResourceCallback)(refs().topStats.food.panel, nil)
    check(not GameUI.openNavigation("economy"), "原权限入口没有重验")
    noPanels()
    equal(snapshot(), before, "旧隐藏国家callback不得写存档")
    if not HUD.canOpen(GS, "localFinance") then
        local beforePublic = snapshot()
        assert(oldPublicCallback)(refs().topStats.gold.panel, nil)
        noPanels()
        equal(snapshot(), beforePublic, "旧隐藏公库callback不得写存档")
    end
end

local function populationSwitch()
    local r, a, b = refs(), fixture.fid, fixture.other.factionId
    local expectedA, expectedB = compact(Economy.getFactionPopulation(GS, a)), compact(Economy.getFactionPopulation(GS, b))
    check(expectedA ~= expectedB, "人口夹具无法分辨A/B")
    textEquals(r.topStats.pop, expectedA, "人口缓存A")
    -- 保持A缓存刚刷新，不能靠等待>1秒正常过期侥幸通过；不改缓存value、不伪造人口查询。
    r.popCacheT_ = os.clock()
    check(Context.bind(GS, fixture.other.id), "切全国B失败")
    update()
    check(Context.controlledFactionId(GS) == b, "B并非实际全国身份")
    textEquals(r.topStats.pop, expectedB, "国君A→B不得串人口缓存")
    textEquals(r.topStats.gold, cash(GS.factions[b].gold), "国君A→B不得串国库")
    r.popCacheT_ = os.clock()
    check(Context.bind(GS, fixture.ruler.id), "切回全国A失败")
    update()
    textEquals(r.topStats.pop, expectedA, "国君B→A不得串人口缓存")
end

local function setCash(public, private)
    GS.factions[fixture.fid].gold, fixture.ruler.personal.gold = public, private
    update()
end

local function expectCash(public, private)
    textEquals(refs().topStats.gold, public, "公库边界值")
    textEquals(refs().privateStats, private, "私金边界值")
    geometry("ruler")
end

local function prepareDrag()
    closePanels(); noPanels()
    local s, v = refs().hudResourceScroll, box(refs().hudResourceScroll)
    local contentW = s:GetContentSize()
    if contentW <= v.w + 24 then
        -- 宽画布可能所有格子都可见；仅缩窄本实例视口制造滚动，不改UI getter/graphics或生产文件。
        fixture.scrollStyle = { width = s.props.width or "auto", flexGrow = s.props.flexGrow or 0,
            flexBasis = s.props.flexBasis or "auto", flexShrink = s.props.flexShrink or 0 }
        fixture.forcedScroll = true
        s:SetStyle({ width = 168 * graphics:GetDPR() / UI.GetScale(), flexGrow = 0, flexBasis = "auto", flexShrink = 0 })
        print("[ResourceHUDProbe] 本实例临时168CSS视口滚动夹具；不冒称设备转屏")
    end
    s.state.velocityX, s.state.velocityY = 0, 0
    s:SetScroll(0, 0)
end

local function beginDrag()
    local s, v, scale = refs().hudResourceScroll, box(refs().hudResourceScroll), UI.GetScale()
    local contentW = s:GetContentSize()
    check(contentW > v.w + 24, "横向滚动夹具没有溢出")
    ---@type Button?
    local pressed = nil
    for _, w in ipairs(refs().hudResources.children) do
        if w:IsVisible() then
            local b = box(w)
            if b.x >= v.x and b.x + b.w <= v.x + v.w
                and b.x + b.w / 2 > v.x + 28 * graphics:GetDPR() / scale then pressed = w --[[@as Button]] end
        end
    end
    check(pressed ~= nil, "找不到真实可见按钮起手横拖")
    local b = touchArea(assert(pressed))
    local x, y = (b.x + b.w / 2) * scale, (b.y + b.h / 2) * scale
    local before = s:GetScroll()
    drag = { x = x, startX = x, y = y, before = before,
        distance = math.min(96 * graphics:GetDPR(), (x - (v.x + 4) * scale) * 0.8) }
    check(drag.distance >= 24 * graphics:GetDPR(), "横拖距离不足手势阈值")
    update()
    local data = snapshot()
    UI.HandleTouchBegin(92, x, y, 1)
    noPanels(); equal(snapshot(), data, "横拖按下不改存档")
end

local function moveDrag(portion)
    drag.x = drag.startX - drag.distance * portion
    local before = snapshot()
    UI.HandleTouchMove(92, drag.x, drag.y, 1)
    noPanels(); equal(snapshot(), before, "横拖move不改存档")
end

local function scaleGeometry()
    noPanels()
    local actual = originalScale()
    UI.GetScale = function() return actual * 0.8 end
    scaleMock = true
    local before = money()
    HUD.layout(GameUI.refs)
    HUD.fitResourceValues(GameUI.refs)
    UI.Layout()
    geometry("ruler") -- 每个实际name/value均按新字号测完整宽度，不断言固定72/108上限。
    equal(money(), before, "scale几何模拟不得写钱")
    restoreScale()
    print("[ResourceHUDProbe] 可恢复GetScale几何模拟通过；未改graphics/DPR，不冒称真机转屏")
end

local function restore()
    restoreScale()
    if not fixture.ruler then return end
    closePanels()
    if fixture.forcedScroll then
        refs().hudResourceScroll:SetStyle(fixture.scrollStyle)
        fixture.forcedScroll = false
    end
    GS.wanderers = fixture.wanderers
    if fixture.localStarted then GS.localFinanceState, GS.buildingState = fixture.financeBefore, fixture.buildingsBefore end
    local f = GS.factions[fixture.fid]
    f.gold, fixture.ruler.personal.gold, fixture.commoner.personal = fixture.nationalGold, fixture.rulerGold, fixture.personal
    GS.factions[fixture.other.factionId].gold = fixture.otherGold
    for id, value in pairs(fixture.resources) do Resources.set(f, id, value) end
    check(Context.bind(GS, fixture.ruler.id), "恢复原主角失败")
    GS.viewFactionId, GS.allyViewFactionId, GS.playerPublicAccountId = fixture.view, fixture.allyView, fixture.publicId
    refs().popCacheT_ = nil
    update()
    refs().hudResourceScroll.state.velocityX, refs().hudResourceScroll.state.velocityY = 0, 0
    refs().hudResourceScroll:SetScroll(0, 0)
    fixture.ruler = nil
end

local function runStep()
    local r = refs()
    if step == 1 then
        setup()
        if shot == "commoner" then bind(fixture.commoner.id)
        elseif shot == "wanderer" then bind(fixture.wanderer.id)
        elseif shot == "local" then localFixture() end
    elseif step == 2 then
        state(shot or "ruler"); geometry(shot or "ruler")
        if shot then shotHolding, shotStartFrame = true, frames; return end
        captureStyles(); reveal(r.topStats.gold.panel)
    elseif step == 3 then clickSnapshot(r.topStats.gold.panel, "localFinancePanel")
    elseif step == 4 then closePanels(); update(); reveal(r.privateStats.panel)
    elseif step == 5 then clickSnapshot(r.privateStats.panel, "selfPanel")
    elseif step == 6 then closePanels(); update(); reveal(r.topStats.food.panel)
    elseif step == 7 then clickSnapshot(r.topStats.food.panel, "economyPanel")
    elseif step == 8 then bind(fixture.commoner.id)
    elseif step == 9 then state("commoner"); geometry("commoner"); staleCallbacks(); reveal(r.privateStats.panel)
    elseif step == 10 then clickSnapshot(r.privateStats.panel, "selfPanel")
    elseif step == 11 then bind(fixture.wanderer.id)
    elseif step == 12 then state("wanderer"); geometry("wanderer"); staleCallbacks(); reveal(r.privateStats.panel)
    elseif step == 13 then clickSnapshot(r.privateStats.panel, "selfPanel")
    elseif step == 14 then bind(fixture.ruler.id)
    elseif step == 15 then restoredStyles(); geometry("ruler"); populationSwitch()
    elseif step == 16 then localFixture()
    elseif step == 17 then state("local"); geometry("local"); staleCallbacks(); reveal(r.topStats.gold.panel)
    elseif step == 18 then clickSnapshot(r.topStats.gold.panel, "localFinancePanel")
    elseif step == 19 then closePanels(); update(); reveal(r.privateStats.panel)
    elseif step == 20 then clickSnapshot(r.privateStats.panel, "selfPanel")
    elseif step == 21 then
        bind(fixture.ruler.id)
        check(Finance.select(GS, fixture.ruler.id, "national:" .. tostring(fixture.fid)), "选回真实国库失败")
        update()
    elseif step == 22 then setCash(0, 0)
    elseif step == 23 then expectCash("0", "0"); setCash(0.25, 4.1)
    elseif step == 24 then expectCash("0.25", "4.1"); setCash(9999.99, 9999.99)
    elseif step == 25 then expectCash("9999.99", "9999.99"); setCash(10000, 10000)
    elseif step == 26 then
        expectCash("1.0万", "1.0万")
        setCash(999999999999, 888888888888)
        local f = GS.factions[fixture.fid]
        for _, d in ipairs(Resources.list()) do
            if d.show and d.id ~= "gold" and not d.computed then Resources.set(f, d.id, 999999999999) end
        end
        update()
    elseif step == 27 then
        expectCash("10000.0亿", "8888.9亿")
        state("ruler"); prepareDrag()
    elseif step == 28 then beginDrag()
    elseif step == 29 then moveDrag(0.5)
    elseif step == 30 then
        moveDrag(1)
        local x = r.hudResourceScroll:GetScroll()
        check(x > drag.before + 1 and x > 0, "真实TouchMove没有横向滚动")
    elseif step == 31 then
        local before = snapshot()
        UI.HandleTouchEnd(92, drag.x, drag.y)
        noPanels(); equal(snapshot(), before, "从按钮横拖抬起误点/改存档")
    elseif step == 32 then
        noPanels()
        if fixture.forcedScroll then r.hudResourceScroll:SetStyle(fixture.scrollStyle); fixture.forcedScroll = false end
        r.hudResourceScroll.state.velocityX, r.hudResourceScroll.state.velocityY = 0, 0
        r.hudResourceScroll:SetScroll(0, 0)
    elseif step == 33 then geometry("ruler"); scaleGeometry()
    elseif step == 34 then geometry("ruler"); noPanels(); restore()
    elseif step == 35 then
        check(Context.controlledFactionId(GS) == fixture.fid, "恢复后未回到原全国身份")
        geometry("ruler")
        finished = true
        print(string.format("[ResourceHUDProbe] ALL PASS checks=%d steps=%d frames=%d；契约/单行/48CSS/透明无边框/四身份/实际公私余额/行旅单私金/恢复/人口跨国/金额边界/原详情/旧回调拒绝/按钮横拖/存档隔离", checks, step, frames))
        print("[ResourceHUDProbe] 内存fixture已恢复；不engineExit、不写存档；未证明真机手指/图形/性能通过")
    end
end

local function advance(eventData)
    frames = frames + 1
    local dt = eventData:GetFloat("TimeStep")
    elapsed, sinceStep = elapsed + dt, sinceStep + dt
    if frames - lastStepFrame < 12 or sinceStep < 0.2 then return end
    if frames % 12 ~= 0 then return end
    local current = box(refs().hudResourceScroll)
    stableSamples = sameBox(previousBox, current) and stableSamples + 1 or 0
    previousBox = current
    if stableSamples < 1 then return end
    if shotHolding then
        if frames - shotStartFrame >= 168 then
            state(shot); geometry(shot); noPanels()
            finished = true
            print(string.format("[ResourceHUDShot] READY %s frame=%d held=%d；ALL PASS checks=%d；不engineExit，保持截图", shot, frames, frames - shotStartFrame, checks))
        end
        return
    end
    step, lastStepFrame, sinceStep, stableSamples = step + 1, frames, 0.0, 0
    print(string.format("[ResourceHUDProbe] STEP %d frame=%d", step, frames))
    runStep()
end

---@param _eventType string
---@param eventData UpdateEventData
function HandleResourceHUDProbe(_eventType, eventData)
    if finished or failed then return end
    failed = true
    advance(eventData) -- 任何异常保持failed=true，直接传播，不执行后续、不输出伪ALL PASS。
    failed = false
end

function Start()
    failed = true
    check(shotMode == "1", "必须SHOT_MODE=1调用真实main")
    check(not shotLoad and not shotEditor and not shotSelect, "不能叠加读档/编辑器/选国入口")
    check(shot == nil or shot == "ruler" or shot == "commoner" or shot == "wanderer" or shot == "local",
        "非法RESOURCE_HUD_SHOT")
    gameStart()
    Time.pause(); GS.paused = true
    SubscribeToEvent("Update", "HandleResourceHUDProbe")
    failed = false
    print("[ResourceHUDProbe] 新源码真实main已运行；shot=" .. tostring(shot) .. "；命中布局*scale，首错锁步")
end

function Stop()
    UI.HandleTouchCancel(91); UI.HandleTouchCancel(92)
    restore()
    if gameStop then gameStop() end
end
