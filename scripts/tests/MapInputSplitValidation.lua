-- 地图输入处理拆分验收：确认 install() 把 8 个输入方法挂回 MapWidget 实例，
-- 并直接调用验证行为（滚轮缩放 / 拖拽判定），不依赖屏幕坐标注入。
local UI = require("urhox-libs/UI")
local Renderer = require("map.MapRenderer")
local GameState = require("core.GameState")

function Start()
    UI.Init({ autoEvents = false, scale = UI.Scale.DEFAULT })
    local w = Renderer.create(GameState)

    local methods = {
        "_maybeStartPinch", "_updatePinch", "OnPointerDown", "OnPointerMove",
        "_selectArmyBadge", "OnPointerUp", "OnMouseLeave", "OnWheel",
    }
    local missing = {}
    for _, m in ipairs(methods) do
        if type(w[m]) ~= "function" then missing[#missing + 1] = m end
    end
    assert(#missing == 0, "拆分后未挂回的输入方法：" .. table.concat(missing, ", "))
    print("[MapInputSplit] PASS 8 个输入方法均已挂回 MapWidget")

    -- 滚轮缩放（OnWheel 读 deps 注入的 ZOOM_MIN/MAX/ZOOM_FACTOR）
    w.zoom, w.targetZoom = 1.0, 1.0
    w:OnWheel(0, 1)
    assert(w.targetZoom > 1.0, "滚轮放大无效（targetZoom=" .. tostring(w.targetZoom) .. "）")
    print(string.format("[MapInputSplit] PASS 滚轮放大：1.0 -> %.4f", w.targetZoom))

    w.targetZoom = 1.0
    w:OnWheel(0, -1)
    assert(w.targetZoom < 1.0, "滚轮缩小无效（targetZoom=" .. tostring(w.targetZoom) .. "）")
    print(string.format("[MapInputSplit] PASS 滚轮缩小：1.0 -> %.4f", w.targetZoom))

    -- 缩放上下限
    w.zoom, w.targetZoom = 1.0, 1.0
    for _ = 1, 50 do w:OnWheel(0, 1) end
    local top = w.targetZoom
    w.zoom, w.targetZoom = 1.0, 1.0
    for _ = 1, 50 do w:OnWheel(0, -1) end
    local bottom = w.targetZoom
    assert(top > bottom and bottom > 0, "缩放上下限异常")
    print(string.format("[MapInputSplit] PASS 缩放上下限：%.3f ~ %.3f", bottom, top))

    -- 拖拽判定：小位移不触发、大位移触发（阈值 14px 随块搬进模块）
    w.pointerDown_, w.isDragging_ = true, false
    w.dragStartX_, w.dragStartY_ = 100, 100
    w:OnPointerMove({ x = 104, y = 103, pointerId = 1, button = MOUSEB_LEFT })
    assert(w.isDragging_ == false, "小位移（4px）不该触发拖拽")
    w:OnPointerMove({ x = 200, y = 100, pointerId = 1, button = MOUSEB_LEFT })
    assert(w.isDragging_ == true, "大位移（100px）应触发拖拽")
    print("[MapInputSplit] PASS 拖拽判定：4px 不拖、100px 触发")

    print("[MapInputSplit] ALL PASS")
    UI.Shutdown()
    engine:Exit()
end
