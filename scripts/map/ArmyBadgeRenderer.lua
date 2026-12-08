-- ============================================================================
-- ArmyBadgeRenderer.lua — 地图军队标识渲染（2026-10-10 从 MapRenderer.lua 拆出）
--
-- 拆分模式：导出 install(MapWidget) 把方法挂回 MapWidget 表；
-- 依赖的模块级 helper（polygonCentroid / labelTextWidth）通过 init(ctx) 注入。
--
-- 内容：行军旗标（同点纵向排成一列）／战斗行（攻守双旗+双剑）／各省驻军旗。
--   本模块只**读** gameState 并绘制，不改军队／驻军／战斗数据。
-- ============================================================================

local UI         = require("urhox-libs/UI")
local ImageCache = require("urhox-libs/UI/Core/ImageCache")
local GameConfig = require("config.GameConfig")
local GameState  = require("core.GameState")

local M = {}

-- 注入的 MapRenderer 模块级 helper（init 时赋值）
local polygonCentroid
local labelTextWidth

------------------------------------------------------------
-- 屏幕空间军队标识（2026-09-01）：固定屏幕尺寸，放大不模糊
--   * 移动中军队：按游戏／现实双时间门槛定位
--   * 同点军情：纵向排成一列，每支各一面旗＋自己的兵力数字
--   * 各省驻军：分级显示（zoom≥0.8 大兵力，≥1.2 全部）
--   * 交战中：攻守双方旗面+国名+数字 + 交叉剑 + 绿/红进度条
------------------------------------------------------------

---@param nvg table
---@param l table absolute layout {x, y, w, h}
---@param zoom number
---@param visibleProvs table array of visible land provinces
---@param visibleCount number
function M.renderArmyBadges(self, nvg, l, zoom, visibleProvs, visibleCount)
    local gs = self.gameState
    if not gs then return end
    local pf = gs.playerFactionId

    -- 本帧所有军队牌/战斗行的屏幕矩形（每帧重建）→ 给标签层做避让用
    self._armyRects_ = {}
    -- 本帧军队旗标的**点击热区**（带 army 引用）→ OnPointerUp 命中用（2026-09-23 军队面板）
    self._armyHitRects_ = {}

    local function badgeSize(scale)
        return math.max(12, math.floor(41 * scale + 0.5)),
            math.max(10, math.floor(28 * scale + 0.5))
    end

    -- 数字完整宽度也纳入点击区；不能只判断旗布矩形。
    local function badgeBounds(size, sx, sy, scale, align)
        local w, h = badgeSize(scale)
        local fs = math.max(8, math.floor(10 * scale + 0.5))
        local numW = UI.MeasureTextWidth(tostring(size), fs, "sans")
        return { x = align == "right" and sx - numW - 8 or sx - 4,
            y = sy - 4, w = w + numW + 12, h = h + 8 }
    end

    -- 画一个军队标识（屏幕坐标，固定尺寸：旗面 46×22，名字在旗面内，数字在外侧）
    ---@param factionId number|nil
    ---@param size number
    ---@param sx number 旗面左上角屏幕 x
    ---@param sy number 旗面左上角屏幕 y
    ---@param align string|nil "left"=数字在旗右侧（默认）；"right"=数字在旗左侧（战斗行守方用）
    ---@param align string|nil "left"=数字在旗右侧（默认）；"right"=数字在旗左侧（战斗行守方用）
    ---@param shape string|nil "army"=牙旗（军队，默认）| "war"=大纛（战斗/战争）
    ---@param scale number|nil 旗标缩放（小省用 <1，避免旗子溢出到邻省）
    ---@param stackDy number|nil 纵向排布的行距（同点多支部队各占一行，0=不排）
    local function drawBadge(factionId, size, sx, sy, align, shape, scale, stackDy)
        local f = gs.factions and gs.factions[factionId]
        local color = f and f.color or { 150, 150, 150, 255 }
        local name = f and f.name or "?"
        shape = shape or "army"
        scale = scale or 1.0
        -- 旗面尺寸按素材比例：牙旗旗面 371:251（横）、大纛旗面 230:428（竖）
        local w, h
        if shape == "war" then
            h = 30; w = math.floor(h * 230 / 428 + 0.5)     -- 16
        else
            h = 28; w = math.floor(h * 371 / 251 + 0.5)     -- 41
        end
        -- 应用缩放（2026-09-29 用户："一个区块一个，可是这个样子不行"）
        --   小省的旗子会**溢出到邻省**，看起来像跑错地方了
        w = math.max(12, math.floor(w * scale + 0.5))
        h = math.max(10, math.floor(h * scale + 0.5))
        -- 记下这块牌子占的屏幕矩形 → 后面的省名/国名标签**避开它**
        --   （2026-09-17 用户："军队和国名重叠了"；EU4/HOI4 的做法：军队牌优先，
        --     省名遇到部队就让位，而不是两层糊在一起）
        self._armyRects_ = self._armyRects_ or {}
        self._armyRects_[#self._armyRects_ + 1] = {
            x = (align == "right") and (sx - 38) or sx,
            y = sy - 3 + (stackDy or 0),
            w = w + 38,
            h = h + 6,
        }
        -- 旗面：AI 纯白素材 → nvgImagePatternTinted 染势力色
        local clothH = ImageCache.Get("image/flags/" .. shape .. "_cloth.png")
        if clothH and clothH > 0 then
            nvgBeginPath(nvg)
            nvgRect(nvg, sx, sy, w, h)
            nvgFillPaint(nvg, nvgImagePatternTinted(nvg, sx, sy, w, h, 0, clothH,
                nvgRGBA(color[1], color[2], color[3], 245)))
            nvgFill(nvg)
        else
            -- 素材没就绪：退回纯色块（保证地图永远有军队标识）
            nvgBeginPath(nvg)
            nvgRoundedRect(nvg, sx, sy, w, h, 3)
            nvgFillColor(nvg, nvgRGBA(color[1], color[2], color[3], 240))
            nvgFill(nvg)
        end
        -- 边：玩家军队金色，其他白
        nvgBeginPath(nvg)
        nvgRoundedRect(nvg, sx, sy, w, h, 2)
        if factionId == pf then
            nvgStrokeColor(nvg, nvgRGBA(255, 200, 50, 255))
        else
            nvgStrokeColor(nvg, nvgRGBA(255, 255, 255, 170))
        end
        nvgStrokeWidth(nvg, 1.2)
        nvgStroke(nvg)
        -- 国名（旗面内居中，1 字大、2 字小）+ 兵力数字（旗面外侧）
        if self:_ensureFont(nvg) then
            nvgFontFace(nvg, "sans")
            nvgTextAlign(nvg, NVG_ALIGN_CENTER)
            local nmLen = #name
            local nmFont = (nmLen >= 6) and 10 or 15      -- 汉字 3 字节：2 字 = 6 字节
            nmFont = math.max(8, math.floor(nmFont * scale + 0.5))   -- 随旗标一起缩
            nvgFontSize(nvg, nmFont)
            -- 描边：靛青投在旗面左上一层，保证亮色旗也读得清
            nvgFillColor(nvg, nvgRGBA(20, 16, 12, 160))
            nvgText(nvg, sx + w / 2 + 1, sy + h / 2 + 5, name)
            nvgFillColor(nvg, nvgRGBA(255, 255, 255, 245))
            nvgText(nvg, sx + w / 2, sy + h / 2 + 4, name)
            nvgFontSize(nvg, math.max(8, math.floor(10 * scale + 0.5)))
            nvgFillColor(nvg, nvgRGBA(255, 255, 255, 230))
            if align == "right" then
                nvgTextAlign(nvg, NVG_ALIGN_RIGHT)      -- 数字在旗左侧（右对齐到旗左边）
                nvgText(nvg, sx - 4, sy + h * 0.8, tostring(size))
            else
                nvgTextAlign(nvg, NVG_ALIGN_LEFT)
                nvgText(nvg, sx + w + 4, sy + h * 0.8, tostring(size))
            end
        end
    end

    -- 选中军队的**沿形金光**（2026-09-23 用户："不要动态的光源…也不要金框…
    --   沿着这个边加一个金光"）：
    --   做法 = 用**同一张旗面素材**放大、染金，垫在旗面**下层**。
    --   因为用的是旗子自己的图，露出来的金边**完全贴合旗形**——牙旗右侧的 V 形燕尾、
    --   大纛的竖幅都跟得上，不需要轮廓数据，也不会出现"矩形框套不住 V 口"的露馅。
    --   三层由外到内（外圈淡、内圈浓）= 静态光晕；**不做呼吸脉冲**。
    ---@param sx number 旗面左上角屏幕 x
    ---@param sy number 旗面左上角屏幕 y
    ---@param w number 旗面宽
    ---@param h number 旗面高
    ---@param shape string|nil "army"=牙旗（默认）| "war"=大纛
    local function drawSelectGlow(sx, sy, w, h, shape)
        local clothH = ImageCache.Get("image/flags/" .. (shape or "army") .. "_cloth.png")
        if not clothH or clothH <= 0 then return end
        local layers = { { 1.18, 88 }, { 1.10, 110 }, { 1.05, 130 } }
        for i = 1, #layers do
            local k, a = layers[i][1], layers[i][2]
            local gw, gh = w * k, h * k
            local gx, gy = sx - (gw - w) * 0.5, sy - (gh - h) * 0.5
            nvgBeginPath(nvg)
            nvgRect(nvg, gx, gy, gw, gh)
            nvgFillPaint(nvg, nvgImagePatternTinted(nvg, gx, gy, gw, gh, 0, clothH,
                nvgRGBA(255, 206, 92, a)))
            nvgFill(nvg)
        end
    end

    -- 屏幕坐标是否在视口附近（带边距，防止边缘标识突然消失）
    ---@param sx number
    ---@param sy number
    ---@return boolean
    local function onScreen(sx, sy)
        return sx > l.x - 80 and sx < l.x + l.w + 80
           and sy > l.y - 60 and sy < l.y + l.h + 60
    end

    -- 移动中军队：直接按双时间进度定位，暂停或重复绘制不会继续追赶位置。
    -- 2026-09-23：军队旗标改为**所有视图模式**都显示（用户："这个军队他是可以点击的，这不就像
    --   历史时代3吗" —— AoH3 的坑正是"区域视图下移动中的军队点不到"）；拉太远仍隐藏。
    local armyDraws = {}
    if zoom >= 0.5 then
        for _, army in pairs(gs.armies or {}) do
            local fromId = army.from or army.fromProvinceId
            local toId   = army.to or army.toProvinceId
            local total  = army.totalHours or 72
            local t = 0
            if total > 0 then
                t = math.min(1, math.max(0, (army.progress or 0) / total))
            end
            -- 与 updateArmies 一致：游戏时长和现实保底都完成才算到达。
            -- 旧档缺 realElapsed 按 0 处理；保底为 0 时仍只按游戏进度。
            local minReal = GameConfig.Military.MIN_MARCH_REAL_SEC
            if minReal > 0 then
                local realT = math.min(1, math.max(0, (army.realElapsed or 0) / minReal))
                t = math.min(t, realT)
            end
            local fromProv = self:_findProvince(fromId)
            local toProv   = self:_findProvince(toId)
            -- 战争迷雾（2026-09-24）：别国军队只在"看得见的省"里才画。
            --   行军中的部队跨两个省 → 出发地或目的地任一可见就可见
            --   （否则会出现"军队走到迷雾里就凭空消失/又凭空出现"的观感）。
            --   自己的军队永远可见（GameState.isArmyVisible 内部已保证）。
            local armyVisible = true
            if gs.isArmyVisible then
                armyVisible = gs.isArmyVisible(army.factionId, fromId)
                    or gs.isArmyVisible(army.factionId, toId)
            end
            if armyVisible and fromProv and toProv and fromProv.polygon and toProv.polygon then
                local fx, fy = polygonCentroid(fromProv.polygon)
                local tx, ty = polygonCentroid(toProv.polygon)
                local x = fx + (tx - fx) * t
                local y = fy + (ty - fy) * t
                local sx, sy = self:logicalToScreen(x, y)

                -- 行军路线（2026-09-27 用户："画出行军路线"）
                --   AoH3 / EU4 都有：点完目标能看到"它要去哪、走哪条路"。
                --   画法：从军队**当前旗子位置** → 剩余各站省中心的折线（屏幕坐标）。
                --   颜色用势力色的亮版，半透明虚线感（每段之间留空隙）。
                --   只在"还有后续站"时画（单跳且快到了就没必要）。
                if nvg and army.routePath and #army.routePath > 0 then
                    -- 固定用**高对比亮金**，不跟随势力色：
                    --   势力色可能和地块撞色（如齐国青绿画在青绿省上几乎看不见）。
                    local cr, cg, cb = 255, 214, 90
                    -- 折线节点：当前位置 + 剩余各站中心
                    local pts = { { sx, sy } }
                    for _, pid in ipairs(army.routePath) do
                        local rp = self:_findProvince(pid)
                        if rp and rp.polygon and #rp.polygon >= 3 then
                            local rx, ry = polygonCentroid(rp.polygon)
                            local psx, psy = self:logicalToScreen(rx, ry)
                            pts[#pts + 1] = { psx, psy }
                        end
                    end
                    if #pts >= 2 then
                        -- 先描一层深色底（保证在浅色地块上也看得见）
                        for pass = 1, 2 do
                            if pass == 1 then
                                nvgStrokeColor(nvg, nvgRGBA(15, 12, 6, 210))
                                nvgStrokeWidth(nvg, 7.0)
                            else
                                nvgStrokeColor(nvg, nvgRGBA(cr, cg, cb, 255))
                                nvgStrokeWidth(nvg, 3.5)
                            end
                            nvgBeginPath(nvg)
                            nvgMoveTo(nvg, pts[1][1], pts[1][2])
                            for i = 2, #pts do
                                nvgLineTo(nvg, pts[i][1], pts[i][2])
                            end
                            nvgStroke(nvg)
                        end
                        -- 终点画一个空心圈，标出"目的地"
                        local last = pts[#pts]
                        nvgBeginPath(nvg)
                        nvgCircle(nvg, last[1], last[2], 11)
                        nvgStrokeColor(nvg, nvgRGBA(15, 12, 6, 220))
                        nvgStrokeWidth(nvg, 6.0)
                        nvgStroke(nvg)
                        nvgBeginPath(nvg)
                        nvgCircle(nvg, last[1], last[2], 11)
                        nvgStrokeColor(nvg, nvgRGBA(cr, cg, cb, 255))
                        nvgStrokeWidth(nvg, 3.0)
                        nvgStroke(nvg)
                    end
                end

                if onScreen(sx, sy) then
                    armyDraws[#armyDraws + 1] = { army = army, sx = sx, sy = sy }
                end
            end
        end
        -- 同点／邻近军队纵向排成一列：每支各一面旗＋自己的兵力数字。
        --   2026-10-10 用户："垂直向下排成一列、不设上限、按数值排、一个一个这样放"。
        --   分组键取旗面左上角取整，只把真正叠在一起的部队归为同列。
        local byCell = {}
        for _, d in ipairs(armyDraws) do
            local key = math.floor(d.sx - 23) .. ":" .. math.floor(d.sy - 11)
            byCell[key] = byCell[key] or {}
            byCell[key][#byCell[key] + 1] = d
        end
        for _, d in ipairs(armyDraws) do
            if not d.done then
                local key = math.floor(d.sx - 23) .. ":" .. math.floor(d.sy - 11)
                local cell = byCell[key]
                for _, member in ipairs(cell) do member.done = true end
                table.sort(cell, function(a, b)
                    local sa, sb = a.army.size or 0, b.army.size or 0
                    if sa ~= sb then return sa > sb end
                    return tostring(a.army.id or a.army) < tostring(b.army.id or b.army)
                end)
                for i, member in ipairs(cell) do
                    local army, sx, sy = member.army, member.sx, member.sy
                    local dy = (i - 1) * 36   -- 每支一行；不设上限，全错开
                    local bx, by = sx - 23, sy - 11 + dy
                    local bounds = badgeBounds(army.size or 0, bx, by, 1)
                    if self.selectedArmy_ == army then drawSelectGlow(bx, by, 41, 28) end
                    drawBadge(army.factionId, army.size or 0, bx, by, nil, nil, 1, dy)
                    self._armyHitRects_[#self._armyHitRects_ + 1] = {
                        army = army, x = bounds.x, y = bounds.y, w = bounds.w, h = bounds.h,
                    }
                end
            end
        end
    end

    -- =====================================================================
    -- 战斗行（2026-09-13 · 照《帝皇：罗马》）：[攻方旗+兵力] ⚔ [兵力+守方旗]
    --   * 屏幕坐标绘制 → 尺寸恒定（放大缩小不变）；**静止不晃**（原来那个摆动已删）
    --   * 与军队标识同一可见性规则：zoom < 0.5 直接不画（拉远自动消失）
    --   * 开战时进攻方军队已从 armies 移除（并入战斗），所以不会画出两个同国旗标
    -- =====================================================================
    -- 2026-09-23 起战斗行同样不限视图模式（与军队旗标口径一致）；拉太远仍隐藏
    -- ⚠️ 2026-10-25 修（用户："正在打仗的地方拉远拉近，这个条幅的数量在变化，让我眼花"）：
    --   原来只有 zoom>=0.5 一个门槛 + 尺寸恒定 → 拉远时横幅还是全尺寸，
    --   交战一多就是一片大牌子，互相重叠、视觉噪音大。
    --   现在两层控制：
    --     ① 尺寸随 zoom 缩（不再是恒定 46×22）；
    --     ② 缩放越小，只显示越大的战斗（小规模摩擦在远处自动隐藏）。
    if zoom >= 0.5 then
        local icon = self:_battleIconHandle()
        local cfg = GameConfig.Icons and GameConfig.Icons.battle
        local SW0 = ((type(cfg) == "table" and cfg.size) or 22)   -- 双剑图标边长基准
        -- ① 尺寸随缩放：0.5→0.6 倍，1.0→1.0 倍，2.0→1.3 倍（放大时略增，但不无限涨）
        local bScale = math.max(0.55, math.min(1.3, 0.4 + zoom * 0.6))
        local BADGE_W, BADGE_H = math.floor(46 * bScale), math.floor(22 * bScale)
        local NUM_W = math.floor(34 * bScale)        -- 数字预留宽度（用于整行居中）
        local GAP = math.floor(6 * bScale)
        local SW = SW0 * bScale
        -- ② 小战斗在远处隐藏：缩放越小，要求的兵力规模越大
        --    zoom>=1.2 全部显示；0.5~1.2 之间按比例提高门槛（最大 400 人）
        local minBattleSize = 0
        if zoom < 1.2 then
            local t = math.max(0, math.min(1, (1.2 - zoom) / 0.7))   -- 0→1
            minBattleSize = math.floor(t * 400)
        end
        for pid, b in pairs(gs.battles or {}) do
            local prov = self:_findProvince(pid)
            -- 战争迷雾（2026-09-24）：战斗行同理 —— 看不见的省里在打什么，不该显示。
            --   例外：**自己参战**的战斗永远可见（否则自己的兵在打却看不见，没法指挥）。
            local battleVisible = true
            if gs.fogOfWar and gs.isProvinceVisible then
                local pf = gs.playerFactionId
                local mineFighting = pf and ((b.att and b.att.factionId == pf)
                                          or (b.def and b.def.factionId == pf))
                battleVisible = mineFighting or gs.isProvinceVisible(pid)
            end
            if battleVisible and prov and prov.polygon and #prov.polygon >= 3 then
                -- 小规模战斗在远处隐藏（2026-10-25）：自己的战斗永远显示，别国的小摩擦缩小时不画
                local myFight = gs.playerFactionId
                    and ((b.att and b.att.factionId == gs.playerFactionId)
                      or (b.def and b.def.factionId == gs.playerFactionId))
                local bSize = ((b.att and b.att.size) or 0) + ((b.def and b.def.size) or 0)
                if myFight or bSize >= minBattleSize then
                local cx, cy = polygonCentroid(prov.polygon)
                local sx, sy = self:logicalToScreen(cx, cy)
                if onScreen(sx, sy) then
                    local halfW = BADGE_W + NUM_W + GAP + SW / 2
                    -- 上移量随横幅大小走（原来是固定 16px，小横幅时显得飘太远）
                    local dyUp = math.floor(16 * bScale)
                    local top = sy - BADGE_H / 2 - dyUp
                    local left = badgeBounds((b.att and b.att.size) or 0, sx - halfW, top, 1, "left")
                    local right = badgeBounds((b.def and b.def.size) or 0, sx + halfW - BADGE_W, top, 1, "right")
                    drawBadge(b.att and b.att.factionId, (b.att and b.att.size) or 0,
                        sx - halfW, top, "left", "army")
                    drawBadge(b.def and b.def.factionId, (b.def and b.def.size) or 0,
                        sx + halfW - BADGE_W, top, "right", "army")
                    if icon and icon > 0 then
                        local iy = sy - dyUp
                        nvgBeginPath(nvg)
                        nvgRect(nvg, sx - SW * 0.5, iy - SW * 0.5, SW, SW)
                        nvgFillPaint(nvg, nvgImagePattern(nvg, sx - SW * 0.5, iy - SW * 0.5,
                            SW, SW, 0, icon, 1.0))
                        nvgFill(nvg)
                    end
                    local row = { x = left.x, y = top - 4,
                        w = right.x + right.w - left.x, h = 36 }
                    self._armyHitRects_[#self._armyHitRects_ + 1] = {
                        battle = b, provId = pid, x = row.x, y = row.y, w = row.w, h = row.h,
                    }
                    self._armyRects_[#self._armyRects_ + 1] = row
                end
                end   -- if myFight or bSize >= minBattleSize
            end
        end
    end

    -- 各省驻军（分级显示，避免拉远密密麻麻；资源模式隐藏军队）
    if (gs.mapMode == "political" or gs.mapMode == "region" or gs.mapMode == "war") and zoom >= 0.8 then
        -- ★ 2026-10-25 改（用户："只要有士兵他就显示"）：
        --   删掉原来的 minGarrison 阈值（原本 ≥40，缩小到 1.2 倍以下还要 ≥80）。
        --   现在任何 >0 的驻军都画旗 —— 玩家要求"有兵就看得见"。
        --   省名已回到省中心（见 MapLabelRenderer），旗标下移让开文字。
        for vi = 1, visibleCount do
            local prov = visibleProvs[vi]
            local live = gs.provinces and gs.provinces[prov.id]
            local garrison = live and live.garrison or 0
            -- 军事控制方 = 占领方优先，否则正式归属（2026-10-10 用户："占领了敌省，
            --   地图上挂的却是敌国旗"）。底层早已统一成 occupiedBy or ownerId
            --   （MilitaryLogistics / MilitaryLedger / WarSystem），这里跟上。
            local ctrlId = live and (live.occupiedBy or live.ownerId) or nil
            -- 战争迷雾（2026-09-24）：看不见的省不画驻军旗（自己的省永远可见，
            --   isArmyVisible 内部已保证）。否则迷雾等于白开 —— 别国兵力一目了然。
            -- 2026-10-10：可见性同样按**实控方**算（EU4 式"自己拥有或控制的省都可见"）；
            --   用原省主人的归属去判，会把自己占领的省错误隐藏。
            local garVisible = true
            if gs.isArmyVisible and live then
                garVisible = gs.isArmyVisible(ctrlId, prov.id)
            end
            -- 驻军 >0 就显示（2026-10-25 用户："只要有士兵他就显示"）
            if garVisible and garrison > 0
                and prov.polygon and #prov.polygon >= 3 then
                local cx, cy = polygonCentroid(prov.polygon)
                local sx, sy = self:logicalToScreen(cx, cy)
                if onScreen(sx, sy) then
                    -- 旗标缩放（2026-09-29 用户："一个区块一个，可是这个样子不行"）：
                    --   省太小 → 41×28 的旗子会**溢出到邻省**，看着像跑错地方了。
                    --   做法：按省的屏幕包围盒算能放多大，超出就等比缩。
                    --   基准：旗面 41×28 + 右侧数字约 34px → 需要约 80×40 才放得下。
                    local pw, ph = self:provinceScreenSize(prov.polygon)
                    local scale = 1.0
                    if pw > 0 and ph > 0 then
                        -- 留 15% 余量，别贴着省界
                        local fitW = (pw * 0.85) / 80
                        local fitH = (ph * 0.85) / 40
                        scale = math.min(1.0, fitW, fitH)
                        -- ⚠️ 2026-10-25（用户："军旗也要随拉远拉近变大变小，
                        --   这样才能保证它一直在这个区块里"）：
                        --   原下限 0.45 → 缩到全图时旗子仍是 0.45 倍，比省还大、盖出边界。
                        --   现在下限降到 0.10，让旗子真正跟着省一起缩小。
                        scale = math.max(0.10, scale)
                    end
                    -- ⚠️ 2026-10-25：原来 max(12/10) 有硬下限，缩小时旗子不再变小。
                    --   现在只保底 2×2（防止 w/h 归零），让旗子真正跟随省的大小。
                    local w = math.max(2, math.floor(41 * scale + 0.5))
                    local h = math.max(2, math.floor(28 * scale + 0.5))
                    -- 2026-10-25：省名钉在省中心（不再上移），旗标必须让得更开，
                    --   否则会压住名字。下移量随旗高走，避免小旗也偏移 26px。
                    local GARRISON_DY = math.max(6, h * 0.5 + 6)
                    local bx, by = sx - w / 2, sy - h / 2 + GARRISON_DY
                    if self.selectedGarrison_ == prov.id then drawSelectGlow(bx, by, w, h) end
                    drawBadge(ctrlId, garrison, bx, by, nil, nil, scale)
                    local bnd = badgeBounds(garrison, bx, by, scale)
                    self._armyHitRects_[#self._armyHitRects_ + 1] = {
                        provId = prov.id, x = bnd.x, y = bnd.y, w = bnd.w, h = bnd.h,
                    }
                end
            end
        end
    end

    -- 资源模式：省上显示**特产**（2026-10-21 改：原来是「金X 粮Y」产出数字）
    --   为什么改（用户 + CK3 参考）：金/粮产出与顶栏的金钱/粮草重复，信息价值低；
    --   CK3/EU4 的地图标的是**特产/贸易品**（铁/马/盐/木材…），更符合策略游戏惯例。
    --   特产**从地形推导**（data/Specialty.lua），零数据改动。
    if gs.mapMode == "resource" and zoom >= 1.0 and self:_ensureFont(nvg) then
        local Specialty = require("data.Specialty")
        for vi = 1, visibleCount do
            local prov = visibleProvs[vi]
            local live = gs.provinces and gs.provinces[prov.id]
            if live and not live.isWasteland and prov.polygon and #prov.polygon >= 3 then
                local cx, cy = polygonCentroid(prov.polygon)
                local sx, sy = self:logicalToScreen(cx, cy)
                if onScreen(sx, sy) then
                    local sp = Specialty.of(live.terrain or prov.terrain)
                    nvgFontFace(nvg, "sans")
                    local fs = 13
                    nvgFontSize(nvg, fs)
                    nvgTextAlign(nvg, NVG_ALIGN_CENTER + NVG_ALIGN_MIDDLE)
                    -- 深色名牌 + 金字（沿用 2026-09-16 的视觉语言：实心底牌在米色/沙色省上也看得清）
                    local rlbl = sp.name
                    local tw = labelTextWidth(rlbl, fs)
                    local pw, ph = tw + 16, 20
                    local pcx, pcy = sx, sy - 16
                    nvgBeginPath(nvg)
                    nvgRoundedRect(nvg, pcx - pw * 0.5, pcy - ph * 0.5, pw, ph, 4)
                    nvgFillColor(nvg, nvgRGBA(24, 18, 10, 205))
                    nvgFill(nvg)
                    nvgStrokeColor(nvg, nvgRGBA(198, 162, 90, 175))
                    nvgStrokeWidth(nvg, 1.0)
                    nvgStroke(nvg)
                    nvgFillColor(nvg, nvgRGBA(255, 236, 176, 250))
                    nvgText(nvg, pcx, pcy, rlbl)
                end
            end
        end
    end
end


--- 把本模块方法挂回 MapWidget 主表
---@param mapWidget table MapWidget 表
function M.install(mapWidget)
    mapWidget._renderArmyBadges = M.renderArmyBadges
end

--- 注入 MapRenderer 的模块级 helper
---@param ctx table { polygonCentroid, labelTextWidth }
function M.init(ctx)
    polygonCentroid = ctx.polygonCentroid
    labelTextWidth  = ctx.labelTextWidth
end

return M
