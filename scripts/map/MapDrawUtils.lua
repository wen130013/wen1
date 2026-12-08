-- ============================================================================
-- MapDrawUtils.lua — 地图绘制工具（2026-10-10 从 MapRenderer.lua 拆出，108 行）
--
-- 拆分模式：install(MapWidget) 挂回方法；模块级常量通过 setDeps 注入。
--
-- 内容：_drawLabel（P 社式描边文字）、DrawBanner（燕尾旗，地图/顶栏/选国卡共用）、
--   _drawOccFlag（占领省中心旗）。
--   ⚠️ DrawBanner 是**对外入口**（scripts/dev/FlagGallery.lua 也调它）→
--   MapRenderer.DrawBanner 必须继续可用，由 MapRenderer 转发到本模块。
-- ============================================================================

local M = {}

-- 注入的 MapRenderer 模块级依赖（install/setDeps 时填充）
---@type table<string, any>
local deps = {}

--- Draw a shadowed label at (x,y) with the given size and colour.
--- 描边偏移表（8 方向）—— NanoVG 没有 text-stroke，用"同一串字偏移画 8 遍深色 + 中心画主色"模拟。
--- 这同时干了两件事：① 描边把字从底色里抠出来（P 社式白字黑边）② 笔画变厚 = 视觉加粗。
local STROKE_DX = {  1, -1,  0,  0,  0.7,  0.7, -0.7, -0.7 }
local STROKE_DY = {  0,  0,  1, -1,  0.7, -0.7,  0.7, -0.7 }

---@param nvg table
---@param x number
---@param y number
---@param text string
---@param size number
---@param color table {r,g,b,a}
---@param strokeColor table|boolean|nil {r,g,b,a} = 画描边；**false = 纯文字**（无描边无阴影）；nil = 旧阴影
---@param strokeW number|nil 描边宽度（px，**相对于 16px 基准字号**；会按实际字号等比放大）
function M.drawLabel(self, nvg, x, y, text, size, color, strokeColor, strokeW)
    nvgFontFace(nvg, "sans")   -- 复用 UI 注册的 sans(MiSans)
    nvgFontSize(nvg, size)
    -- ⚠️ 2026-10-22：垂直对齐从 TOP → **MIDDLE**。
    --   原来 TOP 表示"文字**上边缘**贴到 y"，而调用方传的 y 是省中心
    --   → 整串字从中心往下长，看起来"压在领土下边缘"（用户："周国这个字
    --   就没有在中间"）。改成 MIDDLE 才是真正以中心点为基准。
    nvgTextAlign(nvg, NVG_ALIGN_CENTER + NVG_ALIGN_MIDDLE)
    if strokeColor == false then
        -- 纯文字模式（2026-10-22，CK3 式国名）：**不加任何描边/阴影**。
        --   ⚠️ 为什么必须显式关掉：NanoVG 没有 text-stroke，描边靠"同一串字偏移
        --   8 个方向各画一遍"模拟 → **alpha 叠加 8 次**（120 的 alpha 叠完 ≈99%），
        --   结果字外套一圈近纯白的实心框，把半透明的黑字整个盖住
        --   （用户："不要白边儿""黑色怎么又变白了"）。半透明字+描边是矛盾的需求。
    elseif strokeColor and strokeW and strokeW > 0 then
        -- 描边宽度随字号**次线性**放大（linear 会在 56px 时到 6px，太粗）。
        local ratio = 1.0 + (size / 16.0 - 1.0) * 0.35
        local sw = strokeW * ratio
        nvgFillColor(nvg, nvgRGBA(strokeColor[1], strokeColor[2], strokeColor[3],
            strokeColor[4] or 255))
        for i = 1, 8 do
            nvgText(nvg, x + STROKE_DX[i] * sw, y + STROKE_DY[i] * sw, text, nil)
        end
    else
        nvgFillColor(nvg, nvgRGBA(35, 26, 14, 205))
        nvgText(nvg, x + 1, y + 1, text, nil)
    end
    nvgFillColor(nvg, nvgRGBA(color[1], color[2], color[3], color[4] or 255))
    nvgText(nvg, x, y, text, nil)
end

--- 画一面**燕尾旗**（旗面 = 势力色 + 深色底边 + 金边，旗面写 1~2 个字）。
--- 地图上的占领旗标 / 顶栏势力徽记 / 选择国家卡片 都走这一个函数，保证形制统一。
---@param nvg table
---@param x number 旗面左上角 x
---@param y number 旗面左上角 y
---@param w number 旗面宽
---@param h number 旗面高
---@param col table 势力色 {r,g,b}
---@param text string 旗面文字
---@param opts table|nil { lw=线宽单位(地图里传 1/zoom), fontSize=字号, fontFace=字体名, pole=是否画旗杆 }
function M.drawBanner(nvg, x, y, w, h, col, text, opts)
    opts = opts or {}
    local lw = opts.lw or 1                     -- 线宽单位（屏幕恒定时传 1/zoom）
    local fs = opts.fontSize or (h * 0.58)
    local r, g, b = col[1] or 255, col[2] or 255, col[3] or 255

    -- 旗杆（左侧竖线，伸出旗面一点）
    if opts.pole ~= false then
        nvgBeginPath(nvg)
        nvgMoveTo(nvg, x, y - 5 * lw)
        nvgLineTo(nvg, x, y + h + 5 * lw)
        nvgStrokeColor(nvg, nvgRGBA(38, 28, 16, 235))
        nvgStrokeWidth(nvg, 2.0 * lw)
        nvgStroke(nvg)
    end

    -- 燕尾旗面：右边中部挖一个 V 口
    nvgBeginPath(nvg)
    nvgMoveTo(nvg, x, y)
    nvgLineTo(nvg, x + w, y)
    nvgLineTo(nvg, x + w * 0.68, y + h * 0.5)
    nvgLineTo(nvg, x + w, y + h)
    nvgLineTo(nvg, x, y + h)
    nvgClosePath(nvg)
    -- ① 先描一圈**深色底边**：旗面颜色和底下的省色同色时（占领方=这块领土的既有色），
    --    没有这圈深色旗子就"融进背景"了（踩过）
    nvgStrokeColor(nvg, nvgRGBA(24, 18, 10, 235))
    nvgStrokeWidth(nvg, 4.0 * lw)
    nvgStroke(nvg)
    nvgFillColor(nvg, nvgRGBA(r, g, b, 255))
    nvgFill(nvg)
    -- ② 金边（跟顶栏/国境线的金同色系）
    nvgStrokeColor(nvg, nvgRGBA(214, 176, 92, 245))
    nvgStrokeWidth(nvg, 1.6 * lw)
    nvgStroke(nvg)

    -- 旗面文字：按底色明度自动选深墨/白字
    local luma = (0.299 * r + 0.587 * g + 0.114 * b) / 255
    local ink = luma > 0.62 and { 32, 24, 12, 250 } or { 250, 243, 230, 250 }
    local tx = x + w * (opts.textAnchor or 0.42)
    local ty = y + h * 0.5
    nvgFontFace(nvg, opts.fontFace or "sans")   -- 复用 UI 注册的 sans(MiSans)
    nvgFontSize(nvg, fs)
    nvgTextAlign(nvg, NVG_ALIGN_CENTER + NVG_ALIGN_MIDDLE)
    nvgFillColor(nvg, nvgRGBA(20, 14, 8, 185))  -- 文字投影（浅色旗面上也读得清）
    nvgText(nvg, tx + lw, ty + lw, text, nil)
    nvgFillColor(nvg, nvgRGBA(ink[1], ink[2], ink[3], ink[4]))
    nvgText(nvg, tx, ty, text, nil)
end

--- 占领省中心的旗标：把 DrawBanner 摆到省质心上方。
--- 注意：调用点在 nvgScale(zoom) 之后的**逻辑坐标**空间里 → 尺寸/线宽都要除以 zoom 保持屏幕恒定。
---@param nvg table
---@param cx number 省中心（逻辑坐标）
---@param cy number
---@param zoom number
---@param col table 占领方颜色 {r,g,b}
---@param text string 旗面文字
function M.drawOccFlag(self, nvg, cx, cy, zoom, col, text)
    if not self:_ensureFont(nvg) then return end   -- 字体没就绪就别画（不然只有旗没有字）
    local lw = 1 / zoom
    local w, h = deps.OCC_FLAG_W * lw, deps.OCC_FLAG_H * lw
    -- ⚠️ 整体上移：省名牌子（东胡 500 那种）画在省中心，旗子放中心会被牌子压住看不见
    M.drawBanner(nvg, cx - w * 0.5, cy - h - 26 * lw, w, h, col, text,
        { lw = lw, fontSize = 18 * lw })
end


--- 把本模块方法挂回 MapWidget 主表
---@param mapWidget table MapWidget 表
function M.install(mapWidget)
    mapWidget._drawLabel   = M.drawLabel
    mapWidget._drawOccFlag = M.drawOccFlag
end

--- 注入 MapRenderer 的模块级依赖（常量）
---@param t table
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
