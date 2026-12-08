-- 同点军旗纵向排布专项：真实布局／绘制／触摸输入，不读写玩家存档。
local UI = require("urhox-libs/UI")
local Renderer = require("map.MapRenderer")
local Provinces = require("data.Provinces")
local InputAdapter = require("urhox-libs/UI/Core/InputAdapter")

---@type table
local widget = {}
local gs = { playerFactionId = 1, mapMode = "political", armies = {}, battles = {}, provinces = {},
    factions = { [1] = { name = "甲", color = { 80, 160, 210, 255 } },
        [2] = { name = "乙", color = { 190, 80, 60, 255 } } } }
local ids = { 21001, 21002, 21003 }
local sizes = { 300, 120, 95, 60, 40 }
local stage, frames = 0, 0
local chosen = {}
local shot = os.getenv and os.getenv("ARMY_STACK_SHOT")
local visible = {}

local function tap(x, y)
    local scale = UI.GetScale()
    InputAdapter.HandleTouchBegin(70, x * scale, y * scale, 1)
    InputAdapter.HandleTouchEnd(70, x * scale, y * scale)
end

local function army(id, size, progress)
    return { id = id, factionId = 1, from = ids[1], to = ids[2], progress = progress or 36,
        totalHours = 72, realElapsed = 3, size = size, morale = 100 }
end

local function render(nvg)
    nvgBeginPath(nvg)
    nvgRect(nvg, 0, 0, UI.GetWidth(), UI.GetHeight())
    nvgFillColor(nvg, nvgRGBA(20, 27, 40, 255))
    nvgFill(nvg)
    -- 只替换受控测试的底图，军旗绘制／热区／事件方法均来自生产类。
    widget:_renderArmyBadges(nvg, widget:GetAbsoluteLayout(), 1.2, visible, #visible)
end

local function armyRects()
    local out = {}
    for _, r in ipairs(widget._armyHitRects_) do
        if r.army then out[#out + 1] = r end
    end
    return out
end

local function distinctX(rects)
    local seen, n = {}, 0
    for _, r in ipairs(rects) do
        if not seen[r.x] then seen[r.x] = true; n = n + 1 end
    end
    return n
end

-- 同列：逐行向下、互不重叠，且从上到下按兵力降序。
local function assertPacked(rects, label)
    assert(#rects >= 2, label .. "：样本不足")
    for i = 2, #rects do
        assert(rects[i].y >= rects[i - 1].y + rects[i - 1].h, label .. "：军旗未纵向排开")
        assert((rects[i - 1].army.size or 0) >= (rects[i].army.size or 0), label .. "：未按兵力降序")
    end
end

function Start()
    UI.Init({ autoEvents = false, scale = UI.Scale.DEFAULT })
    local centers = { { 200, 200 }, { 800, 200 }, { 500, 500 } }
    for i, id in ipairs(ids) do
        assert(not Provinces.byId[id], "验证省ID冲突")
        local x, y = centers[i][1], centers[i][2]
        local p = { id = id, name = "验证省" .. i, ownerId = 1, garrison = 0,
            polygon = { { x - 50, y - 50 }, { x + 50, y - 50 }, { x + 50, y + 50 }, { x - 50, y + 50 } } }
        gs.provinces[id], Provinces.byId[id] = p, p
        visible[#visible + 1] = p
    end
    for i = 1, #sizes do gs.armies[i] = army(i, sizes[i]) end
    widget = Renderer.create(gs)
    widget.camX, widget.camY, widget.zoom = 500, 300, 1.2
    widget.Render = function(_, nvg) render(nvg) end
    widget._needFitAll = false
    widget.onArmyClick = function(a) chosen.army = a end
    widget.onGarrisonClick = function(pid) chosen.garrison = pid; return true end
    widget.onBattleClick = function(b) chosen.battle = b; return true end
    UI.SetRoot(UI.Panel { width = "100%", height = "100%", children = { widget } })
    SubscribeToEvent(UI.GetNVGContext(), "NanoVGRender", "HandleArmyStackValidation")
end

local function step()
    if stage == 0 then
        local rects = armyRects()
        assert(#rects == #sizes, "同点军队未各占一面旗")
        assert(distinctX(rects) == 1, "同点军旗未对齐同一列")
        assertPacked(rects, "同点5支")
        assert(rects[1].army.size == 300, "列首不是兵力最大的军队")
        for i, a in ipairs(gs.armies) do
            assert(a.size == sizes[i] and a.progress == 36, "绘制修改军令")
        end
        print("[ArmyStackValidation] PASS 同点5支各一面旗、按兵力降序纵向排开")
        stage = (shot == "five") and 99 or 1
    elseif stage == 1 then
        local target = armyRects()[3]
        tap(target.x + target.w / 2, target.y + target.h / 2)
        assert(chosen.army == target.army and chosen.army.size == 95, "点第3面旗未选中对应军队")
        print("[ArmyStackValidation] PASS 点哪面旗选中哪支军队")
        stage = 2
    elseif stage == 2 then
        gs.armies[3].progress = 12   -- 拉开一支：不应再被排进同列
        stage = 3
    elseif stage == 3 then
        local rects = armyRects()
        assert(#rects == #sizes, "拉开后军旗数量变化")
        assert(distinctX(rects) == 2, "拉开后的军队仍被排进同一列")
        print("[ArmyStackValidation] PASS 不同位置军队不并入同列")
        gs.armies[3].progress = 36
        stage = 4
    elseif stage == 4 then
        gs.battles[ids[3]] = { att = { factionId = 1, size = 123456 }, def = { factionId = 2, size = 98765 } }
        gs.provinces[ids[3]].garrison = 200
        stage = 5
    elseif stage == 5 then
        local battleRect, garrisonRect
        for _, r in ipairs(widget._armyHitRects_) do
            if r.battle then battleRect = r end
            if r.provId then garrisonRect = r end
        end
        assert(battleRect and battleRect.battle == gs.battles[ids[3]], "战斗行热区丢失")
        assert(garrisonRect and garrisonRect.provId == ids[3], "驻军旗热区丢失")
        assert(#armyRects() == #sizes, "加入战斗／驻军后同点军旗数量变化")
        tap(battleRect.x + battleRect.w / 2, battleRect.y + battleRect.h / 2)
        assert(chosen.battle == gs.battles[ids[3]], "点战斗行未打开对应战斗")
        tap(garrisonRect.x + garrisonRect.w / 2, garrisonRect.y + garrisonRect.h / 2)
        assert(chosen.garrison == ids[3], "点驻军旗未打开对应省")
        print("[ArmyStackValidation] PASS 战斗行与驻军旗仍可点选")
        gs.battles, gs.provinces[ids[3]].garrison = {}, 0
        stage = 6
    elseif stage == 6 then
        for i = #sizes + 1, 12 do gs.armies[i] = army(i, 500 - i * 10) end
        stage = 7
    elseif stage == 7 then
        local rects = armyRects()
        assert(#rects == 12, "12支同点军队未全部显示")
        assert(distinctX(rects) == 1, "12支未排在同一列")
        assertPacked(rects, "同点12支")
        print("[ArmyStackValidation] PASS 同点12支仍逐面排开、无上限截断")
        print("[ArmyStackValidation] ALL PASS")
        if not shot then engine:Exit() end
        stage = 8
    end
end

function HandleArmyStackValidation()
    local ok, err = pcall(function()
        UI.Update(1 / 60)
        UI.Render()
        frames = frames + 1
        if frames % 3 == 0 then step() end
    end)
    if not ok then
        print("[ArmyStackValidation] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[ArmyStackValidation] FAIL " .. tostring(err))
        engine:Exit()
    end
end

function Stop()
    UI.Shutdown()
    for _, id in ipairs(ids) do Provinces.byId[id] = nil end
end
