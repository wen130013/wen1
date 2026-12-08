-- ============================================================================
-- TerrainBrush.lua — 笔刷搭世界（2026-11-22，第一期）
--
-- 用户要的是 WorldBox 那种「自己画地形」：先在画布上刷出大陆，再交给切省。
-- 因此笔刷**只改栅格数据**（elev / biome / land / acc），不碰省份，
-- 改完由编辑器点「生成省份」再划分。
--
-- 着色策略（实测依据，见 2026-11-22 BrushPerfProbe）：
--   renderTerrain 全图重算 288²=89ms / 384²=171ms / 512²=301ms —— 每帧重绘必卡。
--   但 Texture2D:SetData 全图只要 0.2ms。
--   所以：**只重算笔刷矩形 + 1px 晕渲边缘** → 拷进影子图 → 整张上传（0.2ms）。
--   一笔 30px 半径约 3000 格 → 约 1~3ms，跟手。
-- ============================================================================

local M = {}

local WorldGenLua = require("systems.WorldGenLua")

-- 群系索引（与 WorldGenLua.BIOME_COLORS 对齐）
M.BIOME = {
    ICE = 0, TUNDRA = 1, CONIFER = 2, TEMPERATE = 3, GRASS = 4,
    SHRUB = 5, SAVANNA = 6, DESERT = 7, RAINFOREST = 8,
    ROCK = 9, SNOW = 10,
}

--- 图层 1：地形笔刷（改栅格）。
---   2026-11-22 用户："右下角也不应该有陆地，而是分为各种地形，什么草原沙漠之类的"。
---   → 工具全部改名为**地形类型**，「陆地」拆成草原/平原（不再出现笼统的"陆地"）。
---   保留一个内部的「抬升陆地」逻辑：每个地形笔刷在刷的时候都会顺带把海变成陆，
---   这样在空白海洋上直接刷"草原"就能长出陆地（WorldBox 也是这样）。
---   land  = true/false/nil（nil = 不改陆地属性）
---   elev  = 目标高程；elevAdd = 相对抬升；elevSmooth = 向 3×3 平均收敛
---   biome = 目标群系索引（nil = 不改）
M.TOOLS = {
    -- 🔴 2026-11-23 用户："你看这个平原居然能够叠加起来…如果我想要这些地形全都是一个平面"。
    --   WorldBox 的模型是：**所有地貌笔刷都落在同一高度**（一块平地），
    --   只有山地/雪峰/降低/河道这类"结构工具"才改变高度。
    --   所以这里全部改成 `elevFlat`（复制相邻地形的高度，而不是叠加）。
    --   新刷在海上时用 `elevDefault` 作初值。
    --   第一组：常见温带/干旱
    { id = "grass",     name = "草原",   land = true,  elevFlat = true, elevDefault = 0.32, biome = M.BIOME.GRASS },
    { id = "plains",    name = "平原",   land = true,  elevFlat = true, elevDefault = 0.30, biome = M.BIOME.SAVANNA },
    { id = "forest",    name = "森林",   land = true,  elevFlat = true, elevDefault = 0.32, biome = M.BIOME.TEMPERATE },
    -- 「沙子」（2026-11-23 用户："沙漠和沙滩就叫一个东西，名字叫沙子"）。
    --   它既是可手刷的地貌，也是海岸高度带自动铺的那层颜色 —— 两者同一个色。
    { id = "desert",    name = "沙子",   land = true,  elevFlat = true, elevDefault = 0.30, biome = M.BIOME.DESERT },
    { id = "rainforest",name = "雨林",   land = true,  elevFlat = true, elevDefault = 0.32, biome = M.BIOME.RAINFOREST },
    -- 第二组：寒冷/高海拔（生成器支持的 11 种群系全部可手刷）
    { id = "ice",       name = "冰原",   land = true,  elevFlat = true, elevDefault = 0.32, biome = M.BIOME.ICE },
    { id = "tundra",    name = "苔原",   land = true,  elevFlat = true, elevDefault = 0.32, biome = M.BIOME.TUNDRA },
    { id = "conifer",   name = "针叶林", land = true,  elevFlat = true, elevDefault = 0.32, biome = M.BIOME.CONIFER },
    { id = "shrub",     name = "灌丛",   land = true,  elevFlat = true, elevDefault = 0.30, biome = M.BIOME.SHRUB },
    -- 第三组：地形结构工具（这些才真正改变高度）
    --   ⚠️ 2026-11-23 用户："既然有降低那么也应该有提高才对" —— 原「山地」改名「升高」。
    --   🔴 同一天再改（用户："升高降低不改地貌"）：**去掉 biome**（原为 ROCK）。
    --      升高/降低只动**高度**；地貌保持原样（原本是草地就还是草地），
    --      只有地形着色层按海拔自动叠加：浅海 / 沙滩 / 裸岩 / 雪峰。
    --      这样从深海一路升高就能看到 深蓝 → 浅蓝 → 沙滩 → 原地貌 的自然过渡。
    --   ⚠️ land 设为 nil：由高程自动判海/陆（否则一刷就整块成陆，没有海岸过渡）。
    { id = "raise",     name = "升高",   land = nil,   elevAdd = 1.0 },
    -- 雪峰：抬升幅度比「升高」大得多 —— 一笔就要从海面以下顶到雪线附近，
    --   否则在深海点一下毫无反应（land 现在由高程自动判，抬不过海面就不成陆）。
    --   ⚠️ land=nil：由高程自动判陆，海岸处的过渡自然出现。
    { id = "snowpeak",  name = "雪峰",   land = nil,   elevAdd = 4.0,     biome = M.BIOME.SNOW },
    -- 「河道」：沿拖动轨迹挖一条低于海平面的沟 → 渲染为水。
    --   ⚠️ 它会把陆地切断，所以切省时河道天然成为省界。
    --   笔刷宽度上限 6：河道不该被"笔刷大小 40"画成海峡。
    { id = "river",     name = "河道",   channel = true, widthCap = 6 },
    -- 「降低」：和「升高」对称的相对高程工具。压低到海平面以下会自动变成水。
    { id = "lower",     name = "降低",   land = nil,   elevAdd = -1.0,    lowerToWater = true },
    { id = "water",     name = "海洋",   land = false, elev = 0.05,       biome = M.BIOME.GRASS },
    -- 抹平（2026-11-22 用户："这个抹平它怎么是弄一个绿色的这种东西"）：
    --   ⚠️ **不要带 biome** —— 原来配了 `biome = GRASS`，所以每抹一次就把地貌
    --   刷成草原（浅绿）。抹平只该压平起伏，不该改地貌。
    --   land 也不强制（下面按平滑后的高程自动判海/陆）。
    { id = "flatten",   name = "抹平",   land = nil,   elevSmooth = true },
}

--- 图层 2：放置物（WorldBox 底部工具栏里的「生物/物件」那一类）。
---   放置 = 在地图上打一个**点**，不刷片区；渲染为屏幕尺寸固定的图形标记。
---   kind: "tree" 树 | "town" 城镇 | "peak" 山峰（**真抬地**，不画图标）
---   ⚠️ 2026-11-23 删掉「河源」：它与地形工具「河道」共用 id `river`，
---      点河源会串到河道；而且河源只是个装饰图标、不产生任何河流数据。
---      真河流现在用「河道」笔刷画。
M.PLACABLES = {
    { id = "tree",         name = "树木", kind = "tree" },
    { id = "town",         name = "城镇", kind = "town" },
    { id = "mountainPeak", name = "山峰", kind = "peak" },
}

---@type table<string, table>
local TOOL_BY_ID = {}
for _, t in ipairs(M.TOOLS) do TOOL_BY_ID[t.id] = t end
local PLACABLE_BY_ID = {}
for _, t in ipairs(M.PLACABLES) do PLACABLE_BY_ID[t.id] = t end
M.PLACABLE_BY_ID = PLACABLE_BY_ID

---@class TerrainBrush
---@field sea number|nil 海平面（「降低」压到这里以下变成水）
---@field landRange number|nil 陆地高差（山峰抬到雪线用）
---@field W integer
---@field H integer
---@field elev table
---@field biome table
---@field land table
---@field acc table|nil
---@field img Image
---@field tex Texture2D
---@field tRiver number
---@field tMain number
local Brush = {}
Brush.__index = Brush

--- 以现有世界数据建画笔上下文
---@param world table RuntimeWorldPack.generate 的返回值
---@return TerrainBrush|nil
---@return string|nil err
function M.new(world)
    if not world or not world.elev or not world.W then
        return nil, "没有地形数据"
    end
    local self = setmetatable({}, Brush)
    self.world = world          -- 会话绑定到哪个世界（换世界时要重建）
    self.W = world.W
    self.H = world.H
    self.elev = world.elev
    self.biome = world.biome
    self.land = world.land
    self.acc = world.acc
    -- 海平面（「降低」压到这里以下就变成水）。noiseworld 生成时存过 sea。
    self.sea = world.sea
    self.landRange = world.landRange

    -- 放置物（树/城/山峰/河源）。存在 world 上，换世界时随之丢；
    --   笔刷会话重建时从 world 取回，不会因为关掉笔刷就消失。
    self.placed = world.placed or {}
    world.placed = self.placed

    -- 图与纹理：优先复用世界已有的，避免重复上传
    self.img = world.terrainImg
    if not self.img then
        self.img = WorldGenLua.renderTerrain(
            self.elev, self.biome, self.land, self.acc, self.W, self.H,
            self.sea, self.landRange)
        world.terrainImg = self.img
    end
    self.tex = world.terrainTex
    if not self.tex then
        self.tex = Texture2D:new()
        self.tex:SetNumLevels(1)
        pcall(function()
            self.tex:SetSize(self.W, self.H, Graphics:GetRGBAFormat(), TEXTURE_DYNAMIC)
        end)
        self.tex:SetData(self.img)
        world.terrainTex = self.tex
    end

    -- 陆地掩膜（province_id 位图）：R=255 = 陆地无省，shader 据此决定画地形还是海色。
    --   ⚠️ 笔刷改了 land 之后**必须同步这张图**，否则新刷出来的陆地在 shader 里
    --      仍被当成海洋 → 画面还是海蓝色（数据对、看着没变化）。
    self.maskImg = world.idImg
    self.maskTex = world.idTex
    if not self.maskImg then
        self.maskImg = WorldGenLua.renderLandMask(self.land, self.W, self.H)
        world.idImg = self.maskImg
    end
    if not self.maskTex then
        self.maskTex = Texture2D:new()
        self.maskTex:SetData(self.maskImg)
        world.idTex = self.maskTex
    end
    self:refreshThresholds()
    return self
end

--- 重新计算河流阈值（陆地面积变了才需要）
function Brush:refreshThresholds()
    self.tRiver, self.tMain = WorldGenLua.riverThresholds(
        self.acc, self.land, self.W * self.H)
end

--- 只重绘一块矩形（含晕渲 1 环）并上传纹理
---@param x0 integer
---@param y0 integer
---@param x1 integer
---@param y1 integer
function Brush:repaint(x0, y0, x1, y1)
    x0 = math.max(0, math.floor(x0))
    y0 = math.max(0, math.floor(y0))
    x1 = math.min(self.W - 1, math.ceil(x1))
    y1 = math.min(self.H - 1, math.ceil(y1))
    if x1 < x0 or y1 < y0 then return end
    local hs = WorldGenLua.computeShadeRect(self.elev, self.W, self.H, x0, y0, x1, y1)
    WorldGenLua.paintTerrainRect(self.img, self.elev, self.biome, self.land,
        self.acc, self.W, self.H, x0, y0, x1, y1, hs, self.tRiver, self.tMain,
        self.sea, self.landRange)
    self.tex:SetData(self.img)

    -- 陆地掩膜同步（改了 land 之后必须重画，否则 shader 仍按旧海陆判定着色）
    if self.maskImg then
        for y = y0, y1 do
            local b = y * self.W
            for x = x0, x1 do
                local i = b + x
                if self.land[i] then
                    self.maskImg:SetPixelInt(x, y, 0xFF0000FF)   -- R=255 陆地无省
                else
                    self.maskImg:SetPixelInt(x, y, 0xFF000000)
                end
            end
        end
        self.maskTex:SetData(self.maskImg)
    end
end

--- 应用一次笔刷落点。
---@param cx number 地图逻辑坐标（像素）
---@param cy number
---@param toolId string M.TOOLS 里的 id
---@param radius number 半径（地图像素）
---@param strength number|nil 力度 0.05~1，缺省 0.35
---@return boolean changed
function Brush:apply(cx, cy, toolId, radius, strength)
    local tool = TOOL_BY_ID[toolId]
    if not tool then return false end
    -- 「河道」宽度上限（防止"笔刷大小 40"把河画成海峡）
    if tool.widthCap and radius > tool.widthCap then radius = tool.widthCap end
    radius = math.max(1, radius or 6)
    strength = math.max(0.05, math.min(1.0, strength or 0.35))

    -- 「河道」是挖沟专用分支：整笔范围内统一压到海平面以下，不留渐隐，
    --   否则边缘会变成"半水下"的糊边。其余工具走原来的加权逻辑。
    if tool.channel then
        return self:_applyChannel(cx, cy, radius)
    end

    local W, H = self.W, self.H
    local x0 = math.max(0, math.floor(cx - radius))
    local y0 = math.max(0, math.floor(cy - radius))
    local x1 = math.min(W - 1, math.ceil(cx + radius))
    local y1 = math.min(H - 1, math.ceil(cy + radius))
    if x1 < x0 or y1 < y0 then return false end

    local r2 = radius * radius
    local changed = false

    -- 平地工具需要周边原值做平均：先取矩形内高程快照
    local snap = nil
    if tool.elevSmooth then
        snap = {}
        for y = y0, y1 do
            local b = y * W
            for x = x0, x1 do snap[b + x] = self.elev[b + x] end
        end
    end

    -- 「地貌笔刷统一高度」（2026-11-23）：
    --   先算出这一笔该落在多高 —— 取笔刷范围内**已有陆地**的中位高度；
    --   一块陆地都没有时用工具的 elevDefault。
    --   这样连续刷同一片区域永远是同一个高度，不会再叠出一圈圈台阶。
    local flatH = nil
    if tool.elevFlat then
        local hs = {}
        for y = y0, y1 do
            local b = y * W
            for x = x0, x1 do
                local i = b + x
                if self.land[i] then hs[#hs + 1] = self.elev[i] end
            end
        end
        if #hs > 0 then
            table.sort(hs)
            flatH = hs[math.max(1, math.floor(#hs / 2))]
        else
            flatH = tool.elevDefault or 0.32
        end
    end

    for y = y0, y1 do
        local b = y * W
        local dy = y - cy
        for x = x0, x1 do
            local dx = x - cx
            local d2 = dx * dx + dy * dy
            if d2 <= r2 then
                local i = b + x
                -- 边缘渐隐：中心 1.0，边缘 0.15
                local t = math.max(0.15, 1.0 - math.sqrt(d2) / radius)
                local w = strength * t

                local e = self.elev[i]
                local isLand = self.land[i]

                if tool.land ~= nil then
                    self.land[i] = tool.land
                    isLand = tool.land
                end

                if tool.elevAdd then
                    -- ⚠️ 抬升也要能在**海面**上生效（WorldBox 的升高从深海开始），
                    --   所以不再用 `isLand` 拦截。
                    e = e + tool.elevAdd * w * 0.25
                    local sea = self.sea or 0.5
                    if tool.lowerToWater then
                        -- 「降低」：压到海平面以下 → 自动变成水
                        if e < sea then
                            self.land[i] = false
                            isLand = false
                        end
                    elseif tool.elevAdd > 0 then
                        -- 「升高」：抬过海平面 → 自动变成陆地
                        --   （这样从深海慢慢抬升会先出现"浅海"，再出现海岸线）
                        local wasLand = self.land[i]
                        self.land[i] = (e >= sea)
                        isLand = self.land[i]
                        if isLand and not wasLand then
                            -- 新露出水面的地方给草地，避免凭空出现白色冰原
                            if self.biome[i] == M.BIOME.ICE then
                                self.biome[i] = M.BIOME.GRASS
                            end
                        end
                    end
                elseif tool.elevSmooth then
                    -- 3×3 平均，向"平地"收敛
                    local sum, cnt = 0, 0
                    local xl = math.max(0, x - 1)
                    local xr = math.min(W - 1, x + 1)
                    local yu = math.max(0, y - 1)
                    local yd = math.min(H - 1, y + 1)
                    for yy = yu, yd do
                        local bb = yy * W
                        for xx = xl, xr do
                            sum = sum + (snap and snap[bb + xx] or self.elev[bb + xx])
                            cnt = cnt + 1
                        end
                    end
                    local avg = sum / cnt
                    e = e + (avg - e) * w
                    -- 抹平按平滑后的高度决定海/陆（WorldBox 的 flatten 同理：
                    --   平地压低到水面以下就是水）。
                    local sea = self.sea or 0.5
                    self.land[i] = (e >= sea)
                    isLand = self.land[i]
                elseif tool.elevFlat then
                    -- 地貌笔刷：直接**对齐**到这一笔的统一高度（不叠加、不插值）。
                    --   海边/山边会留下一圈过渡？不会 —— flatH 取的是范围内陆地的中位高度，
                    --   刷到海面上时用 elevDefault，所以整块是平的。
                    e = flatH
                    -- 抬高到海平面以上就变成陆地（在海上刷草地上岸）
                    local sea = self.sea or 0.5
                    if e >= sea then
                        self.land[i] = true
                        isLand = true
                    end
                elseif tool.elev ~= nil then
                    -- 朝目标高程收敛（陆地/海）
                    e = e + (tool.elev - e) * w
                end

                if e < 0 then e = 0 elseif e > 1 then e = 1 end
                self.elev[i] = e

                if tool.biome then
                    -- 群系只在陆地改（海面群系无意义）
                    if isLand then
                        -- 🔴 2026-11-22 用户："我选草原在雪地上画，为什么外面那圈还是白的"
                        --   原实现是 `if w >= strength * 0.5` 才改群系 —— 只有笔刷中心
                        --   那半个半径换色，外圈只被抬成陆地、群系仍是原来的（冰原/雪峰）
                        --   → 画出来是"绿心 + 白环"。
                        --   群系本来就是离散值，没有渐隐可言：**整个笔刷范围都改**，
                        --   边缘形状由圆形范围本身决定（和 WorldBox 的笔刷一致）。
                        self.biome[i] = tool.biome
                        -- 顺带把高程往该地形的典型高度收敛，
                        -- 否则"在雪峰上刷草原"会因为海拔仍很高而画出雪色。
                        --   ⚠️ 抬升类工具（山地）不参与；elevFlat 已在上面直接对齐过。
                        if tool.elev ~= nil and not tool.elevAdd
                            and not tool.elevSmooth and not tool.elevFlat then
                            e = e + (tool.elev - e) * w
                            if e < 0 then e = 0 elseif e > 1 then e = 1 end
                            self.elev[i] = e
                        end
                    end
                end
                changed = true
            end
        end
    end

    if changed then
        self:repaint(x0, y0, x1, y1)
    end
    return changed
end

--- 河道专用：把 (cx,cy) 半径内挖到海平面以下。
---   不写 biome（水面不需要群系），只改 elev 与 land。
---@param cx number
---@param cy number
---@param radius number
---@return boolean changed
function Brush:_applyChannel(cx, cy, radius)
    local W, H = self.W, self.H
    local sea = self.sea or 0.5
    -- 河底：比海平面低一点点，保证着色判成"水"
    local floor = sea - 0.02
    if floor < 0 then floor = 0 end

    local x0 = math.max(0, math.floor(cx - radius))
    local y0 = math.max(0, math.floor(cy - radius))
    local x1 = math.min(W - 1, math.ceil(cx + radius))
    local y1 = math.min(H - 1, math.ceil(cy + radius))
    local r2 = radius * radius
    local changed = false
    for y = y0, y1 do
        local b = y * W
        for x = x0, x1 do
            local dx, dy = x - cx, y - cy
            if dx * dx + dy * dy <= r2 then
                local i = b + x
                if self.elev[i] > floor then
                    self.elev[i] = floor
                    changed = true
                end
                if self.land[i] then
                    self.land[i] = false
                    changed = true
                end
            end
        end
    end
    if changed then
        self:repaint(x0, y0, x1, y1)
    end
    return changed
end

--- 一笔结束后调用：重算河流阈值（陆地面积/高程分布变了）
function Brush:finishStroke()
    -- 一笔结束后河流阈值可能变（陆地面积/高程分布变了）。
    --   阈值一变，**整张图都要重绘**，否则只重画了笔刷矩形的那部分仍按旧阈值着色。
    local oldR, oldM = self.tRiver, self.tMain
    self:refreshThresholds()
    if oldR ~= self.tRiver or oldM ~= self.tMain then
        self:repaint(0, 0, self.W - 1, self.H - 1)
    end
end

--- 擦掉全部地形（全海洋）——「新建空白世界」用
function Brush:clearAll()
    local n = self.W * self.H
    for i = 0, n - 1 do
        self.elev[i] = 0.05
        self.land[i] = false
        self.biome[i] = M.BIOME.GRASS
        if self.acc then self.acc[i] = 0 end
    end
    -- acc 全清零（否则旧的汇流量会让"新刷的陆地"被判成河）
    if self.acc then
        for i = 0, self.W * self.H - 1 do self.acc[i] = 0 end
    end
    self:refreshThresholds()
    self:repaint(0, 0, self.W - 1, self.H - 1)
end

--- 在地图上放一个物件（不刷片区，只加一个点）
---@param x number 地图像素坐标
---@param y number
---@param placableId string M.PLACABLES 的 id
---@param minGap number|nil 与同种物件的**最小间距**（格）。拖动连续放置时用，
---       避免指针在同一处抖动而堆出一叠重叠图标。缺省 3。
---@return boolean ok
function Brush:place(x, y, placableId, minGap)
    local p = PLACABLE_BY_ID[placableId]
    if not p then return false end
    x = math.floor(x); y = math.floor(y)
    if x < 0 or y < 0 or x >= self.W or y >= self.H then return false end

    -- 「山峰」不放图标，而是**真的把地面抬起来**（2026-11-22 用户："山峰和山顶
    --   之类的东西…山峰真正抬地"）。
    --   抬到 rel ≥ 0.80 会由群系规则自动判成雪峰（见 noiseworld 的 ③ 海拔覆写），
    --   所以这里是"造一座真山"，会挡路、会影响切省、缩放时跟着地形走。
    if p.kind == "peak" then
        -- 2026-11-22 用户："如果世界盒子是可以放在海岸上，它就会出现一个真的山峰"。
        --   所以**不再要求落点是陆地**：山峰会连带把周围一起抬起来（海岸外就是岛）。
        return self:raisePeak(x, y)
    end

    -- 物件只放在陆地上（水里的树/城没有意义）
    if not self.land[y * self.W + x] then return false end

    -- 防重复：离同种物件太近就不落点（拖动时会连续经过同一区域）
    local gap = minGap or 3
    local g2 = gap * gap
    for i = 1, #self.placed do
        local it = self.placed[i]
        if it.id == placableId then
            local dx, dy = it.x - x, it.y - y
            if dx * dx + dy * dy < g2 then return false end
        end
    end

    self.placed[#self.placed + 1] = { x = x, y = y, kind = p.kind, id = placableId }
    return true
end

--- 在 (cx,cy) 造一座真山（半径内抬到雪线以上，边缘自然过渡）
---@param cx integer
---@param cy integer
---@return boolean ok
function Brush:raisePeak(cx, cy)
    local W, H = self.W, self.H
    local radius = 4
    -- 目标高度：rel = (e - sea) / landRange ≥ 0.80 判雪峰。
    --   landRange 缺省按 1-sea 估，保证一定过线。
    local sea = self.sea or 0.5
    local landRange = self.landRange or math.max(0.01, 1 - sea)
    local target = sea + landRange * 0.86
    if target > 1 then target = 1 end

    local x0 = math.max(0, cx - radius)
    local y0 = math.max(0, cy - radius)
    local x1 = math.min(W - 1, cx + radius)
    local y1 = math.min(H - 1, cy + radius)
    local r2 = radius * radius
    local touched = false
    for y = y0, y1 do
        local b = y * W
        for x = x0, x1 do
            local dx, dy = x - cx, y - cy
            local d2 = dx * dx + dy * dy
            if d2 <= r2 then
                local i = b + x
                -- ⚠️ 不再要求原本是陆地：海岸/海面也能造山（WorldBox 同语义）。
                --   抬上来的部分自动变成陆地，边缘留在水下就是自然的海岸线。
                local t = 1.0 - 0.65 * math.sqrt(d2) / radius
                local e = self.elev[i]
                local e2 = e + (target - e) * t
                if e2 > 1 then e2 = 1 end
                self.elev[i] = e2
                local wasLand = self.land[i]
                if e2 >= sea then
                    self.land[i] = true
                    -- 超过 0.6 的给裸岩，过 0.8 的给雪峰（和生成器同一条规则）
                    local rel = (e2 - sea) / landRange
                    if rel >= 0.80 then
                        self.biome[i] = M.BIOME.SNOW
                    elseif rel >= 0.60 then
                        self.biome[i] = M.BIOME.ROCK
                    elseif not wasLand and self.biome[i] == M.BIOME.ICE then
                        -- 新露出的海岸保持草色，避免海边出现奇怪的白边
                        self.biome[i] = M.BIOME.GRASS
                    end
                else
                    self.land[i] = false
                end
                touched = true
            end
        end
    end
    if touched then self:repaint(x0, y0, x1, y1) end
    return touched
end

--- 删掉离 (x,y) 最近的物件（在 radius 内），返回是否删掉了一个
---@param x number
---@param y number
---@param radius number|nil 缺省 4 格
---@return boolean removed
function Brush:eraseAt(x, y, radius)
    radius = radius or 4
    local r2 = radius * radius
    local best, bestD = nil, r2
    for i, it in ipairs(self.placed) do
        local dx, dy = it.x - x, it.y - y
        local d = dx * dx + dy * dy
        if d <= bestD then best, bestD = i, d end
    end
    if not best then return false end
    table.remove(self.placed, best)
    return true
end

--- 取全部放置物（渲染层用）
---@return table[]
function Brush:getPlaced()
    return self.placed
end

--- 替换放置物表（读档/载入世界时用）
---@param list table[]
function Brush:setPlaced(list)
    self.placed = list or {}
end

--- 用笔刷结果同步回 world（供切省/存档/渲染使用）
---@param world table
function Brush:syncTo(world)
    world.elev = self.elev
    world.biome = self.biome
    world.land = self.land
    world.acc = self.acc
    world.terrainImg = self.img
    world.terrainTex = self.tex
    world.idImg = self.maskImg
    world.idTex = self.maskTex
end

return M
