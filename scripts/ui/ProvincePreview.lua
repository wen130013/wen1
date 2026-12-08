-- ============================================================================
-- ProvincePreview.lua — 省份划分算法预览（2026-11-21）
--
-- 用途：在游戏里用**矢量**画出几种省份划分算法的结果，可缩放/拖动。
--   矢量绘制 → 放大多少都不糊（不是位图，是 NanoVG 现画的多边形）。
--
-- 数据：scripts/data/province_samples/Data.lua（Python 离线生成）
--   坐标是 1000×1000 的样例区域，原点左上。
--
-- 入口：游玩集面板底部的「省界方案」按钮。
-- ============================================================================

local UI = require("urhox-libs/UI")

local M = {}

local COLORS = {
    { 206, 204, 199 }, { 190, 196, 188 }, { 199, 193, 183 }, { 196, 199, 192 },
    { 203, 196, 188 }, { 192, 199, 196 }, { 198, 191, 199 }, { 191, 197, 190 },
    { 186, 194, 190 }, { 197, 190, 186 }, { 193, 199, 194 }, { 200, 193, 189 },
}
---@type integer[][]
COLORS = COLORS

local DEFAULT_SRC = 1000

--- 画一个多边形（扁平坐标数组）
---@param nvg NVGContextWrapper
---@param pts number[]
---@param fill integer[]
---@param ox number
---@param oy number
---@param scale number
local function drawPoly(nvg, pts, fill, ox, oy, scale)
    if #pts < 6 then return end
    nvgBeginPath(nvg)
    nvgMoveTo(nvg, ox + pts[1] * scale, oy + pts[2] * scale)
    local i = 3
    while i < #pts do
        nvgLineTo(nvg, ox + pts[i] * scale, oy + pts[i + 1] * scale)
        i = i + 2
    end
    nvgClosePath(nvg)
    nvgFillColor(nvg, nvgRGBA(fill[1], fill[2], fill[3], 255))
    nvgFill(nvg)
    -- 线宽用屏幕像素：不随数据尺度（700 / 7000）或缩放变化，否则大尺度下会粗成一条带
    nvgStrokeWidth(nvg, 1.2)
    nvgStrokeColor(nvg, nvgRGBA(70, 72, 70, 220))
    nvgStroke(nvg)
end

--- 创建全屏预览面板
---@return Widget
function M.create()
    local Data = require("data.province_samples.Data")
    local SRC_SIZE = Data.size or DEFAULT_SRC

    ---@type fun()|nil
    local syncZoom

    -- 方案顺序（数据自带，缺省时按遍历顺序）
    local ORDER = Data.order
    if not ORDER or #ORDER == 0 then
        ORDER = {}
        for k in pairs(Data) do
            if type(Data[k]) == "table" and Data[k].cells then ORDER[#ORDER + 1] = k end
        end
        table.sort(ORDER)
    end

    local st = {
        data = Data,
        order = ORDER,
        cur = ((os.getenv and tonumber(os.getenv("SHOT_ALGO"))) or 1),  -- SHOT_ALGO 供离屏验证
        zoom = ((os.getenv and tonumber(os.getenv("SHOT_ZOOM"))) or 0.9),  -- SHOT_ZOOM 供离屏验证
        panX = 0, panY = 0,
        dragging = false,
        pointers = {},
        pinchDist = nil,
        srcSize = SRC_SIZE,
        w = 800, h = 600,
    }

    ---@type Label|nil
    local nameLabel
    ---@type Widget[] 侧栏条目
    local listItems = {}

    -- ================= 画布 =================
    local canvas = UI.Panel {
        width = "100%", height = "100%",
        backgroundColor = { 32, 40, 52, 255 },
        overflow = "hidden",
        pointerEvents = "auto",
    }

    -- 库实际调用是 `widget:Render(nvg)` → self 会自动传入。
    -- 它的类型声明漏了 self，这里用 diagnostic disable 绕开（不是真错误）。
    ---@param self Widget
    ---@param nvg NVGContextWrapper
    ---@diagnostic disable-next-line: assign-type-mismatch
    canvas.Render = function(self, nvg)
        local x, y = self:GetAbsolutePosition()
        local w, h = self:GetComputedSize()
        st.w, st.h = w, h

        nvgSave(nvg)
        nvgIntersectScissor(nvg, x, y, w, h)

        nvgBeginPath(nvg)
        nvgRect(nvg, x, y, w, h)
        nvgFillColor(nvg, nvgRGBA(32, 40, 52, 255))
        nvgFill(nvg)

        ---@diagnostic disable-next-line: undefined-field
        local entry = st.data[st.order[st.cur]]
        if entry then
            -- 每项可以有自己的坐标尺度（ring24 是 7000，其余是 700）
            local srcSize = entry.size or st.srcSize
            local scale = st.zoom * math.min(w, h) / srcSize
            local ox = x + w * 0.5 - srcSize * 0.5 * scale + st.panX
            local oy = y + h * 0.5 - srcSize * 0.5 * scale + st.panY
            for i, pts in ipairs(entry.cells) do
                drawPoly(nvg, pts, COLORS[(i - 1) % #COLORS + 1], ox, oy, scale)
            end
        end

        nvgRestore(nvg)
    end

    -- ================= 平移 / 捏合缩放 =================
    local function dist(a, b)
        local dx, dy = a.x - b.x, a.y - b.y
        return math.sqrt(dx * dx + dy * dy)
    end

    canvas.props.onPointerDown = function(ev)
        st.pointers[ev.pointerId] = { x = ev.x, y = ev.y }
        if ev.isPrimary then
            st.dragging = true
        end
        local ids = {}
        for id in pairs(st.pointers) do ids[#ids + 1] = id end
        if #ids >= 2 then
            st.pinchDist = dist(st.pointers[ids[1]], st.pointers[ids[2]])
        end
    end

    canvas.props.onPointerMove = function(ev)
        local prev = st.pointers[ev.pointerId]
        st.pointers[ev.pointerId] = { x = ev.x, y = ev.y }

        local ids = {}
        for id in pairs(st.pointers) do ids[#ids + 1] = id end
        if #ids >= 2 then
            local d = dist(st.pointers[ids[1]], st.pointers[ids[2]])
            if st.pinchDist and st.pinchDist > 1 then
                st.zoom = math.max(0.2, math.min(12.0, st.zoom * (d / st.pinchDist)))
            end
            st.pinchDist = d
            return
        end

        if st.dragging and prev then
            st.panX = st.panX + (ev.x - prev.x)
            st.panY = st.panY + (ev.y - prev.y)
        end
    end

    canvas.props.onPointerUp = function(ev)
        st.pointers[ev.pointerId] = nil
        st.pinchDist = nil
        st.dragging = false
    end
    canvas.props.onPointerCancel = canvas.props.onPointerUp

    -- ================= 鼠标滚轮缩放 =================
    -- UI 库没有滚轮事件，订阅引擎的 MouseWheel；只在指针位于画布上时生效。
    -- 用 FindWidgetAt 反查最深控件，确认命中的是 canvas 本身或其子控件。
    local function isPointerOnCanvas()
        if not input then return false end
        local pos = input.mousePosition
        local s = UI.GetScale and UI.GetScale() or 1
        local hit = UI.FindWidgetAt(pos.x / s, pos.y / s)
        if not hit then return false end
        local w = hit
        while w do
            if w == canvas then return true end
            w = w.parent
        end
        return false
    end

    ---@param eventType string
    ---@param eventData MouseWheelEventData
    local function handleWheel(eventType, eventData)
        if not isPointerOnCanvas() then return end
        local wheel = eventData:GetInt("Wheel")
        if wheel == 0 then return end
        -- 每格滚轮 ≈ 10% 缩放，向上放大
        local factor = wheel > 0 and 1.12 or (1 / 1.12)
        st.zoom = math.max(0.2, math.min(12.0, st.zoom * factor))
        syncZoom()
    end
    SubscribeToEvent("MouseWheel", handleWheel)


    -- ================= 切换 =================
    local function refreshList()
        for i, item in ipairs(listItems) do
            local on = (i == st.cur)
            if on then
                item:SetStyle({
                    backgroundColor = { 166, 42, 34, 255 },
                    borderColor = { 120, 26, 20, 255 },
                })
            else
                item:SetStyle({
                    backgroundColor = { 38, 46, 60, 255 },
                    borderColor = { 60, 70, 88, 255 },
                })
            end
        end
    end

    local function applyName()
        ---@diagnostic disable-next-line: undefined-field
        local e = st.data[st.order[st.cur]]
        if nameLabel and e then
            ---@diagnostic disable-next-line: undefined-field
            nameLabel:SetText(string.format("%s   %d 块", e.label or st.order[st.cur], #e.cells))
        end
    end

    local function select(idx)
        st.cur = idx
        st.zoom, st.panX, st.panY = 0.9, 0, 0
        refreshList()
        applyName()
    end

    -- ================= 侧栏 =================
    local sideItems = {}
    for i, key in ipairs(ORDER) do
        local e = Data[key]
        if e then
            local btn = UI.Button {
                width = "100%", height = 50, fontSize = 14,
                text = string.format("%d. %s（%d）", i, e.label or key, #e.cells),
                backgroundColor = { 38, 46, 60, 255 },
                borderColor = { 60, 70, 88, 255 },
                borderWidth = 1,
                borderRadius = 8,
                textColor = { 230, 236, 246, 255 },
                onClick = function() select(i) end,
            }
            sideItems[#sideItems + 1] = btn
            listItems[#listItems + 1] = btn
        end
    end

    local sidebar = UI.Panel {
        width = 200,
        height = "100%",
        padding = 10,
        gap = 8,
        backgroundColor = { 24, 30, 40, 255 },
        children = {
            UI.Label { text = "省界方案", fontSize = 17, fontColor = { 235, 240, 250, 255 } },
            UI.Divider { color = { 70, 82, 100, 255 }, thickness = 1 },
            UI.ScrollView {
                width = "100%", flexGrow = 1, flexBasis = 0,
                scrollY = true, showScrollbar = true,
                children = {
                    UI.Panel { width = "100%", gap = 8, children = sideItems },
                },
            },
        },
    }

    -- ================= 顶部工具条 =================
    ---@type Label|nil
    local zoomLabel
    function syncZoom()
        if zoomLabel then zoomLabel:SetText(string.format("%.0f%%", st.zoom * 100 / 0.9)) end
    end

    -- 先建控件，再组装（Lua 表构造器里不能写 `refs.x = 值`）
    local nameWidget = UI.Label {
        text = "", fontSize = 16, fontColor = { 235, 240, 250, 255 },
    }
    nameLabel = nameWidget
    zoomLabel = UI.Label { text = "100%", fontSize = 14, fontColor = { 160, 172, 190, 255 } }

    local toolbar2 = UI.Panel {
        flexDirection = "row", alignItems = "center", gap = 10,
        width = "100%", padding = 10,
        backgroundColor = { 26, 32, 42, 255 },
        children = {
            nameWidget,
            UI.Panel { flexGrow = 1, flexShrink = 1 },
            zoomLabel,
            UI.Button {
                text = "－", width = 42, height = 38, fontSize = 18,
                onClick = function() st.zoom = math.max(0.2, st.zoom * 0.85); syncZoom() end,
            },
            UI.Button {
                text = "＋", width = 42, height = 38, fontSize = 18,
                onClick = function() st.zoom = math.min(12.0, st.zoom * 1.18); syncZoom() end,
            },
            UI.Button {
                text = "复位", width = 66, height = 38, fontSize = 14,
                onClick = function() st.zoom, st.panX, st.panY = 0.9, 0, 0; syncZoom() end,
            },
        },
    }

    -- ================= 整体 =================
    local root = UI.Panel {
        width = "100%", height = "100%",
        backgroundColor = { 18, 22, 30, 255 },
        children = {
            toolbar2,
            UI.Panel {
                flexDirection = "row",
                width = "100%", flexGrow = 1, flexBasis = 0,
                gap = 0,
                children = {
                    sidebar,
                    UI.Panel {
                        flexGrow = 1, flexShrink = 1, height = "100%",
                        children = { canvas },
                    },
                },
            },
            UI.Panel {
                width = "100%", padding = 8,
                backgroundColor = { 26, 32, 42, 255 },
                children = {
                    UI.Label {
                        text = "左侧选方案 · 拖动平移 · 滚轮/双指捏合/＋－ 缩放 · 矢量绘制，放大不糊",
                        fontSize = 13, fontColor = { 150, 160, 175, 255 },
                    },
                },
            },
        },
    }

    refreshList()
    applyName()
    syncZoom()
    return root
end

return M
