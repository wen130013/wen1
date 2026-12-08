-- 基于官方2D与Start/pcall/Exit脚手架，调用真实军旗绘制及军令更新；不启动用户游戏或读写存档。
local UI = require("urhox-libs/UI")
local Renderer = require("map.MapRenderer")
local Military = require("systems.MilitarySystem")
local Config = require("config.GameConfig")
local Provinces = require("data.Provinces")
local Save = require("save.MilitarySave")
local Json = require("cjson")

---@type table
local widget = {}
local done = false
local keepScreenshot = os.getenv and os.getenv("ARMY_BADGE_SHOT") == "1"
local layout = { x = 0, y = 0, w = 1000, h = 600 }
local ids = { 20001, 20002, 20003 }

local function fixture()
    local ps = {}
    local centers = { { 200, 200 }, { 800, 200 }, { 800, 500 } }
    for i, id in ipairs(ids) do
        local x, y = centers[i][1], centers[i][2]
        ps[id] = { id = id, name = "验证省" .. i, ownerId = 1, garrison = 0,
            population = 10000, morale = 100, terrain = "平原", neighbors = ids,
            polygon = { { x - 50, y - 50 }, { x + 50, y - 50 },
                { x + 50, y + 50 }, { x - 50, y + 50 } } }
        assert(not Provinces.byId[id], "验证省ID与正式数据冲突")
        Provinces.byId[id] = ps[id]
    end
    return { playerFactionId = 1, mapMode = "political", factions = {
        [1] = { id = 1, name = "甲", color = { 80, 160, 210, 255 },
            armySize = 500, mainUnitId = "light_inf", provinces = ids, characters = {}, policies = {} }
    }, provinces = ps, armies = {}, battles = {}, wars = {}, manpower = {}, relations = {} }
end

local function close(actual, expected, message)
    assert(math.abs(actual - expected) < 0.00001,
        message .. string.format("：实际 %.6f，预期 %.6f", actual, expected))
end

local function armyAt(progress, realElapsed, totalHours)
    return { id = 1, factionId = 1, from = ids[1], to = ids[2], size = 500,
        morale = 100, unitMix = { light_inf = 1 }, progress = progress,
        realElapsed = realElapsed, totalHours = totalHours or 72 }
end

-- 读取真实绘制产生的点击热区，旗的路线锚点为左上偏移(27,15)。
local function checkPosition(nvg, gs, army, fraction, x0, y0, x1, y1, expectedMorale)
    gs.armies = { army }
    widget.gameState = gs
    widget:_renderArmyBadges(nvg, layout, widget.zoom, {}, 0)
    local rects = widget._armyHitRects_
    assert(#rects == 1 and rects[1].army == army, "军旗热区未跟随真实军令")
    local sx, sy = widget:logicalToScreen(x0 + (x1 - x0) * fraction, y0 + (y1 - y0) * fraction)
    close(rects[1].x + 27, sx, "军旗横坐标")
    close(rects[1].y + 15, sy, "军旗纵坐标")
    assert(army.size == 500 and army.morale == (expectedMorale or 100), "绘制改变军队状态")
end

local function run(nvg)
    local gs = fixture()
    widget.gameState = gs
    widget.absoluteLayout = layout
    widget.camX, widget.camY, widget.zoom = 500, 300, 1
    local minimum = Config.Military.MIN_MARCH_REAL_SEC
    assert(minimum == 3, "本回归的受控现实门槛应为3秒")

    local army = armyAt(1440, 1.5)
    checkPosition(nvg, gs, army, 0.5, 200, 200, 800, 200)
    for _ = 1, 30 do checkPosition(nvg, gs, army, 0.5, 200, 200, 800, 200) end
    print("[ArmyBadgeValidation] PASS 高倍速半程、暂停重复绘制不追赶")

    for _, row in ipairs({ { 18, 3, 0.25 }, { 0, 3, 0 }, { 1440, 0, 0 },
        { 1440, 2.99, 2.99 / 3 }, { 72, 3, 1 }, { 100, 10, 1 }, { -10, -1, 0 } }) do
        checkPosition(nvg, gs, armyAt(row[1], row[2]), row[3], 200, 200, 800, 200)
    end
    checkPosition(nvg, gs, armyAt(72, nil), 0, 200, 200, 800, 200)
    checkPosition(nvg, gs, armyAt(24, 1.5, 48), 0.5, 200, 200, 800, 200)
    checkPosition(nvg, gs, armyAt(48, 3, 96), 0.5, 200, 200, 800, 200)
    print("[ArmyBadgeValidation] PASS 低速、到达边界、缩短时长及旧档缺省；不验证历史位置连续")

    army = armyAt(36, 3)
    checkPosition(nvg, gs, army, 0.5, 200, 200, 800, 200)
    assert(Military.forcedMarch(army), "真实急行军操作失败")
    local morale = math.max(0, 100 - (Config.Military.FORCED_MARCH_COST or 15))
    local ratio = math.min(1, 36 / army.totalHours)
    checkPosition(nvg, gs, army, ratio, 200, 200, 800, 200, morale)
    assert(army.progress == 36 and army.realElapsed == 3 and army.forced, "绘制改变急行军进度")
    print("[ArmyBadgeValidation] PASS 真实急行军后按新时长定位；既有比例跳变保留")

    -- 相同累计时间：低帧率、60帧和144帧应得同一位置；绘制不额外推进。
    for _, frames in ipairs({ 3, 60, 144 }) do
        army = armyAt(0, 0)
        gs.armies = { army }
        for _ = 1, frames do
            Military.updateArmies(gs, 480 * 1.5 / frames, 1.5 / frames)
            local fraction = (army.realElapsed or 0) / minimum
            checkPosition(nvg, gs, army, fraction, 200, 200, 800, 200)
        end
        assert(#gs.armies == 1, "双门槛未满却提前到达")
        checkPosition(nvg, gs, army, 0.5, 200, 200, 800, 200)
    end
    print("[ArmyBadgeValidation] PASS 三种帧率等累计时间位置一致")

    army = armyAt(0, 0)
    gs.armies = { army }
    Military.updateArmies(gs, 480, 1)
    checkPosition(nvg, gs, army, 1 / 3, 200, 200, 800, 200)
    local frozenProgress, frozenReal = army.progress, army.realElapsed
    for _ = 1, 10 do checkPosition(nvg, gs, army, 1 / 3, 200, 200, 800, 200) end
    assert(army.progress == frozenProgress and army.realElapsed == frozenReal, "暂停绘制推进军令")
    Military.updateArmies(gs, 480, 1)
    checkPosition(nvg, gs, army, 2 / 3, 200, 200, 800, 200)
    Military.updateArmies(gs, 480, 1)
    assert(#gs.armies == 0 and gs.provinces[ids[2]].garrison == 500, "真实到达未并兵")
    widget:_renderArmyBadges(nvg, layout, 1, {}, 0)
    assert(#widget._armyHitRects_ == 0, "到达后残留军令热区")
    gs.provinces[ids[2]].garrison = 0
    print("[ArmyBadgeValidation] PASS 暂停恢复、真实到达、无残留热区及兵力守恒")

    army = armyAt(0, 0)
    army.routePath = { ids[2], ids[3] }
    gs.armies = { army }
    Military.updateArmies(gs, 1440, 3)
    assert(#gs.armies == 1 and army.from == ids[2] and army.to == ids[3]
        and army.progress == 0 and army.realElapsed == 0, "多段续接未重置进度")
    checkPosition(nvg, gs, army, 0, 800, 200, 800, 500)
    Military.updateArmies(gs, 720, 1.5)
    checkPosition(nvg, gs, army, 0.5, 800, 200, 800, 500)
    print("[ArmyBadgeValidation] PASS 多段续接从新起点移动，不沿旧缓存切弯")

    local restored = { factions = gs.factions, provinces = gs.provinces }
    Save.restore(restored, Json.decode(Json.encode(Save.capture(gs))))
    checkPosition(nvg, restored, restored.armies[1], 0.5, 800, 200, 800, 500)
    print("[ArmyBadgeValidation] PASS JSON军事存档往返保持军旗位置")

    local ok, err = pcall(function()
        Config.Military.MIN_MARCH_REAL_SEC = 0
        checkPosition(nvg, gs, armyAt(36, 0), 0.5, 200, 200, 800, 200)
    end)
    Config.Military.MIN_MARCH_REAL_SEC = minimum
    assert(ok, err)
    print("[ArmyBadgeValidation] PASS 关闭现实保底不除零")
    if not keepScreenshot then
        for _, id in ipairs(ids) do Provinces.byId[id] = nil end
    end
    print("[ArmyBadgeValidation] ALL PASS")
end

-- 同一帧展示受控四个时刻；不靠渲染速度猜“第几帧走到哪”。
local function renderSamples(nvg)
    local samples = { { 0, 0 }, { 480, 1 }, { 960, 2 }, { 1440, 3 } }
    nvgBeginPath(nvg)
    nvgRect(nvg, 0, 0, layout.w, layout.h)
    nvgFillColor(nvg, nvgRGBA(20, 27, 40, 255))
    nvgFill(nvg)
    for i, row in ipairs(samples) do
        local army = armyAt(row[1], row[2])
        local gs = { playerFactionId = 1, mapMode = "resource", armies = { army }, battles = {},
            factions = { [1] = { name = "甲", color = { 80, 160, 210, 255 } } } }
        widget.gameState = gs
        widget.camY = 500 - i * 115
        local ax, ay = widget:logicalToScreen(200, 200)
        local bx, by = widget:logicalToScreen(800, 200)
        nvgBeginPath(nvg)
        nvgMoveTo(nvg, ax, ay)
        nvgLineTo(nvg, bx, by)
        nvgStrokeColor(nvg, nvgRGBA(120, 138, 160, 255))
        nvgStrokeWidth(nvg, 2)
        nvgStroke(nvg)
        for _, pt in ipairs({ { ax, ay }, { bx, by } }) do
            nvgBeginPath(nvg)
            nvgCircle(nvg, pt[1], pt[2], 8)
            nvgFillColor(nvg, nvgRGBA(220, 180, 90, 255))
            nvgFill(nvg)
        end
        widget:_renderArmyBadges(nvg, layout, 1, {}, 0)
        nvgFontFace(nvg, "sans")
        nvgFontSize(nvg, 16)
        nvgTextAlign(nvg, NVG_ALIGN_LEFT)
        nvgFillColor(nvg, nvgRGBA(245, 240, 225, 255))
        nvgText(nvg, 100, ay - 30, "20速 · " .. row[2] .. "秒 · " .. math.floor(row[2] / 3 * 100) .. "%")
    end
end

function Start()
    UI.Init({ autoEvents = false, scale = UI.Scale.DEFAULT })
    widget = Renderer.create({ armies = {}, battles = {}, factions = {} })
    SubscribeToEvent(UI.GetNVGContext(), "NanoVGRender", "HandleArmyBadgeValidation")
end

function HandleArmyBadgeValidation()
    if done and not keepScreenshot then return end
    local nvg = UI.GetNVGContext()
    local scale = UI.GetScale()
    nvgBeginFrame(nvg, graphics:GetWidth() / scale, graphics:GetHeight() / scale, scale)
    local ok, err = pcall(function()
        if not done then
            done = true
            run(nvg)
        end
        if keepScreenshot then renderSamples(nvg) end
    end)
    nvgEndFrame(nvg)
    if not ok then
        print("[ArmyBadgeValidation] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[ArmyBadgeValidation] FAIL " .. tostring(err))
        engine:Exit()
    elseif not keepScreenshot then
        engine:Exit()
    end
end

function Stop()
    UI.Shutdown()
end
