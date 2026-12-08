-- 侠客5C真实UI专项。沿用BuildingScreenshot / BattleProvincePanel入口脚手架。
-- 普通验证：SHOT_MODE=1，结果明确输出ALL PASS / FAIL后退出。
-- 截图：SHOT_MODE=1 RAID_UI_SHOT=1 RAID_UI_VIEW=confirm|report（默认report）。
-- 由外层run-lua-validate指定800x450或1000x600及截图路径；本脚本不写图像/存档。
-- 截图仍先跑全部断言，再定位真实ScrollView，输出READY并等待外层结束。
-- 本轮参考沿用主线程查证：FreeCol 1690a5f SimpleCombatModel（GPL-2.0-or-later，
-- 只借独立胜率/随机方法）；CK3公开攻略的收益/守军反制/冷却；AoH3公式未核实。
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local Time = require("core.TimeSystem")
local Wanderers = require("systems.WandererSystem")
local Raid = require("systems.WandererRaid")
local Host = require("systems.WandererHost")
local Trade = require("systems.WandererTrade")
local Service = require("systems.WandererService")
local Panel = require("ui.panels.WandererPanel")
local GameUI = require("ui.GameUI")
local UI = require("urhox-libs/UI")
require("main")
local gameStart = Start

local shot = os.getenv("RAID_UI_SHOT") == "1"
local shotView = os.getenv("RAID_UI_VIEW") or "report"
local pass, fail, frames = 0, 0, 0
local tested, ready, finished = false, false, false
local testedFrame = 0
---@type table
local fixture = {}

---@param name string
---@param condition boolean|nil
---@param detail string|nil
local function check(name, condition, detail)
    local ok = condition == true
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[RaidUI] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" | " .. detail) or ""))
end

---@param a number
---@param b number
---@return boolean
local function near(a, b)
    return math.abs(a - b) < 0.000001
end

---@param value table
---@return table
local function copyTable(value)
    local out = {}
    for key, item in pairs(value) do
        out[key] = type(item) == "table" and copyTable(item) or item
    end
    return out
end

---@return WandererPanelWidgets
local function widgets()
    local w = GameUI.refs.wandererWidgets --[[@as WandererPanelWidgets?]]
    assert(w, "入口未创建wandererWidgets")
    return w
end

---@param id string
---@return Button
local function button(id)
    local result = widgets().panel:FindById(id) --[[@as Button?]]
    assert(result and result._className == "Button", "真实按钮不存在：" .. id)
    return result
end

---@param id string
---@return string
local function text(id)
    local result = widgets().panel:FindById(id) --[[@as Label?]]
    assert(result and result._className == "Label", "真实文本不存在：" .. id)
    return result:GetText() or ""
end

---@param node Widget
---@return string
local function allText(node)
    local parts = {}
    if node._className == "Label" then
        local item = node --[[@as Label]]
        parts[#parts + 1] = item:GetText() or ""
    end
    for _, child in ipairs(node:GetChildren()) do parts[#parts + 1] = allText(child) end
    return table.concat(parts, "\n")
end

---@param node Widget
---@return Button|nil
local function closeButton(node)
    if node._className == "Button" then
        local result = node --[[@as Button]]
        if result.props.text == "关闭" then return result end
    end
    for _, child in ipairs(node:GetChildren()) do
        local result = closeButton(child)
        if result then return result end
    end
    return nil
end

local function refresh()
    Panel.refreshWidget(widgets(), GS, true)
    GameUI.update(GS, Time)
    UI.Layout()
    widgets().scroll:UpdateContentSize()
end

---@param c table
---@param p table
---@param f table
---@return table
local function ledger(c, p, f)
    return {
        gold = c.personal.gold, food = Trade.holding(c, "food"), men = Host.totalOf(c),
        host = c.personal.host.light_inf, morale = c.personal.hostMorale, prestige = c.prestige,
        publicGold = f.gold, publicFood = f.food, garrison = p.garrison,
        wanted = Raid.isWanted(f, c.id), day = c.personal.raidLastDay,
        provinceDay = p.raidLastDay, report = c.personal.raidLastReport,
        order = p.stability, mood = p.mood,
    }
end

---@param c table
---@param p table
---@param f table
---@param before table
---@return boolean
local function unchanged(c, p, f, before)
    local after = ledger(c, p, f)
    for key, value in pairs(after) do if value ~= before[key] then return false end end
    for key, value in pairs(before) do if value ~= after[key] then return false end end
    return true
end

---@param node Widget|nil
---@param x number
---@param y number
---@return boolean
local function hit(node, x, y)
    if not node or not node:IsVisible() then return false end
    local rect = node:GetAbsoluteLayout()
    return x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h
end

--- 框外测试须排除已有顶栏/导航/省份面板，不把它们的合法拦截误判为侠客遮罩。
---@param x number
---@param y number
---@return boolean
local function existingHUDHit(x, y)
    return hit(GameUI.refs.topBar, x, y) or hit(GameUI.refs.navigation, x, y)
        or hit(GameUI.refs.provincePanel, x, y) or hit(GameUI.refs.warBar, x, y)
end

local function geometryChecks()
    local w = widgets()
    UI.Layout()
    local box, root = w.box:GetAbsoluteLayout(), UI.GetRoot()
    assert(root and root:FindById("wandererPanel") == w.panel, "侠客面板不是实际UITree子节点")
    check("入口create的真实UITree挂树", root:FindById("wandererPanel") == w.panel
        and w.panel.parent == GameUI.refs.rootPanel and GameUI.refs.rootPanel.parent ~= nil)
    check("真实框有尺寸且未扩UI根", box.w > 0 and box.h > 0
        and box.x >= -1 and box.y >= -1 and box.x + box.w <= UI.GetWidth() + 1
        and box.y + box.h <= UI.GetHeight() + 1,
        string.format("box=(%.1f,%.1f %.1fx%.1f) viewport=%.1fx%.1f", box.x, box.y,
            box.w, box.h, UI.GetWidth(), UI.GetHeight()))
    local cx, cy = box.x + box.w / 2, box.y + box.h / 2
    assert(not existingHUDHit(cx, cy), "框中心被既有HUD覆盖，不能用于关闭后地图命中断言")
    check("框中心屏蔽地图", GameUI.isPointOverPanel(cx, cy))
    GameUI.hideWandererPanel()
    check("关闭后同一框中心不屏蔽地图", not GameUI.isPointOverPanel(cx, cy))
    local outside = { x = -1, y = -1 }
    for y = 12, math.floor(UI.GetHeight()) - 12, 12 do
        for x = 12, math.floor(UI.GetWidth()) - 12, 12 do
            local inBox = x >= box.x and x <= box.x + box.w and y >= box.y and y <= box.y + box.h
            if not inBox and not existingHUDHit(x, y) and not GameUI.isPointOverPanel(x, y) then
                outside.x, outside.y = x, y
                break
            end
        end
        if outside.x >= 0 then break end
    end
    assert(outside.x >= 0, "没有排除已有HUD后的框外真实地图测试点")
    GameUI.showWandererPanel()
    UI.Layout()
    check("全屏遮罩不吞框外地图", not GameUI.isPointOverPanel(outside.x, outside.y),
        string.format("map=(%d,%d)，已排除topbar/navigation/province/warBar", outside.x, outside.y))
end

--- 只选本局有主陆省，不造假国家、不假设f.id恰好等于任意循环数字。
local function chooseFixture()
    local ids = {}
    for id in pairs(GS.provinces) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do
        local p = GS.provinces[id]
        local fid = p.occupiedBy or p.ownerId
        local f = fid and GS.factions[fid]
        if p.id == id and not p.isOcean and not p.isWasteland and f and f.id == fid
            and f.alive ~= false and not GS.battles[id] and not p.raidLastDay
            and (p.baseGold or 0) > 0 and (p.baseFood or 0) > 0
            and (f.gold or 0) > 0 and (f.food or 0) > 0 and Service.vacanciesOf(GS, fid) > 0 then
            for _, nid in ipairs(p.neighbors or {}) do
                local np = GS.provinces[nid]
                local nfid = np and (np.occupiedBy or np.ownerId)
                local nf = nfid and GS.factions[nfid]
                if np and np.id == nid and not np.isOcean and not np.isWasteland
                    and nf and nf.id == nfid and nf.alive ~= false and not GS.battles[nid]
                    and not np.raidLastDay then
                    fixture.pid, fixture.fid, fixture.otherPid = id, fid, nid
                    fixture.p, fixture.f, fixture.originalGarrison = p, f, p.garrison
                    return
                end
            end
        end
    end
    error("真实新局缺有效有主陆省/相邻省/可靠f.id及空职fixture")
end

local function run()
    assert(not shot or shotView == "confirm" or shotView == "report", "RAID_UI_VIEW仅支持confirm|report")
    Time.pause()
    chooseFixture()
    local p, f = fixture.p, fixture.f
    local c = Wanderers.create(GS, { name = "劫掠专项侠客", provinceId = p.id, gold = 400.25 })
    fixture.c = c
    c.personal.host, c.personal.hostMorale, c.prestige = { light_inf = 0.63 }, 80, 20
    assert(Context.bind(GS, c.id), "无法绑定本局真实侠客")
    assert(Context.getPerson(GS) == c and Wanderers.get(GS, c.id) == c, "侠客身份不在真实GS")
    GameUI.hideProvincePanel()
    local w = widgets()
    check("入口默认Hide且无待确认", not w.panel:IsVisible() and w.raidConfirm == nil)
    Panel.show(GameUI.refs)
    refresh()
    check("Panel.show与GameUI入口共用真实控件", w.panel:IsVisible() and GameUI.refs.gameState == GS)
    check("0.63团真实显示63人", Host.totalOf(c) == 63
        and allText(w.body):find("0.63 团 · 63 人", 1, true) ~= nil)
    check("残兵标题不被截为0团/0人", allText(w.body):find("部曲：63 /", 1, true) ~= nil)
    geometryChecks()

    -- 第一次点击只生成确认；取消和原确认按钮的重复点击均不能落账。
    local before = ledger(c, p, f)
    button("wandererRaidBtn"):OnClick(nil)
    check("首次点击仅进入确认不落账", w.raidConfirm ~= nil and unchanged(c, p, f, before))
    local cancelledConfirm = button("wandererRaidConfirm")
    button("wandererRaidCancel"):OnClick(nil)
    check("取消清确认并还原主按钮", w.raidConfirm == nil
        and w.panel:FindById("wandererRaidConfirm") == nil and w.panel:FindById("wandererRaidBtn") ~= nil
        and unchanged(c, p, f, before))
    cancelledConfirm:OnClick(nil)
    check("取消后旧确认重复点击不落账", unchanged(c, p, f, before) and w.raidConfirm == nil)

    button("wandererRaidBtn"):OnClick(nil)
    local closedConfirm = button("wandererRaidConfirm")
    local close = assert(closeButton(w.box), "真实关闭按钮不存在")
    close:OnClick(nil)
    check("真实关闭按钮Hide并清确认", not w.panel:IsVisible() and w.raidConfirm == nil)
    closedConfirm:OnClick(nil)
    check("关闭后旧确认不能劫掠", unchanged(c, p, f, before))
    GameUI.showWandererPanel()
    check("重新打开不复用旧确认", w.panel:IsVisible() and w.raidConfirm == nil
        and w.panel:FindById("wandererRaidConfirm") == nil)

    -- 不刷新先点击旧按钮：回调必须读当前人物/所在地，而不是旧闭包。
    local oldRaid = button("wandererRaidBtn")
    c.personal.provinceId = fixture.otherPid
    oldRaid:OnClick(nil)
    check("目标变化拒旧发动按钮", w.raidConfirm == nil and unchanged(c, p, f, before)
        and w.feedback:GetText():find("所在地已变化", 1, true) ~= nil)
    c.personal.provinceId = p.id
    refresh()
    button("wandererRaidBtn"):OnClick(nil)
    local movedConfirm = button("wandererRaidConfirm")
    c.personal.provinceId = fixture.otherPid
    movedConfirm:OnClick(nil)
    check("目标变化拒旧确认按钮", w.raidConfirm == nil and unchanged(c, p, f, before))
    c.personal.provinceId = p.id
    refresh()

    local other = Wanderers.create(GS, { name = "换人专项侠客", provinceId = p.id, gold = 100 })
    other.personal.host, other.personal.hostMorale, other.prestige = { light_inf = 0.63 }, 80, 100
    oldRaid = button("wandererRaidBtn")
    assert(Context.bind(GS, other.id))
    oldRaid:OnClick(nil)
    check("人物变化拒旧发动按钮", w.raidConfirm == nil and unchanged(c, p, f, before)
        and other.personal.raidLastReport == nil)
    assert(Context.bind(GS, c.id))
    refresh()
    button("wandererRaidBtn"):OnClick(nil)
    local personConfirm = button("wandererRaidConfirm")
    assert(Context.bind(GS, other.id))
    personConfirm:OnClick(nil)
    check("人物变化拒旧确认按钮", w.raidConfirm == nil and unchanged(c, p, f, before)
        and other.personal.raidLastReport == nil)
    assert(Context.bind(GS, c.id))
    refresh()

    -- 相同ID但不同对象的恢复态fixture：不调用存档/读档，模拟旧ticket跨对象失效。
    button("wandererRaidBtn"):OnClick(nil)
    local sameIdConfirm = button("wandererRaidConfirm")
    local index = 0
    for i, value in ipairs(GS.wanderers) do if value == c then index = i; break end end
    assert(index > 0)
    local replacement = copyTable(c)
    GS.wanderers[index] = replacement
    assert(Context.bind(GS, replacement.id))
    sameIdConfirm:OnClick(nil)
    check("相同ID换对象仍拒旧确认", w.raidConfirm == nil
        and replacement.personal.raidLastReport == nil and unchanged(c, p, f, before))
    GS.wanderers[index] = c
    assert(Context.bind(GS, c.id))
    refresh()

    -- 活计使用真实接活和取消Button，disabled路径不绕过Button:OnClick。
    button("wandererJob_escort"):OnClick(nil)
    check("真实接活后劫掠禁用且有原因", c.personal.wanderJob ~= nil
        and button("wandererRaidBtn"):IsDisabled()
        and text("wandererRaidReason"):find("营生", 1, true) ~= nil)
    button("wandererRaidBtn"):OnClick(nil)
    check("禁用活计按钮点击无确认无落账", w.raidConfirm == nil and unchanged(c, p, f, before))
    button("wandererJobCancel"):OnClick(nil)
    check("真实取消活计恢复劫掠资格", c.personal.wanderJob == nil
        and not button("wandererRaidBtn"):IsDisabled())

    button("wandererRaidBtn"):OnClick(nil)
    local travelConfirm = button("wandererRaidConfirm")
    button("wandererNb_" .. tostring(fixture.otherPid)):OnClick(nil)
    check("真实旅途清确认并移除劫掠控件", c.personal.travel ~= nil and w.raidConfirm == nil
        and w.panel:FindById("wandererRaidBtn") == nil and w.panel:FindById("wandererRaidConfirm") == nil
        and not Raid.preview(GS, c).canRaid and Raid.preview(GS, c).reason:find("旅途中", 1, true) ~= nil)
    travelConfirm:OnClick(nil)
    check("旅途中旧确认点击无落账", unchanged(c, p, f, before) and w.raidConfirm == nil)
    button("wandererCancelBtn"):OnClick(nil)
    check("真实中止旅途恢复主按钮", c.personal.travel == nil and not button("wandererRaidBtn"):IsDisabled())

    -- 按正规战斗真实字段：p.garrison=0但battle.def.size仍是173；暂停不推进战斗。
    p.garrison = 0
    GS.battles[p.id] = { att = { factionId = f.id, size = 300, initialSize = 300, morale = 90 },
        def = { factionId = f.id, size = 173, initialSize = 173, morale = 80 }, progress = 0, accHours = 0 }
    refresh()
    check("交战守军显示真实173而非p.garrison零", Raid.garrisonOf(GS, p) == 173
        and text("wandererRaidGarrison"):find("驻军 173 人（交战中）", 1, true) ~= nil)
    check("交战禁劫掠且明确不能复用守军", button("wandererRaidBtn"):IsDisabled()
        and text("wandererRaidReason"):find("正规交战", 1, true) ~= nil)
    before = ledger(c, p, f)
    button("wandererRaidBtn"):OnClick(nil)
    check("交战禁用按钮无落账", unchanged(c, p, f, before) and GS.battles[p.id].def.size == 173)
    local firstLabel = w.panel:FindById("wandererRaidGarrison")
    GS.battles[p.id].def.size = 91
    Panel.refreshWidget(w, GS, true)
    check("驻军战损refreshWidget(true)重建真实91人", firstLabel ~= w.panel:FindById("wandererRaidGarrison")
        and text("wandererRaidGarrison"):find("驻军 91 人（交战中）", 1, true) ~= nil)
    GS.battles[p.id] = nil
    p.garrison = 212
    refresh()
    check("战斗结束刷新回驻军212且按钮可用", not button("wandererRaidBtn"):IsDisabled()
        and text("wandererRaidGarrison"):find("驻军 212 人 ·", 1, true) ~= nil)
    p.garrison = 137
    w.lastRefresh = -1
    Panel.refreshWidget(w, GS, false)
    check("无force签名也跟踪驻军137人", text("wandererRaidGarrison"):find("驻军 137 人 ·", 1, true) ~= nil)

    -- 先确认，再将同一真实省驻军临时清零，确定性胜利但不替换Raid.roll/结算/按钮。
    button("wandererRaidBtn"):OnClick(nil)
    local actualConfirm = button("wandererRaidConfirm")
    p.garrison = 0
    before = ledger(c, p, f)
    local estimate = Raid.preview(GS, c)
    assert(estimate.canRaid and estimate.chance == 1 and estimate.gold > 0 and estimate.food > 0,
        "真实空驻军fixture无法实际抢到钱粮")
    actualConfirm:OnClick(nil)
    local report = c.personal.raidLastReport
    assert(report, "第二次真实确认未产生战报")
    fixture.report = report
    check("两次真实按钮确认只结算一次", w.raidConfirm == nil and report.won == true
        and report.provinceId == p.id and report.factionId == f.id and report.defBefore == 0)
    check("私财增加来自真实国库扣账", near(c.personal.gold, before.gold + report.gold)
        and near(f.gold, before.publicGold - report.gold) and near(report.gold, estimate.gold))
    check("粮食进入真实行囊且国家库存同额减少", Trade.holding(c, "food") == before.food + report.food
        and f.food == before.publicFood - report.food and report.food == estimate.food)
    check("空驻军实结算无虚假双方伤亡", p.garrison == 0 and report.attLoss == 0 and report.defLoss == 0
        and Host.totalOf(c) == 63 and near(c.personal.host.light_inf, 0.63))
    check("真实通缉及个人/省冷却落账", Raid.isWanted(f, c.id)
        and c.personal.raidLastDay == Raid.nowDay() and p.raidLastDay == Raid.nowDay())
    check("最近战报对应实际结果", text("wandererRaidReport") == string.format(
        "上次得手：部曲损失%d人／守军损失%d人；所得%.1f金、%d粮；盘缠损失%.1f金。",
        report.attLoss, report.defLoss, report.gold, report.food, report.goldLost))
    print(string.format("[RaidUI] LEDGER char=%s pid=%s fid=%s 私财%.2f->%.2f 国库%.2f->%.2f"
        .. " 行囊粮%d->%d 国粮%d->%d 守军%d->%d 通缉%s->%s",
        tostring(c.id), tostring(p.id), tostring(f.id), before.gold, c.personal.gold,
        before.publicGold, f.gold, before.food, Trade.holding(c, "food"), before.publicFood,
        f.food, before.garrison, p.garrison, tostring(before.wanted), tostring(Raid.isWanted(f, c.id))))
    before = ledger(c, p, f)
    actualConfirm:OnClick(nil)
    check("已消费确认重复点击不重复扣账", unchanged(c, p, f, before))
    check("冷却后的主按钮确实disabled", button("wandererRaidBtn"):IsDisabled())
    button("wandererRaidBtn"):OnClick(nil)
    check("冷却禁用按钮无二次ticket/结算", w.raidConfirm == nil and unchanged(c, p, f, before))
    check("通缉提示与禁投靠说明可见", text("wandererRaidWanted"):find(f.name, 1, true) ~= nil
        and text("wandererRaidWanted"):find("不能普通投靠", 1, true) ~= nil
        and w.panel:FindById("wandererJoin_" .. tostring(f.id)) == nil)
    local joinOk, joinReason = Service.join(GS, c, f.id)
    check("真实Service拒通缉者普通投靠不洗白", not joinOk and joinReason:find("通缉", 1, true) ~= nil
        and Context.getPerson(GS) == c and Wanderers.get(GS, c.id) == c and unchanged(c, p, f, before))

    -- 另一真实侠客合法入仕：站未被劫掠的相邻省，避免把本省90天冷却当UI失败。
    -- 身份真的退出侠客，refresh必须移除原劫掠按钮。
    other.personal.provinceId = fixture.otherPid
    assert(Context.bind(GS, other.id))
    refresh()
    button("wandererRaidBtn"):OnClick(nil)
    local leavingConfirm = button("wandererRaidConfirm")
    local left, why = Service.join(GS, other, f.id)
    assert(left, "普通入仕fixture失败：" .. tostring(why))
    refresh()
    check("真实入仕退出侠客后刷新不留旧按钮", not other.isWanderer
        and Wanderers.get(GS, other.id) == nil and Context.getPerson(GS) == other
        and w.raidConfirm == nil and w.panel:FindById("wandererRaidBtn") == nil
        and w.panel:FindById("wandererRaidConfirm") == nil and w.body:GetNumChildren() == 0)
    leavingConfirm:OnClick(nil)
    check("退出侠客旧确认不能劫掠", other.personal.raidLastReport == nil and unchanged(c, p, f, before))

    -- 跨ticket负例：A摘树后不应消费后来创建的B。使用干净真实侠客/相邻省隔离原战报。
    local crossPerson = Wanderers.create(GS, { name = "跨确认专项侠客", provinceId = fixture.otherPid, gold = 200 })
    crossPerson.personal.host, crossPerson.personal.hostMorale = { light_inf = 0.63 }, 80
    assert(Context.bind(GS, crossPerson.id))
    refresh()
    button("wandererRaidBtn"):OnClick(nil)
    local confirmA = button("wandererRaidConfirm")
    local cancelA = button("wandererRaidCancel")
    cancelA:OnClick(nil)
    button("wandererRaidBtn"):OnClick(nil)
    local ticketB = w.raidConfirm
    local crossProvince = GS.provinces[fixture.otherPid]
    local crossFaction = GS.factions[crossProvince.occupiedBy or crossProvince.ownerId]
    local crossBefore = ledger(crossPerson, crossProvince, crossFaction)
    cancelA:OnClick(nil)
    check("跨ticket旧A取消不能清后来B", w.raidConfirm == ticketB and ticketB ~= nil
        and crossPerson.personal.raidLastReport == nil
        and unchanged(crossPerson, crossProvince, crossFaction, crossBefore))
    confirmA:OnClick(nil)
    check("跨ticket旧A确认不能消费后来B", w.raidConfirm == ticketB and ticketB ~= nil
        and crossPerson.personal.raidLastReport == nil
        and unchanged(crossPerson, crossProvince, crossFaction, crossBefore))
    if w.panel:FindById("wandererRaidCancel") then button("wandererRaidCancel"):OnClick(nil) end

    assert(Context.bind(GS, c.id))
    GameUI.showWandererPanel()
    refresh()
    check("返回原侠客显示真实最近战报", c.personal.raidLastReport == report
        and w.panel:FindById("wandererRaidReport") ~= nil)
    check("全程时间暂停无存档写入路径", Time.isPaused())

    if shot and fail == 0 and shotView == "confirm" then
        -- 不清除已测人物/省份的真实冷却，另造干净截图侠客站在未劫掠的真实相邻省。
        local previewPerson = Wanderers.create(GS, { name = "确认截图侠客", provinceId = fixture.otherPid, gold = 400.25 })
        previewPerson.personal.host, previewPerson.personal.hostMorale = { light_inf = 0.63 }, 80
        assert(Context.bind(GS, previewPerson.id))
        GameUI.showWandererPanel()
        assert(not button("wandererRaidBtn"):IsDisabled(), "确认截图相邻省fixture不可劫掠")
        button("wandererRaidBtn"):OnClick(nil)
        check("confirm截图只有待确认不额外发动", w.raidConfirm ~= nil
            and previewPerson.personal.raidLastReport == nil and not button("wandererRaidConfirm"):IsDisabled())
    end
    refresh()
end

local function position()
    Time.pause()
    GameUI.update(GS, Time)
    UI.Layout()
    local w = widgets()
    w.scroll:UpdateContentSize()
    local section = assert(w.body:FindById("wandererRaidSection"), "截图劫掠区块不存在")
    local body, area, viewport = w.body:GetAbsoluteLayout(), section:GetAbsoluteLayout(), w.scroll:GetAbsoluteLayout()
    assert(viewport.w > 0 and viewport.h >= 80, "真实ScrollView坍缩，不能用于截图")
    local _, contentHeight = w.scroll:GetContentSize()
    local maxScroll = math.max(0, contentHeight - viewport.h)
    w.scroll:SetScroll(0, math.min(maxScroll, math.max(0, area.y - body.y)))
    UI.Layout()
    -- ScrollView绘制时nvgTranslate(-scrollY)，普通AbsoluteLayout是未滚动坐标。
    -- HitTest布局才包含所有祖先ScrollView的视觉偏移，不把真实已定位内容误判为框外。
    local visible = section:GetAbsoluteLayoutForHitTest()
    local box = w.box:GetAbsoluteLayout()
    check("真实滚动定位到劫掠区块", visible.y >= viewport.y - 2 and visible.y < viewport.y + viewport.h
        and visible.y + visible.h <= viewport.y + viewport.h + 2,
        string.format("section y=%.1f h=%.1f scroll y=%.1f h=%.1f", visible.y, visible.h, viewport.y, viewport.h))
    check("定位后框仍在原UI视口内", box.x >= -1 and box.y >= -1
        and box.x + box.w <= UI.GetWidth() + 1 and box.y + box.h <= UI.GetHeight() + 1)
    check("定位后暂停窗口保留", Time.isPaused() and w.panel:IsVisible())
    print(string.format("[RaidUI] 结果 PASS=%d FAIL=%d", pass, fail))
    if fail > 0 then
        print("[RaidUI] FAIL 有断言失败；不得当作截图验收通过")
        finished = true
        engine:Exit()
    elseif shot then
        ready = true
        print(string.format("[RaidUI] READY view=%s physical=%dx%d base=%.1fx%.1f ALL PASS=%d"
            .. "；真实UITree/暂停/无存档写入，截图文件与结束帧由外层validate指定",
            shotView, graphics:GetWidth(), graphics:GetHeight(), UI.GetWidth(), UI.GetHeight(), pass))
    else
        finished = true
        print("[RaidUI] ALL PASS")
        engine:Exit()
    end
end

function Start()
    assert(os.getenv("SHOT_MODE") == "1", "真实main专项须SHOT_MODE=1，禁止误进菜单/读档")
    gameStart()
    SubscribeToEvent("Update", "HandleWandererRaidUIProbe")
end

function HandleWandererRaidUIProbe()
    if finished then return end
    if ready then Time.pause(); return end -- 截图等待外层validate自动结束，不自行Exit。
    frames = frames + 1
    local ok, err = xpcall(function()
        if not tested then
            if GameUI.refs.gameState ~= GS or not GameUI.refs.wandererWidgets or not UI.GetRoot() then
                assert(frames < 400, "400帧内真实入口未完成UI挂树")
                return
            end
            Time.pause()
            if frames < 18 then return end
            run()
            tested, testedFrame = true, frames
        elseif frames >= testedFrame + 24 then position() end -- 等实际字体/布局帧稳定，不扩根或替造UI。
    end, debug.traceback)
    if not ok then
        fail = fail + 1
        finished = true
        print("[RaidUI] FAIL " .. tostring(err))
        print(string.format("[RaidUI] 结果 PASS=%d FAIL=%d", pass, fail))
        engine:Exit()
    end
end
