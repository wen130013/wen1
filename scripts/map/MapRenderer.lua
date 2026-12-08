------------------------------------------------------------------------
-- MapRenderer.lua — 地图 Widget（v4，3D shader 主线 + 2D 回退）
--
-- ✅ 2026-10-21 复活 3D shader 方案，**手机真机已验证可用**
--    （2026-10-27 日志：`[Main] 地图走 3D shader 路线`，画面正常）。
--    当前地图画面 = 3D quad + SurfaceShader + LUT（GPU 逐像素上色）。
--    若 3D 层创建失败（设备/资源问题）→ 自动回退 2D 矢量路径，不空屏。
--
-- 渲染架构（P 社式 GPU 逐像素方案）：
--   * 地图画面 → MapShaderRenderer（3D quad + SurfaceShader + LUT）
--     位图 = 唯一事实源：底图/填色/边界/点击全部同源，数据层 0 缝隙
--   * 本 Widget → 交互层（hover/点击/拖拽/滚轮）+ 叠加层
--     （省名标签、首都、驻军、minimap、调军目标、军队箭头、编辑工具）
--
-- v3 变化：
--   * 删除 NanoVG 的底图/逐省填色/边界线绘制（改由 GPU shader 处理）
--   * hover/选中高亮由 shader uniform 完成
--   * 每帧同步相机到 3D 层；势力/地形变化时重建 LUT 纹理
------------------------------------------------------------------------

local Widget = require("urhox-libs/UI/Core/Widget")
local UI = require("urhox-libs/UI")
local ImageCache = require("urhox-libs/UI/Core/ImageCache")
local Provinces = require("data.Provinces")
local SpatialIndex = require("map.SpatialIndex")
local Geography = require("data.Geography")
local MapPack = require("data.MapPack")
local GameState = require("core.GameState")
local GameConfig = require("config.GameConfig")

local MapRenderer = {}

-- Build spatial index once at load time (world map space)
local spatialIdx = SpatialIndex.new(Geography.MAP_W, Geography.MAP_H)
spatialIdx:build(Provinces.data)

----------------------------------------------------------------------------
-- Constants
----------------------------------------------------------------------------
local CAM_PAN_SPEED    = 3000  -- logical units per second at zoom 1.0 (scaled 10x)
local ZOOM_MIN         = MapPack.MIN_ZOOM or 0.07
local ZOOM_MAX         = MapPack.MAX_ZOOM or 6.0
local ZOOM_FACTOR      = 1.15  -- multiplicative zoom per wheel notch (15%)
local ZOOM_LERP_SPEED  = 12.0  -- smooth interpolation speed (higher = snappier)

-- 手机端手感参数（2026-09-12）
local PAN_FLING_DECAY      = 5.0    -- 惯性平移衰减（越大停得越快）
local PAN_FLING_MIN        = 40.0   -- 惯性停止阈值（逻辑像素/秒）
local TILE_LOADS_PER_FRAME = 2      -- 每帧最多新建几张瓦片（PNG 解码贵，一次全建会卡顿）

local INITIAL_CAM_X    = Geography.MAP_W * 0.5  -- 地图中心
local INITIAL_CAM_Y    = Geography.MAP_H * 0.5
local INITIAL_ZOOM     = MapPack.INITIAL_ZOOM or 0.20  -- 世界地图全图视角（视口≈地图宽）

-- Province label LOD thresholds (screen-space)
local LABEL_MIN_ZOOM          = 0.35  -- below this, no province names
-- ⚠️ 2026-10-22 删除 SELECT_FACTION_MAX_ZOOM（"两段式选择"已废弃）：
--   原设计远视角第一下选国家、第二下才钻到省 → 玩家反馈"点不了地区"。
--   现在任何缩放都直接选省（见 _resolveSelectionLevel），整国高亮只作为视觉辅助。
local LABEL_FOCUS_MIN_ZOOM    = 0.20  -- hovered/selected always labeled above this
local LABEL_MIN_AREA          = 700   -- min on-screen px² for a name at medium zoom
local LABEL_MIN_AREA_SMALL    = 250   -- min on-screen px² at high zoom (small fragments)
local CAPITAL_MIN_ZOOM        = 0.30  -- capital markers appear above this zoom
-- 国名显示区间（2026-09-18 用户："放大的话这个国家的名字就不见，这样的话就不会占地方"）
--   zoom < MIN ：国家在屏幕上太小，名字挤不下 → 不画（面积门槛会再过滤一轮小国）
--   MIN ~ MAX  ：显示（战略视角看国家分布）
--   zoom ≥ MAX ：放大是在看省/细节，国名又小又占地方 → **隐去**
local FACTION_LABEL_MIN_ZOOM  = 0.20  -- 国名出现倍率（0.55→0.20：缩到全图也能看见国家分布）
local FACTION_LABEL_MAX_ZOOM  = 0.80  -- ⚠️ 2026-10-22 已停用（放大不再隐去国名，见 MapLabelRenderer）
local FACTION_LABEL_MIN_AREA = 700   -- 领土屏幕面积(px²)低于此值不显示国名(拉远小国消失)
-- 国名字号下限（2026-10-25 改）：原来 16px 是"缩小时也不小于 16"，
--   结果全图视角下国名相对领土反而变大、盖出边界。
--   用户要求"名字随拉远拉近变大变小，才能一直待在自己的区块里" → 下限降到 5。
local FACTION_LABEL_SIZE_MIN = 5
local FACTION_LABEL_SIZE_MAX = 22    -- ⚠️ 2026-10-22 已停用（改由 SIZE_MAX_NEAR 封顶）
local FACTION_LABEL_SIZE_MAX_NEAR = 56   -- 近景字号上限（zoom 2.5 以上封顶，防贴脸时字过大）
-- 国名配色（2026-10-22 · 仿 CK3）：**纯半透明黑字，无描边**。
--   用户原话："完全可以让他既是黑色又有点透明可以看到后边的" —— 这就是 CK3 的做法：
--   字本身是深色、半透明，后面的省界/地形能透出来，不靠描边。
--   ⚠️ 为什么描边必须去掉（踩了两次）：
--     NanoVG 没有 text-stroke，描边是"同一串字偏移 8 方向各画一遍"模拟的，
--     **alpha 会叠加 8 次**（哪怕单次只要 120，叠完也接近 99% 不透明）→
--     字外套一圈纯白实心框，黑字被完全盖住（用户："不要白边儿""黑色怎么又变白了"）。
--     **半透明字 + 描边本身就矛盾**：要么透（不要描边），要么有边（不透明）。
--   alpha 145：字够深能读，又能明显透出底下的省界。
local FACTION_LABEL_FILL     = { 20, 16, 10, 145 }   -- 半透明近黑
local FACTION_LABEL_STROKE   = false                 -- false = 纯文字，不描边（见 drawLabel）
local FACTION_LABEL_STROKE_W = 0

-- Minimap removed (手机版：小地图占地方，删掉，2026-08-29)

-- 分块瓦片渲染：成品图切成 1024px 瓦片（assets/image/tiles/map_TX_TY.png），
-- 只渲染视口内可见的瓦片（为世界大地图铺路，2026-08-30）
local TILE_PX   = MapPack.TILE_PX or 1024
local TILE_L    = TILE_PX * (Geography.MAP_W / Geography.BITMAP_W)  -- 每块逻辑尺寸
local TILE_COLS = math.ceil(Geography.BITMAP_W / TILE_PX)
local TILE_ROWS = math.ceil(Geography.BITMAP_H / TILE_PX)

-- 瓦片边缘出血（bleed）：与 gen_tiles / gen_political_map / gen_neutral_tiles 三个
-- 切片脚本的 PAD 必须保持一致。切片时每块向外多带 TILE_PAD 源像素（裙边），绘制时
-- 同样外扩，邻块的出血互相覆盖 → 消除缩小时瓦片接缝处出现的横竖细线。
local TILE_PAD   = 4
local TILE_PAD_L = TILE_PAD * (Geography.MAP_W / Geography.BITMAP_W)  -- 出血逻辑尺寸

--- 换地图包之后**重新同步所有"加载时抓死"的东西**（2026-09-15）
---
--- 为什么需要：本文件有一堆模块级 local 是 require 时就算好的
--- （ZOOM_MIN/MAX、INITIAL_CAM/INITIAL_ZOOM、TILE_*，以及按旧 MAP 尺寸 + 旧省份数据
---   建出来的 spatialIdx）。换包之后它们全是旧包的，而**渲染 / 相机钳制 / 点击命中 /
---   视口裁剪全在用它们** → 画面压扁、点击错位。
--- `MapPack.switchTo()` 会在「切包 + 重载省份数据」之后调它。
---
--- ⚠️ **以后再加"加载时抓包"的常量，必须同时加进这个函数**，否则就是同一个坑。
--- （排查方法：`grep -n '^local [A-Za-z_]* *= *(Geography|MapPack|Provinces)\.' scripts/`）
function MapRenderer.refreshMapConstants()
    ZOOM_MIN      = MapPack.MIN_ZOOM or 0.07
    ZOOM_MAX      = MapPack.MAX_ZOOM or 6.0
    INITIAL_CAM_X = Geography.MAP_W * 0.5
    INITIAL_CAM_Y = Geography.MAP_H * 0.5
    INITIAL_ZOOM  = MapPack.INITIAL_ZOOM or 0.20

    TILE_PX    = MapPack.TILE_PX or 1024
    TILE_L     = TILE_PX * (Geography.MAP_W / Geography.BITMAP_W)
    TILE_COLS  = math.ceil(Geography.BITMAP_W / TILE_PX)
    TILE_ROWS  = math.ceil(Geography.BITMAP_H / TILE_PX)
    TILE_PAD_L = TILE_PAD * (Geography.MAP_W / Geography.BITMAP_W)

    -- 空间索引是按旧尺寸 + 旧省份数据建的 → 必须重建
    spatialIdx = SpatialIndex.new(Geography.MAP_W, Geography.MAP_H)
    spatialIdx:build(Provinces.data)

    -- 渲染模块持有这些常量的快照 → 换包后必须重新同步，否则画的是旧包尺寸
    if MapRenderer.syncRenderPassDeps then MapRenderer.syncRenderPassDeps() end
    if MapRenderer.syncInputDeps then MapRenderer.syncInputDeps() end

    print(string.format("[Map] 换包后重算：%dx%d，倍率 %.3f~%g，索引 %d 省",
        Geography.MAP_W, Geography.MAP_H, ZOOM_MIN, ZOOM_MAX, #Provinces.data))
end

-- 整图底图（2026-09-12 主线，见 MapPack.WHOLE_IMAGE_PATH）
--   地图画面 = 一张完整成品图直接铺满 (0,0,MAP_W,MAP_H)，不再分块。
--   低倍率用半分辨率图（显存 1/4、缩小采样摩尔纹更少），≥ WHOLE_FULL_ZOOM 用全分辨率。
local WHOLE_FULL_ZOOM    = 1.0   -- 切换到全分辨率整图的倍率阈值
local WHOLE_RETRY_SEC    = 0.5   -- 整图未就绪时的重试间隔（秒）；手机边玩边下时靠它续等

-- 被占领省的斜条纹（2026-09-13）
-- 被占领省的画法（2026-09-16 重调 · 用户："被占领了但颜色显示不明显"）
--   借 EU4/CK3 的做法，三条线索叠起来：
--     ① 底色压暗（OCCUPIED_DIM_ALPHA）
--     ② 占领方颜色的**粗斜纹**（OCCUPIED_STRIPE_*）
--     ③ 一圈占领方颜色的**边框**（OCCUPIED_BORDER_ALPHA）
--   原来只有 ②，而且条纹细（tile=32 把 64px 图缩一半 → 屏幕 ~3px）、透明度也低（150）
--   → 占领方与原主颜色接近时（秦的橄榄绿 vs 白狄的土黄）几乎看不出来
local OCCUPIED_STRIPE_TILE  = 56   -- 条纹**贴图**的拉伸尺寸（texel）；贴图 64px 含 4 周期 → 周期 14
                                   --   2026-10-25 由设置页决定，此处只是默认「细」
-- 「每省独立」开关（2026-10-25）：true = 每省相位错开、不连片；false = 全图连续（EU4 式）
local OCCUPIED_STRIKE_PER_PROVINCE = true
local OCCUPIED_STRIPE_ALPHA = 240  -- 条纹透明度（接近实色，才压得住底下的原主颜色）
local OCCUPIED_DIM_ALPHA    = 70   -- 被占省底色压暗程度（0=不压暗）
local OCCUPIED_BORDER_ALPHA = 235  -- 被占省外圈描边透明度（用占领方颜色）

-- ==========================================================================
-- 被占领表现：4 种方案对比开关（2026-09-16 用户："把方法全做出来让我看看哪个更好"）
--   1 = 现状      ：底压暗 + 占领方色斜纹 + 占领方色描边
--   2 = EU4 强制明暗：原主色**强制降饱和+压暗**（一律变灰暗底），占领方色**保色相拉亮度**
--                  → 明暗关系是"绝对"的，不依赖两国颜色像不像
--   3 = HOI4 铺满  ：占领方色**铺满整块**，被占状态靠半透明黑斜纹表达（没有两层颜色叠色）
--   4 = 铺满+旗标  ：方案 3 + 省中心插一面占领方小燕尾旗（颜色 + 国名首字）
-- 运行时用 MapRenderer.SetOccupiedStyle(n) 或环境变量 OCC_STYLE=n 切换
-- ==========================================================================
-- 2026-09-16 用户拍板：默认用**方案 2**（EU4 强制明暗）——撞色测试下也分得开，
-- 且保留"这块原本是谁的"信息（底色 = 原主色的灰暗版）
local OCCUPIED_STYLE = 2
local OCC_BASE_DESAT   = 0.72   -- 方案2：原主色降饱和到剩多少（0=全灰 1=不变）
local OCC_BASE_MAX_L   = 0.30   -- 方案2：原主色压暗后的亮度上限（0~1）
local OCC_STRIPE_MIN_L = 0.42   -- 方案2：条纹亮度下限（暗色国家会提到这里）
local OCC_STRIPE_MAX_L = 0.68   -- 方案2：条纹亮度上限（亮色国家会压到这里）
local OCC_FULL_DIM     = 0      -- 方案3/4：占领方色铺满时是否也压暗（0=不压）
local OCC_FLAG_W       = 26     -- 被占省中心旗：旗面宽（屏幕 px）
local OCC_FLAG_H       = 32     -- 被占省中心旗：旗面高（屏幕 px）
local OCC_FLAG_MIN_ZOOM = 0.45  -- 中心旗的最低缩放（2026-09-19：从"仅方案4"放开为**所有方案都画**——
                                --   用户反复"放大也看不到被占"，省变色+斜纹仍可能被当成"邻国的地"，
                                --   插一面占领方的旗是最后、也是最醒目的兜底线索；再小就不画免得糊成一片）

-- 省界描边的最低缩放（2026-10-20 性能）：低于此值**只填充、不描边**。
--   为什么：描边要跑一遍全部顶点（2457 省 ≈ 9 万顶点/帧），而缩小到全图时
--   3px 深灰省界糊成一团、根本看不出来 → 纯浪费。去掉可省约一半几何计算。
--   0.35 取值理由：全图视角约 0.1~0.3，放大看国界时通常 ≥0.5。
local BORDER_STROKE_MIN_ZOOM = 0.35

--- 切换被占领表现方案（1~4）
function MapRenderer.SetOccupiedStyle(n)
    OCCUPIED_STYLE = tonumber(n) or 1
    -- 渲染模块持有 OCCUPIED_STYLE 的快照 → 切换后重新同步
    if MapRenderer.syncRenderPassDeps then MapRenderer.syncRenderPassDeps() end
    print("[Map] 被占领表现方案 = " .. tostring(OCCUPIED_STYLE))
end

-- ── 占领显示方式（2026-10-26，设置页可切换）────────────────────────────
--   1 = 保留条纹：地面原主色 + 占领方色斜纹（AoH3 式）
--   2 = 直接占领：整块变占领方纯色
--   ⚠️ 只影响**视觉**，不改 occupiedBy / ownerId —— 和约割让逻辑完全不变。
local OCC_DISPLAY_STYLE = 1

--- 当前是否「直接占领」模式（地面直接变占领方色）
---@return boolean
function MapRenderer.OccStyleIsDirect()
    return OCC_DISPLAY_STYLE == 2
end

--- 应用设置页的占领显示方式
---@param cs table|nil {occStyle = 1|2}
function MapRenderer.ApplyOccStyle(cs)
    if type(cs) ~= "table" then return end
    local v = tonumber(cs.occStyle) or 1
    OCC_DISPLAY_STYLE = (v == 2) and 2 or 1
    print(string.format("[Map] 占领显示方式 = %s",
        OCC_DISPLAY_STYLE == 2 and "直接占领（纯色）" or "保留条纹（原主色+占领方斜纹）"))
end

--- 应用设置页的条纹样式（2026-10-25）
---   粗细 1极细/2细/3中/4粗 → 周期 10/14/22/36 texel
---   范围 1每省独立/2整片连续 → OCCUPIED_STRIKE_PER_PROVINCE
--- ⚠️ 必须在 MapRenderer.create 之前调用，deps 快照才带得进去。
--- ⚠️ 2D 路径的 tile 是**整张贴图**的拉伸尺寸，而 pattern_occupied_stripes.png
---    64px 里含 4 个周期 → tile = 周期 × 4，与 3D 的 period 语义不同，别混用。
function MapRenderer.ApplyStripeSettings(cs)
    if type(cs) ~= "table" then return end
    local w = tonumber(cs.stripeWidth) or 2
    local period = MapRenderer.stripePeriodFor(w)
    OCCUPIED_STRIPE_TILE = period * 4 --[[@as integer]]
    local scope = tonumber(cs.stripeScope) or 1
    OCCUPIED_STRIKE_PER_PROVINCE = (scope == 1)
    print(string.format("[Map] 被占条纹：粗细=%s（周期 %d texel），范围=%s",
        MapRenderer.stripeWidthName(w), period,
        OCCUPIED_STRIKE_PER_PROVINCE and "每省独立" or "整片连续"))
end

--- 设置索引 → 条纹周期（位图 texel）。3D/2D 共用同一张表，别各写一份。
---@param w number 1极细 2细 3中 4粗
---@return integer
function MapRenderer.stripePeriodFor(w)
    if w == 1 then return 10 end
    if w == 3 then return 22 end
    if w == 4 then return 36 end
    return 14
end

---@param w number
---@return string
function MapRenderer.stripeWidthName(w)
    if w == 1 then return "极细" end
    if w == 3 then return "中" end
    if w == 4 then return "粗" end
    return "细"
end

--- 测试探针用：读出 2D 路径 deps 里实际拿到的条纹参数
---@return table|nil {tile:integer, perProvince:boolean}
function MapRenderer.debugStripeDeps()
    return { tile = OCCUPIED_STRIPE_TILE, perProvince = OCCUPIED_STRIKE_PER_PROVINCE }
end

---@return integer
function MapRenderer.GetOccupiedStyle()
    return OCCUPIED_STYLE
end

-- ---------------------------------------------------------------- 颜色工具
-- RGB(0~255) → HSL(0~1)；再转回来。用于"强制明暗角色"（方案2）
local function rgbToHsl(r, g, b)
    r, g, b = r / 255, g / 255, b / 255
    local mx, mn = math.max(r, g, b), math.min(r, g, b)
    local l = (mx + mn) * 0.5
    if mx == mn then return 0, 0, l end
    local d = mx - mn
    local s = l > 0.5 and d / (2 - mx - mn) or d / (mx + mn)
    local h
    if mx == r then h = (g - b) / d + (g < b and 6 or 0)
    elseif mx == g then h = (b - r) / d + 2
    else h = (r - g) / d + 4 end
    return h / 6, s, l
end

local function hslToRgb(h, s, l)
    local function hue(p, q, t)
        if t < 0 then t = t + 1 elseif t > 1 then t = t - 1 end
        if t < 1 / 6 then return p + (q - p) * 6 * t end
        if t < 1 / 2 then return q end
        if t < 2 / 3 then return p + (q - p) * (2 / 3 - t) * 6 end
        return p
    end
    if s <= 0 then
        local v = math.floor(l * 255 + 0.5)
        return v, v, v
    end
    local q = l < 0.5 and l * (1 + s) or l + s - l * s
    local p = 2 * l - q
    return math.floor(hue(p, q, h + 1 / 3) * 255 + 0.5),
           math.floor(hue(p, q, h) * 255 + 0.5),
           math.floor(hue(p, q, h - 1 / 3) * 255 + 0.5)
end

local function clamp01(v)
    if v < 0 then return 0 elseif v > 1 then return 1 end
    return v
end

--- 方案2 底：原主色 → 灰暗底（降饱和 + 压亮度）
local function occupyBaseColor(c)
    local h, s, l = rgbToHsl(c[1] or 150, c[2] or 150, c[3] or 150)
    s = s * OCC_BASE_DESAT
    l = math.min(l, OCC_BASE_MAX_L)
    return hslToRgb(h, s, l)
end

--- 方案2 条纹：占领方色 → 保色相、把亮度拉进 [MIN_L, MAX_L]、饱和度抬起来
local function occupyStripeColor(c)
    local h, s, l = rgbToHsl(c[1] or 255, c[2] or 255, c[3] or 255)
    s = clamp01(math.max(s, 0.55))
    l = clamp01(math.max(OCC_STRIPE_MIN_L, math.min(OCC_STRIPE_MAX_L, l)))
    return hslToRgb(h, s, l)
end

--- 粗略估算一段文字的像素宽（汉字按 size、ASCII 按 0.55×size）。
--- 用途：给文字画"深色名牌"托底时要知道要多宽（引擎没绑 nvgTextBounds，自己量）
---@param s string
---@param size number
---@return number
local function labelTextWidth(s, size)
    local w = 0
    local i = 1
    local n = #s
    while i <= n do
        local b = string.byte(s, i) or 32
        local step = 1
        if b >= 0xF0 then step = 4
        elseif b >= 0xE0 then step = 3
        elseif b >= 0xC0 then step = 2 end
        if step > 1 then
            w = w + size          -- 汉字：按字号宽
        else
            w = w + size * 0.55   -- 数字/空格：窄一些
        end
        i = i + step
    end
    return w
end

--- 取国名首字（旗面上只写一个字）。
--- ⚠️ 不能直接用 string.sub(name,1,1)：那会截出半个汉字（3 字节 UTF-8 的第 1 个字节），
---    字体渲染出来是空白（踩过：旗子画出来了但旗面上没字）。
---    引擎里 `utf8` 库不可用，所以按首字节的位模式判断该字占几个字节自己切。
local function firstCharOf(name)
    if not name or name == "" then return "?" end
    local b = string.byte(name, 1)
    if not b then return "?" end
    local n = 1
    if b >= 0xF0 then n = 4
    elseif b >= 0xE0 then n = 3
    elseif b >= 0xC0 then n = 2 end
    return string.sub(name, 1, n)
end
local WHOLE_MAX_RETRY    = 20    -- 下载等待上限（约 10 秒）；超了就不再催，避免无休止重试

local HIGHLIGHT_R, HIGHLIGHT_G, HIGHLIGHT_B = 255, 215, 0   -- gold selection
local MOVE_TARGET_R, MOVE_TARGET_G, MOVE_TARGET_B = 50, 255, 100  -- green move targets
local HIGHLIGHT_WIDTH = 3.0

-- Label text colours
local LABEL_INK       = { 62, 46, 26, 235 }   -- dark ink brown (readable on parchment)

----------------------------------------------------------------------------
-- Geographical colour palette (earth tones by regional zone, Spring & Autumn)
-- Each faction is coloured by its home region on the map.
-- Unowned provinces use the parchment base colour.
----------------------------------------------------------------------------
-- 🔴 2026-11-25：配色统一到 map/MapColors.lua（唯一定义处）。
--   无主省 = 灰白 206,204,199；荒地 = 米黄 210,196,158。
local MapColors = require("map.MapColors")
local UNOWNED_R, UNOWNED_G, UNOWNED_B = MapColors.rgb(MapColors.UNOWNED)
--- 无主省共用的势力键（2026-11-07）。
---   ⚠️ 必须与 map/MapLayer.lua 的 UNOWNED_KEY 一致 —— 两处都会建 LUT
---   （选国页首建 / 游戏内每 20 帧刷新），不一致会导致画面来回跳。
local UNOWNED_KEY = 271

-- 势力色亮度补偿（2026-10-21）：**已撤除，恢复原值**。
--   用户："颜色就用当初的，所有的不管是荒地还是什么，从所有的颜色全像当初一样。"
--   曾试 1.3 提亮，但用户认为与 2D 观感不符 → 回到 1.0（不补偿）。
local FACTION_GAIN = 1.0

-- 荒地固定色（2026-09-23 用户拍板："米色那种是荒地、不可点击；不管右下角换什么观看模式，
--   国家还是地形，都是那个颜色"）——取旧底图沙地米色，全矢量底里荒地**一律**填它，
--   任何视图模式都不会被覆盖。玩家看到的语义：**灰白 = 未占领（可点）／米色 = 荒地（不可点）**。
--   ⚠️ 2026-10-21 核实：2D 时代游戏内底图**不绘制**（useBitmapBase=false），
--   玩家看到的就是这个矢量层的色 → 值保持 210,196,158 不变（与 2D 一致）。
--   🔴 2026-11-25：改为引用 MapColors（唯一定义处）。
local WASTELAND_R, WASTELAND_G, WASTELAND_B = MapColors.rgb(MapColors.WASTELAND)

local FACTION_GEO_COLORS = {
    [1]  = {150, 115, 195},  -- 周王室 中原 purple（2026-08-31 原 gold 与沙漠色撞,改紫）
    [2]  = {92, 155, 145},  -- 齐 齐鲁 teal
    [3]  = {165, 115, 75},  -- 晋 晋地 sienna
    [4]  = {105, 138, 80},  -- 楚 荆楚 olive
    [5]  = {178, 175, 58},  -- 秦 关中 terracotta
    [6]  = {122, 135, 165},  -- 鲁 齐鲁 seafoam
    [7]  = {185, 105, 125},  -- 宋 中原 rose（2026-08-31 原 beige 与沙漠色撞,改玫红）
    [8]  = {138, 160, 115},  -- 卫 中原 sage
    [9]  = {80, 150, 175},  -- 郑 中原 azure（2026-08-31 原 amber 与沙漠色撞,改青蓝）
    [10] = {150, 105, 150},  -- 燕 北方 slate
    [11] = {75, 150, 138},  -- 吴 江南 teal
    [12] = {85, 98, 135},  -- 越 江南 forest teal
    [13] = {85, 140, 118},  -- 蔡 荆楚 dusty olive
    [14] = {168, 140, 95},  -- 陈 中原 sandy tan
    [15] = {172, 148, 90},  -- 曹 中原 warm tan
    [16] = {130, 150, 65},  -- 赤狄 北方 rust
    [17] = {160, 150, 135},  -- 白狄 西北 grey-brown
    [18] = {125, 120, 115},  -- 长狄 北方 dark grey
    [19] = {115, 120, 130},  -- 山戎 东北 dark slate
    [20] = {140, 105, 70},  -- 犬戎 西 dark ochre
    [21] = {110, 125, 95},  -- 东胡 东北 dark olive
    [22] = {100, 120, 85},  -- 林胡 北方 forest grey
    [23] = {135, 133, 110},  -- 楼烦 北方 stone grey
    [24] = {150, 115, 85},  -- 邢 晋地 muted sienna
    [25] = {115, 160, 150},  -- 邾 齐鲁 seafoam
    [26] = {127, 110, 155},  -- 莒 齐鲁 coastal
    [27] = {120, 162, 152},  -- 纪 齐鲁 pale teal
    [28] = {170, 150, 110},  -- 许 中原 warm sand
    [29] = {142, 155, 108},  -- 息 荆楚 pale olive
    [30] = {132, 150, 100},  -- 申 荆楚 sage
    [31] = {155, 90, 60},  -- 西虢 关中 rust
    [32] = {120, 142, 95},  -- 邓 荆楚 muted green
    [33] = {115, 140, 90},  -- 随 荆楚 olive green
    [34] = {112, 155, 145},  -- 杞 齐鲁 coastal
    [35] = {108, 152, 140},  -- 薛 齐鲁 sea green
    [36] = {118, 160, 145},  -- 滕 齐鲁 pale teal
    [37] = {145, 142, 82},  -- 黄 荆楚 gold-olive
    [38] = {95, 145, 130},  -- 江 江南 river teal
    [39] = {120, 148, 140},  -- 谭 齐鲁 coastal grey
}

local ARROW_COLOR_R, ARROW_COLOR_G, ARROW_COLOR_B = 220, 220, 30
local ARROW_WIDTH      = 2.5
local ARROW_HEAD_SIZE  = 8.0

----------------------------------------------------------------------------
-- Terrain view colours (CK3-style terrain mode, toggled with T key)
----------------------------------------------------------------------------
-- 地形视图配色（2026-09-23 重配：拉开对比）
--   旧表的毛病：平原(米)/农田(浅绿)/丘陵(黄)/草原(黄绿) 四个色挤在米黄绿区间，远看一整片；
--   沙漠的沙黄又和旧"无主米色"撞。
--   新表按 暖（黄系）/ 中（褐系）/ 冷（绿系、蓝系）三档拉开色调与明度：
local TERRAIN_VIEW_COLORS = {
    ["平原"] = {188, 202, 142},   -- 淡黄绿
    ["丘陵"] = {182, 166, 110},   -- 黄褐
    ["山地"] = {142, 116,  90},   -- 深棕
    ["森林"] = { 92, 144,  88},   -- 深绿
    ["草原"] = {212, 202, 116},   -- 干草黄绿（偏黄）
    ["沿海"] = {176, 198, 178},   -- 青灰绿
    ["沼泽"] = {110, 138, 110},   -- 墨绿
    ["盆地"] = {196, 172, 118},   -- 褐
    ["沙漠"] = {232, 205, 118},   -- 亮沙黄（与无主灰白 206,204,199 明显分开）
    ["高原"] = {170, 150, 112},   -- 灰褐
    ["江湖"] = {112, 168, 178},   -- 水蓝
    ["荒漠"] = {222, 200, 146},   -- 浅沙（比沙漠淡，仍明显暖色）
    -- 真实地理地形（gen_terrain.py 的 11 种）对应色
    ["农田"]  = {166, 196, 104},  -- 亮绿（良田）
    ["针叶林"] = { 70, 126, 100},  -- 青绿
    ["丛林"]  = { 58, 126,  66},  -- 浓绿
    ["冻土"]  = {190, 214, 232},  -- 灰蓝
}

----------------------------------------------------------------------------
-- Utility helpers
----------------------------------------------------------------------------

--- Clamp a number between lo and hi.
local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Clamp a camera axis; when the viewport is bigger than the map, centre it.
local function clampCamAxis(v, minV, maxV)
    if minV >= maxV then return (minV + maxV) * 0.5 end
    return clamp(v, minV, maxV)
end

--- Lighten an RGB channel by amount (cap 255).
local function lighten(c, amount)
    local v = c + amount
    return v > 255 and 255 or v
end

--- Compute the centroid of a polygon (list of {x,y} tables).
--- 多边形重心（**面积重心**，不是顶点平均）
---   2026-10-04 修：原来用的是"顶点平均"，顶点分布不均时会被拉偏
---   （用户截图：细长省的驻军旗/军队旗飘到邻省地盘上）。
---   现在改成面积重心，与省份数据里的 prov.center 算法一致。
---@param polygon table
---@return number cx
---@return number cy
local function polygonCentroid(polygon)
    local n = #polygon
    if n == 0 then return 0, 0 end
    if n < 3 then
        local sx, sy = 0, 0
        for i = 1, n do sx = sx + polygon[i][1]; sy = sy + polygon[i][2] end
        return sx / n, sy / n
    end
    local A, cx, cy = 0, 0, 0
    for i = 1, n do
        local x0, y0 = polygon[i][1], polygon[i][2]
        local j = (i % n) + 1
        local x1, y1 = polygon[j][1], polygon[j][2]
        local cr = x0 * y1 - x1 * y0
        A = A + cr
        cx = cx + (x0 + x1) * cr
        cy = cy + (y0 + y1) * cr
    end
    if math.abs(A) < 1e-9 then
        -- 退化（面积≈0）：回退到顶点平均
        local sx, sy = 0, 0
        for i = 1, n do sx = sx + polygon[i][1]; sy = sy + polygon[i][2] end
        return sx / n, sy / n
    end
    A = A * 0.5
    return cx / (6 * A), cy / (6 * A)
end

--- 把一条环（含洞）追加进"当前 path"（**不**调用 nvgBeginPath）。
--- 多省合成一条 path 一次填充时必须用这个：path 内的若干子路径会按并集填充，
--- 共享边落在并集内部 → 既不会重影、也不会被叠加两次（见选中高亮）。
--- 支持洞（holes）：洞环以 NVG_HOLE winding 绘制，fill 时自动挖洞。
---@param nvg table
---@param polygon table
---@param holes table|nil
local function traceRingInto(nvg, polygon, holes)
    if not polygon or #polygon < 3 then return end
    nvgMoveTo(nvg, polygon[1][1], polygon[1][2])
    for i = 2, #polygon do
        nvgLineTo(nvg, polygon[i][1], polygon[i][2])
    end
    nvgClosePath(nvg)
    if holes then
        for _, hole in ipairs(holes) do
            if #hole >= 3 then
                nvgMoveTo(nvg, hole[1][1], hole[1][2])
                for i = 2, #hole do
                    nvgLineTo(nvg, hole[i][1], hole[i][2])
                end
                nvgClosePath(nvg)
                nvgPathWinding(nvg, NVG_HOLE)
            end
        end
    end
end

--- Trace a polygon path using NanoVG transform (no manual offset needed).
--- 单省绘制用这个（自开一条 path）。
---@param nvg table
---@param polygon table
---@param holes table|nil
local function tracePolygon(nvg, polygon, holes)
    nvgBeginPath(nvg)
    traceRingInto(nvg, polygon, holes)
end

--- Draw an arrow head at (toX,toY) pointing from (fromX,fromY).
local function drawArrowHead(nvg, fromX, fromY, toX, toY, size)
    local dx, dy = toX - fromX, toY - fromY
    local len = math.max(1, math.sqrt(dx * dx + dy * dy))
    local ux, uy = dx / len, dy / len
    local px, py = -uy, ux
    local ax = toX - ux * size * 0.7
    local ay = toY - uy * size * 0.7
    nvgBeginPath(nvg)
    nvgMoveTo(nvg, ax, ay)
    nvgLineTo(nvg, ax + px * size * 0.5, ay + py * size * 0.5)
    nvgLineTo(nvg, toX, toY)
    nvgLineTo(nvg, ax - px * size * 0.5, ay - py * size * 0.5)
    nvgClosePath(nvg)
    nvgFill(nvg)
end

---@class MapWidget : Widget
local MapWidget = Widget:Extend("MapWidget")

-- 地图绘制工具（2026-10-10 拆到 map/MapDrawUtils.lua，108 行）
--   _drawLabel／DrawBanner／_drawOccFlag；常量通过 setDeps 注入。
local MapDrawUtils = require("map.MapDrawUtils")
MapDrawUtils.setDeps({
    OCC_FLAG_W = OCC_FLAG_W, OCC_FLAG_H = OCC_FLAG_H,
})
MapDrawUtils.install(MapWidget)
-- ⚠️ 对外入口：scripts/dev/FlagGallery.lua 直接调 MapRenderer.DrawBanner
function MapRenderer.DrawBanner(nvg, x, y, w, h, col, text, opts)
    return MapDrawUtils.drawBanner(nvg, x, y, w, h, col, text, opts)
end


--- Ensure the label font is loaded, return true on success.
---@param nvg table
---@return boolean
function MapWidget:_ensureFont(nvg)
    if self.fontId_ then
        return true
    end
    if not nvg then return false end
    self.fontId_ = nvgCreateFont(nvg, "mapfont", "Fonts/ChunQiuMain.ttf")
    return self.fontId_ and self.fontId_ >= 0
end

function MapWidget:Init(props)
    props = props or {}
    props.overflow = "hidden"
    props.backgroundColor = {12, 18, 30, 255}   -- 深色背景（地图外区域，避免黑边刺眼）

    -- Store custom props before calling parent
    self.gameState = props.gameState
    -- P 社 shader 渲染层（3D 地图画面）
    self.shaderRenderer = props.shaderRenderer or nil

    -- Camera state
    self.camX = INITIAL_CAM_X
    self.camY = INITIAL_CAM_Y
    self.zoom = INITIAL_ZOOM
    self.targetZoom = INITIAL_ZOOM    -- smooth zoom target

    -- 首帧自适应"全图视角"（2026-09-15）
    --   原来 INITIAL_ZOOM 是**按 900px 视口宽硬猜**的一个常数（见 eu4.lua 的注释），
    --   视口不是 900 就装不下整张图 —— 选国页左边加了「地图名」那一列之后
    --   地图面板只剩 ~548px，西非直接被切掉，这才暴露出来。
    --   改成等布局算完（Render 里第一次拿到有效 layout）按实际视口算倍率。
    self._needFitAll = true

    -- Interaction state
    self.hoveredProvinceId  = nil
    self.selectedProvinceId = nil
    -- 选择粒度："faction"=整国（整国染亮）／"province"=单省／nil=无选择
    self.selectionLevel_    = nil
    -- 只按国家选（选国页用）：点谁都只整国高亮，永不钻到省
    self.factionSelectOnly  = props.factionSelectOnly or false

    -- Army move mode: highlight valid target provinces
    self.armyMoveMode       = false
    self.armyMoveFrom       = nil
    self.armyMoveTargets    = {}          -- set of valid target province ids {[id]=true}
    self.elapsedTime_       = 0           -- for pulse animation
    -- 选中的军队 → 金色脉冲光晕（2026-09-23 用户："点之后可以发光来证明我们点击了它"）
    self.selectedArmy_      = nil         -- 行军军队对象（r.army）
    self.selectedGarrison_  = nil         -- 驻军所在省 id（r.provId）

    -- Callback (set externally)
    self.onProvinceClick = props.onProvinceClick or nil
    self.onArmyMoveTarget = props.onArmyMoveTarget or nil
    -- 点击地图上的军队旗标 → 打开军队面板（2026-09-23）
    self.onArmyClick = props.onArmyClick or nil
    -- 点击省上的驻军旗 → 打开左下角驻军面板，不选省
    self.onGarrisonClick = props.onGarrisonClick or nil

    -- Drag panning state (left-click drag)
    self.isDragging_   = false
    self.dragStartX_   = 0
    self.dragStartY_   = 0
    self.lastDragX_    = 0
    self.lastDragY_    = 0
    self.pointerDown_  = false

    -- Pointer position (for zoom-to-cursor on wheel)
    self.pointerX_ = nil
    self.pointerY_ = nil

    -- 多点触控（双指捏合缩放，手机版）
    self.touchPoints_ = {}          -- [pointerId] = {x, y}
    self.lastPinchDist_ = nil       -- 上一帧两指距离

    -- 手势状态：捏合缩放（锚点固定手指下的地点）+ 松手惯性平移
    self.pinchActive_        = false
    self.pinchStartDist_     = nil
    self.pinchBaseZoom_      = nil
    self.pinchAnchorScreen_  = nil  -- {x,y} 两指中点（屏幕）
    self.pinchAnchorLogical_ = nil  -- {x,y} 对应的地图逻辑坐标
    self.flingVX_            = 0    -- 惯性速度（逻辑像素/秒）
    self.flingVY_            = 0
    self.prevCamX_           = nil
    self.prevCamY_           = nil
    self.dragFromTouch_      = false

    -- 地图编辑工具（MapEditor）已于 2026-11-15 整体废弃，相关字段删除。

    -- 和平条约涂抹选省（历史时代3 式：按住左键滑动连续加选）
    -- 通用"涂抹模式"（2026-09-16 泛化）——两种场景共用同一套：
    --   ① 和平条约选省（外部用 isPaintable 限定"可索取省"）
    --   ② 国交行动（点/涂抹国家即执行：宣战、改善关系…）
    --   由外部设 paintEnabled + onPaintProvince，就进入该模式。
    self.paintEnabled = false       -- 是否处于涂抹模式（由面板/窗口开启）
    self.paintDown_   = false       -- 当前是否按住涂抹
    self.painted_     = false       -- 本次按住是否确实涂抹过省（用于区分单击 vs 涂抹）
    self.paintStartPickable_ = false -- 按住起点是否落在"可涂省"上（决定涂抹 vs 拖动地图）
    self.onPaintProvince = props.onPaintProvince or nil  -- 涂抹/点选回调(forceSelect)
    self.onPaintEnd      = props.onPaintEnd or nil       -- 一次涂抹结束（松开）回调
    self.isPaintable     = props.isPaintable or nil      -- 判断省是否可涂（nil=都可涂）
    -- 地形笔刷（2026-11-22）：编辑器「笔刷搭世界」用。
    --   开启后左键改成涂抹地形（见 MapInputController 的三个钩子）。
    --   回调：onTerrainBrushDown(x,y) → 返回 true 表示已处理，吞掉本次点击；
    --         onTerrainBrushMove(x,y) / onTerrainBrushUp()
    self.terrainBrushEnabled = false
    self.onTerrainBrushDown  = props.onTerrainBrushDown or nil
    self.onTerrainBrushMove  = props.onTerrainBrushMove or nil
    self.onTerrainBrushUp    = props.onTerrainBrushUp or nil
    self.brushDown_          = false

    -- 选中势力"国家外轮廓"缓存（点击选中国家时构建；切换选择时重算）
    -- 2026-11-24（B 方案）：outlineSegs_ 等矢量金边状态已随矢量层一起撤销

    -- shader LUT 状态（归属/地形/地图模式变化 → 重建 LUT 纹理）
    self.lutDirty_    = true
    self.lutSig_      = nil
    self.lutFrame_    = 0
    -- 视口同步回调（由地图 3D 层提供：把 widget 逻辑布局同步成 3D 视口矩形）
    self.onSyncViewport = props.onSyncViewport or nil

    -- View mode: "political" (faction colours) or "terrain" (CK3-style)
    self.viewMode_ = props.viewMode or "political"

    -- Lazy caches
    self.fontId_   = nil
    self.terrCenters_ = nil
    -- 整图底图：重试节流 + 失败计数（见 _wholeImageHandle）
    self.wholeRetryAt_ = 0
    ---@type table<string, number>
    self.wholeFail_    = {}    -- 每张整图的失败次数（仅用于日志节流）
    ---@type table<string, boolean>
    self.wholeDownloadAsked_ = {}  -- 已主动发起过下载的整图（避免重复请求）
    ---@type string|nil
    self.wholeLodPath_ = nil   -- 当前用的整图（用于 LOD 切换时打日志）
    -- 省份 ID 位图（P 社方案）：懒加载一次
    self.provinceBitmap_ = nil  --[[@as Image]]
    self.provinceBitmapAttempted_ = false

    -- LUT 刷新标记（势力/地形变化时重建）
    self.lutVersion_ = -1
    self.lutViewMode_ = nil

    -- Call parent constructor (MUST do this!)
    Widget.Init(self, props)
end

------------------------------------------------------------
-- Coordinate transforms
------------------------------------------------------------

--- Logical (map) coords  -->  screen coords (absolute).
function MapWidget:logicalToScreen(lx, ly)
    local l = self:GetAbsoluteLayout()
    if not l then return 0, 0 end
    local halfW = l.w * 0.5
    local halfH = l.h * 0.5
    local sx = (lx - self.camX) * self.zoom + halfW + l.x
    local sy = (ly - self.camY) * self.zoom + halfH + l.y
    return sx, sy
end

--- 算某个省在屏幕上的**包围盒尺寸**（用于判断旗标放不放得下）
---   2026-09-29 加：小省的旗标会溢出到邻省，需要按省的实际大小缩放。
---@param polygon table 省的多边形（地图坐标）
---@return number w 屏幕宽度
---@return number h 屏幕高度
function MapWidget:provinceScreenSize(polygon)
    if not polygon or #polygon < 3 then return 0, 0 end
    local minX, minY = math.huge, math.huge
    local maxX, maxY = -math.huge, -math.huge
    for i = 1, #polygon do
        local p = polygon[i]
        local sx, sy = self:logicalToScreen(p[1], p[2])
        if sx < minX then minX = sx end
        if sx > maxX then maxX = sx end
        if sy < minY then minY = sy end
        if sy > maxY then maxY = sy end
    end
    return maxX - minX, maxY - minY
end

--- Screen coords (absolute)  -->  logical (map) coords.
function MapWidget:screenToLogical(sx, sy)
    local l = self:GetAbsoluteLayout()
    if not l then return 0, 0 end
    local halfW = l.w * 0.5
    local halfH = l.h * 0.5
    local lx = (sx - l.x - halfW) / self.zoom + self.camX
    local ly = (sy - l.y - halfH) / self.zoom + self.camY
    return lx, ly
end

-- 游戏内顶栏遮挡的高度（屏幕像素）。相机上滑补偿用（2026-09-23）：
--   顶栏盖住视口顶部这一条，不补偿的话最上面的领土永远滑不出来、点不到。
local TOP_UI_PX = 64

--- Clamp the camera so the viewport stays inside the world map.
--- ⚠️ 顶部 UI 补偿（2026-09-23 用户："上滑到极限后，最上面的领土被顶栏挡住、点不到"）：
---   原本按"视口顶部 = 地图顶边"卡死，被顶栏盖住的那条领土永远露不出来；
---   现在允许相机再往上滑 TOP_UI_PX 个屏幕像素（换算成地图坐标），被挡的领土即可滑进可见区。
---   左右/底部不补（无遮挡，底部是海洋）。
function MapWidget:_clampCamera()
    local l = self:GetAbsoluteLayout()
    if not l or l.w <= 0 or l.h <= 0 then return end
    local minX = l.w * 0.5 / self.zoom
    local minY = l.h * 0.5 / self.zoom
    local padTop = TOP_UI_PX / self.zoom
    self.camX = clampCamAxis(self.camX, minX, Geography.MAP_W - minX)
    self.camY = clampCamAxis(self.camY, minY - padTop, Geography.MAP_H - minY)
end

--- 把整张世界图缩放到刚好装进**当前视口**，并居中。
---
--- 为什么不直接用 INITIAL_ZOOM：那是按「视口宽 ≈ 900px」硬猜的常数
--- （`mappacks/eu4.lua:36` 的注释写明）。视口一变（手机分辨率不同、
--- 选国页左边多了「地图名」那一列…）就装不下整图了 —— 表现是地图被切掉一边。
--- 这个函数按实际 layout 算，任何视口都对。
---@param fill number|nil 留白系数（默认 0.98，别贴边）
---@return boolean 成功与否（布局还没算好时返回 false）
function MapWidget:fitWholeMap(fill)
    local l = self:GetAbsoluteLayout()
    if not l or l.w <= 0 or l.h <= 0 then return false end
    fill = fill or 0.98
    -- 取两个轴向里更"紧"的那个，保证整图两个方向都装得下
    local z = math.min(l.w / Geography.MAP_W, l.h / Geography.MAP_H) * fill
    self.zoom = clamp(z, ZOOM_MIN, ZOOM_MAX)
    self.targetZoom = self.zoom
    self.camX = Geography.MAP_W * 0.5
    self.camY = Geography.MAP_H * 0.5
    -- 装不满的那个轴向 min>=max，clampCamAxis 会直接取中点（=居中），安全
    self:_clampCamera()
    return true
end

------------------------------------------------------------
-- Province lookup（P 社栅格位图方案：位图 = 唯一事实源）
------------------------------------------------------------

--- 懒加载省份 ID 位图（province_id.png，P社位图即数据）
---@return Image|nil
function MapWidget:getProvinceBitmap()
    if not self.provinceBitmapAttempted_ then
        self.provinceBitmapAttempted_ = true
        self.provinceBitmap_ = cache:GetResource("Image", MapPack.PROVINCE_ID_PATH)
        if not self.provinceBitmap_ then
            print("[Map] 警告：province_id.png 未加载，点击检测不可用")
        end
    end
    return self.provinceBitmap_
end

--- 按位图查色确定省份：逻辑坐标 → 位图像素 → O(1) 查省 ID。
--- 位图像素 RGB = (R=0, G=id>>8, B=id&0xFF)。
--- ⚠️ GetPixelInt 字节序 = 0xAABBGGRR（A 最高位，R 最低位）：
---   B = (v>>16)&0xFF, G = (v>>8)&0xFF
--- 点击命中省（2026-09-18 加"就近吸附"）
--- 用户需求：手指点偏一点（落在海面/边界缝隙/空白）时不该"没反应"，
--- 而应吸附到最近的省份 —— 这是所有地图游戏的通行容错做法（EU4/AoH3/三国志都有）。
--- 实现：先精确问一次位图；没中就在一个逐渐放大的方框里螺旋外扩找最近的非空像素。
---@param sx number
---@param sy number
---@param allowSnap boolean|nil 就近吸附（默认 **关**；2026-10-21 用户："点海居然还是相当于点这个领土"）
---@return number|nil
function MapWidget:getProvinceAtPoint(sx, sy, allowSnap)
    local lx, ly = self:screenToLogical(sx, sy)
    local img = self:getProvinceBitmap()
    if not img then
        return nil
    end

    -- 精确命中
    local id = self:_provinceIdAtLogical(lx, ly)
    if id then return id end

    -- 就近吸附（**默认关闭**）：以 SNAP_R 逻辑像素为半径，逐圈外扩找第一个省
    -- ⚠️ 2026-10-21 用户拍板：**点海/点荒地 = 不选中**（不再吸附到旁边陆地）。
    --   原设计是"手指容错"（EU4/AoH3 都这么做），但用户要精确：
    --   点海就该没反应，而不是选中隔壁领土。
    --   需要吸附的场景（编辑器涂抹）显式传 allowSnap=true。
    if allowSnap ~= true then return nil end
    -- 吸附半径按**屏幕**恒定（≈20px），换算成逻辑像素后夹在 [10, 40]：
    --   放大 → 吸得紧（不会抢到隔壁省）；缩小 → 吸得宽（手指精度的容错）
    -- （2026-09-18：原来写死 24 逻辑像素 —— zoom=3 时等于屏幕上 72px，太抢）
    local SNAP_R = math.min(40, math.max(10, 20 / math.max(self.zoom, 0.001)))
    local step = Geography.BITMAP_SCALE          -- 一轮走一个位图像素
    local maxRing = math.max(1, math.floor(SNAP_R / step))
    for ring = 1, maxRing do
        -- 上/下两条横边
        for dx = -ring, ring do
            local cand = self:_provinceIdAtLogical(lx + dx * step, ly - ring * step)
                or self:_provinceIdAtLogical(lx + dx * step, ly + ring * step)
            if cand then return cand end
        end
        -- 左/右两条竖边
        for dy = -ring + 1, ring - 1 do
            local cand = self:_provinceIdAtLogical(lx - ring * step, ly + dy * step)
                or self:_provinceIdAtLogical(lx + ring * step, ly + dy * step)
            if cand then return cand end
        end
    end
    return nil
end

--- 逻辑坐标 → 省 ID（位图 O(1) 查询；越界/海面返回 nil）
---@param lx number
---@param ly number
---@return number|nil
function MapWidget:_provinceIdAtLogical(lx, ly)
    local img = self:getProvinceBitmap()
    if not img then return nil end
    local px = math.floor(lx / Geography.BITMAP_SCALE)
    local py = math.floor(ly / Geography.BITMAP_SCALE)
    if px < 0 or py < 0 or px >= Geography.BITMAP_W or py >= Geography.BITMAP_H then
        return nil
    end
    local v = img:GetPixelInt(px, py)
    -- ⚠️ 2026-11-07：R 通道 = 255 表示「有地形但没有省份」的陆地
    --   （青藏、西域、蒙古等外围）。这些像素没有省号，不能当省份命中。
    --   字节序 0xAABBGGRR → R 是最低字节，不是最高位。
    local r = v & 0xFF
    if r >= 128 then return nil end
    local g = (v >> 8) & 0xFF
    local b = (v >> 16) & 0xFF
    local id = g * 256 + b
    if id <= 0 or id > #Provinces.data then
        return nil
    end
    return id
end

--- 2026-11-24（B 方案）：原 _buildOwnerOutlineAtlas / _getBorderAtlas / _buildOwnerOutline
---   已删除 —— 它们只服务「矢量选中金边」。现在选中高亮由 shader 的
---   selected_id / selected_faction uniform 逐像素绘制，不再需要任何几何轮廓。

------------------------------------------------------------
-- Selection helpers
------------------------------------------------------------

--- 调试资源注入（历史时代3 式快捷键：小键盘1/R/3/4/5 各资源 +100）
---@param kind string "gold"|"food"|"army"|"prestige"|"stability"
---@param amount number
function MapWidget:addDebugResource(kind, amount)
    local gs = self.gameState
    local fid = gs and gs.playerFactionId
    local f = fid and gs.factions[fid]
    if not f then return end
    local names = {
        gold = "金钱", food = "粮草", army = "兵力",
        prestige = "名声", stability = "稳定",
    }
    if kind == "gold" then
        f.gold = (f.gold or 0) + amount
    elseif kind == "food" then
        f.food = (f.food or 0) + amount
    elseif kind == "army" then
        f.armySize = (f.armySize or 0) + amount
    elseif kind == "prestige" then
        f.prestige = (f.prestige or 0) + amount
    elseif kind == "stability" then
        f.stability = math.min(100, (f.stability or 0) + amount)
    else
        return
    end
    if gs.addMessage then
        gs.addMessage("[" .. (names[kind] or kind) .. "] +" .. tostring(amount), "system")
    end
    print("[Debug] " .. (names[kind] or kind) .. " +" .. tostring(amount))
end

--- 决定"这次点击"应该选到哪一级
---
--- 规则（2026-10-22 简化）：
---   * 局内 → **任何缩放都直接选省**（两段式已废弃，玩家反馈"点不了地区"）
---   * 无主省/沙漠 → 不选中（清空）
---   * `factionSelectOnly`（选国页）→ 只选国家，**永不钻到省**
---@param provId number|nil
---@return string|nil level "province" | "faction" | nil（清空选择）
function MapWidget:_resolveSelectionLevel(provId)
    if not provId then return nil end
    local live = self.gameState and self.gameState.provinces[provId]
    if live and live.isWasteland then return nil end

    local ownerId = live and live.ownerId or nil

    -- 选国页：点谁都只按"国家"选（整国高亮 + 右侧介绍卡），不给钻到省
    if self.factionSelectOnly then
        return ownerId and "faction" or nil
    end

    -- 2026-10-25（用户："我选这个选中了地图国家，那么我应该一点就是整个国家才对"）：
    --   「国家」地图模式下点省 = **选中整个国家**（整国金色描边 + 省份面板仍显示单个省）。
    --   其余模式（地区/战争/盟友/资源/地形）保持"点省选省"——
    --   那些模式要看的是省本身的细节，整国高亮反而干扰。
    --   ⚠️ 2026-10-22 曾把整国高亮全关（当时用户嫌"一片都亮着"）；
    --      现在按地图模式区分：想看国家就切「国家」模式，想看细节就切别的模式。
    local mode = self.gameState and self.gameState.mapMode
    if (mode == nil or mode == "political") and ownerId then
        return "faction"
    end

    -- 其余模式：点省选省
    return "province"
end

--- 清掉地图上的选中高亮（2026-09-23 用户："关闭详情（点叉号）…为什么这个区块还是发亮"）：
---   省选中高亮 + 军队旗的沿形金光。由 UI 层在"用户主动关面板/点空白"时调
---   （GameUI.onClearMapHighlight → main.lua 注入）。
---   ⚠️ 不要在程序化 hide（如点别的省顺手收起）里调 —— 那会把刚设上的新高亮也清掉。
function MapWidget:clearSelectionHighlight()
    self.selectedArmy_     = nil
    self.selectedGarrison_ = nil
    self:setSelectedProvince(nil)
end

--- 只清军队金光（点省份时用 —— 省高亮随后由 setSelectedProvince 另设，不能一起清）
function MapWidget:clearArmyHighlight()
    self.selectedArmy_     = nil
    self.selectedGarrison_ = nil
end

---@param id number|nil 省 id（nil = 清空选择）
---@param level string|nil "province" | "faction"；不传则保持现有粒度（没有则按省兜底）
function MapWidget:setSelectedProvince(id, level)
    self.selectedProvinceId = id
    if not id then
        self.selectionLevel_ = nil
    elseif level then
        self.selectionLevel_ = level
    elseif not self.selectionLevel_ then
        -- ⚠️ 2026-10-22：兜底从"按 zoom 判定 faction/province"改成**恒定 province**
        --   （两段式已移除，任何缩放都选省，见 _resolveSelectionLevel）。
        self.selectionLevel_ = "province"
    end
    if self.shaderRenderer then
        -- 🔴 2026-12-03（用户："选国家的边界会发金光，放大缩小像流体一样闪"）：
        --   **恢复 shader 侧选中高亮**。
        --   2026-11-16 曾把它关掉，理由是"3D 下由矢量多边形描边"——
        --   但 2026-11-24 的 B 方案把 VectorBorderOverlay 整个撤销了，
        --   于是两边都不画金边，只剩残留的 selected_id 值在个别像素误判（闪烁）。
        --   ⚠️ 现在 shader 是唯一的边界来源，金边必须由它画。
        local selLevel = self.selectionLevel_ or "province"
        if selLevel == "faction" then
            -- 归属优先取实时态（编辑器/游戏内都可能变），退回静态数据
            local live = self.gameState and self.gameState.provinces
                and self.gameState.provinces[id]
            local ownerId = live and live.ownerId
            if not ownerId then
                local prov = Provinces.byId[id]
                ownerId = prov and prov.ownerId
            end
            print(string.format("[Map] 选中高亮：省 %s 归属=%s", tostring(id), tostring(ownerId)))
            self.shaderRenderer:setSelected(nil)
            self.shaderRenderer:setSelectedFaction(ownerId)
        else
            self.shaderRenderer:setSelectedFaction(nil)
            self.shaderRenderer:setSelected(id)
        end
    end
end

--- 标记 LUT 需要重建（归属变化 / 地图模式切换 / 编辑器上色后调用）
function MapWidget:markLutDirty()
    self.lutDirty_ = true
end

--- 归属签名：用于自动检测归属变化（大陆军占领、AI 战争等不经过本 widget 的修改）
---@return integer
function MapWidget:_lutSignature()
    local h = 2166136261
    local mode = tostring((self.gameState and self.gameState.mapMode) or "political")
    for i = 1, #mode do
        h = (h ~ mode:byte(i)) * 16777619
    end
    h = (h ~ (self.viewMode_ == "terrain" and 1 or 2)) * 16777619
    local provs = self.gameState and self.gameState.provinces
    if provs then
        for pid, st in pairs(provs) do
            local o = (st and st.ownerId) or 0
            -- ⚠️ occupiedBy 必须进签名（2026-10-21）：占领/解围只改这个字段，
            --   签名不含它 → LUT 不重建 → 地面颜色永远停在占领前。
            local occ = (st and st.occupiedBy) or 0
            local pn = tonumber(pid) or 0
            h = (h ~ (o * 31 + pn)) * 16777619
            h = (h ~ (occ * 131 + pn)) * 16777619
        end
    end
    return h
end

--- 领土缓存的失效检查 —— **两条渲染路线共用**（2026-11-09）
---   3D 时期这段写在 _refreshLutIfNeeded 里，而那个函数被 shaderRenderer 短路，
---   2D 下就完全不执行 → 占领/战争改变领土后，国名一直停在旧的几何中心。
function MapWidget:_refreshTerritoryIfNeeded()
    self.lutFrame_ = (self.lutFrame_ or 0) + 1
    if self.lutDirty_ then
        if (self.lutFrame_ - (self.lutLastBuild_ or -99)) < 4 then
            return false
        end
        self.lutDirty_ = false
    elseif (self.lutFrame_ % 20) == 0 then
        local sig = self:_lutSignature()
        if sig == self.lutSig_ then return false end
    else
        return false
    end
    self.lutLastBuild_ = self.lutFrame_
    self.lutSig_ = self:_lutSignature()
    -- 领土变了 → 国名的几何中心/包围盒也变了（2026-10-22）。不失效会一直画在旧位置。
    self.terrCenters_ = nil
    return true
end

--- LUT 重建（脏标记 or 每 20 帧兜底比对签名）
--- ⚠️ 单次重建实测约 9ms（CPU 侧 2×4096 次 Image:SetPixel），编辑器连续涂抹时
---    必须限流：两次重建至少间隔 4 帧，避免每笔都重建拖慢编辑器。
function MapWidget:_refreshLutIfNeeded()
    local sr = self.shaderRenderer
    if not sr then return end
    -- 失效判定与 2D 共用（见 _refreshTerritoryIfNeeded）
    if not self:_refreshTerritoryIfNeeded() then return end
    -- 🔴 2026-11-18 修（用户："在国家和地区的切换的时候就会很卡"）：
    --   **矢量填色模式下整块跳过 LUT 重建。**
    --
    --   为什么可以跳过：矢量模式下 shader 只画地形（vectorFillMode_ → terrain_pure=1），
    --   shader 里 `if (terrain_pure > 0.5) col = texture(terrain_map, ...)` 直接
    --   覆盖了 LUT 取到的颜色 —— 重建 LUT 对画面**没有任何影响**。
    --
    --   为什么必须跳过：updateLUT 内部会调 `mat_:SetSurfaceShader(SHADER_PATH)`
    --   强制重建采样器绑定，那等于**重新加载并编译 shader**。切一次地图模式
    --   （onSetMapMode → lutDirty_ = true）就触发一次，所以卡得明显。
    -- 2026-11-24（B 方案）：矢量填色已撤销，vectorFillMode_ 永远是 false，
    --   本函数不再需要按它短路 —— 每次都正常重建 LUT。
    sr:updateLUT(
        function(id) return self:_lutColorFor(id) end,
        function(id) return self:_lutFactionKeyFor(id) end,
        function(id) return self:_occupiedMark(id) end,
        -- ⚠️ 2026-10-26：第 4 个参数是**条纹色**（占领方颜色）。
        --   漏传时 MapShaderRenderer 用默认值 → 条纹色 = 原主色 → 条纹和地面同色
        --   完全看不见，表现就是"战斗胜利后直接变成占领方纯色、没有任何条纹"。
        function(id) return self:_lutOccupiedColorFor(id) end
    )
    -- 省界开关（2026-10-21）：按地图模式 —— 「地区」和「资源」模式画省界（要看到每块地），
    --   其余（国家/战争/盟友）只画国界。
    --   ⚠️ 2026-10-21 补：resource 也要（用户："资源的时候应该是显示每一个地区才对"）——
    --     资源/特产是**按省**标的，不画省界就分不清哪块地属于哪个标签。
    -- 2026-11-13 用户拍板：**所有地图模式都画省界**。
    --   原来只在「地区」「资源」模式画，国家模式下省界完全消失，
    --   导致同一势力内部看不到任何分隔线（用户："那块区域边界线和其他的不同"）。
    --   现在统一：国界 + 省界都画，都用同一套窄线（粗细由 MapShaderRenderer 控制）。
    --
    -- 🔴 2026-11-24：这里**不再**把省界压成 0。
    --   原来无条件 setProvinceBorder(false)，把 provinceBorder_ 永久设成 0；
    --   低倍率下矢量层不画边界、shader 又拿着 0 → 整张图一条边界都没有
    --   （用户："缩小的时候边界线没了、土地变成一整片紫色"）。
    --   现在二选一统一交给 MapShaderRenderer:_applyUniforms：
    --     zoom <  VECTOR_BORDER_MIN_ZOOM → shader 画像素省界/国界
    --     zoom >= VECTOR_BORDER_MIN_ZOOM → 矢量层画，shader 侧自动压制 0
    if sr.setProvinceBorder then
        sr:setProvinceBorder(true)
    end
    -- border_mix（国界线）交给 MapShaderRenderer 按 zoom 二选一
    --   （低倍率 shader 画、高倍率矢量层画）；这里不要再压成 0。
    -- shader 只画地形/海面，势力色由多边形半透明填充画
    --   （与省界同一份 polygon → 形状永远一致，放大不再是方块）
    -- 2026-11-24（B 方案）：shader 永远是地图的**唯一**渲染者。
    --   vectorFillMode = false → shader 按包配置的 terrain_pure / terrain_base 上色
    --   （政治地图 = 0/0，纯地形 = 1），LUT 直接生效。
    if sr.setVectorFillMode then
        sr:setVectorFillMode(false)
    else
        sr.vectorFillMode_ = false
    end
    print("[Map] LUT 重建（shader 地图上色）")
end

--- 聚焦到省份：把镜头移动到省份中心并选中它
---@param provinceId number
---@param zoom number|nil
---@return boolean
function MapWidget:focusProvince(provinceId, zoom)
    local prov = provinceId and Provinces.byId[provinceId]
    if not prov or not prov.center then return false end

    -- 显式按"省"粒度：本函数的语义就是"聚焦到这一块省"（不管当前倍率多低）
    self:setSelectedProvince(provinceId, "province")
    self.camX = prov.center[1]
    self.camY = prov.center[2]
    if zoom then
        self.zoom = clamp(zoom, ZOOM_MIN, ZOOM_MAX)
        self.targetZoom = self.zoom
    end
    self:_clampCamera()
    return true
end

function MapWidget:getSelectedProvince()
    return self.selectedProvinceId
end

--- 聚焦到一组省份的包围盒（和平条约打开时把镜头拉到被索取方领土）
--- 自动计算中心 + 适配视口的最佳缩放（留出条约左右栏的余量，避免遮挡）。
---@param provinceIds number[]|nil  逻辑坐标（地图单位）
---@param options table|nil { paddingRatio=0.18, maxZoom=2.2, instant=false }
---@return boolean
function MapWidget:focusTerritory(provinceIds, options)
    options = options or {}
    local l = self:GetAbsoluteLayout()
    if not l or l.w <= 0 or l.h <= 0 then return false end

    local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
    local n = 0
    for _, pid in ipairs(provinceIds or {}) do
        local prov = pid and Provinces.byId[pid]
        if prov and prov.center then
            local cx, cy = prov.center[1], prov.center[2]
            if cx < minX then minX = cx end
            if cx > maxX then maxX = cx end
            if cy < minY then minY = cy end
            if cy > maxY then maxY = cy end
            n = n + 1
        end
    end
    if n == 0 then return false end

    local padRatio = options.paddingRatio or 0.18
    local w = (maxX - minX) * (1 + padRatio * 2)
    local h = (maxY - minY) * (1 + padRatio * 2)
    if w < 1 then w = 1 end
    if h < 1 then h = 1 end

    -- 视口可用区 = 减去左右条约栏 + 顶部标题栏（用宽高比折算）
    local availW = l.w * 0.52   -- 中间地图可见区≈屏幕宽 52%
    local availH = l.h * 0.82   -- 顶部标题栏约 12%、底部留白
    local zoomX = availW / w
    local zoomY = availH / h
    local z = math.min(zoomX, zoomY)
    z = math.max(ZOOM_MIN, math.min(ZOOM_MAX, z))
    local maxZoom = options.maxZoom or 2.2
    if z > maxZoom then z = maxZoom end

    local cx = (minX + maxX) * 0.5
    local cy = (minY + maxY) * 0.5

    if options.instant then
        self.camX, self.camY, self.zoom, self.targetZoom = cx, cy, z, z
    else
        self.camX, self.camY = cx, cy
        self.targetZoom = z
    end
    self:_clampCamera()
    return true
end

------------------------------------------------------------
-- 多边形取用（描边/填色共用）
-- 2026-09-12：删掉低模（lodLow）。原因：金边是 2px 细线，容差 8px 的低模
-- 会把底图上 ±8px 的小弯捋成直线 → 用户看到"金边是直的、不贴边界"。
-- 现在数据本身就是「按判省位图共享像素边重建 + 容差 1px」的高精度环，
-- 低缩放/高缩放共用同一份几何，也就不再需要 LOD 切换。
------------------------------------------------------------

---@param prov table
---@return table[] polygon
function MapWidget:_renderPoly(prov)
    return prov.polygon
end

---@param prov table
---@return table[]|nil holes
function MapWidget:_renderHoles(prov)
    return prov.holes
end


------------------------------------------------------------
-- Live ownership helpers
------------------------------------------------------------

--- Live owner faction id for a province (falls back to static data).
---@param prov table province record (static data is fine, we read .id)
---@return number|nil
function MapWidget:_ownerId(prov)
    if self.gameState and self.gameState.provinces then
        local live = self.gameState.provinces[prov.id]
        if live and live.ownerId ~= nil then
            return live.ownerId
        end
    end
    return prov.ownerId
end

--- Faction colour by faction id.
---@param factionId number|nil
function MapWidget:_factionColorById(factionId)
    if factionId then
        -- ⚠️ 2026-11-07 顺序改了：**先读实际势力颜色，再用 geo 表兜底**。
        --    原来反过来 —— FACTION_GEO_COLORS 是**旧大陆包**按 id 硬编码的调色板，
        --    春秋包的势力 id 完全不同（1=周、2=齐、3=晋、4=楚…但颜色定义不同），
        --    结果春秋图上一律显示旧大陆那 21 个颜色，我生成的配色完全没用上
        --    （用户实测：楚在数据里是紫红 170,80,100，画出来是橄榄绿 105,138,80）。
        if self.gameState and self.gameState.factions then
            local faction = self.gameState.factions[factionId]
            if faction and faction.color then
                return faction.color[1] or 180,
                       faction.color[2] or 180,
                       faction.color[3] or 180
            end
        end
        local gc = FACTION_GEO_COLORS[factionId]
        if gc then
            return gc[1], gc[2], gc[3]
        end
    end
    return UNOWNED_R, UNOWNED_G, UNOWNED_B
end

--- Get the faction colour for a province (uses LIVE ownership when available).
function MapWidget:_factionColor(prov)
    return self:_factionColorById(self:_ownerId(prov))
end

--- Live faction display name by id (falls back to "?").
function MapWidget:_factionName(factionId)
    if self.gameState and self.gameState.factions then
        local f = self.gameState.factions[factionId]
        if f then return f.name or "?" end
    end
    return "?"
end

--- 从国家的**省中心**里挑一个最适合放国名的点（2026-10-22 替代 polylabel）。
---
--- 为什么换掉 polylabel：
---   polylabel 虽好（离边界最远），但① 代码复杂、自己移植出过崩（`poly[0]` 索引错），
---   ② 对"等宽候选"有多个等价解，浮点误差会让国名在几个点之间跳（瞬移）。
---   省中心方案简单、**确定性**（输入一样输出永远一样）、不会跑出领土——
---   因为省中心本来就落在本国某个省内。
---
--- 怎么挑：优先「首都所在省」；否则选**离本国其他省重心最近的省中心**
---   （= 最靠中间的那块，视觉上最像"国土中央"）。
---   全是 O(n) 遍历，无迭代、无浮点累积误差。
---@param provIds number[]
---@param capitalId number|nil 首都省 id（有就优先用）
---@return number|nil x
---@return number|nil y
function MapWidget:_bestProvinceCenter(provIds, capitalId)
    -- ① 首都所在省：直接用它（最稳，P 社也常把国名标在首都附近）
    if capitalId then
        local cprov = Provinces.byId[capitalId]
        if cprov and cprov.center then
            return cprov.center[1], cprov.center[2]
        end
    end

    -- ② 没有首都 → 收集所有有 center 的省，算它们的中点，再取离中点最近的省中心
    local bestX, bestY
    local sx, sy, n = 0, 0, 0
    for i = 1, #provIds do
        local prov = Provinces.byId[provIds[i]]
        if prov and prov.center then
            sx = sx + prov.center[1]
            sy = sy + prov.center[2]
            n = n + 1
        end
    end
    if n == 0 then return nil end

    local mx, my = sx / n, sy / n
    local bestD = math.huge
    local bestId
    for i = 1, #provIds do
        local prov = Provinces.byId[provIds[i]]
        if prov and prov.center then
            local dx, dy = prov.center[1] - mx, prov.center[2] - my
            local d = dx * dx + dy * dy
            local pid = prov.id or 0
            -- 同距离时取省 id 小的（确定性 tie-break：不依赖遍历顺序）
            if d < bestD - 1e-9
                or (math.abs(d - bestD) <= 1e-9 and (not bestId or pid < bestId)) then
                bestD = d
                bestId = pid
                bestX, bestY = prov.center[1], prov.center[2]
            end
        end
    end
    if not bestX then return nil end
    return bestX, bestY
end

--- Build (and cache) the capital marker list from live faction data.
--- 每个势力的 capitalId 即首都（GenFactions 生成）；EU4 数据无 ownerId，
--- 计算每个势力的领土几何中心与包围盒（所有省份 center 平均 + bbox 合并），
--- 国名显示在领土中央（避免拉远错位）；bbox 用于屏幕面积过滤与碰撞避让。
---@return table[]  array of { factionId, center={x,y}, bbox={minX,minY,maxX,maxY} }
function MapWidget:_buildTerritoryCenters()
    if self.terrCenters_ then return self.terrCenters_ end
    local list = {}
    local gs = self.gameState
    if gs and gs.factions then
        -- ⚠️ 2026-10-22：势力记录**不一定带 provinces 数组**。
        --   选国页的 selectGS.factions[id] 只有 { id, name, color }
        --   （领土是反过来存在 selectGS.provinces[pid].ownerId 里的），
        --   而开局后的 GameState 才有 f.provinces。原来只认 f.provinces
        --   → 选国页一个国名都不显示（用户："在这个界面显示国家"）。
        --   兼容做法：势力有 provinces 就直接用；没有就从 gs.provinces 反查。
        local reverse = nil    -- 懒构建：fid → {pid, ...}
        local function ownedBy(fid)
            if reverse then return reverse[fid] end
            reverse = {}
            for pid, p in pairs(gs.provinces or {}) do
                local oid = p and p.ownerId
                if oid then
                    local t = reverse[oid]
                    if not t then t = {}; reverse[oid] = t end
                    t[#t + 1] = pid
                end
            end
            return reverse[fid]
        end

        for fid, f in pairs(gs.factions) do
            local provs = f and f.provinces
            if not provs or #provs == 0 then
                provs = ownedBy(fid)
            end
            if provs and #provs > 0 then
                local sx, sy, n = 0, 0, 0
                local bMinX, bMinY, bMaxX, bMaxY = nil, nil, nil, nil
                for _, pid in ipairs(provs) do
                    local prov = Provinces.byId[pid]
                    if prov and prov.center then
                        sx = sx + prov.center[1]
                        sy = sy + prov.center[2]
                        n = n + 1
                    end
                    local bb = prov and spatialIdx:getAABB(prov.id)
                    if bb then
                        if not bMinX or bb.minX < bMinX then bMinX = bb.minX end
                        if not bMinY or bb.minY < bMinY then bMinY = bb.minY end
                        if not bMaxX or bb.maxX > bMaxX then bMaxX = bb.maxX end
                        if not bMaxY or bb.maxY > bMaxY then bMaxY = bb.maxY end
                    end
                end
                if n > 0 then
                    -- ⚠️ 2026-10-22（用户："他们所处的位置怎么都不对啊"）：
                    --   原来 center = 所有省中心的**算术平均** —— 凹形/分散领土
                    --   的平均点会落到别国地盘或海里（秦的国名跑到犬戎地界，
                    --   蔡/宋跑到楚国里，吴/越一个跑到越、一个跑到海上）。
                    --   现在改为**从本国省中心里挑一个**（优先首都省），
                    --   保证点一定落在本国某个省内，且不依赖迭代 → 不会瞬移。
                    local cx, cy = sx / n, sy / n    -- 兜底值
                    local px, py = self:_bestProvinceCenter(provs, f.capitalId)
                    if px then cx, cy = px, py end
                    list[#list + 1] = {
                        factionId = fid,
                        center    = { cx, cy },
                        bbox      = bMinX and {
                            minX = bMinX, minY = bMinY, maxX = bMaxX, maxY = bMaxY,
                        } or nil,
                    }
                end
            end
        end
    end
    table.sort(list, function(a, b) return a.factionId < b.factionId end)
    self.terrCenters_ = list
    return self.terrCenters_
end

--- LUT 颜色函数：省 id → {r,g,b}（0-255）。返回 nil 用默认色。
--- political 模式：势力色；无主 = 米色。terrain 模式：地形色。
---@param id number
---@return table|nil
function MapWidget:_lutColorFor(id)
    local prov = Provinces.byId[id]
    if not prov or prov.isOcean then
        return nil
    end
    -- 🔴 2026-11-24（用户："未占领地区…那一个颜色"）：
    --   删除 chunkColor 随机上色，无主省统一用 UNOWNED 灰白（与 2D/编辑器一致）。
    -- 编辑器等外部上色回调优先（自定义政治着色）
    if self.overlayColorFn then
        local r, g, b = self.overlayColorFn(id, prov)
        if r then return { r, g, b } end
        -- 无主省：默认涂无主色（盖住底图）。
        -- ⚠️ 2026-10-27：编辑器换用「地形+省界」底图后，涂色会把地形整片盖掉
        --    → 编辑器可设 overlayShowBasemap = true 让无主省**透出底图**（返回 nil 即不填）。
        --    仍保留省界：省界线由 overlayColorFn 之外的另一条路径画（见 _drawBorders）。
        if self.overlayShowBasemap then
            return nil
        end
        -- 🔴 2026-11-23 修正（用户："你把无人占领的地区以及这些势力的颜色都搞成米白色了"）：
        --   上一版**无条件**判荒地，把"有主的荒地省"也涂成了米黄 → 势力色全丢
        --   （春秋包 146 个 isWasteland 省里有主的占多数）。
        --   正确优先级是**一次判完**，不是"先给个色再覆盖"：
        --     ① 有主      → 用回调给的势力色（上面已 return）
        --     ② 无主+荒地 → 荒地米黄
        --     ③ 无主      → 无主灰
        --   ⚠️ 荒地只影响"无主"这一档，绝不覆盖势力色。
        local liveW = self.gameState and self.gameState.provinces
            and self.gameState.provinces[id]
        local owned = liveW and liveW.ownerId
        if not owned and ((liveW and liveW.isWasteland) or prov.isWasteland) then
            return { WASTELAND_R, WASTELAND_G, WASTELAND_B }
        end
        return { UNOWNED_R, UNOWNED_G, UNOWNED_B }
    end
    -- ⚠️ 2026-10-21：荒地**先判**（用户："荒地还是没有显示出来"）。
    --   语义（见文件顶 WASTELAND_* 注释）：灰白 = 未占领（可点）／米色 = 荒地（不可点）。
    --   原来这里不查 isWasteland → 荒地落进"无主"分支 → 两者同色，分不清。
    --   放在 overlayColorFn 之后（编辑器自定色优先），但在地形/势力色之前
    --   （荒地任何视图模式都固定米色，用户 2026-09-23 拍板）。
    local live = self.gameState and self.gameState.provinces and self.gameState.provinces[id]
    -- ⚠️ 2026-11-15：地图包可声明 IGNORE_WASTELAND（空白沙盒包）→ 荒地也按无主处理
    local ignoreWaste = false
    do
        local okMP, MP = pcall(require, "data.MapPack")
        if okMP and MP and MP.getActive then
            local pk = MP.getActive()
            ignoreWaste = (pk and pk.IGNORE_WASTELAND == true)
        end
    end
    -- 🔴 2026-11-23 修（用户："你把无人占领的地区以及这些势力的颜色都搞成米白色了"）：
    --   荒地判断原来写在**归属判断之前**，于是"有主的荒地省"也被涂成米黄 →
    --   春秋 146 个 isWasteland 省里绝大多数有主（秦/楚/晋…），势力色整片消失。
    --   （矢量填色路径 2026-11-23 已修成"有主优先"，这里 LUT 路径是同一 bug 的第二处。
    --    低倍率 LOD 重新启用 LUT 后它又露出来了 —— 见 MapRenderPass 的 lowZoomFillActive。）
    --   正确优先级：地形模式 → ① 有主 → 势力色  ② 无主+荒地 → 米黄  ③ 无主 → 灰白
    -- 地形模式（2026-09-19 用户：「文化」按钮改「地形」）：
    --   走 mapMode（不是 viewMode_）—— LUT 签名本来就含 mapMode，切模式自动重建，少一处同步
    -- ⚠️ 2026-10-21 修 bug：原来读 `prov.terrain`（**静态省份数据**），
    --   但地形是 GameState 在运行时算好写进 `live.terrain` 的（见 GameState.lua 的
    --   `if not p.terrain then ... TerrainReal ...`）。静态表里**没有 terrain 字段**
    --   → 永远 fallback 到"平原" → 全图一个色（用户："资源地图全都是一个颜色"）。
    --   改为**优先 live.terrain，回退 prov.terrain**（编辑器等无 gameState 的场景仍可用静态）。
    local terrainName = (live and live.terrain) or prov.terrain
    if self.gameState and self.gameState.mapMode == "terrain" then
        return TERRAIN_VIEW_COLORS[terrainName] or TERRAIN_VIEW_COLORS["平原"]
    end
    if self.viewMode_ == "terrain" then
        return TERRAIN_VIEW_COLORS[terrainName] or TERRAIN_VIEW_COLORS["平原"]
    end
    -- 地面色（2026-10-26）
    --   「保留条纹」模式（默认，学 AoH3）：地面 = **原主色**，占领方色走斜纹。
    --     看得出"这块地原本是谁的、现在谁占着"。
    --   「直接占领」模式：地面直接换成占领方色（最干净，适合不想看条纹的玩家）。
    --   历史：2D 路径 2026-09 就是「保留条纹」；2026-10-21 的 3D LUT 改造
    --     误改成"实控方优先"（= 直接占领），条纹只剩黑色，原设计丢失（用户："我们当初就设计好了"）。
    local oid = self:_ownerId(prov)
    if MapRenderer.OccStyleIsDirect() then
        local liveOcc = live and live.occupiedBy
        if liveOcc then oid = liveOcc end
    end
    if oid then
        local r, g, b = self:_factionColorById(oid)
        -- ⚠️ 亮度补偿（2026-10-21）：3D shader 的 ACES 逆变换对饱和色压缩过度，
        --   势力色比 2D 暗（用户："势力的颜色好像太淡了…有些发暗"）。
        --   只提亮**势力色** —— 荒地/无主/海色不动（用户："不要改变荒地"）。
        return { math.min(255, r * FACTION_GAIN), math.min(255, g * FACTION_GAIN), math.min(255, b * FACTION_GAIN) }
    end
    -- 无主 + 荒地 → 米黄（荒地只影响"无主"这一档，绝不覆盖上面的势力色）
    if not ignoreWaste and ((live and live.isWasteland) or prov.isWasteland) then
        return { WASTELAND_R, WASTELAND_G, WASTELAND_B }
    end
    -- 无主省：灰白（与矢量路径 / 2D 的 UNOWNED_* 一致）
    return { UNOWNED_R, UNOWNED_G, UNOWNED_B }
end

--- 省是否处于"被占领、尚未割让"状态（shader 用它决定叠不叠斜纹）。
--- 语义与 2D 路径一致：occupiedBy 存在且与原主不同才算（同主 = 已割让/已归位）。
--- 地形模式返回 false：那个模式地面是地形色、不表达归属，叠占领斜纹只会干扰读数。
---@param id number
---@return boolean
function MapWidget:_occupiedMark(id)
    if self.viewMode_ == "terrain" then return false end
    if self.gameState and self.gameState.mapMode == "terrain" then return false end
    -- 「直接占领」模式：地面已经整块变占领方色，再叠条纹没有意义
    if MapRenderer.OccStyleIsDirect() then return false end
    local live = self.gameState and self.gameState.provinces and self.gameState.provinces[id]
    if not live then return false end
    local occ = live.occupiedBy
    return occ ~= nil and occ ~= live.ownerId
end

--- 占领条纹的颜色（2026-10-26）= **占领方**的颜色
---   原设计（2D 路径 2026-09）：地面原主色 + 条纹占领方色，学的是历史时代3。
---   未占领 / 地形模式 → 返回 nil（shader 侧回落到原主色，不会出色差）。
---@param id number
---@return number[]|nil {r,g,b}
function MapWidget:_lutOccupiedColorFor(id)
    if not self:_occupiedMark(id) then return nil end
    local live = self.gameState and self.gameState.provinces and self.gameState.provinces[id]
    local occ = live and live.occupiedBy
    if not occ then return nil end
    local r, g, b = self:_factionColorById(occ)
    -- 与 _lutColorFor 用同一个亮度补偿：两层都提亮，混出来的条纹才不会偏暗
    return { math.min(255, r * FACTION_GAIN), math.min(255, g * FACTION_GAIN),
             math.min(255, b * FACTION_GAIN) }
end

--- LUT 势力键函数：省 id → 边界判定键（同势力同键 → 不画内部边界）。
--- 有主省 = faction_id；无主省 = 256 + id（每省唯一，与势力键不冲突）；
--- 海洋 = 0（由 shader 单独处理海岸线）。
---@param id number
---@return number
function MapWidget:_lutFactionKeyFor(id)
    local prov = Provinces.byId[id]
    if not prov or prov.isOcean then
        return 0
    end
    -- 🔴 2026-11-03：荒地露地形底图（用户："荒地从此显示底图"）。
    --   TERRAIN_BASE=1 时给荒地返回 TERRAIN_KEY=65535，shader 见到就用 terrain_map 上色。
    --   ⚠️ 这条必须和 map/MapLayer.lua 的 factionKeyFn 保持一致，
    --      否则「首次建 LUT」和「刷新 LUT」会给出不同键，画面会来回跳。
    --   🔴 2026-11-23：**只对无主荒地**生效。有主的荒地省键值必须跟着归属走，
    --      否则 shader 会按 TERRAIN_KEY 把它画成地形色、盖掉 LUT 里的势力色
    --      （与 _lutColorFor 的"有主优先"配套，缺一个就会势力色消失）。
    local liveKW = self.gameState and self.gameState.provinces and self.gameState.provinces[id]
    local ownedKW = liveKW and liveKW.ownerId
    if not ownedKW and ((liveKW and liveKW.isWasteland) or prov.isWasteland) then
        local pk = (function()
            local ok, MP = pcall(require, "data.MapPack")
            return ok and MP and MP.getActive and MP.getActive()
        end)()
        if pk and (tonumber(pk.TERRAIN_BASE) or 0) > 0.5 then
            return 65535
        end
    end
    -- 地形模式：每省独立键 → 画出全部省界（地形按地块看，不该按国家合并）
    --   ⚠️ 2026-11-03：荒地已在上面返回 TERRAIN_KEY，走不到这里；
    --      非荒地仍用 256+id 画省界。但 256+id 会落进 shader 的 isTerrain 判定区间吗？
    --      不会：isTerrain 判定是 key >= 65534.5，而 256+id 最大约 256+3359 = 3615。
    if self.gameState and self.gameState.mapMode == "terrain" then
        return 256 + id
    end
    local oid = self:_ownerId(prov)
    -- 被占领省归入**占领方**的边界组（2026-10-21）：地面已换占领方色，边界也得跟着，
    --   否则会出现"占领方颜色的地却画着原主的国界线"这种自相矛盾的画面。
    local liveOcc = self.gameState and self.gameState.provinces
        and self.gameState.provinces[id] and self.gameState.provinces[id].occupiedBy
    if liveOcc then oid = liveOcc end
    if oid then
        return oid
    end
    -- ⚠️ 2026-11-07（用户："没有颜色的地方是纯白的，没有任何省份的分化，所以不该有这么多黑线"）：
    --   无主省必须**共用一个键**，否则每省一个唯一键 → shader 认为相邻两省是"不同势力"
    --   → 无主区铺满深色国界线。必须与 map/MapLayer.lua 的 UNOWNED_KEY 一致（271）。
    --   ⚠️ terrain 模式例外（上面已提前 return 256+id）：那个模式就是要每省独立、画出全部省界。
    return UNOWNED_KEY
end

-- 地图每帧更新（2026-10-10 拆到 map/MapCameraController.lua，145 行）
--   调试快捷键／键盘平移／惯性／缩放／捏合／相机钳制／shader 同步。
local MapCameraController = require("map.MapCameraController")
MapCameraController.setDeps({
    CAM_PAN_SPEED = CAM_PAN_SPEED, PAN_FLING_DECAY = PAN_FLING_DECAY,
    PAN_FLING_MIN = PAN_FLING_MIN, ZOOM_LERP_SPEED = ZOOM_LERP_SPEED,
    UI = UI,
})
MapCameraController.install(MapWidget)


------------------------------------------------------------
-- 底图（整图）
------------------------------------------------------------

--- 取整图纹理句柄；失败返回 0。
--- 失败分两种，处理方式相反：
---   ① 资源还在「边玩边下」（手机首次进入）→ 主动催下载 + 隔 0.5s 清负缓存重试
---   ② 文件已在本地却仍解不出来（纹理超设备上限/显存不够）→ **不再重试**
---      （重试等于反复解码几十 MB 的 PNG，只会让画面一直卡）
---@param path string|nil
---@return number handle
function MapWidget:_wholeImageHandle(path)
    if not path or path == "" then
        return 0
    end
    local wasLoaded = ImageCache.IsLoaded(path)
    local t0 = os.clock()
    local h = ImageCache.Get(path)
    if h and h > 0 then
        if not wasLoaded then
            print(string.format("[Map] 底图解码 %s → %.0f ms", path, (os.clock() - t0) * 1000))
        end
        return h
    end

    -- 文件在本地了吗？（拿不到下载状态 API 时按「在本地」处理，只看解码结果）
    local c = GetCache()
    local state = (c and c.GetDownloadState) and c:GetDownloadState(path) or nil
    local localReady = (state == nil) or (state == DOWNLOAD_COMPLETED)
    if localReady then
        local n = (self.wholeFail_[path] or 0) + 1
        self.wholeFail_[path] = n
        if n == 1 then
            print(string.format("[Map] ⚠️ 底图解码失败（本地已有文件，判为设备纹理/显存限制）: %s", path))
        end
        return 0
    end

    -- 还没下完：催下载 + 节流重试
    local n = (self.wholeFail_[path] or 0) + 1
    if n > WHOLE_MAX_RETRY then
        return 0
    end
    if os.clock() >= self.wholeRetryAt_ then
        self.wholeRetryAt_ = os.clock() + WHOLE_RETRY_SEC
        self.wholeFail_[path] = n
        if n == 1 or n % 10 == 0 then
            print(string.format("[Map] ⏳ 底图还在下载 %s（第 %d 次重试，state=%s）",
                path, n, tostring(state)))
        end
        ImageCache.Release(path)              -- 清负缓存，下一轮重新尝试解码
        if not self.wholeDownloadAsked_[path] then
            self.wholeDownloadAsked_[path] = true
            if c and c.DownloadResource then
                c:DownloadResource(path, function(ok, err)
                    print(string.format("[Map] 底图下载 %s → %s%s", path, tostring(ok),
                        err and (" / " .. tostring(err)) or ""))
                end)
            end
        end
    end
    return 0
end

--- 底图是否已就绪（载入画面据此决定「要不要再等一帧」—— 手机首次进入要下载底图）。
--- 未就绪时顺手催一下（首次会发起 DWP 下载），所以载入循环里调它就能推进下载。
---@return boolean
function MapWidget:IsMapImageReady()
    local p = MapPack.WHOLE_IMAGE_HALF_PATH or MapPack.WHOLE_IMAGE_PATH
    if not p then
        return true
    end
    if ImageCache.IsLoaded(p) then
        return true
    end
    self:_wholeImageHandle(p)
    return false
end

--- 交战标记图标（双剑交叉）句柄；加载不出来返回 0（调用方退回白叉）。
--- 路径在 GameConfig.Icons.battle.path（玩家/模组可改）；手机首次可能还在下载，
--- 所以失败时隔 1 秒清一次负缓存重试。
---@return number handle
function MapWidget:_battleIconHandle()
    local cfg = GameConfig.Icons and GameConfig.Icons.battle
    ---@type string|nil
    local path = nil
    if type(cfg) == "table" then
        path = cfg.path                      -- { path =, size =, frames =, fps = }
    elseif type(cfg) == "string" then
        path = cfg                           -- 兼容只写路径的老写法
    end
    if not path or path == "" then
        return 0
    end
    local h = ImageCache.Get(path)
    if h and h > 0 then
        return h
    end
    local now = os.clock()
    if now >= (self.battleIconRetryAt_ or 0) then
        self.battleIconRetryAt_ = now + 1.0
        ImageCache.Release(path)
    end
    return 0
end

--- 被占领省的斜条纹图案句柄；配套 GameConfig.Icons.occupiedStripes（模组可换）
--- ⚠️ 必须带 **REPEAT** 标志创建：条纹靠"平铺"铺满整个省，默认 CLAMP 模式下
---    只有第一格是实的、其余是边缘拉伸 → 看起来什么都没有（踩过）。
---@return number handle
function MapWidget:_occupiedStripeHandle()
    local path = GameConfig.Icons and GameConfig.Icons.occupiedStripes
    if not path or path == "" then
        return 0
    end
    if self.stripeHandle_ and self.stripeHandle_ > 0 then
        return self.stripeHandle_
    end
    local now = os.clock()
    if now < (self.stripeRetryAt_ or 0) then
        return 0
    end
    self.stripeRetryAt_ = now + 1.0
    local nvg = ImageCache.GetContext and ImageCache.GetContext()
    if not nvg then
        return 0
    end
    -- 6 = NVG_IMAGE_REPEATX(2) | NVG_IMAGE_REPEATY(4)
    local h = nvgCreateImage(nvg, path, 6)
    if h and h > 0 then
        self.stripeHandle_ = h
        print("[Map] 被占领条纹贴图已加载：" .. path)
        return h
    end
    return 0
end

--- 选当前帧该画的整图：低倍率→半分辨率（省显存），≥WHOLE_FULL_ZOOM→全分辨率。
--- 全分辨率未就绪（如手机显存不足/加载失败）时自动回退半分辨率，绝不空图。
---@return number handle
---@return string|nil path
function MapWidget:_pickWholeImage()
    -- ① 运行时纹理（2026-10-28）：编辑器「生成随机世界」的底图在内存里，没有路径。
    --    这类世界只有一张全尺寸图（生成时就不做 LOD），直接用。
    if MapPack.runtimeWholeTexture then
        -- 🔴 2026-10-28 最终解：**用 nvgCreateVideo 直接包 Texture2D，全程不碰文件**。
        --
        -- 走过两条弯路（都失败，别再试）：
        --   ① 存沙箱 PNG + nvgCreateImage(path) → 手机报 "Could not find resource"
        --      （nvgCreateImage 走资源系统，解析不到沙箱路径）
        --   ② 用 nvgCreateImageRGBA → 该 API 不存在
        --
        -- nvgCreateVideo(ctx, texture) 接受 Texture2D 对象，正好是我们生成的东西。
        -- 手机真机已验证可用（scripts/dev/RttScreenTest.lua 里的结论：
        --   "手机 2048×2048 render target 可建、nvgCreateVideo 可采样、贴图渲染正常"）。
        --
        -- ⚠️ 只创建一次，失败也**不重试**（避免刷错误）。用 runtimeNvgTried_ 防重入。
        -- ⚠️ 句柄存 MapPack 而不是 self（2026-10-28 修）：编辑器 opts.rebuild → assemble()
        --    会**重建 mapWidget**，新实例的 self.runtimeNvgHandle_ 是 nil，
        --    但 runtimeNvgTried_ 已是 true → 永远不再创建 → 底图空白、全图米色。
        if not MapPack.runtimeNvgTried_ then
            MapPack.runtimeNvgTried_ = true
            local tex = MapPack.runtimeWholeTexture
            local okUI, UIlib = pcall(require, "urhox-libs/UI")
            local ctx = (okUI and UIlib and UIlib.GetNVGContext) and UIlib.GetNVGContext() or nil
            if ctx and tex then
                local h = nvgCreateVideo(ctx, tex)
                if h and h > 0 then
                    MapPack.runtimeNvgHandle = h
                    print("[Map] 运行时底图 nvgCreateVideo → handle=" .. tostring(h))
                else
                    print("[Map] ⚠️ nvgCreateVideo 失败（返回 " .. tostring(h) .. "）→ 只画矢量层，不再重试")
                end
            else
                print("[Map] ⚠️ 拿不到 nvg ctx 或纹理 → 只画矢量层，不再重试")
            end
        end
        self.runtimeNvgHandle_ = MapPack.runtimeNvgHandle
        if self.wholeLodPath_ ~= "__runtime__" then
            self.wholeLodPath_ = "__runtime__"
        end
        return (self.runtimeNvgHandle_ or 0), "__runtime__"
    end

    local full = MapPack.WHOLE_IMAGE_PATH
    local half = MapPack.WHOLE_IMAGE_HALF_PATH
    local handle, path = 0, nil
    if full and self.zoom >= WHOLE_FULL_ZOOM then
        local h = self:_wholeImageHandle(full)
        if h > 0 then handle, path = h, full end
    end
    if handle <= 0 and half then
        local h = self:_wholeImageHandle(half)
        if h > 0 then handle, path = h, half end
    end
    -- 没有半分辨率版、或半分辨率加载失败：低倍率时仍用全分辨率顶着
    if handle <= 0 and full then
        local h = self:_wholeImageHandle(full)
        if h > 0 then handle, path = h, full end
    end
    if path ~= self.wholeLodPath_ then
        self.wholeLodPath_ = path
        print(string.format("[Map] 底图 → %s (zoom=%.2f)", tostring(path), self.zoom))
    end
    return handle, path
end

--- 预加载底图（建地图 widget 时同步解一次）。
--- 两张都解：半分辨率（低倍率用）+ 全分辨率（放大到 ≥1.0 用）——
--- 否则第一次捏合放大要现解码几百毫秒，手感上就是「卡一下」。
--- 返回主用图（半分辨率）句柄。
---@return number handle
function MapWidget:PreloadMapImage()
    -- 按需加载（2026-11-01）：位图只在“没有3D shader地图层”的兜底路径才真正需要。
    --   两条 5640×3840 底图同步预解码会占住开局帧；有 shader 地图时先跳过，
    --   真要回退2D时由 _pickWholeImage 在第一帧按原逻辑解码。
    if self.shaderRenderer ~= nil and self.overlayColorFn == nil then
        print("[Map] 3D shader 地图在位，跳过位图预载")
        return 0
    end
    local half = MapPack.WHOLE_IMAGE_HALF_PATH
    local full = MapPack.WHOLE_IMAGE_PATH
    local t0 = os.clock()
    local h = self:_wholeImageHandle(half or full)
    if full and full ~= half then
        self:_wholeImageHandle(full)     -- 全分辨率：失败也继续（_pickWholeImage 会回退半图）
    end
    print(string.format("[Map] 底图预载完成 %.0f ms（半图 handle=%s）",
        (os.clock() - t0) * 1000, tostring(h)))
    return h
end

--- 分块瓦片底图（回退路径：地图包没配 WHOLE_IMAGE_PATH 时使用）
--- 瓦片按需解码、每帧限流，未就绪的块会短暂露黑底 —— 主线已改整图。
---@param nvg any
---@param vMinX number
---@param vMinY number
---@param vMaxX number
---@param vMaxY number
function MapWidget:_renderTileBackground(nvg, vMinX, vMinY, vMaxX, vMaxY)
    local txMin = math.max(0, math.floor(vMinX / TILE_L))
    local txMax = math.min(TILE_COLS - 1, math.floor(vMaxX / TILE_L))
    local tyMin = math.max(0, math.floor(vMinY / TILE_L))
    local tyMax = math.min(TILE_ROWS - 1, math.floor(vMaxY / TILE_L))

    -- 每帧最多新建 N 张瓦片（PNG 解码很贵，一次全建会卡顿）；
    -- 同时向外扩一圈做「预加载」（只加载不绘制），拖动/缩放时下一块已就绪
    local newLoads = 0
    local handle = 0
    local lxMin = math.max(0, txMin - 1)
    local lxMax = math.min(TILE_COLS - 1, txMax + 1)
    local lyMin = math.max(0, tyMin - 1)
    local lyMax = math.min(TILE_ROWS - 1, tyMax + 1)

    for ty = lyMin, lyMax do
        for tx = lxMin, lxMax do
            local inView = (tx >= txMin and tx <= txMax and ty >= tyMin and ty <= tyMax)
            local tilePath = string.format(MapPack.TILE_PATH_PATTERN, tx, ty)
            local loaded = ImageCache.IsLoaded(tilePath)
            if not loaded and newLoads >= TILE_LOADS_PER_FRAME then
                handle = 0                      -- 本帧配额用完：下一帧再加载
            else
                if not loaded then newLoads = newLoads + 1 end
                handle = ImageCache.Get(tilePath)
            end
            if not inView then handle = 0 end   -- 外圈只预加载，不绘制
            if not handle or handle <= 0 then
                -- nvgCreateImage 首次失败会被 ImageCache 永久缓存为 handle=0(Web 首帧
                -- 异步/资源未就绪常见),之后永不重试 → 地图整片黑。释放负缓存,
                -- 让后续帧重新尝试加载,直到成功为止。
                ImageCache.Release(tilePath)
            else
                -- 出血瓦片：文件为 (TILE_PX+2*PAD)²，绘制同样外扩 PAD 逻辑尺寸；
                -- 邻块的出血区内容一致，互相覆盖后无接缝（消除缩小时的横竖细线）
                local ox = tx * TILE_L - TILE_PAD_L
                local oy = ty * TILE_L - TILE_PAD_L
                local ow = TILE_L + TILE_PAD_L * 2
                local oh = TILE_L + TILE_PAD_L * 2
                nvgBeginPath(nvg)
                nvgRect(nvg, ox, oy, ow, oh)
                nvgFillPaint(nvg, nvgImagePattern(nvg, ox, oy, ow, oh, 0, handle, 1.0))
                nvgFill(nvg)
            end
        end
    end
end

-- 地图主渲染（2026-10-10 拆到 map/MapRenderPass.lua，751 行）
--   依赖（含可变常量）通过 setDeps 注入；换地图包后 refreshMapConstants 会再同步一次。
local MapRenderPass = require("map.MapRenderPass")

local function syncRenderPassDeps()
    MapRenderPass.setDeps({
        Geography = Geography, ImageCache = ImageCache,
        MapPack = MapPack, Provinces = Provinces, MapWidget = MapWidget,
        spatialIdx = spatialIdx,
        ARROW_COLOR_R = ARROW_COLOR_R, ARROW_COLOR_G = ARROW_COLOR_G, ARROW_COLOR_B = ARROW_COLOR_B,
        ARROW_HEAD_SIZE = ARROW_HEAD_SIZE, ARROW_WIDTH = ARROW_WIDTH,
        HIGHLIGHT_R = HIGHLIGHT_R, HIGHLIGHT_G = HIGHLIGHT_G, HIGHLIGHT_B = HIGHLIGHT_B,
        HIGHLIGHT_WIDTH = HIGHLIGHT_WIDTH,
        MOVE_TARGET_R = MOVE_TARGET_R, MOVE_TARGET_G = MOVE_TARGET_G, MOVE_TARGET_B = MOVE_TARGET_B,
        INITIAL_CAM_X = INITIAL_CAM_X, INITIAL_CAM_Y = INITIAL_CAM_Y, INITIAL_ZOOM = INITIAL_ZOOM,
        OCCUPIED_BORDER_ALPHA = OCCUPIED_BORDER_ALPHA, OCCUPIED_DIM_ALPHA = OCCUPIED_DIM_ALPHA,
        OCCUPIED_STRIPE_ALPHA = OCCUPIED_STRIPE_ALPHA, OCCUPIED_STRIPE_TILE = OCCUPIED_STRIPE_TILE,
        -- 2026-10-25：2D 路径的「每省独立」开关（由设置页写入 _G.CS_SETTINGS）
        OCCUPIED_STRIKE_PER_PROVINCE = (_G.CS_SETTINGS and tonumber(_G.CS_SETTINGS.stripeScope) == 1),
        OCCUPIED_STYLE = OCCUPIED_STYLE, OCC_FLAG_MIN_ZOOM = OCC_FLAG_MIN_ZOOM, OCC_FULL_DIM = OCC_FULL_DIM,
        BORDER_STROKE_MIN_ZOOM = BORDER_STROKE_MIN_ZOOM,
        TERRAIN_VIEW_COLORS = TERRAIN_VIEW_COLORS,
        UNOWNED_R = UNOWNED_R, UNOWNED_G = UNOWNED_G, UNOWNED_B = UNOWNED_B,
        WASTELAND_R = WASTELAND_R, WASTELAND_G = WASTELAND_G, WASTELAND_B = WASTELAND_B,
        drawArrowHead = drawArrowHead, firstCharOf = firstCharOf, labelTextWidth = labelTextWidth,
        occupyBaseColor = occupyBaseColor, occupyStripeColor = occupyStripeColor,
        polygonCentroid = polygonCentroid, tracePolygon = tracePolygon, traceRingInto = traceRingInto,
    })
end
syncRenderPassDeps()
MapRenderPass.install(MapWidget)
--- 换地图包后重新同步（含可变常量 INITIAL_* / OCCUPIED_STYLE / spatialIdx）
function MapRenderer.syncRenderPassDeps() syncRenderPassDeps() end


-- 军队标识渲染（2026-10-10 拆到 map/ArmyBadgeRenderer.lua，439 行）
--   行军旗标／战斗行／各省驻军旗；方法由 install() 挂回 MapWidget。
local ArmyBadgeRenderer = require("map.ArmyBadgeRenderer")
ArmyBadgeRenderer.init({ polygonCentroid = polygonCentroid, labelTextWidth = labelTextWidth })
ArmyBadgeRenderer.install(MapWidget)


------------------------------------------------------------
-- Screen-space labels (province names / garrison / capitals)
------------------------------------------------------------

--- 屏幕矩形是否压到本帧任何军队牌/战斗行上
---   标签避让用：军队牌优先，标签让位（EU4 / HOI4 的 declutter 做法）
---@param x number 标签中心 x
---@param y number 标签左上 y
---@param w number
---@param h number
---@param margin number|nil 额外间隙（px）：判定框外扩这么多再比（2026-10-22）
---@return boolean
function MapWidget:_labelHitsArmy(x, y, w, h, margin)
    local rects = self._armyRects_
    if not rects or #rects == 0 then return false end
    margin = margin or 0
    local x0, x1 = x - w * 0.5 - margin, x + w * 0.5 + margin
    local y0, y1 = y - margin, y + h + margin
    for i = 1, #rects do
        local r = rects[i]
        if x1 > r.x and x0 < r.x + r.w and y1 > r.y and y0 < r.y + r.h then
            return true
        end
    end
    return false
end

-- 地图标签渲染（2026-10-10 拆到 map/MapLabelRenderer.lua，144 行）
--   省名／国名标签；依赖通过 setDeps 注入。
local MapLabelRenderer = require("map.MapLabelRenderer")
MapLabelRenderer.setDeps({
    CAPITAL_MIN_ZOOM = CAPITAL_MIN_ZOOM,
    FACTION_LABEL_FILL = FACTION_LABEL_FILL, FACTION_LABEL_STROKE = FACTION_LABEL_STROKE,
    FACTION_LABEL_STROKE_W = FACTION_LABEL_STROKE_W,
    FACTION_LABEL_MIN_ZOOM = FACTION_LABEL_MIN_ZOOM, FACTION_LABEL_MAX_ZOOM = FACTION_LABEL_MAX_ZOOM,
    FACTION_LABEL_MIN_AREA = FACTION_LABEL_MIN_AREA,
    FACTION_LABEL_SIZE_MIN = FACTION_LABEL_SIZE_MIN, FACTION_LABEL_SIZE_MAX = FACTION_LABEL_SIZE_MAX,
    FACTION_LABEL_SIZE_MAX_NEAR = FACTION_LABEL_SIZE_MAX_NEAR,
    LABEL_MIN_ZOOM = LABEL_MIN_ZOOM, LABEL_FOCUS_MIN_ZOOM = LABEL_FOCUS_MIN_ZOOM,
    LABEL_MIN_AREA = LABEL_MIN_AREA, LABEL_MIN_AREA_SMALL = LABEL_MIN_AREA_SMALL,
    LABEL_INK = LABEL_INK,
    spatialIdx = spatialIdx, labelTextWidth = labelTextWidth, utf8 = utf8,
})
MapLabelRenderer.install(MapWidget)


-- 地图输入处理（2026-10-10 拆到 map/MapInputController.lua，332 行）
--   按下/移动/抬起、捏合、滚轮、旗标点选；依赖通过 setDeps 注入。
local MapInputController = require("map.MapInputController")
local function syncInputDeps()
    MapInputController.setDeps({
        ZOOM_MIN = ZOOM_MIN, ZOOM_MAX = ZOOM_MAX, ZOOM_FACTOR = ZOOM_FACTOR,
        UI = UI, Widget = Widget, Provinces = Provinces, clamp = clamp,
    })
end
syncInputDeps()
MapInputController.install(MapWidget)
--- 换地图包后重新同步（ZOOM_MIN/MAX 会变）
function MapRenderer.syncInputDeps() syncInputDeps() end


------------------------------------------------------------
-- Army move mode API
------------------------------------------------------------

--- Enter army move mode: highlight neighbor provinces as valid targets.
---@param fromId number  source province id
---@param neighborIds table  array of valid target province ids
--- 进入"待选调军目标"状态（2026-09-26 改为 AoH3 式）
---   neighborIds 不传 = **任意省都可选**（点哪走哪，内部 BFS 寻路）；
---   传了 = 只允许这些省（旧行为，保留兼容）。
---@param fromId number 出发省
---@param neighborIds number[]|nil
function MapWidget:enterArmyMoveMode(fromId, neighborIds)
    self.armyMoveMode = true
    self.armyMoveFrom = fromId
    self.armyMoveTargets = {}
    self.armyMoveAnyTarget = (neighborIds == nil)   -- 任意省模式
    if neighborIds then
        for _, nid in ipairs(neighborIds) do
            self.armyMoveTargets[nid] = true
        end
    end
end

--- Exit army move mode and clear highlights.
function MapWidget:exitArmyMoveMode()
    self.armyMoveMode = false
    self.armyMoveFrom = nil
    self.armyMoveTargets = {}
    self.armyMoveAnyTarget = nil
end

--- Zoom in programmatically (e.g. from UI button).
function MapWidget:zoomIn()
    self.targetZoom = clamp(self.targetZoom * ZOOM_FACTOR * ZOOM_FACTOR, ZOOM_MIN, ZOOM_MAX)
    self:_clampCamera()
end

--- Zoom out programmatically (e.g. from UI button).
function MapWidget:zoomOut()
    self.targetZoom = clamp(self.targetZoom / (ZOOM_FACTOR * ZOOM_FACTOR), ZOOM_MIN, ZOOM_MAX)
    self:_clampCamera()
end

--- Get the current zoom level.
function MapWidget:getZoom()
    return self.zoom
end

--- 切换渲染风格（2026-11-30）
---   "pixel"（默认）→ shader 逐像素上色 + shader 像素边界，边缘是方块台阶
---   "smooth"       → 多边形矢量填色 + 矢量描边，任意缩放都平滑
---
---   两种风格各自**内部同源**，所以不会出现历史 bug「色块是台阶、边界是平滑线
---   的两套形状错位 → 项链/重影」：
---     pixel  : 色块与边界都来自同一张 province_id 位图
---     smooth : 色块与边界都来自同一份 polygon
---@param style string "\"pixel\" | \"smooth\""
---@return boolean ok
function MapWidget:setRenderStyle(style)
    local smooth = (style == "smooth")
    self.smoothMode = smooth
    local sr = self.shaderRenderer
    if sr then
        -- smooth：shader 只画地形/海面，势力色交给本层的 polygon 填充
        if sr.setVectorFillMode then
            sr:setVectorFillMode(smooth)
        else
            sr.vectorFillMode_ = smooth
        end
        -- 🔴 2026-12-06：像素省界**始终关闭**，省界统一由 VectorBorderOverlay 画。
        --   原来 smooth 开、pixel 关 —— 但 pixel 模式下 shader 像素边会闪（用户多次反馈），
        --   而矢量层在 zoom >= VectorBorderOverlay.MIN_ZOOM 时接管，
        --   所以 pixel 模式也保持 shader 省界关闭是对的（此时该缩放段本来就用像素边，
        --   关掉后由矢量层补上；若矢量层未达阈值则不画线，也不闪）。
        if sr.forceProvinceBorder then
            sr:forceProvinceBorder(false)
        elseif sr.setProvinceBorder then
            sr:setProvinceBorder(false)
        end
    end
    print(string.format("[Map] 渲染风格 → %s", smooth and "smooth（多边形矢量）" or "pixel（逐像素位图）"))
    return true
end

--- 当前渲染风格
---@return string
function MapWidget:getRenderStyle()
    return self.smoothMode and "smooth" or "pixel"
end

--- Lookup a province record by id
function MapWidget:_findProvince(id)
    return Provinces.byId[id]
end

------------------------------------------------------------
-- Public factory
------------------------------------------------------------

--- Create the map renderer widget.
---@param gameState table  -- shared game state with .factions, .armies etc.
---@param shaderRenderer table|nil  -- MapShaderRenderer 实例（P 社 shader 地图画面）
---@param opts table|nil  -- 可选：{ viewMode = "political"|"terrain", onSyncViewport = function,
---                                    factionSelectOnly = boolean }
---   factionSelectOnly：只按国家选（选国页）—— 点谁都只整国高亮，永不钻到省
---@return table widget    -- a Widget instance (use as child of a Panel)
function MapRenderer.create(gameState, shaderRenderer, opts)
    opts = opts or {}
    local widget = MapWidget {
        gameState = gameState,
        shaderRenderer = shaderRenderer,
        viewMode = opts.viewMode,
        onSyncViewport = opts.onSyncViewport,
        factionSelectOnly = opts.factionSelectOnly,
        position  = "absolute",
        top       = 0,
        left      = 0,
        width     = "100%",
        height    = "100%",
    }
    -- 底图在这里就解码（首次解码较贵）：建地图 widget 时同步解一次，
    -- 之后走缓存；手机首次进入若底图还没下载完，靠渲染侧 0.5s 重试自动补上。
    widget:PreloadMapImage()
    return widget
end

return MapRenderer
