-- 占领省驻军旗专项：旗色与迷雾可见性都按实控方（occupiedBy or ownerId）。
-- 真实 MapRenderer 渲染路径 + 替身 isArmyVisible 记录调用参数，不读写玩家存档。
local UI = require("urhox-libs/UI")
local Renderer = require("map.MapRenderer")
local Provinces = require("data.Provinces")

---@type table
local widget = {}
local gs = { playerFactionId = 1, mapMode = "political", fogOfWar = true,
    armies = {}, battles = {}, provinces = {},
    factions = { [1] = { name = "甲", color = { 80, 160, 210, 255 } },
        [2] = { name = "乙", color = { 190, 80, 60, 255 } } } }
local ids = { 21011, 21012, 21013 }
local stage, frames = 0, 0
local calls = {}
local shot = os.getenv and os.getenv("OCCUPY_SHOT")
local visible = {}

local function render(nvg)
    nvgBeginPath(nvg)
    nvgRect(nvg, 0, 0, UI.GetWidth(), UI.GetHeight())
    nvgFillColor(nvg, nvgRGBA(20, 27, 40, 255))
    nvgFill(nvg)
    widget:_renderArmyBadges(nvg, widget:GetAbsoluteLayout(), 1.2, visible, #visible)
end

local function garrisonRect(pid)
    for _, r in ipairs(widget._armyHitRects_) do
        if r.provId == pid then return r end
    end
end

-- 替身：自己的永远可见，别国一律隐藏（模拟"占领省不与本土接壤"的最严迷雾）。
local function stubVisible(fid, pid)
    calls[#calls + 1] = { fid = fid, pid = pid }
    return fid == 1
end

local function calledWith(fid, pid)
    for _, c in ipairs(calls) do
        if c.fid == fid and c.pid == pid then return true end
    end
    return false
end

function Start()
    UI.Init({ autoEvents = false, scale = UI.Scale.DEFAULT })
    local centers = { { 200, 200 }, { 600, 200 }, { 900, 200 } }
    -- 三省互不相邻：被占省不在"本土接壤"范围内，才能验证可见性口径。
    local defs = {
        { ownerId = 2, occupiedBy = 1 },   -- 玩家占领的敌省
        { ownerId = 1, occupiedBy = nil }, -- 玩家自己的省
        { ownerId = 2, occupiedBy = nil }, -- 未占的敌省
    }
    for i, id in ipairs(ids) do
        assert(not Provinces.byId[id], "验证省ID冲突")
        local x, y = centers[i][1], centers[i][2]
        local p = { id = id, name = "验证省" .. i, ownerId = defs[i].ownerId,
            occupiedBy = defs[i].occupiedBy, garrison = 200,
            polygon = { { x - 60, y - 60 }, { x + 60, y - 60 }, { x + 60, y + 60 }, { x - 60, y + 60 } } }
        gs.provinces[id], Provinces.byId[id] = p, p
        visible[#visible + 1] = p
    end
    gs.isArmyVisible = stubVisible
    widget = Renderer.create(gs)
    widget.camX, widget.camY, widget.zoom = 600, 300, 1.2
    widget.Render = function(_, nvg) render(nvg) end
    widget._needFitAll = false
    UI.SetRoot(UI.Panel { width = "100%", height = "100%", children = { widget } })
    SubscribeToEvent(UI.GetNVGContext(), "NanoVGRender", "HandleOccupationGarrisonValidation")
end

local function step()
    if stage == 0 then
        assert(garrisonRect(ids[1]), "玩家占领的省未画驻军旗")
        assert(garrisonRect(ids[2]), "自己的省未画驻军旗")
        assert(not garrisonRect(ids[3]), "未占领的敌省驻军旗未被迷雾隐藏")
        print("[OccupationGarrisonValidation] PASS 占领省显示驻军旗、未占敌省隐藏")
        stage = 1
    elseif stage == 1 then
        -- 关键：被占省传给可见性判定的是**占领方(1)**，不是原省主人(2)。
        assert(calledWith(1, ids[1]), "占领省未按实控方判定可见性")
        assert(not calledWith(2, ids[1]), "占领省仍按原省主人判定可见性")
        assert(calledWith(2, ids[3]), "未占敌省未按原归属判定")
        print("[OccupationGarrisonValidation] PASS 可见性按实控方而非原省主人")
        stage = 2
    elseif stage == 2 then
        if shot == "flag" then return end
        -- 失去占领 → 回到原省主人，且不与本土接壤 → 应重新隐藏。
        gs.provinces[ids[1]].occupiedBy = nil
        calls = {}
        stage = 3
    elseif stage == 3 then
        assert(not garrisonRect(ids[1]), "失去占领后驻军旗未按新归属隐藏")
        assert(calledWith(2, ids[1]), "失去占领后未按原归属判定")
        assert(not calledWith(1, ids[1]), "失去占领后仍按占领方判定")
        print("[OccupationGarrisonValidation] PASS 失去占领后归属与可见性同步")
        -- 无主地：ownerId 与 occupiedBy 都为空 → 不应崩，也不该画旗。
        gs.provinces[ids[3]].ownerId, gs.provinces[ids[3]].garrison = nil, 0
        calls = {}
        stage = 4
    elseif stage == 4 then
        assert(not garrisonRect(ids[3]), "无主省仍画了驻军旗")
        print("[OccupationGarrisonValidation] PASS 无主／废土省不画驻军旗")
        print("[OccupationGarrisonValidation] ALL PASS")
        if not shot then engine:Exit() end
        stage = 5
    end
end

function HandleOccupationGarrisonValidation()
    local ok, err = pcall(function()
        UI.Update(1 / 60)
        UI.Render()
        frames = frames + 1
        if frames % 3 == 0 then step() end
    end)
    if not ok then
        print("[OccupationGarrisonValidation] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[OccupationGarrisonValidation] FAIL " .. tostring(err))
        engine:Exit()
    end
end

function Stop()
    UI.Shutdown()
    for _, id in ipairs(ids) do Provinces.byId[id] = nil end
end
