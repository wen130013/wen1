-- 月结期间只停输入与控件Update；NanoVG/地图Render保留，不修改UI库或地图实现。
local UI = require("urhox-libs/UI")
local MonthWork = require("core.MonthWork")
local M = {}
---@type fun(): table|nil
local getMapWidget_ = function() return nil end
local locked_ = false
local restoreInput_, restoreUpdate_ = false, false

local function clearInteractions()
    -- 先拷贝ID：Reset会注销触点，不能边遍历活表边依赖它的内容。
    local pointers = {}
    for id, pointer in pairs(UI.Input.GetActivePointers()) do
        pointers[#pointers + 1] = { id = id, kind = pointer.pointerType }
    end
    for _, pointer in ipairs(pointers) do UI.CancelPointer(pointer.id, pointer.kind) end
    -- 鼠标抬起已注销pointer但可能仍留按压；CancelPointer对无按压安全。
    UI.CancelPointer(0, UI.PointerEvent.PointerTypes.Mouse)
    UI.InputAdapter.Reset()
    UI.Gesture.Reset()
    UI.ClearFocus()
    -- 地图继承的OnPointerCancel不会清自有拖动/涂抹/捏合状态。
    -- 只清当前实例输入态，不调用OnPointerUp（后者可能提交军令/国交行动）。
    local map = getMapWidget_()
    if map then
        map.pointerDown_, map.isDragging_, map.paintDown_ = false, false, false
        map.painted_, map.paintStartPickable_, map.pinchActive_ = false, false, false
        map.touchPoints_ = {}
        map.lastPinchDist_, map.pinchStartDist_, map.pinchBaseZoom_ = nil, nil, nil
        map.pinchAnchorScreen_, map.pinchAnchorLogical_ = nil, nil
        map.flingVX_, map.flingVY_, map.dragFromTouch_ = 0, 0, false
        map.prevCamX_, map.prevCamY_ = nil, nil
    end
end

local function barrier(locked)
    if locked then
        if locked_ then return end
        restoreInput_, restoreUpdate_ = UI.IsAutoEventsInputEnabled(), UI.IsAutoEventsUpdateEnabled()
        locked_ = true
        UI.DisableAutoEventsInput()
        -- UI.Update会直接poll地图调试快捷键写钱/强制民变，不能只禁KeyDown。
        UI.DisableAutoEventsUpdate()
        clearInteractions()
    elseif locked_ then
        clearInteractions()
        if restoreUpdate_ then UI.EnableAutoEventsUpdate() end
        if restoreInput_ then UI.EnableAutoEventsInput() end
        restoreInput_, restoreUpdate_, locked_ = false, false, false
    end
end

-- 开局准备与月结互斥，共用相同输入/Update屏障；不停止Render。
function M.setLocked(locked)
    barrier(locked)
end

---@param getMapWidget fun(): table|nil
function M.install(getMapWidget)
    assert(not MonthWork.isBusy(), "月结期间不能重装输入屏障")
    getMapWidget_ = getMapWidget
    MonthWork.setBarrier(barrier)
end

-- 仅引擎Stop调用；丢弃作业，不伪造结算完成，也不写玩家存档。
function M.shutdown()
    MonthWork.shutdown()
    barrier(false)
    getMapWidget_ = function() return nil end
end

return M
