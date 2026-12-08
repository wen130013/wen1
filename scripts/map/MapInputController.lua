-- ============================================================================
-- MapInputController.lua — 地图输入处理（2026-10-10 从 MapRenderer.lua 拆出，332 行）
--
-- 拆分模式：install(MapWidget) 挂回方法；模块级常量/模块通过 setDeps 注入。
--   ⚠️ ZOOM_MIN / ZOOM_MAX 是**可变**的（换地图包时 refreshMapConstants 重赋值）
--   → 换包后必须重新 setDeps，否则滚轮缩放上下限用旧包的值。
--
-- 内容：鼠标/触摸按下、移动、抬起（拖拽判定／点击命中／涂抹／调军选目标／
--   军队旗标点选）、双指捏合、滚轮缩放、鼠标离开。
-- ============================================================================

local M = {}

--- 是否"左键/主触点"。
---   2026-11-22 实测（离屏打印）：引擎原始鼠标事件的 button = 0（0=左键），
---   而 UI 层触摸事件用 PointerEvent.Button.Left = MOUSEB_LEFT = 1.0。
---   只写 `event.button == MOUSEB_LEFT` 会让**鼠标路径永远进不来**
---   （编辑器里"点地图没反应、拖不动"就是这个）。
---   ⚠️ 这里不做兜底的"所有非右键都算左键"——右键要留给拖地图。
---@param event table
---@return boolean
local function isPrimaryButton(event)
    local b = event.button
    if b == nil then return false end
    -- 触屏：PointerEvent 明确标了 isTouch/pointerType，一律算主键
    if event.IsPrimaryAction and event:IsPrimaryAction() then
        -- IsPrimaryAction 已按 pointerType 判好：触屏恒真、鼠标判 Left
        return true
    end
    -- 鼠标：引擎原始事件 button=0（左键），UI 层事件 button=MOUSEB_LEFT(=1)
    return b == MOUSEB_LEFT or b == 0
end

-- 注入的 MapRenderer 模块级依赖（install/setDeps 时填充）
---@type table<string, any>
local deps = {}

-- 按下后移动超过这个距离才算"拖地图"，否则抬手算"点击"
-- ⚠️ 2026-09-18：原来是 5px —— 手机上手指点一下常会移动十几像素，
--    于是点击被吞、用户反馈"放到很大也点不了地区"。鼠标/触摸统一放宽到 14px。
local DRAG_THRESHOLD = 14

--- 当前触点数量
---@return integer
local function countTouches(self)
    local n = 0
    for _ in pairs(self.touchPoints_) do n = n + 1 end
    return n
end

--- 出现第二个触点 → 进入捏合：记录锚点（两指中点 + 其对应该地图逻辑点，用当前 zoom）
function M._maybeStartPinch(self)
    local tp = {}
    for _, p in pairs(self.touchPoints_) do tp[#tp + 1] = p end
    if #tp < 2 then return end
    local d = math.sqrt((tp[1].x - tp[2].x) ^ 2 + (tp[1].y - tp[2].y) ^ 2)
    if d <= 0 then return end
    local cx = (tp[1].x + tp[2].x) * 0.5
    local cy = (tp[1].y + tp[2].y) * 0.5
    local lx, ly = self:screenToLogical(cx, cy)
    self.pinchActive_        = true
    self.pinchStartDist_     = d
    self.pinchBaseZoom_      = self.zoom      -- 以当前（而非目标）缩放为基准，避免跳变
    self.pinchAnchorScreen_  = { x = cx, y = cy }
    self.pinchAnchorLogical_ = { x = lx, y = ly }
    self.pointerDown_        = false
    self.isDragging_         = false
end

--- 捏合中：比例按「起始距离」累计算目标缩放；锚点跟随两指中点（可同时平移）
function M._updatePinch(self)
    local tp = {}
    for _, p in pairs(self.touchPoints_) do tp[#tp + 1] = p end
    if #tp < 2 or not self.pinchStartDist_ or self.pinchStartDist_ <= 0 then return end
    local d = math.sqrt((tp[1].x - tp[2].x) ^ 2 + (tp[1].y - tp[2].y) ^ 2)
    if d <= 0 then return end
    self.targetZoom = deps.clamp(self.pinchBaseZoom_ * (d / self.pinchStartDist_), deps.ZOOM_MIN, deps.ZOOM_MAX)
    self.pinchAnchorScreen_ = { x = (tp[1].x + tp[2].x) * 0.5, y = (tp[1].y + tp[2].y) * 0.5 }
end

function M.OnPointerDown(self, event)
    deps.Widget.OnPointerDown(self, event)

    -- 记录触点（多指捏合用）
    local pid = event.pointerId or 0
    self.touchPoints_[pid] = { x = event.x, y = event.y }
    self.dragFromTouch_ = (pid ~= 0)
    self.flingVX_, self.flingVY_ = 0, 0          -- 触摸即停惯性
    if countTouches(self) >= 2 then
        self:_maybeStartPinch()
    end

    if isPrimaryButton(event) then
        -- 2026-11-22：地形笔刷模式（编辑器「笔刷搭世界」）。
        --   开启后左键不再是拖地图/选省，而是涂抹地形；右/中键仍可拖地图。
        --   返回 true = 已处理，后续逻辑全部跳过。
        if self.terrainBrushEnabled and self.onTerrainBrushDown
            and self.onTerrainBrushDown(event.x, event.y) then
            self.brushDown_ = true
            self.pointerDown_ = false
            self.isDragging_ = false
            return
        end

        -- 笔刷开启且回调已就绪时，按键已被上方的笔刷分支处理（返回了 true）；
        --   没处理（点到 UI 上等）就只吞掉本次点击，不拖相机。
        if self.terrainBrushEnabled and self.onTerrainBrushDown then
            return
        end

        -- 2026-11-15：MapEditor 编辑模式分支已删除（那套键盘编辑功能整个废弃，
        --   由「剧本编辑器」取代）。这里现在只剩单纯的拖动/涂抹逻辑。

        -- 涂抹模式：仅当按住起点落在"可涂省"上才进入涂抹（否则正常拖动地图）
        --   ⚠️ 2026-11-22：笔刷模式下且未启用涂抹时，左键不再拖动地图
        --      （否则刷地形时会顺手把相机拖走）。笔刷开启时**右/中键**仍可拖。
        if self.paintEnabled then
            local provId = self:getProvinceAtPoint(event.x, event.y)
            local pickable = provId and self.isPaintable and self.isPaintable(provId)
            self.paintStartPickable_ = pickable == true
            self.paintDown_ = self.paintStartPickable_
            self.painted_   = false
        end

        self.pointerDown_ = true
        self.isDragging_  = false
        self.dragStartX_  = event.x
        self.dragStartY_  = event.y
        self.lastDragX_   = event.x
        self.lastDragY_   = event.y
    end
end

---@param event PointerEvent
function M.OnPointerMove(self, event)
    deps.Widget.OnPointerMove(self, event)

    self.pointerX_ = event.x
    self.pointerY_ = event.y

    -- 更新触点位置
    local pid = event.pointerId or 0
    if self.touchPoints_[pid] then
        self.touchPoints_[pid].x = event.x
        self.touchPoints_[pid].y = event.y
    end

    -- 双指捏合：事件里只更新触点，缩放/锚点交给 Update 按帧统一计算
    -- （触摸事件一帧可能到多次，直接算会抖）
    if self.pinchActive_ then
        self:_updatePinch()
        self.pointerDown_ = false
        self.isDragging_ = false
        return
    end
    if countTouches(self) >= 2 then
        self:_maybeStartPinch()
        return
    end
    self.lastPinchDist_ = nil

    -- 地形笔刷：按下后拖动 = 连续刷（Left 已由 OnPointerDown 吃掉，这里也接双保险）
    if self.brushDown_ and self.onTerrainBrushMove then
        self.onTerrainBrushMove(event.x, event.y)
        return
    end

    if self.pointerDown_ then
        -- 2026-11-15：MapEditor 编辑模式分支已删除（见文件上方说明）。

        -- 和平条约涂抹：按住拖动时连续刷选可索取省（仅加选，不拖相机）
        if self.paintDown_ then
            local provId = self:getProvinceAtPoint(event.x, event.y)
            if provId and self.onPaintProvince then
                self.onPaintProvince(provId, true)   -- forceSelect: 涂抹只加选
                self.painted_ = true
            end
            return
        end

        if not self.isDragging_ then
            local dx = event.x - self.dragStartX_
            local dy = event.y - self.dragStartY_
            if dx * dx + dy * dy > DRAG_THRESHOLD * DRAG_THRESHOLD then
                self.isDragging_ = true
            end
        end

        if self.isDragging_ then
            local dx = event.x - self.lastDragX_
            local dy = event.y - self.lastDragY_
            self.camX = self.camX - dx / self.zoom
            self.camY = self.camY - dy / self.zoom
            self.lastDragX_ = event.x
            self.lastDragY_ = event.y
        end
    else
        -- Not pressing → update hover（同步到 shader 高亮）
        -- ⚠️ 悬停染亮默认关闭（2026-08-31 用户要求）；如要开启，传入 props.hoverHighlight = true
        self.hoveredProvinceId = self:getProvinceAtPoint(event.x, event.y, false)
        if self.shaderRenderer and self.hoverHighlight then
            self.shaderRenderer:setHover(self.hoveredProvinceId)
        end
    end
end

-- 旗标点击 → 打开对应详情（战斗／驻军／军队），不建立第二套军令操作。
function M._selectArmyBadge(self, r)
    local handled = false
    if r.battle and self.onBattleClick then
        handled = self.onBattleClick(r.battle, r.provId) ~= false
    elseif r.provId and self.onGarrisonClick then
        handled = self.onGarrisonClick(r.provId) ~= false
    elseif r.army and self.onArmyClick then
        self.onArmyClick(r.army)
        handled = true
    end
    if handled then
        self.selectedArmy_ = r.army
        self.selectedGarrison_ = r.provId
    end
    return handled
end

---@param event PointerEvent
function M.OnPointerUp(self, event)
    deps.Widget.OnPointerUp(self, event)

    -- 地形笔刷：抬手 = 结束笔画（重算河流阈值等收尾）
    if self.brushDown_ then
        self.brushDown_ = false
        if self.onTerrainBrushUp then self.onTerrainBrushUp() end
        if isPrimaryButton(event) then return end
    end

    -- ⚠️ deps.UI 遮挡（2026-09-19 用户："我点那个上面不会透过这个框直接点到后边的领土"）：
    --   点击落在浮层面板上时直接吞掉，不选省（否则点弹窗会把后面的省份选中）
    if isPrimaryButton(event) and self.pointerBlockCheck
        and self.pointerBlockCheck(event.x, event.y) then
        self.pointerDown_ = false
        self.isDragging_ = false
        return
    end

    -- 清除触点；全部抬起 → 结束捏合（拖动速度保留给惯性滑行）
    local pid = event.pointerId or 0
    self.touchPoints_[pid] = nil
    if countTouches(self) == 0 then
        self.lastPinchDist_      = nil
        self.pinchActive_        = false
        self.pinchStartDist_     = nil
        self.pinchBaseZoom_      = nil
        self.pinchAnchorScreen_  = nil
        self.pinchAnchorLogical_ = nil
    end

    if isPrimaryButton(event) then
        if self.pointerDown_ and not self.isDragging_ then
            -- 军队点击**优先**（2026-09-23）：旗标热区命中 → 开军队面板，不再选省。
            --   * 行军中的军队（r.army）同样可点（AoH3 痛点：移动中点不到）
            --   * 省上的驻军旗（r.provId）也走这里：旗面常压到邻省，不能穿透去选省
            --   倒序：后画的牌子在上层，重叠时点到的是眼睛看到的那面旗。
            if (self.onArmyClick or self.onGarrisonClick or self.onBattleClick) and self._armyHitRects_ then
                for i = #self._armyHitRects_, 1, -1 do
                    local r = self._armyHitRects_[i]
                    if event.x >= r.x and event.x <= r.x + r.w
                        and event.y >= r.y and event.y <= r.y + r.h then
                        if self:_selectArmyBadge(r) then
                            self.pointerDown_ = false
                            self.isDragging_ = false
                            return
                        end
                        break
                    end
                end
            end
            -- 没点到军队 → 取消军队高亮（发光只属于"当前点中的那面旗"）
            self.selectedArmy_     = nil
            self.selectedGarrison_ = nil
            local provId = self:getProvinceAtPoint(event.x, event.y)

            -- 2026-11-15：MapEditor 的 select/paint 分支已删除（编辑功能整体废弃）。

            -- 和平条约涂抹：
            --   按住拖动 → 已在 OnPointerMove 连续刷选（painted_=true），松开时不再触发单击
            --   单击（未拖）→ 交给当前涂抹模式处理
            if self.paintEnabled then
                if not self.painted_ then
                    if provId and self.onPaintProvince then
                        self.onPaintProvince(provId)
                    end
                end
            elseif self.armyMoveMode then
                -- 任意省模式（2026-09-26）：点哪走哪（内部 BFS 寻路）；
                --   旧模式只认 armyMoveTargets 里的相邻省。
                local valid = provId and (self.armyMoveAnyTarget or self.armyMoveTargets[provId])
                if valid and provId ~= self.armyMoveFrom then
                    if self.onArmyMoveTarget then
                        self.onArmyMoveTarget(self.armyMoveFrom, provId)
                    end
                end
                self:exitArmyMoveMode()
            else
                -- 选择粒度（2026-09-18 用户口径 · 两段式）：
                --   远视角第一下 = 选国家；已选该国的前提下再点内部 = 选那块省；近视角直接选省
                --   沙漠废土/海洋 → 清空选择（不选中、不高亮、不弹面板，2026-09-01 规则保留）
                local level = self:_resolveSelectionLevel(provId)
                local selId = level and provId or nil
                self:setSelectedProvince(selId, level)
                if self.onProvinceClick then
                    self.onProvinceClick(selId)
                end
            end
        end
        self.pointerDown_ = false
        self.isDragging_  = false
        self.paintDown_ = false   -- 涂抹结束复位
        if self.paintEnabled and self.onPaintEnd then self.onPaintEnd() end
    end
end

function M.OnMouseLeave(self)
    self.hoveredProvinceId = nil
    if self.shaderRenderer then
        self.shaderRenderer:setHover(nil)
    end
    self.pointerDown_ = false
    self.isDragging_  = false
    self.paintDown_ = false
    self.touchPoints_ = {}
    self.lastPinchDist_ = nil
end

function M.OnWheel(self, dx, dy)
    local factor = 1.0
    if dy > 0 then
        factor = deps.ZOOM_FACTOR
    elseif dy < 0 then
        factor = 1.0 / deps.ZOOM_FACTOR
    else
        return
    end

    local newTarget = deps.clamp(self.targetZoom * factor, deps.ZOOM_MIN, deps.ZOOM_MAX)
    if newTarget == self.targetZoom then return end

    self.targetZoom = newTarget

    -- Zoom TOWARD the cursor
    local l = self:GetAbsoluteLayout()
    if l and self.pointerX_ and self.pointerY_ then
        local mx = self.pointerX_
        local my = self.pointerY_
        local halfW = l.w * 0.5
        local halfH = l.h * 0.5
        local lx = (mx - l.x - halfW) / self.zoom + self.camX
        local ly = (my - l.y - halfH) / self.zoom + self.camY
        self.camX = lx - (mx - l.x - halfW) / newTarget
        self.camY = ly - (my - l.y - halfH) / newTarget
    end

    self:_clampCamera()
end


--- 把本模块方法挂回 MapWidget 主表
---@param mapWidget table MapWidget 表
function M.install(mapWidget)
    mapWidget._maybeStartPinch = M._maybeStartPinch
    mapWidget._updatePinch     = M._updatePinch
    mapWidget.OnPointerDown    = M.OnPointerDown
    mapWidget.OnPointerMove    = M.OnPointerMove
    mapWidget._selectArmyBadge = M._selectArmyBadge
    mapWidget.OnPointerUp      = M.OnPointerUp
    mapWidget.OnMouseLeave     = M.OnMouseLeave
    mapWidget.OnWheel          = M.OnWheel
end

--- 注入 MapRenderer 的模块级依赖（常量 + 模块）
---@param t table
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
