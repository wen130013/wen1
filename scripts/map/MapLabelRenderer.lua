-- ============================================================================
-- MapLabelRenderer.lua — 地图标签渲染（2026-10-10 从 MapRenderer.lua 拆出，144 行）
--
-- 拆分模式：install(MapWidget) 挂回方法；模块级常量/helper 通过 setDeps 注入。
--
-- 内容：省名标签（地区模式）＋ 国名标签（EU4 式三件套：面积门槛／字号随缩放／碰撞避让），
--   两者都会避让军队牌（_labelHitsArmy）。
-- ============================================================================

local M = {}

-- 注入的 MapRenderer 模块级依赖（install/setDeps 时填充）
---@type table<string, any>
local deps = {}

---@param nvg table
---@param l table absolute layout {x, y, w, h}
---@param visibleProvs table array of visible land provinces
---@param visibleCount number
---@param zoom number
function M.renderLabels(self, nvg, l, visibleProvs, visibleCount, zoom)
    local gs = self.gameState
    local mapMode = gs and gs.mapMode or "political"
    -- 2026-09-01 地图模式：省名只在"地区"模式显示；
    --   政治模式只显示国名（省名留给地区模式），war/ally 只显示国名
    -- 2026-09-16 用户："显示资源的同时为什么还会显示其他的" → 资源模式**不再叠省名**
    --   （资源模式 = 纯数据覆盖层：省名会跟"金X 粮Y"的名牌糊在一起）
    local showProvinceNames = (mapMode == "region")
    local focusedId = self.hoveredProvinceId or self.selectedProvinceId
    local showNames  = zoom >= deps.LABEL_MIN_ZOOM
    local showFocused = zoom >= deps.LABEL_FOCUS_MIN_ZOOM

    -- 捏合缩放时先不画省名（手机上明显省帧；松手后立刻恢复）
    if self.pinchActive_ then return end
    if (not showNames and not (showFocused and focusedId)) and zoom < deps.CAPITAL_MIN_ZOOM then
        return
    end

    if not self:_ensureFont(nvg) then return end

    local minArea = (zoom >= 0.9) and deps.LABEL_MIN_AREA_SMALL or deps.LABEL_MIN_AREA

    -- 省名字号（2026-10-25 改，用户："地区的名字随着拉远拉近它也会变大变小，
    --   这样才能保证它一直在这个区块里"）：
    --   ⚠️ 原来 clamp 到 [11,16] —— 缩到 0.55 倍以下字就不再变小，
    --      于是文字相对区块越来越大、溢出到邻省。现在**纯随 zoom**，
    --      只保留一个极小的可读下限（4px），保证任何倍率都不会撑破区块。
    --   0.16（全图）→ 4px；0.5 → 9px；1.0 → 18px；2.0 → 30px（上限 30 防止大得过火）
    local nameSize = math.max(4, math.min(30, zoom * 18))

    -- Province names + garrison numbers
    if showProvinceNames and (showNames or showFocused) then
        for vi = 1, visibleCount do
            local prov = visibleProvs[vi]
            -- 沙漠省不显示名字（外围荒地/废土无名）
            local liveProv = self.gameState and self.gameState.provinces[prov.id]
            if not prov.isOcean and not prov.isWasteland
               and not (liveProv and liveProv.isWasteland) and prov.center then
                local bb = deps.spatialIdx:getAABB(prov.id)
                local area = 0
                if bb then
                    area = (bb.maxX - bb.minX) * (bb.maxY - bb.minY) * zoom * zoom
                end
                local isFocused = (prov.id == self.selectedProvinceId)
                -- 2026-09-01: 省名常显（AoH3 式）——大面积省平时直接显示，
                -- 选中省强制显示；省名下方的驻军数字已由"旗帜+数字"标识取代，不再重复绘制
                local wantName = showNames and (area >= minArea or isFocused)
                if wantName then
                    local cx, cy = prov.center[1], prov.center[2]
                    local sx, sy = self:logicalToScreen(cx, cy)
                    if sx >= l.x - 60 and sx <= l.x + l.w + 60
                       and sy >= l.y - 24 and sy <= l.y + l.h + 24 then
                        local size = isFocused and (nameSize + 2) or nameSize
                        -- 2026-10-25：省名**回到省的真实几何中心**（用户："这个名字绝对不能
                        --   偏离，它是相当于紧贴在这个地区才对"）。
                        --   之前为躲军旗把名字上移 22px —— 那会让名字离开地理中心，
                        --   远看就像"跑到别处去了"。名字必须钉在省中心，这是硬要求。
                        --   军旗则改到名字下方（见 ArmyBadgeRenderer 的 GARRISON_DY），
                        --   让开文字而不是推开文字。
                        local NAME_DY = 0
                        -- ⚠️ 空名省份不画标签（2026-11-07）：
                        --    春秋包等生成的省份暂时没有名字，空字符串会画出空标签，
                        --    白白消耗一次文本绘制。
                        if prov.name and prov.name ~= "" then
                            self:_drawLabel(nvg, sx, sy + NAME_DY, prov.name, size, deps.LABEL_INK)
                        end
                    end
                end
            end
        end
    end

    -- Capital markers + faction names（地区/资源模式不显示国名）
    if zoom >= deps.CAPITAL_MIN_ZOOM and mapMode ~= "region" and mapMode ~= "resource" then
        M.renderCapitals(self, nvg, l, zoom)
    end
end

--- 渲染各国国名（EU4 式三件套）：
---  1. 领土屏幕面积 >= deps.FACTION_LABEL_MIN_AREA 才显示（拉远小国名消失）
---  2. 字号随缩放 12-18px
---  3. 标签碰撞避让：重叠时隐藏面积较小的国名（先画大的）
---@param nvg table
---@param l table absolute layout
---@param zoom number
function M.renderCapitals(self, nvg, l, zoom)
    -- ⚠️ 2026-10-27 修（用户："放大和缩小国家的名字会消失，松手时它会出现"）：
    --   根因 = **缩放是平滑插值**（MapCameraController 每帧把 self.zoom 往 targetZoom 靠），
    --   而国名可见性用**硬阈值**判（zoom < 0.20 直接 return、area < 700 直接跳过）。
    --   捏合过程中 zoom 一路变化 → 反复跨过阈值 → 名字整片闪没；松手后 zoom 停在
    --   targetZoom（往往刚好在阈值之上）→ 名字又出现。
    --
    --   修法：给阈值加**迟滞（hysteresis）**——进入用严格门槛，退出用更宽松的门槛。
    --   这样 animation 途中不会来回跳，松手后也不需要"恰好超过"才显示。
    --   self._capShown_ 记录上一帧是否在显示，作为迟滞状态。
    local minZoomIn  = deps.FACTION_LABEL_MIN_ZOOM            -- 进入门槛（严）
    local minZoomOut = deps.FACTION_LABEL_MIN_ZOOM * 0.75     -- 退出门槛（松 25%）
    local threshold = self._capShown_ and minZoomOut or minZoomIn
    local shown = zoom >= threshold
    self._capShown_ = shown
    if not shown then return end
    -- ⚠️ 2026-10-22 移除 MAX_ZOOM 上限（用户："到了近处却又不显示了，别的游戏是怎么回事"）。
    --   原设计"放大 = 看省细节 → 国名让位"是**为省地方**做的取舍，但 EU4/CK3
    --   都是放大后国名继续显示、字号跟着变大。现在改成同样行为：
    --   不再隐去，改由字号上限（FACTION_LABEL_SIZE_MAX_NEAR）和面积门槛自然收敛。
    local list = self:_buildTerritoryCenters()
    local gs = self.gameState

    -- 收集满足面积/视口条件的国名,按领土屏幕面积从大到小排序
    local items = {}
    for ci = 1, #list do
        local item = list[ci]
        local fid = item.factionId
        local live = gs and gs.factions and gs.factions[fid]
        if live and live.alive ~= false and item.bbox then
            local bw = (item.bbox.maxX - item.bbox.minX) * zoom
            local bh = (item.bbox.maxY - item.bbox.minY) * zoom
            local area = bw * bh
            -- ⚠️ 2026-10-22：另外存一份**逻辑面积**（不含 zoom）。
            --   字号系数必须用它 —— 否则字号会被 zoom 影响两次
            --   （baseSize 一次 + 面积系数一次），放大时字会失控地暴涨。
            local lw = item.bbox.maxX - item.bbox.minX
            local lh = item.bbox.maxY - item.bbox.minY
            local logicalArea = lw * lh
            -- ⚠️ 2026-10-27 面积门槛也加迟滞：缩放动画中 area = 宽×高×zoom² 变化很快，
            --   硬门槛会让国名在捏合时反复"出现→消失→出现"。
            --   进入用 700，已显示则退到 490 才隐藏（松 30%），避免抖动。
            self._capAreaShown_ = self._capAreaShown_ or {}
            local wasShown = self._capAreaShown_[fid] == true
            local areaThreshold = wasShown and (deps.FACTION_LABEL_MIN_AREA * 0.7)
                or deps.FACTION_LABEL_MIN_AREA
            local areaOk = area >= areaThreshold
            self._capAreaShown_[fid] = areaOk
            if areaOk then
                local sx, sy = self:logicalToScreen(item.center[1], item.center[2])
                if sx >= l.x - 60 and sx <= l.x + l.w + 60
                   and sy >= l.y - 30 and sy <= l.y + l.h + 30 then
                    local r, g, b = self:_factionColorById(fid)
                    items[#items + 1] = {
                        fid = fid,
                        name = self:_factionName(fid),
                        sx = sx, sy = sy, area = area, logicalArea = logicalArea,
                        r = r, g = g, b = b,
                    }
                end
            end
        end
    end
    table.sort(items, function(a, b) return a.area > b.area end)

    -- 字号（2026-10-22 改）：**基础字号随 zoom，再按国家领土面积缩放**。
    --   用户："如果一个国（领土）太小我们可以让它自己变小点，并不一定让所有字同样大"
    --   —— 这正是 EU4/CK3 的做法：大国用大字、小国用小字，小国才不会挤成一团。
    --
    --   基础字号：zoom 0.20→16px，zoom 1.0→30px，zoom 2.5+→封顶 56px
    local baseSize = math.floor(11 + zoom * 19)
    baseSize = math.max(deps.FACTION_LABEL_SIZE_MIN,
                        math.min(deps.FACTION_LABEL_SIZE_MAX_NEAR, baseSize))

    -- 面积系数（用**逻辑面积**，不含 zoom → 与缩放无关，纯看国家大小）：
    --   实测逻辑面积（eu4 包，包围盒）：
    --     周(1省) 4,134 ｜ 卫(3省) 8,316 ｜ 晋(4省) 21,744
    --     秦(5省) 33,807 ｜ 燕(7省) 31,000 ｜ 楚(15省) 67,620
    --   ⚠️ 基准值必须取这个量级（3 万）。上一版写 1,000,000 大了 20~250 倍
    --      → 所有国家 sqrt 后都远小于下限 → 全被钳到 0.5 → 字一样小
    --      （用户："又全都是一样的小"）。
    --   用 sqrt：面积 4 倍 → 字号 2 倍；夹在 [0.55, 1.5]。
    local AREA_REF = 30000
    -- 碰撞避让（AABB）：重叠则跳过较小的（已按面积降序,后面的更小）
    local placed = {}
    for ci = 1, #items do
        local it = items[ci]
        local areaScale = math.sqrt((it.logicalArea or 0) / AREA_REF)
        if areaScale > 1.5 then areaScale = 1.5 end
        if areaScale < 0.55 then areaScale = 0.55 end
        local size0 = math.max(8, math.floor(baseSize * areaScale + 0.5))

        local chars = deps.utf8 and deps.utf8.len(it.name) or #it.name

        local size = size0
        local w = chars * size * 0.95 + 6
        local h = size * 1.25

        -- ⚠️ 2026-10-22 撤销"挪位避让"+"缩小重试"（用户两次反馈）：
        --   ① "随着镜头放大缩小这些字在瞬移" —— 挪位步长跟着字号走，缩放时跳档
        --   ② "放大之后名字反而变小" —— 「放不下就缩」在放大时被触发
        --
        --   现在：**字号只由 zoom 和领土面积决定**，与碰撞无关；
        --   位置只由领土决定，与缩放无关。放不下就这帧不画（下一帧条件不变，
        --   不会闪烁跳动）。国名重叠宁可少显示一个，也不能让字号乱跳。
        --
        --   ⚠️ 2026-10-22 再改：**不再避让军队牌**（照 P 社 Clausewitz 引擎）。
        --     渲染顺序本来就是"军队 → 省名/国名 → UI"，标签天然在上层。
        --     原来还额外查 _labelHitsArmy → 被旗子挡住的国名整片消失。
        --     现在只保留"国名之间不互相重叠"的判定（那个是必要的，否则字叠字读不清）。
        local collide = false
        for pi = 1, #placed do
            local p = placed[pi]
            if it.sx + w * 0.5 > p.x - p.w * 0.5 and it.sx - w * 0.5 < p.x + p.w * 0.5
               and it.sy + h * 0.5 > p.y - p.h * 0.5 and it.sy - h * 0.5 < p.y + p.h * 0.5 then
                collide = true
                break
            end
        end

        if not collide then
            self:_drawLabel(nvg, it.sx, it.sy, it.name, size,
                deps.FACTION_LABEL_FILL, deps.FACTION_LABEL_STROKE, deps.FACTION_LABEL_STROKE_W)
            placed[#placed + 1] = { x = it.sx, y = it.sy, w = w, h = h }
        end
    end
end


--- 把本模块方法挂回 MapWidget 主表
---@param mapWidget table MapWidget 表
function M.install(mapWidget)
    mapWidget._renderLabels   = M.renderLabels
    mapWidget._renderCapitals = M.renderCapitals
end

--- 注入 MapRenderer 的模块级依赖（常量 + helper）
---@param t table
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
