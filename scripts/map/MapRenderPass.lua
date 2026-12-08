-- ============================================================================
-- MapRenderPass.lua — 地图主渲染（2026-10-10 从 MapRenderer.lua 拆出，751 行）
--
-- 拆分模式：install(MapWidget) 挂回方法；模块级常量/helper 通过 setDeps 注入。
--   ⚠️ 其中 INITIAL_CAM_X/Y、INITIAL_ZOOM、OCCUPIED_STYLE、spatialIdx 是**可变**的
--   （换地图包时 refreshMapConstants 会重赋值）→ 换包后必须重新 setDeps，
--   否则本模块读到的是旧值。MapRenderer.refreshMapConstants 已加同步。
--
-- 内容：NanoVG 叠加层主循环 —— 瓦片底图、逐省上色/占领条纹/选中高亮、
--   势力外轮廓、行军箭头、调军目标、编辑工具、屏幕空间叠加层调度。
--   本模块只**读** gameState 并绘制。
-- ============================================================================

local M = {}

-- 注入的 MapRenderer 模块级依赖（install/setDeps 时填充）
local deps = {}

------------------------------------------------------------------------
-- 🔴 2026-11-24（B 方案）：地图改为纯 shader 位图渲染。
--   本文件不再做逐省多边形填充/描边 —— 色块、省界、国界全部由
--   MapShaderRenderer 的 ParadoxMapV4.shader 从 province_id 位图逐像素算。
--   原「填充 LOD」（2026-11-23 加，zoom<0.6 切 shader 上色）随之删除：
--   已经没有矢量填充需要 LOD 了。
------------------------------------------------------------------------

------------------------------------------------------------
-- Render (NanoVG 叠加层；底图 = 整图或瓦片)
------------------------------------------------------------

function M.render(self, nvg)
    local l = self:GetAbsoluteLayout()
    if not l or l.w <= 0 or l.h <= 0 then
        return
    end
    -- NaN 相机防御：zoom/cam 出现非有限数时跳过本帧（否则所有坐标变换 NaN → 整图不绘制）
    if self.zoom ~= self.zoom or self.camX ~= self.camX or self.camY ~= self.camY then
        return
    end

    -- 首帧自适应全图视角：布局这时才算出有效尺寸，所以只能等到这里做（只做一次）
    -- ⚠️ 只在"没人动过相机"时才自动全图：相机还停在初始常量上才算没人动过。
    --    否则会把 SHOT_CAM（直接写 camX/camY）、focusProvince、SHOT_ZOOM 这类
    --    **显式指定过视角**的调用覆盖掉。
    if self._needFitAll then
        self._needFitAll = false
        if self.camX == deps.INITIAL_CAM_X and self.camY == deps.INITIAL_CAM_Y
            and self.zoom == deps.INITIAL_ZOOM then
            self:fitWholeMap()
        end
    end

    local camX = self.camX
    local camY = self.camY
    local zoom = self.zoom

    -- Compute viewport bounds in logical coords for culling (labels / overlays)
    local halfW = l.w * 0.5
    local halfH = l.h * 0.5
    local vMinX = camX - halfW / zoom
    local vMinY = camY - halfH / zoom
    local vMaxX = camX + halfW / zoom
    local vMaxY = camY + halfH / zoom

    -- 可见省（标签/叠加层用；地图画面已由 shader 全权渲染）
    local visibleProvs = {}
    local visibleCount = 0
    for i = 1, #deps.Provinces.data do
        local prov = deps.Provinces.data[i]
        if not prov.isOcean and prov.polygon and #prov.polygon >= 3 then
            if deps.spatialIdx:isInViewport(prov.id, vMinX, vMinY, vMaxX, vMaxY) then
                visibleCount = visibleCount + 1
                visibleProvs[visibleCount] = prov
            end
        end
    end

    -- Transform: map logical coords → screen coords（叠加层绘制）
    nvgSave(nvg)
    nvgIntersectScissor(nvg, l.x, l.y, l.w, l.h)
    nvgTranslate(nvg, l.x + halfW - camX * zoom, l.y + halfH - camY * zoom)
    nvgScale(nvg, zoom, zoom)

    -- =====================================================================
    -- 底图：整图优先（deps.MapPack.WHOLE_IMAGE_PATH 存在时），否则回退分块瓦片
    --
    -- 为什么改整图（2026-09-12）：瓦片按需解码（每帧限流 2 张），未就绪的块就是
    -- 一块黑——拖动/缩放时满屏黑方块。整图只有一次解码（建 widget 时预载），
    -- 之后永不缺块；显存也更省（5640×3840 整图 86MB < 全部瓦片 100MB+）。
    -- 低倍率画半分辨率图（21MB），放大到 ≥1.0 才切全分辨率。
    -- =====================================================================
    -- 全矢量改造（2026-09-22）：游戏内（有 gameState）映射底图**不再绘制** —— 下方的
    --   「矢量地图底」已全覆盖（海=纯色、陆=逐省矢量填色），缩放不再有像素感；
    --   位图底图仅保留给编辑器（overlayColorFn）和无 gameState 的兜底路径。
    --   要回退成"位图底 + 矢量叠加"：把 useBitmapBase 改回恒 true 即可。
    local useBitmapBase = (self.gameState == nil) or (self.overlayColorFn ~= nil)
    if not self.shaderRenderer and useBitmapBase then
        -- ⚠️ 2026-10-28：运行时世界没有磁盘路径，但有内存纹理（runtimeWholeTexture）。
        --    原来只判 WHOLE_IMAGE_PATH → 运行时世界整个分支被跳过、底图不画。
        if deps.MapPack.WHOLE_IMAGE_PATH or deps.MapPack.runtimeWholeTexture then
            local handle = self:_pickWholeImage()
            if handle > 0 then
                nvgBeginPath(nvg)
                nvgRect(nvg, 0, 0, deps.Geography.MAP_W, deps.Geography.MAP_H)
                nvgFillPaint(nvg, nvgImagePattern(nvg, 0, 0, deps.Geography.MAP_W, deps.Geography.MAP_H,
                    0, handle, 1.0))
                nvgFill(nvg)
            end
        else
            self:_renderTileBackground(nvg, vMinX, vMinY, vMaxX, vMaxY)
        end
    end

    -- =====================================================================
    -- 🔴 2026-11-30：「平滑」渲染风格 —— 多边形矢量填色 + 矢量省界
    --
    --   背景：2026-11-24 的 B 方案撤销了矢量层，只留 shader 逐像素上色。
    --   于是放大后色块边缘必然是方块台阶（1 texel = N 屏幕像素，数据密度不够）。
    --   现在把「平滑」做成一档可选风格：
    --     self.smoothMode == true  →
    --       · shader 只画地形（setVectorFillMode(true) → terrain_pure）
    --       · 势力色/荒地/无主色由本层的 polygon 填充画（形状 = 真实省界）
    --       · 省界由 VectorBorderOverlay 用同一份 polygon 描线（同源，不会错位）
    --     false（默认）→ 保持现状：shader LUT 逐像素上色 + shader 像素边界
    --
    --   ⚠️ 关键：色块和边界必须**同源**。历史 bug "项链/重影" 就是因为
    --      色块来自位图、边界来自多边形，两套形状必然错位。
    -- =====================================================================
    if self.smoothMode and self.shaderRenderer then
        local colorFn = self.overlayColorFn
        for vi = 1, visibleCount do
            local prov = visibleProvs[vi]
            if prov.polygon and #prov.polygon >= 3 and not prov.isOcean then
                local live = self.gameState and self.gameState.provinces
                    and self.gameState.provinces[prov.id]
                local r, g, b
                -- ① 编辑器等外部回调优先（返回 nil = 透出底图地形）
                if colorFn then
                    r, g, b = colorFn(prov.id, prov)
                    if not r and not self.overlayShowBasemap then
                        -- 无主：荒地米黄 / 普通灰白（优先级与 shader LUT 一致）
                        local owned = live and live.ownerId
                        local waste = (not owned)
                            and ((live and live.isWasteland) or prov.isWasteland)
                        if waste then
                            r, g, b = deps.WASTELAND_R, deps.WASTELAND_G, deps.WASTELAND_B
                        else
                            r, g, b = deps.UNOWNED_R, deps.UNOWNED_G, deps.UNOWNED_B
                        end
                    end
                else
                    -- ② 无外部回调（游戏内）：按归属上色
                    local owned = live and live.ownerId
                    if owned then
                        local c = self:_factionColorById(owned)
                        if c then r, g, b = c[1], c[2], c[3] end
                    end
                    if not r then
                        local ownedNow = live and live.ownerId
                        local waste = (not ownedNow)
                            and ((live and live.isWasteland) or prov.isWasteland)
                        if waste then
                            r, g, b = deps.WASTELAND_R, deps.WASTELAND_G, deps.WASTELAND_B
                        else
                            r, g, b = deps.UNOWNED_R, deps.UNOWNED_G, deps.UNOWNED_B
                        end
                    end
                end
                if r then
                    nvgBeginPath(nvg)
                    deps.tracePolygon(nvg, self:_renderPoly(prov), self:_renderHoles(prov))
                    nvgClosePath(nvg)
                    nvgFillColor(nvg, nvgRGBA(r, g, b, 242))
                    nvgFill(nvg)
                    -- 同色描边：闭合相邻省之间的 1px 缝（否则放大后露底图）
                    nvgStrokeColor(nvg, nvgRGBA(r, g, b, 242))
                    nvgStrokeWidth(nvg, 1.0 / math.max(0.01, zoom))
                    nvgStroke(nvg)
                end
            end
        end
    end

    -- =====================================================================
    -- 矢量省界 / 海岸线（2026-12-06）
    --
    -- ⚠️ 必须**在 smoothMode 之外**：原来这段写在 smooth 分支里面，
    --   而编辑器/游戏内默认都是 pixel 模式 → 矢量边界一次都没画过
    --   （试渲染风格时看到的海岸蓝边一直是 shader 自己的 coast_color）。
    --   现在 pixel 模式也画：shader 像素省界已由 forceProvinceBorder(false) 关掉，
    --   边界全靠这一层；zoom < MIN_ZOOM 时它自己 return 0，不产生开销。
    -- =====================================================================
    if self.shaderRenderer then
        local VB = require("map.VectorBorderOverlay")
        VB.render(nvg, {
            zoom = zoom,
            visibleProvs = visibleProvs,
            visibleCount = visibleCount,
            tracePolygon = deps.tracePolygon,
            renderPoly = function(p) return self:_renderPoly(p) end,
            renderHoles = function(p) return self:_renderHoles(p) end,
            editor = self.overlayColorFn ~= nil,
            -- 2026-12-06：判国界用（对面省份归属不同 = 国界）
            gameState = self.gameState,
            selectedFaction = self.shaderRenderer
                and self.shaderRenderer.selectedFaction_ or nil,
        })
    end

    -- =====================================================================
    -- 自定义政治着色层（可选）：编辑器等场景设置 mapWidget.overlayColorFn 后，
    -- 已归属(有主)省份按返回的 RGB 填充国家色；返回 nil 的省(无主/海洋/沙漠)不画。
    -- shader 地图层在位时改由 LUT 上色（_lutColorFor 会优先调用 overlayColorFn），
    -- 因此这里不再重复填充（避免盖住 shader 底图）。
    -- =====================================================================
    if self.overlayColorFn and not self.shaderRenderer then
        for vi = 1, visibleCount do
            local prov = visibleProvs[vi]
            if prov.polygon and #prov.polygon >= 3 then
                local r, g, b = self.overlayColorFn(prov.id, prov)
                if r then
                    local rp = self:_renderPoly(prov)
                    local rh = self:_renderHoles(prov)
                    nvgBeginPath(nvg)
                    deps.tracePolygon(nvg, rp, rh)
                    nvgClosePath(nvg)
                    nvgFillColor(nvg, nvgRGBA(r, g, b, 242))
                    nvgFill(nvg)
                    -- 同色 2px 描边：闭合相邻省多边形之间的底图缝隙，
                    -- 避免放大后色块边界出现"锯齿裂纹"（填充+同色描边=无缝拼接）
                    nvgStrokeColor(nvg, nvgRGBA(r, g, b, 242))
                    nvgStrokeWidth(nvg, 2.0)
                    nvgStroke(nvg)
                end
            end
        end
    end

    -- =====================================================================
    -- 沙漠化地块：黄褐色覆盖 + 颗粒纹理（polygon 与底图同源,贴边无缝）
    -- isWasteland 是运行时状态,从 gameState.provinces 读取
    -- 注意:静态沙漠省(数据自带 isWasteland,如外围荒地)底图瓦片已是沙漠色,
    --   这里只渲染"游戏内动态沙漠化"的省(静态非沙漠但运行时变沙漠)
    -- =====================================================================
    for vi = 1, visibleCount do
        local prov = visibleProvs[vi]
        local live = self.gameState and self.gameState.provinces[prov.id]
        -- ⚠️ 2026-10-29 用户要求："把米黄色的去除，底下才是真地图"
        --    编辑器（overlayColorFn 存在）里**完全不画沙漠覆盖层** ——
        --    编辑器是划地用的，沙漠黄会盖住地形，让人以为地形就是米色。
        --    ⚠️ 这块只在编辑器跳过；游戏内保留（动态沙漠化仍有视觉反馈）。
        local skipDesert = self.overlayColorFn ~= nil
        if not skipDesert and live and live.isWasteland and not prov.isWasteland
           and prov.polygon and #prov.polygon >= 3 then
            local renderPoly = self:_renderPoly(prov)
            local renderHoles = self:_renderHoles(prov)
            -- 2026-09-17 用户："化为沙漠为什么像这个样子？我们的沙漠不长这样，为什么这么多点"
            --   → 不再用"纯色 + 点阵"，改成**直接取底图上真实沙漠的贴图**来平铺（同一张底图、
            --     同一个缩放，所以和地图天然的沙漠一模一样，也不会有颗粒感）。
            --   做法：找出一个**静态沙漠省**的中心当采样点，把整图 pattern 平移过去：
            --     图案原点 = -采样点 → 该省范围就贴上了那里的沙漠纹理。
            if not self._desertSample and self.provinces then
                for _, p in pairs(self.provinces) do
                    if p.isWasteland and p.polygon and #p.polygon >= 3 then
                        local cx0, cy0 = deps.polygonCentroid(p.polygon)
                        self._desertSample = { x = cx0, y = cy0 }
                        break
                    end
                end
            end
            local desertHandle = (not self.shaderRenderer and deps.MapPack.WHOLE_IMAGE_PATH)
                and self:_pickWholeImage() or 0
            if desertHandle > 0 and self._desertSample then
                nvgBeginPath(nvg)
                deps.tracePolygon(nvg, renderPoly, renderHoles)
                nvgClosePath(nvg)
                nvgFillPaint(nvg, nvgImagePattern(nvg,
                    -self._desertSample.x, -self._desertSample.y,
                    deps.Geography.MAP_W, deps.Geography.MAP_H, 0, desertHandle, 1.0))
                nvgFill(nvg)
            else
                -- 兜底（shader 地图 / 拿不到底图）：纯沙漠色
                nvgBeginPath(nvg)
                deps.tracePolygon(nvg, renderPoly, renderHoles)
                nvgClosePath(nvg)
                nvgFillColor(nvg, nvgRGBA(214, 186, 132, 245))
                nvgFill(nvg)
            end
            nvgBeginPath(nvg)
            deps.tracePolygon(nvg, renderPoly, renderHoles)
            nvgClosePath(nvg)
            nvgStrokeColor(nvg, nvgRGBA(140, 95, 48, 230))
            nvgStrokeWidth(nvg, 1.5 / zoom)
            nvgStroke(nvg)
        end
    end

    -- 地图模式着色（2026-09-01）：war 参战国红 / ally 视角国绿·敌红·盟友蓝·中立灰
    local mapMode = self.gameState and self.gameState.mapMode or "political"

    -- =====================================================================
    -- 矢量地图底（2026-09-22 全矢量改造 · 用户："把所有的都改成那个矢量…不要再出问题"）
    --   海面铺纯色 + 逐省矢量填色/描边 —— 海/陆/界线全部矢量绘制：
    --     · 任意缩放都平滑（不再有底图放大的像素感）
    --     · 观感与旧底图一致（海色 156,183,212 与无主米色 210,196,158 都对齐旧底图）
    --   取色（按当前 mapMode）：
    --     terrain            → 地形色（含无主/荒地）
    --     war / ally         → 我方蓝 / 敌方红 / 盟友蓝 / 中立灰（口径沿用旧分支）
    --     political/region/resource → 势力色（无主 = 米色兜底）
    --   画法：① 先描深灰粗边（地图坐标 3.0：缩放行为与旧底图一致、并盖住省间缝隙）
    --         ② 再填色 → 只留边界外侧的深灰线（无缝且区块清楚）
    --   低倍率（zoom < 0.4）省界看不清 → 跳过描边省一半开销
    -- =====================================================================
    -- ⚠️ 2026-11-09 用户："我不是让你改成 3d 了吗，然后你这个并没有改过去"。
    --   之前为了"颜色和边界贴合"在 3D 上叠了一层 NanoVG 多边形填充 ——
    --   那不是 3D 的实现，是把 2D 画在了 3D 上面，两套数据源必然互相打架
    --   （海里的无省碎岛、尖刺、色差都是这层叠加盖不住 shader 造成的）。
    --   现在恢复为：**3D 模式下完全由 shader 渲染，这段只服务 2D 路线。**
    --
    -- 🔴 2026-11-16（用户："这个势力的颜色还是那种小像素，为什么不改为同一个算法"）：
    --   色块由 shader 从 province_id 位图逐像素采样 → 放大必然是方块；
    --   边界线已改由 polygon 矢量描边 → 平滑。同一张图上两套形状，永远对不齐。
    --   现在 3D 下**也走多边形填色**，与描边同一份 polygon 数据 → 彻底同源。
    --   shader 那边只留地形明暗/海面（见 MapShaderRenderer 的 terrain_pure）。
    --   ⚠️ 3D 下不铺海色矩形（会盖住 shader 的海面与地形）。
    -- 🔴 2026-11-24（B 方案）：矢量填色循环已删除。
    --   势力色 / 荒地 / 无主 / 海洋全部由 shader 从 LUT 逐像素上色（GPU，一次 draw call），
    --   CPU 每帧不再遍历省份多边形 —— 这是放大缩小卡顿的根因。

    -- （war / ally 的填色已并入上面的「矢量地图底」统一分支 —— 2026-09-22 全矢量改造）

    -- （2026-11-29 撤销向量省界叠加）
    --   用户实测截图："边界的这个颜色…怎么又变成这个项链了…不是说是像素的吗"。
    --   根因：VectorBorderOverlay 描的是**平滑多边形**，而色块仍由 shader 从
    --   province_id 位图逐像素上色 —— 两套形状必然错位，多边形线切过像素台阶时
    --   露出底色，就是用户看到的"项链/重影"。用户明确要**像素的**边界：
    --   线与色块必须同源（都来自同一张位图）。
    --   现在边界回到 shader 逐像素计算（见 ParadoxMapV4.shader 的细线路径）。

    -- 占领标记（2026-09-01）：被占领(occupiedBy)省 → 白色斜线；
    --   被吞并(ownerId≠初始)省 → 运行时填充当前主色；
    --   战斗中的省也叠加斜线（AoH3 式被占标记）
    -- ⚠️ 2026-11-09：恢复 3D 守卫 —— 3D 下占领着色/斜纹由 shader 逐像素完成。
    --   （上一版为了多边形填充层能看到占领，把这里也放开了，属于 2D 补丁。）
    if self.gameState and not self.shaderRenderer then
        local gs = self.gameState
        for vi = 1, visibleCount do
            local prov = visibleProvs[vi]
            local live = gs.provinces and gs.provinces[prov.id]
            if live and not live.isWasteland and prov.polygon and #prov.polygon >= 3 then
                local occupiedBy = live.occupiedBy
                local annexed = live._initOwner and live.ownerId and live.ownerId ~= live._initOwner
                -- 交战标记改由 _renderArmyBadges 的「战斗行」画（屏幕坐标），这里只管占领/吞并
                if occupiedBy or annexed then
                    -- 吞并后颜色更新（运行时填充当前主色）
                    if annexed and live.ownerId then
                        local f = gs.factions and gs.factions[live.ownerId]
                        local c = f and f.color or { 150, 150, 150, 255 }
                        nvgBeginPath(nvg)
                        deps.tracePolygon(nvg, self:_renderPoly(prov), self:_renderHoles(prov))
                        nvgClosePath(nvg)
                        nvgFillColor(nvg, nvgRGBA(c[1], c[2], c[3], 255))
                        nvgFill(nvg)
                    end
                    -- 省中心标记（2026-09-13 用户拍板的三态）：
                    --   * 被占领 → 占领方颜色的**斜条纹**（EU4/AoH3 通用语；替掉原来的白叉）
                    --   * 交战中 → 由 _renderArmyBadges 里的「战斗行」（两军旗标 + 中间双剑）负责，
                    --     这里不再画省中心图标（原来那个会随缩放/摆动，已废弃）
                    --   * 已割让/吞并 → 直接变新主人纯色（上面那段重填）
                    if occupiedBy then
                        local cx, cy = deps.polygonCentroid(prov.polygon)
                        local sx, sy = self:logicalToScreen(cx, cy)
                        local onScreen = (sx >= l.x - 80 and sx <= l.x + l.w + 80
                            and sy >= l.y - 80 and sy <= l.y + l.h + 80)
                        local pat = self:_occupiedStripeHandle()
                        if pat > 0 and onScreen then
                            local occ = gs.factions and gs.factions[occupiedBy]
                            local col = (occ and occ.color) or { 255, 255, 255 }
                            -- 2026-10-25（用户："条纹钉在地图上" + "每省独立可选"）：
                            --   ⚠️ 本函数上方已调过 nvgScale(zoom, zoom)（见第 74 行），
                            --      所以这里单位**已是地图坐标**，tile 直接写常量即可。
                            --   tile 由 deps.OCCUPIED_STRIPE_TILE 控制（设置页「粗细」改它）。
                            local tile = deps.OCCUPIED_STRIPE_TILE
                            -- 「每省独立」：给每省一个由 id 决定的固定相位偏移，
                            --   相邻省条纹错开 → 不连成一条直线；同省任何缩放相位恒定 → 不闪。
                            local legacyOx, legacyOy = 0, 0
                            if deps.OCCUPIED_STRIKE_PER_PROVINCE then
                                legacyOx = (prov.id * 37) % tile
                                legacyOy = (prov.id * 61) % tile
                            end
                            local style = deps.OCCUPIED_STYLE
                            local poly = self:_renderPoly(prov)
                            local holes = self:_renderHoles(prov)

                            if style == 3 or style == 4 then
                                -- ============ 方案3/4：HOI4 铺满 ============
                                -- 占领方色**直接铺满整块**（不再做"两层颜色叠色"→
                                -- 根本不存在"占领方色和原主色像不像"的问题），
                                -- "被占了"这个状态由**半透明黑斜纹**（非颜色信号）表达。
                                nvgBeginPath(nvg)
                                deps.tracePolygon(nvg, poly, holes)
                                nvgClosePath(nvg)
                                nvgFillColor(nvg, nvgRGBA(col[1] or 255, col[2] or 255, col[3] or 255,
                                    255 - deps.OCC_FULL_DIM))
                                nvgFill(nvg)

                                -- 黑斜纹 = "被占、尚未割让"的统一符号（跟占领方是谁无关）
                                nvgBeginPath(nvg)
                                deps.tracePolygon(nvg, poly, holes)
                                nvgClosePath(nvg)
                                nvgFillPaint(nvg, nvgImagePatternTinted(nvg, legacyOx, legacyOy, tile, tile, 0, pat,
                                    nvgRGBA(20, 16, 10, 100)))
                                nvgFill(nvg)
                            elseif style == 2 then
                                -- ============ 方案2：EU4 强制明暗 ============
                                -- 原主色**强制降饱和+压暗** → 一律变"灰暗底"；
                                -- 占领方色**保色相、把亮度拉进固定区间** → 一律是"鲜色条纹"。
                                -- 差异来自"灰 vs 彩、暗 vs 亮"，跟两国颜色像不像无关。
                                local br0, bg0, bb0 = self:_factionColorById(live.ownerId)
                                local br, bg, bb = deps.occupyBaseColor({ br0, bg0, bb0 })
                                nvgBeginPath(nvg)
                                deps.tracePolygon(nvg, poly, holes)
                                nvgClosePath(nvg)
                                nvgFillColor(nvg, nvgRGBA(br, bg, bb, 255))
                                nvgFill(nvg)

                                local sr, sg, sb = deps.occupyStripeColor(col)
                                nvgBeginPath(nvg)
                                deps.tracePolygon(nvg, poly, holes)
                                nvgClosePath(nvg)
                                nvgFillPaint(nvg, nvgImagePatternTinted(nvg, legacyOx, legacyOy, tile, tile, 0, pat,
                                    nvgRGBA(sr, sg, sb, deps.OCCUPIED_STRIPE_ALPHA)))
                                nvgFill(nvg)
                            else
                                -- ============ 方案1：现状（压暗 + 占领方色斜纹）============
                                -- ① 先压暗底色（EU4 式"被占地区整体变暗"）：
                                --    不压暗的话，占领方颜色和原主颜色接近时（如 秦 的橄榄绿 vs 白狄 的土黄）
                                --    条纹会糊在一起，根本看不出被占了
                                nvgBeginPath(nvg)
                                deps.tracePolygon(nvg, poly, holes)
                                nvgClosePath(nvg)
                                nvgFillColor(nvg, nvgRGBA(0, 0, 0, deps.OCCUPIED_DIM_ALPHA))
                                nvgFill(nvg)

                                -- ② 占领方颜色的**粗斜纹**（2026-09-16 加粗/提到接近不透明）：
                                --    图案锚在 (0,0) → 全图条纹连续（不会每省各画一套）；填充自动裁剪在多边形内
                                nvgBeginPath(nvg)
                                deps.tracePolygon(nvg, poly, holes)
                                nvgClosePath(nvg)
                                nvgFillPaint(nvg, nvgImagePatternTinted(nvg, legacyOx, legacyOy, tile, tile, 0, pat,
                                    nvgRGBA(col[1] or 255, col[2] or 255, col[3] or 255, deps.OCCUPIED_STRIPE_ALPHA)))
                                nvgFill(nvg)
                            end

                            -- ③ 描一圈**占领方颜色**的边（所有方案共用；最醒目的一条线索）：
                            --    缩到全图时条纹会变糊，但"谁占了这块"看边框颜色就够
                            nvgBeginPath(nvg)
                            deps.tracePolygon(nvg, poly, holes)
                            nvgClosePath(nvg)
                            nvgStrokeColor(nvg, nvgRGBA(col[1] or 255, col[2] or 255, col[3] or 255,
                                deps.OCCUPIED_BORDER_ALPHA))
                            -- 2026-09-19 加粗（1.6/2.2 → 2.4/3.0）：用户"占了但地图上看不出来"
                            nvgStrokeWidth(nvg, math.max(2.4, 3.0 / zoom))
                            nvgStroke(nvg)

                            -- ④ 方案4：省中心插一面占领方小燕尾旗（颜色 + 国名首字）兜底
                            -- 被占省中心插旗（2026-09-19：所有方案都画，不再只是方案4）——
                            --   占领方色 + 国名首字，任何缩放下都能一眼认出"这块被谁占了"
                            if zoom >= deps.OCC_FLAG_MIN_ZOOM then
                                self:_drawOccFlag(nvg, cx, cy, zoom, col,
                                    deps.firstCharOf(occ and occ.name))
                            end
                        end
                    end
                end
            end
        end
    end

    -- 交互高亮（2026-11-24 B 方案）：改由 shader 的 selected_id / selected_faction
    --   逐像素画金色轮廓 —— 不再逐省 trace 多边形（省掉每帧 O(可见省 × 顶点) 开销）。
    --   ⚠️ 每帧强制重下发：updateLUT 重建材质后 uniform 可能被重置，
    --      而 setSelected 的缓存比较会让它以为"没变"而跳过。
    if self.shaderRenderer then
        local sr = self.shaderRenderer
        local sid = self.selectedProvinceId
        local liveSel = sid and self.gameState and self.gameState.provinces[sid]
        local owner = liveSel and liveSel.ownerId
        sr.selectedId_, sr.selectedFaction_ = nil, nil
        if sid and self.selectionLevel_ == "faction" and owner then
            sr:setSelected(nil)
            sr:setSelectedFaction(owner)
        else
            sr:setSelectedFaction(nil)
            sr:setSelected(sid)
        end
    end

    -- =====================================================================
    -- 叠加层（逻辑坐标空间）：编辑高亮 / 调军目标 / 军队箭头
    -- =====================================================================

    -- 和平会议：已选省份金色高亮（点选割让目标，2026-09-02）
    if self.peaceSelectedIds and next(self.peaceSelectedIds) then
        for vi = 1, visibleCount do
            local prov = visibleProvs[vi]
            if self.peaceSelectedIds[prov.id] then
                nvgBeginPath(nvg)
                deps.tracePolygon(nvg, self:_renderPoly(prov), self:_renderHoles(prov))
                nvgClosePath(nvg)
                nvgFillColor(nvg, nvgRGBA(255, 200, 90, 40))
                nvgFill(nvg)
                nvgBeginPath(nvg)
                deps.tracePolygon(nvg, self:_renderPoly(prov), self:_renderHoles(prov))
                nvgClosePath(nvg)
                nvgStrokeColor(nvg, nvgRGBA(255, 200, 90, 235))
                nvgStrokeWidth(nvg, (deps.HIGHLIGHT_WIDTH + 1.5) / zoom)
                nvgStroke(nvg)
            end
        end
    end

    -- 2026-11-15：编辑工具的"选中区块高亮"已删除（MapEditor 整体废弃，改走剧本编辑器）。

    -- 军队移动目标：绿色脉冲描边（多个目标，用 NanoVG 叠加）
    if self.armyMoveMode then
        for vi = 1, visibleCount do
            local prov = visibleProvs[vi]
            if self.armyMoveTargets[prov.id] then
                local pulse = math.abs(math.sin(self.elapsedTime_ * 3.0))
                nvgBeginPath(nvg)
                deps.tracePolygon(nvg, self:_renderPoly(prov), self:_renderHoles(prov))
                nvgClosePath(nvg)
                nvgStrokeColor(nvg, nvgRGBA(deps.MOVE_TARGET_R, deps.MOVE_TARGET_G, deps.MOVE_TARGET_B,
                    math.floor(140 + 115 * pulse)))
                nvgStrokeWidth(nvg, (deps.HIGHLIGHT_WIDTH + 1) / zoom)
                nvgStroke(nvg)
                nvgBeginPath(nvg)
                deps.tracePolygon(nvg, self:_renderPoly(prov), self:_renderHoles(prov))
                nvgClosePath(nvg)
                nvgFillColor(nvg, nvgRGBA(deps.MOVE_TARGET_R, deps.MOVE_TARGET_G, deps.MOVE_TARGET_B,
                    math.floor(30 + 25 * pulse)))
                nvgFill(nvg)
            end
        end
    end

    -- 5. Army movement arrows
    if self.gameState and self.gameState.armies then
        nvgFillColor(nvg, nvgRGBA(deps.ARROW_COLOR_R, deps.ARROW_COLOR_G, deps.ARROW_COLOR_B, 220))
        nvgStrokeColor(nvg, nvgRGBA(deps.ARROW_COLOR_R, deps.ARROW_COLOR_G, deps.ARROW_COLOR_B, 220))
        nvgStrokeWidth(nvg, deps.ARROW_WIDTH / zoom)

        for _, army in pairs(self.gameState.armies) do
            local fromId = army.from or army.fromProvinceId
            local toId   = army.to or army.toProvinceId
            if fromId and toId then
                local fromProv = self:_findProvince(fromId)
                local toProv   = self:_findProvince(toId)
                if fromProv and toProv and fromProv.polygon and toProv.polygon then
                    local fx, fy = deps.polygonCentroid(fromProv.polygon)
                    local tx, ty = deps.polygonCentroid(toProv.polygon)
                    nvgBeginPath(nvg)
                    nvgMoveTo(nvg, fx, fy)
                    nvgLineTo(nvg, tx, ty)
                    nvgStroke(nvg)
                    deps.drawArrowHead(nvg, fx, fy, tx, ty, deps.ARROW_HEAD_SIZE / zoom)
                end
            end
        end
    end


    nvgRestore(nvg)

    -- =====================================================================
    -- Screen-space overlay pass (labels, capitals, minimap)
    -- =====================================================================
    nvgSave(nvg)
    nvgIntersectScissor(nvg, l.x, l.y, l.w, l.h)

    self:_renderArmyBadges(nvg, l, zoom, visibleProvs, visibleCount)

    -- 国名/省名标签最后画（2026-09-01：文字在最上层，不被军队旗面遮挡）
    self:_renderLabels(nvg, l, visibleProvs, visibleCount, zoom)

    -- 2026-11-15：编辑工具的"屏幕提示"和"按键帮助面板"已全部删除
    --   （MapEditor 整体废弃：手机上没键盘，编辑改走剧本编辑器）。

    -- 放置物（2026-11-22，2026-11-23 去掉河源）：编辑器笔刷里放的树/城。
    --   屏幕尺寸固定（缩放不变大变小），和 WorldBox 的单位图标同理。
    --   数据在 MapPack.runtimePlaced，由 TerrainBrush 写入。
    --   山峰不放图标（它直接改地形）；河源已删除（改用「河道」笔刷）。
    if deps.MapPack and deps.MapPack.runtimePlaced then
        ---@type table[]
        local placed = deps.MapPack.runtimePlaced
        local size = 4
        for i = 1, #placed do
            local it = placed[i]
            local px, py = self:logicalToScreen(it.x, it.y)
            if px >= l.x - 20 and px <= l.x + l.w + 20
                and py >= l.y - 20 and py <= l.y + l.h + 20 then
                if it.kind == "tree" then
                    nvgBeginPath(nvg)
                    nvgCircle(nvg, px, py - size * 0.4, size)
                    nvgFillColor(nvg, nvgRGBA(46, 110, 54, 235))
                    nvgFill(nvg)
                    nvgBeginPath(nvg)
                    nvgRect(nvg, px - 0.8, py - size * 0.2, 1.6, size * 0.8)
                    nvgFillColor(nvg, nvgRGBA(96, 70, 44, 235))
                    nvgFill(nvg)
                elseif it.kind == "town" then
                    nvgBeginPath(nvg)
                    nvgRect(nvg, px - size, py - size, size * 2, size * 2)
                    nvgFillColor(nvg, nvgRGBA(196, 164, 104, 240))
                    nvgFill(nvg)
                    nvgStrokeColor(nvg, nvgRGBA(70, 52, 30, 240))
                    nvgStrokeWidth(nvg, 1.2)
                    nvgStroke(nvg)
                elseif it.kind == "peak" then
                    -- 2026-11-22：山峰已改为**真的抬高地面**（TerrainBrush:raisePeak），
                    --   不再画图标 —— 地形本身就是山，图标会变成多余的一层贴纸。
                end
                -- ⚠️ 2026-11-23 删掉河源标记：河源是纯装饰图标、不产生河流数据，
                --   而且和地形工具「河道」共用 id `river` 导致点错。
            end
        end
    end

    nvgRestore(nvg)
end


--- 把本模块方法挂回 MapWidget 主表
---@param mapWidget table MapWidget 表
function M.install(mapWidget)
    mapWidget.Render = M.render
end

--- 注入 MapRenderer 的模块级依赖（常量 + helper + 引擎模块）
---   换地图包后（refreshMapConstants）必须再调一次，同步可变项。
---@param t table
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
