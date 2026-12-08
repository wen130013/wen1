-- ============================================================================
-- MapCameraController.lua — 地图每帧更新（2026-10-10 从 MapRenderer.lua 拆出，145 行）
--
-- 拆分模式：install(MapWidget) 挂回方法；模块级常量/模块通过 setDeps 注入。
--
-- 内容：调试资源快捷键、键盘平移、视图模式切换（T）、拖动惯性滑行、
--   平滑缩放、捏合锚点重算、相机钳制、shader 层相机/LUT 同步。
--   ⚠️ 全是相机/输入状态更新，不读写 gameState 玩法数据。
-- ============================================================================

local M = {}

-- 注入的 MapRenderer 模块级依赖（install/setDeps 时填充）
---@type table<string, any>
local deps = {}

------------------------------------------------------------
-- Update (per-frame)
------------------------------------------------------------

function M.update(self, dt)
    self.elapsedTime_ = self.elapsedTime_ + dt

    -- 2026-11-15：**整块键盘快捷键已删除**（用户定："这些是很多年以前的了，现在没必要了"）。
    --   删掉的有：
    --     · 小键盘 1/3/4/5 = 资源注入（金/兵/名声/稳定）、R = 粮草
    --     · 小键盘 6 = 强制民变、小键盘 7 = 强制生育
    --     · S = 地图编辑器保存、ESC = 退出编辑模式
    --   删除理由：
    --     ① 手机上根本没有这些键 —— 玩家永远用不到
    --     ② MapEditor 的编辑模式**没有任何入口能进**（enterSelect/enterPaint 零调用），
    --        S 键存下的永远是"没改动过的地图"
    --     ③ 地图/势力编辑已由「剧本编辑器」（UI 面板，触摸可点）完整覆盖
    --   需要的调试能力改走测试脚本（tests/），不再挂在玩家输入上。

    -- Keyboard panning
    local speed = deps.CAM_PAN_SPEED * dt / self.zoom
    if input:GetKeyDown(KEY_UP) then
        self.camY = self.camY - speed
    end
    if input:GetKeyDown(KEY_DOWN) then
        self.camY = self.camY + speed
    end
    if input:GetKeyDown(KEY_LEFT) then
        self.camX = self.camX - speed
    end
    if input:GetKeyDown(KEY_RIGHT) then
        self.camX = self.camX + speed
    end

    -- Minimap toggle removed (M key freed)

    -- 2026-11-15：`T` 键（政治 ↔ 地形视图切换）已删除 ——
    --   右上角的「地形」按钮在做同一件事（GameCallbacks 里设 mapMode），
    --   手机上点得到；键盘快捷键属于多余的第二入口。

    -- ── 拖动中记录相机速度（供松手后的惯性）──
    if self.isDragging_ and self.prevCamX_ then
        local inv = 1.0 / math.max(dt, 0.001)
        local vx = (self.camX - self.prevCamX_) * inv
        local vy = (self.camY - self.prevCamY_) * inv
        self.flingVX_ = self.flingVX_ * 0.6 + vx * 0.4
        self.flingVY_ = self.flingVY_ * 0.6 + vy * 0.4
    end
    self.prevCamX_, self.prevCamY_ = self.camX, self.camY

    -- ── 松手惯性：指数衰减滑行（只对触摸生效，鼠标拖动无惯性）──
    if not self.isDragging_ and not self.pinchActive_ and self.dragFromTouch_ then
        local sp = math.sqrt(self.flingVX_ * self.flingVX_ + self.flingVY_ * self.flingVY_)
        if sp > deps.PAN_FLING_MIN then
            -- ⚠️ 方向必须与拖动一致：拖动时 camX 的增量就是速度方向 → 这里要「加」
            -- （2026-09-12 修：之前写成减号，松手后地图往反方向回弹）
            self.camX = self.camX + self.flingVX_ * dt
            self.camY = self.camY + self.flingVY_ * dt
            local k = math.exp(-deps.PAN_FLING_DECAY * dt)
            self.flingVX_ = self.flingVX_ * k
            self.flingVY_ = self.flingVY_ * k
            -- 速度上限：约 2.5 屏/秒，避免快速滑动后地图飞出去
            local pl = self:GetAbsoluteLayout()
            if pl and pl.w > 0 then
                local vmax = 2.5 * pl.w / math.max(self.zoom, 0.001)
                local sp2 = math.sqrt(self.flingVX_ * self.flingVX_ + self.flingVY_ * self.flingVY_)
                if sp2 > vmax then
                    local scale = vmax / sp2
                    self.flingVX_ = self.flingVX_ * scale
                    self.flingVY_ = self.flingVY_ * scale
                end
            end
        else
            self.flingVX_, self.flingVY_ = 0, 0
        end
    end

    -- ── 平滑缩放 ──
    local diff = self.targetZoom - self.zoom
    if math.abs(diff) > 0.001 then
        local t = 1.0 - math.exp(-deps.ZOOM_LERP_SPEED * dt)
        self.zoom = self.zoom + diff * t
    elseif self.zoom ~= self.targetZoom then
        self.zoom = self.targetZoom
    end

    -- ── 捏合锚点：每帧按「当前 zoom」重算相机 ──
    -- （旧实现按 targetZoom 算，而画面还在渐变 → 手指下的地点会漂）
    if self.pinchActive_ and self.pinchAnchorLogical_ and self.pinchAnchorScreen_ then
        local pl = self:GetAbsoluteLayout()
        if pl and pl.w > 0 and pl.h > 0 then
            local sx, sy = self.pinchAnchorScreen_.x, self.pinchAnchorScreen_.y
            self.camX = self.pinchAnchorLogical_.x - (sx - pl.x - pl.w * 0.5) / self.zoom
            self.camY = self.pinchAnchorLogical_.y - (sy - pl.y - pl.h * 0.5) / self.zoom
        end
    end

    self:_clampCamera()

    -- =====================================================================
    -- 🔧 P 社 shader 层同步：相机 + LUT（势力/地形变化时重建）
    -- =====================================================================
    if self.shaderRenderer then

        local l = self:GetAbsoluteLayout()
        -- NaN 防御（布局首帧可能返回 NaN，NaN 比较恒为 false）
        local lw, lh = (l and l.w) or 0, (l and l.h) or 0
        if not (lw == lw) or not (lh == lh) then lw, lh = 0, 0 end
        local viewW = lw > 0 and lw or 800
        local viewH = lh > 0 and lh or 600
        self.shaderRenderer:update(self.camX, self.camY, self.zoom, viewW, viewH)

        -- 3D 视口对齐到 widget 区域（否则地图会画到其它 deps.UI 面板范围外）
        if self.onSyncViewport and l and lw > 0 and lh > 0 then
            self.onSyncViewport(l.x, l.y, lw, lh)
        end

        -- 归属/地形/地图模式变化 → 重建 LUT 纹理
        self:_refreshLutIfNeeded()
    else
        -- 2026-11-09 2D 路线：没有 LUT，但**领土缓存照样要失效**
        --   （占领/战争改变领土后，国名中心必须重算，否则一直画在旧位置）。
        self:_refreshTerritoryIfNeeded()
    end
end


--- 把本模块方法挂回 MapWidget 主表
---@param mapWidget table MapWidget 表
function M.install(mapWidget)
    mapWidget.Update = M.update
end

--- 注入 MapRenderer 的模块级依赖（常量 + 模块）
---@param t table
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
