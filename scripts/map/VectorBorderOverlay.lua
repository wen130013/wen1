------------------------------------------------------------------------
-- VectorBorderOverlay.lua
-- 向量省界叠加层（2026-11-08）
--
-- 为什么需要：
--   shader 地图用 province_id 整数图判边界。放大到「1 texel = 18 屏幕像素」时，
--   纹理在 18 像素范围内只提供 1 个数据点 —— 任何基于它做的边界检测，最细
--   也只能是 18 像素宽的方块。fwidth / texel_per_px / 邻省混色都突破不了这个上限。
--
-- 做法：
--   改用 Provinces_*.lua 里已有的 polygon（由 gen_province_rings.py 从共享像素边
--   重建，容差 0.6 像素，相邻两省共用同一份坐标 → 无缝无重影）。
--   在 shader 地图之上用 NanoVG 描一层细线，线宽按**屏幕像素**固定，任意放大都平滑。
--
-- 性能：
--   · 只在 zoom >= MIN_ZOOM 时绘制（缩小看不清，不画）
--   · 只画视口内可见省（复用 MapRenderPass 已算好的 visibleProvs）
--   · 只描边不填充，一条 path 一个省
------------------------------------------------------------------------

local M = {}

-- 低于此缩放不画向量边界。
--   0.05 = 全图也画 → 实测 592 省 16.8ms/帧，60FPS 预算只有 16.7ms，会卡。
--   0.5  = 全图用 shader 像素边界（免费），放大后才用矢量（此时可见省少，约 2-4ms）。
--   这是「地图样式随缩放渐变」的做法：远看粗、近看细。
M.MIN_ZOOM = 0.5
-- 目标线宽（屏幕物理像素）
M.LINE_PX = 0.5
-- 编辑器里省界加粗（2026-11-22 用户："你的边界这个线能弄得粗一点吗
--   …不用改为平滑还是现在的这个横平竖直就可以"）。
--   只在编辑器生效：那里没有国家色，省界是唯一能看清分块的东西；
--   游戏内保持 1.6，避免盖住势力色。
M.EDITOR_LINE_PX = 4.0
-- 边界颜色（山河沙盘 rgb(28,19,13)）
M.COLOR = { 28, 19, 13, 200 }
-- 海岸线颜色（2026-12-06 用户："海岸线用蓝灰色区分"）
--   取 shader 的 coast_color (0.42,0.53,0.66) 换算成 0-255 = (107,135,168)
M.COAST_COLOR = { 107, 135, 168, 220 }
-- 🔴 2026-12-06：国界也走矢量层（用户："把国界也改成矢量层"）。
--   与省界同源，粗线压在细线上必然完全覆盖 —— 不会像 shader 那样错位/露像素。
--   颜色对齐 shader 的 border_color (0.22,0.20,0.18) = (56,51,46)
M.BORDER_COLOR = { 56, 51, 46, 235 }
M.BORDER_MUL = 2.2          -- 国界线宽 = 省界 × 2.2
-- 选中势力的国界色（金）。取 shader selected_tint 的金调
M.SEL_BORDER = { 214, 168, 70, 255 }

--- 绘制向量省界。
--- 调用方已完成 nvgSave / Translate / Scale(zoom)，所以这里单位是**地图逻辑坐标**。
---@param nvg table
---@param opts table {
---   zoom = number,                 -- 当前缩放（决定是否绘制、线宽换算）
---   visibleProvs = table[],        -- 视口内可见省（已剔除海洋）
---   visibleCount = number,
---   tracePolygon = function,       -- MapDrawUtils.tracePolygon
---   renderPoly = function,         -- 返回 prov.polygon
---   renderHoles = function,        -- 返回 prov.holes
---   editor = boolean|nil,          -- true = 编辑器，用加粗线宽 EDITOR_LINE_PX
--- }
---@return number drawn 实际描边的省数（诊断用）
function M.render(nvg, opts)
    local zoom = opts.zoom or 1
    if zoom < M.MIN_ZOOM then return 0 end

    local provs, count = opts.visibleProvs, opts.visibleCount or 0
    if count <= 0 then return 0 end

    local tracePolygon = opts.tracePolygon
    if not tracePolygon then return 0 end

    -- 线宽：目标物理像素 ÷ zoom = 地图逻辑坐标下的线宽
    --   缩小时 zoom 小 → 逻辑线宽大，但那时不画（MIN_ZOOM 挡住）。
    local targetPx = opts.editor and M.EDITOR_LINE_PX or M.LINE_PX
    local w = targetPx / math.max(0.01, zoom)
    if w < 0.2 then w = 0.2 end
    if w > 12.0 then w = 12.0 end

    local drawn = 0
    -- 当前势力归属：用于判断哪条边是国界（对面省份归属不同 = 国界）
    local function ownerOf(pid)
        local gs = opts.gameState
        if not gs then return nil end
        local live = gs.provinces and gs.provinces[pid]
        if not live then return nil end
        return live.ownerId
    end
    local selFaction = opts.selectedFaction

    for vi = 1, count do
        local prov = provs[vi]
        local poly = opts.renderPoly and opts.renderPoly(prov) or prov.polygon
        if poly and #poly >= 3 and not prov.isOcean then
            local n = #poly
            local coast = prov.coast
            local enbr = prov.enbr

            -- ① 内陆边：省界（细）整圈描一遍 —— 作为底
            nvgStrokeWidth(nvg, w)
            nvgStrokeColor(nvg, nvgRGBA(M.COLOR[1], M.COLOR[2], M.COLOR[3], M.COLOR[4]))
            local holes = opts.renderHoles and opts.renderHoles(prov) or prov.holes
            tracePolygon(nvg, poly, holes)
            nvgStroke(nvg)

            -- ② 海岸线边：蓝灰
            if coast and #coast > 0 then
                nvgStrokeWidth(nvg, w)
                nvgStrokeColor(nvg, nvgRGBA(M.COAST_COLOR[1], M.COAST_COLOR[2],
                    M.COAST_COLOR[3], M.COAST_COLOR[4]))
                nvgBeginPath(nvg)
                for _, ei in ipairs(coast) do
                    local a = poly[ei + 1]
                    local b = poly[(ei + 1) % n + 1]
                    if a and b then
                        nvgMoveTo(nvg, a[1], a[2])
                        nvgLineTo(nvg, b[1], b[2])
                    end
                end
                nvgStroke(nvg)
            end

            -- ③ 国界边：对面省份归属不同 → 用更粗的线**盖住**省界
            --   2026-12-06：山河沙盘的做法 —— 国界由矢量层画，
            --   与省界同源，粗线压在细线上天然完全覆盖，不会错位。
            if enbr and opts.gameState then
                local myOwner = ownerOf(prov.id)
                local selMine = selFaction ~= nil and myOwner ~= nil
                    and math.abs(myOwner - selFaction) < 0.5
                local hasBorder = false
                local hasSelBorder = false
                nvgBeginPath(nvg)
                for ei = 0, n - 1 do
                    local other = enbr[ei + 1]
                    if other and other > 0 then
                        local otherOwner = ownerOf(other)
                        local differ = (myOwner ~= otherOwner)
                        if differ then
                            local a = poly[ei + 1]
                            local b = poly[(ei + 1) % n + 1]
                            if a and b then
                                nvgMoveTo(nvg, a[1], a[2])
                                nvgLineTo(nvg, b[1], b[2])
                                hasBorder = true
                                if selMine then hasSelBorder = true end
                            end
                        end
                    end
                end
                if hasBorder then
                    nvgStrokeWidth(nvg, w * M.BORDER_MUL)
                    if hasSelBorder then
                        -- 选中势力：金边
                        nvgStrokeColor(nvg, nvgRGBA(M.SEL_BORDER[1], M.SEL_BORDER[2],
                            M.SEL_BORDER[3], M.SEL_BORDER[4]))
                    else
                        nvgStrokeColor(nvg, nvgRGBA(M.BORDER_COLOR[1], M.BORDER_COLOR[2],
                            M.BORDER_COLOR[3], M.BORDER_COLOR[4]))
                    end
                    nvgStroke(nvg)
                end
            end

            drawn = drawn + 1
        end
    end
    return drawn
end

return M
