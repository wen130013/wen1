------------------------------------------------------------------------
-- MapShaderRenderer.lua — P 社式 GPU 逐像素地图渲染（3D 层）v2 (2026-09-12)
--
-- 地图画面 = 3D 正交相机 + 全屏 quad + ParadoxMapV4.shader
--   shader 采样省 ID 位图(NEAREST) → 查 LUT(省ID→显示色)
--   → 4 邻比较「势力键」画边界（同势力不画）→ 海陆交界画海岸线
-- 世界坐标 = 逻辑坐标 / 1000（归一化，避开大 orthoSize 引擎异常）
-- UI（NanoVG）渲染在 3D 层之上（引擎默认叠加顺序）
--
-- ⚠️ 渲染要点（踩坑记录）：
--   * quad 绕 Y 转 180°：相机（朝 +Z）看到 Box 的本地 -Z 面，
--     旋转后其 u 轴与世界 +X 同向 → 地图不镜像，与标签/小地图一致
--   * 海色底 quad 必须用 depth_draw_never 的 SurfaceShader（与地图同
--     渲染队列），不透明技术会写深度盖住地图
--   * LUT 纹理运行时刷新（2026-09-12 实测）：
--     同一个 Texture2D 对象 SetData 刷新像素后，材质必须重新
--     调一次 SetSurfaceShader(...) 强制重绑采样器；否则 shader 采到全黑
--     （只 SetData / 只 SetSurfaceTexture / 换新纹理对象 / 换新材质都不行，
--       重建节点也只有旧色）。重绑后需重新下发全部 uniform。
--   * 输出色彩：引擎最终输出 = ACES + sRGB 编码（Zone.tonemapMode 与
--     renderer HDR 开关均无效，实测 4 组对照）→ 由 shader 末尾逆变换抵消，
--     LUT 里直接写「显示色」（与 UI 调色板同值）。
--
-- 由 MapWidget 每帧驱动：
--   update(camX, camY, zoom, viewW, viewH)  同步相机
--   updateLUT(colorFn, factionKeyFn)         重建两张 LUT（势力/地形变化时）
--   setHover / setSelected / setSelectedFaction
------------------------------------------------------------------------
---@class MapShaderRenderer
---@field mat_ Material 地图 quad 材质（ParadoxMapV4.shader）
---@field lutTex_ Texture2D 省 ID → 显示色 LUT 纹理
---@field factionTex_ Texture2D 省 ID → 势力键 LUT 纹理
---@field camNode_ Node 地图正交相机节点
---@field camera_ Camera 地图正交相机
---@field stripePeriod_ number|nil 被占条纹周期（位图 texel）
---@field stripePerProvince_ boolean|nil 被占条纹是否每省独立
---@field stripeDuty_ number|nil 暗带占周期的比例
local MapPack = require("data.MapPack")

local MapShaderRenderer = {}

-- 地图着色 shader（V4：修正 ID 解码 + 抵消引擎 ACES/sRGB 输出，屏幕色 == LUT 值）
local SHADER_PATH = "Shaders/BLGL/ParadoxMapV4.shader"

local WORLD_SCALE = 1000.0
local MAP_W = MapPack.MAP_W / WORLD_SCALE       -- 世界单位（eu4=5.64）
local MAP_H = MapPack.MAP_H / WORLD_SCALE       -- 世界单位（eu4=3.84）
local BITMAP_W = MapPack.BITMAP_W               -- 位图宽（map_texel 用）
local BITMAP_H = MapPack.BITMAP_H               -- 位图高
local LUT_W = MapPack.LUT_W or 4096             -- LUT 纹理宽


-- 🔴 2026-11-25：配色统一到 map/MapColors.lua（唯一定义处）。
--   SEA_COLOR 原来写 156,183,212，而 MapColors.SEA 是 156,182,211 —— 差 1~2 个色阶，
--   缩略图/海面会有细微色差，现在共用同一份常量。
local MapColors = require("map.MapColors")
local SEA_COLOR = MapColors.SEA
-- LUT 查不到颜色时的兜底 = 荒地色（原先单独写的 210,196,158）
local DEFAULT_LAND = MapColors.WASTELAND

------------------------------------------------------------------------
-- 内部：LUT 图像构建（4096×1 RGBA）
------------------------------------------------------------------------
--- 颜色 LUT 图像：**两行**
---   第 0 行（y=0）：省 → 原主色（ownerId 的颜色）
---   第 1 行（y=1）：省 → 占领方色（occupiedBy 的颜色；未占领则同第 0 行）
---
--- 2026-10-26（用户："条纹的颜色应该是占领国的，我们学的是历史时代3"）：
---   原来只有一行，且这一行存的是**占领方色** → 地面变占领方色 + 近黑条纹，
---   看不出"这块地原本是谁的"。AoH3 的做法正相反：
---     · 地面 = **原主色**（还是被打那个国家的颜色）
---     · 条纹 = **占领方色**（谁占的，条纹就是谁的颜色）
---   所以需要两张色表，shader 分别采样。
---@param colorFn function|nil 省 id → {r,g,b} 原主色
---@param occupiedColorFn function|nil 省 id → {r,g,b} 占领方色（未占领返回 nil）
---@return Image
local function buildColorLutImage(colorFn, occupiedColorFn)
    local img = Image()
    img:SetSize(LUT_W, 2, 4)
    for x = 0, LUT_W - 1 do
        -- 第 0 行：原主色
        local c
        if x == 0 then
            c = SEA_COLOR
        else
            c = colorFn and colorFn(x) or nil
            if not c then c = DEFAULT_LAND end
        end
        img:SetPixel(x, 0, Color(c[1] / 255, c[2] / 255, c[3] / 255, 1.0))
        -- 第 1 行：占领方色（没有 → 用原主色，这样未占领省两层一致、不会出条纹色差）
        local oc = (x > 0 and occupiedColorFn) and occupiedColorFn(x) or nil
        local cc = oc or c
        img:SetPixel(x, 1, Color(cc[1] / 255, cc[2] / 255, cc[3] / 255, 1.0))
    end
    return img
end

---@param factionKeyFn function|nil
---@param occupiedFn function|nil 省 id → boolean（被占领、尚未割让）
---@return Image
local function buildFactionLutImage(factionKeyFn, occupiedFn)
    local img = Image()
    img:SetSize(LUT_W, 1, 4)
    for x = 0, LUT_W - 1 do
        local k = 0
        if x > 0 and factionKeyFn then
            k = math.floor(factionKeyFn(x) or 0) % 65536
        end
        local hi = (k >> 8) & 0xFF
        local lo = k & 0xFF
        -- ⚠️ B 通道空着没用（decode_key 只读 R/G）→ 拿来传「被占领」标记，
        --   省掉第三张 LUT 纹理（2026-10-21）。shader 据此叠斜纹。
        local occ = (x > 0 and occupiedFn and occupiedFn(x)) and 1.0 or 0.0
        img:SetPixel(x, 0, Color(hi / 255, lo / 255, occ, 1.0))
    end
    return img
end

------------------------------------------------------------------------
-- 创建：海色底 quad + 地图 quad + 正交相机
------------------------------------------------------------------------
MapShaderRenderer.__index = MapShaderRenderer

---@param scene Scene 共享 3D 场景（需已有 Octree）
---@param colorFn function|nil 省 id → {r,g,b} 显示色（0-255）；nil 用默认米色
---@param factionKeyFn function|nil 省 id → 势力键（整数）
---@param occupiedFn function|nil 省 id → boolean（被占领、尚未割让）
---@param occupiedColorFn function|nil 省 id → {r,g,b} 占领方颜色（未占领 nil）
---@return table MapShaderRenderer 实例
function MapShaderRenderer.create(scene, colorFn, factionKeyFn, occupiedFn, occupiedColorFn)
    local self = setmetatable({}, MapShaderRenderer)

    -- 每次创建时读取当前地图包尺寸（运行时切换地图包 → 需重建本渲染器）
    local MAP_W = MapPack.MAP_W / WORLD_SCALE
    local MAP_H = MapPack.MAP_H / WORLD_SCALE
    self.mapW_ = MAP_W
    self.mapH_ = MAP_H

    self.hoverId_ = -1
    self.selectedId_ = -1
    self.selectedFaction_ = -1
    self.borderWidth_ = 1.0
    self.pxPerTexel_ = 0.0    -- 每帧 update() 计算下发；≤1 时 shader 走原环采样
    self.stripePeriod_ = 14.0
    self.stripePerProvince_ = false
    self.stripeDuty_ = 0.30

    -- 0. 关闭色调映射（引擎默认 LUT tonemap 会压色；当前版本 Zone 设置已不生效，
    --    真正的色彩还原靠 shader 末尾逆变换，见 ParadoxMapV4.shader）
    --    🔧 环境光置零：引擎默认 ambient 会加进 unlit 输出，必须显式指定
    --    ambientSource=COLOR，否则 ambientColor 设置被默认 PREBAKED/SKYBOX 源忽略
    local zoneNode = scene:CreateChild("MapZone")
    local zone = zoneNode:CreateComponent("Zone")
    zone.tonemapMode = TONEMAP_MODE_NONE
    zone.ambientSource = AMBIENT_COLOR
    zone.ambientColor = Color(0.0, 0.0, 0.0, 1.0)
    zone.ambientStartColor = Color(0.0, 0.0, 0.0, 1.0)
    zone.ambientEndColor = Color(0.0, 0.0, 0.0, 1.0)
    zone.ambientIntensity = 0.0
    zone.boundingBox = BoundingBox(Vector3(-20.0, -20.0, -40.0), Vector3(30.0, 20.0, 10.0))
    zone:SetPriority(100)

    -- 1. 海色底 quad —— **已移除**（2026-11-04 用户："最外那层淡蓝色没用，去掉，外面是黑的"）
    --    原先铺一块比地图大 2 单位的 Box 当背景海色，兜住相机稍微越界时的黑边。
    --    纯地形模式下 terrain_map 本身已含海色，这层只会在地图边缘露出一圈更浅的蓝，
    --    反而成了视觉负担。现在直接不建它 —— 相机超出地图时露出场景背景色（黑）。

    -- 2. 地图 quad（shader 材质）
    --    🔧 CustomGeometry 显式 quad：Box 模型的面 UV 是图集式布局（不全幅），
    --    直接采样只能取到位图一角。自建顶点让 UV 精确 [0,1]²：
    --    uv(0,0)=左上(逻辑顶部/位图首行)，v 向下。
    local mapNode = scene:CreateChild("MapQuad")
    mapNode:SetPosition(Vector3(0.0, 0.0, 0.0))
    local geom = mapNode:CreateComponent("CustomGeometry")
    geom:BeginGeometry(0, TRIANGLE_LIST)
    local vn = Vector3(0.0, 0.0, -1.0)
    geom:DefineVertex(Vector3(0.0, MAP_H, 0.0))       geom:DefineNormal(vn)  geom:DefineTexCoord(Vector2(0.0, 0.0))
    geom:DefineVertex(Vector3(MAP_W, MAP_H, 0.0))     geom:DefineNormal(vn)  geom:DefineTexCoord(Vector2(1.0, 0.0))
    geom:DefineVertex(Vector3(MAP_W, 0.0, 0.0))       geom:DefineNormal(vn)  geom:DefineTexCoord(Vector2(1.0, 1.0))
    geom:DefineVertex(Vector3(0.0, MAP_H, 0.0))       geom:DefineNormal(vn)  geom:DefineTexCoord(Vector2(0.0, 0.0))
    geom:DefineVertex(Vector3(MAP_W, 0.0, 0.0))       geom:DefineNormal(vn)  geom:DefineTexCoord(Vector2(1.0, 1.0))
    geom:DefineVertex(Vector3(0.0, 0.0, 0.0))         geom:DefineNormal(vn)  geom:DefineTexCoord(Vector2(0.0, 1.0))
    geom:Commit()
    local mat = Material:new()
    if not mat:SetSurfaceShader(SHADER_PATH) then
        -- shader 编译失败（个别平台/后端）：标记失败，调用方回退旧瓦片路径，避免整片黑图
        print("[MapShaderRenderer] ⚠️ " .. SHADER_PATH .. " 加载失败 → 回退瓦片渲染")
        self.failed = true
    end

    -- 省 ID 位图（世界大地图 5640×3840）
    -- ⚠️ 手机端排查：部分设备单张纹理上限 4096/2048，原图会被截断或加载失败 → 地图黑屏。
    --    这里按「原图 → 1/2 → 1/4」依次尝试（降级图由 gen_id_lod2 用最近邻切片生成，
    --    省 id 字节完全一致，只是边界精度下降），并在日志里说明用了哪一级。
    local Profile = require("core.Profile")
    local idTex, div = nil, 1
    -- ① 运行时纹理优先（2026-10-28）：编辑器「生成随机世界」时，省 ID 图是内存 Image
    --    转成的 Texture2D，没有磁盘路径。MapPack.runtimeIdTexture 存在就直接用它。
    if MapPack.runtimeIdTexture then
        idTex = MapPack.runtimeIdTexture
        div = 1
        print(string.format("[MapShaderRenderer] 使用运行时省 ID 纹理 %.0f×%.0f",
            idTex.width, idTex.height))
    end

    -- ⚠️ 2026-10-28：运行时世界（编辑器「随机地形」）只有 runtimeIdTexture，
    --    **完全不碰降级图链路**。
    --    原因：它没有磁盘路径，basePath 可能指向不存在的文件；而且
    --    之前的 PROVINCE_ID_PATH 会残留成上一个包（如 image/random1/province_id.png），
    --    去取 _quarter/_half 变体会打出 "Could not find resource" 错误（用户实测）。
    local useRuntimeId = MapPack.runtimeIdTexture ~= nil

    local basePath = MapPack.PROVINCE_ID_PATH
    local candidates = {}
    if not useRuntimeId and basePath then
        -- 2026-11-08 实测：把 _half 提到首选**反而更差**（截图对比确认）。
        --   纹理 texel 变少 → 每个 texel 覆盖屏幕面积翻倍 → NEAREST 台阶翻倍，
        --   且 shader 边界检测半径按 texel 计，div=2 让实际跨度也翻倍 → 边界更粗更锯齿。
        --   恢复为「原图优先」，分辨率越高边界越细腻。
        candidates = {
            { path = basePath, div = 1 },
            { path = (basePath:gsub("%.png$", "_half.png")), div = 2 },
            { path = (basePath:gsub("%.png$", "_quarter.png")), div = 4 },
        }
    end
    if not idTex then
        for _, c in ipairs(candidates) do
            -- ⚠️ 先判断资源是否存在，存在才 GetResource。
            --    直接 GetResource 一个不存在的文件，引擎会打
            --    "ERROR: Could not find resource ..."（我们拦不住）。
            if not cache:Exists(c.path) then
                print("[MapShaderRenderer] 跳过不存在的降级图：" .. c.path)
            else
                local t = cache:GetResource("Texture2D", c.path)
                if t then
                    local wantW = MapPack.BITMAP_W / c.div
                    local wantH = MapPack.BITMAP_H / c.div
                    if math.abs(t.width - wantW) < 1.5 and math.abs(t.height - wantH) < 1.5 then
                        idTex, div = t, c.div
                        break
                    end
                    print(string.format(
                        "[MapShaderRenderer] ⚠️ %s 尺寸异常：期望 %d×%d，实际 %.0f×%.0f（设备纹理上限截断？换下一级）",
                        c.path, wantW, wantH, t.width, t.height))
                else
                    print("[MapShaderRenderer] ⚠️ 位图未加载：" .. c.path)
                end
            end
        end
    end
    self.texelDiv_ = div
    self.idTexInfo_ = idTex and string.format("%.0fx%.0f", idTex.width, idTex.height) or "无"
    if idTex then
        idTex.filterMode = FILTER_NEAREST
        -- ⚠️ 必须关掉 mipmap：判省图在缩小时会采样到更低的 mip 层，
        --    把相邻省的 id 混在一起 → 到处是假边界/脏色（实测降级图没关 mip 会整片发灰）
        if idTex.SetNumLevels then idTex:SetNumLevels(1) end
        mat:SetSurfaceTexture("province_map", idTex)
        print(string.format("[MapShaderRenderer] ID 位图 %.0f×%.0f 已绑定（%s）",
            idTex.width, idTex.height, div == 1 and "原图" or ("降级 1/" .. div)))
    else
        -- 一张都用不了 → shader 地图没数据可查，标记失败让调用方回退瓦片渲染
        print("[MapShaderRenderer] ⚠️ 判省位图全部不可用 → 回退瓦片渲染")
        self.failed = true
    end
    Profile.mark("  └ ID 位图加载/上传")

    -- LUT 纹理：自建（不用 pak 里的静态 province_lut.png，颜色由游戏实时决定）
    self.lutTex_ = Texture2D:new()
    self.lutTex_:SetData(buildColorLutImage(colorFn, occupiedColorFn))
    self.lutTex_:SetNumLevels(1)
    self.lutTex_.filterMode = FILTER_NEAREST
    mat:SetSurfaceTexture("province_lut", self.lutTex_)

    Profile.mark("  └ 颜色 LUT 构建")
    self.factionTex_ = Texture2D:new()
    self.factionTex_:SetData(buildFactionLutImage(factionKeyFn, occupiedFn))
    self.factionTex_:SetNumLevels(1)
    self.factionTex_.filterMode = FILTER_NEAREST
    mat:SetSurfaceTexture("faction_lut", self.factionTex_)
    Profile.mark("  └ 势力键 LUT 构建")

    -- 地形明暗图（2026-10-27）：把真实地形乘到国家色上。
    --   由地图包可选声明 TERRAIN_SHADE_PATH；没声明就跳过（terrain_strength 保持 0）。
    --   ⚠️ 这张图**不带省界**（省界由 shader 用 province_map 现算），只提供明暗。
    --
    -- 🔴 2026-11-19：运行时世界（编辑器「生成地图」）的地形图是**内存 Texture2D**，
    --   没有资源路径，TERRAIN_SHADE_PATH 在 RuntimeWorldPack.applyToGame 里被清成 nil。
    --   原来只认路径 → 3D 层永远绑不上 terrain_map → shader 只能铺无主米色，
    --   生成出来的世界就是一片米色 + 省界（用户截图）。
    --   现在先认运行时纹理：世界尺寸与 terrain 图同源，宽高比天然一致。
    local runtimeTerrainTex = MapPack.runtimeTerrainTexture
    if runtimeTerrainTex then
        local tp = tonumber(MapPack.TERRAIN_PURE) or 0
        local tb = tonumber(MapPack.TERRAIN_BASE) or 0
        runtimeTerrainTex.filterMode = FILTER_BILINEAR
        mat:SetSurfaceTexture("terrain_map", runtimeTerrainTex)
        self.hasTerrainMap_ = true
        self.terrainDiv_ = 1
        mat:SetShaderParameter("terrain_base", Variant(tb))
        mat:SetShaderParameter("terrain_pure", Variant(tp))
        -- 2026-12-05：运行时生成的地形版 —— 没有省份时也要看到地形色（不涂荒地米黄）。
        --   区块大陆没有真正的地形图（只有陆/海双色），保持荒地米黄。
        --   由 RuntimeWorldPack.applyToGame 按 world.chunkMode 写入。
        mat:SetShaderParameter("terrain_land_show",
            Variant(tonumber(MapPack.TERRAIN_LAND_SHOW) or 0.0))
        mat:SetShaderParameter("terrain_strength", Variant(tonumber(MapPack.TERRAIN_STRENGTH) or 0.0))
        mat:SetShaderParameter("terrain_floor", Variant(tonumber(MapPack.TERRAIN_FLOOR) or 0.62))
        mat:SetShaderParameter("terrain_tint", Variant(tonumber(MapPack.TERRAIN_TINT) or 0.0))
        print(string.format(
            "[MapShaderRenderer] 地形图使用运行时纹理 %.0f×%.0f（terrain_base=%d terrain_pure=%d）",
            runtimeTerrainTex.width, runtimeTerrainTex.height, tb, tp))
    end
    local shadePath = MapPack.TERRAIN_SHADE_PATH
    if not runtimeTerrainTex and shadePath and shadePath ~= "" then
        -- ⚠️ 2026-11-04：地形图必须跟着**判省位图的降级倍率**走。
        --   手机端单张纹理上限常见 4096（世界包 9600×3840 原图会超限），
        --   province_map 会自动降级到 _half/_quarter，而 terrain_map 若仍绑原图：
        --     ① 尺寸对不上 → 下面 dimOK 判死 → terrain_map 是空的 → 采样得黑/白；
        --     ② 就算传上去了，它和 province_map 的分辨率不同，mUV 也对不齐。
        --   配套：_half/_quarter 由 gen 脚本用 LANCZOS 生成（见 terrain_precomp_*.jpg）。
        -- 依次尝试 原图 → 1/2 → 1/3 → 1/4，取**设备真能上传成功的最大一档**。
        --   ⚠️ 判定只要求**宽高比一致**，不要求与 province_id 同尺寸：
        --      shader 用的 mUV 是归一化 UV，两张图只要经纬度范围相同就能对齐；
        --      分辨率不同只会让地形图更模糊，不会错位。
        --   （原来要求尺寸严格相等 → 手机纹理上限低于 9600 时 terrain_map 绑不上，
        --     连 terrain_pure 都不下发，整张图退回省份 LUT 色 —— 2026-11-04 用户截图。）
        local wantAspect = MapPack.BITMAP_W / MapPack.BITMAP_H
        local variants = {
            { path = shadePath, div = 1 },
            { path = (shadePath:gsub("%.jpg$", "_half.jpg")), div = 2 },
            { path = (shadePath:gsub("%.jpg$", "_third.jpg")), div = 3 },
            { path = (shadePath:gsub("%.jpg$", "_quarter.jpg")), div = 4 },
        }
        local tex = nil
        for _, c in ipairs(variants) do
            if cache:Exists(c.path) then
                local t = cache:GetResource("Texture2D", c.path)
                if t then
                    local aspect = t.width / t.height
                    if math.abs(aspect - wantAspect) < 0.02 then
                        tex, self.terrainDiv_ = t, c.div
                        break
                    end
                    print(string.format(
                        "[MapShaderRenderer] ⚠️ 地形图 %s 宽高比不符（%.3f vs %.3f，尺寸 %.0f×%.0f）→ 换下一级",
                        c.path, aspect, wantAspect, t.width, t.height))
                end
            end
        end
        if tex then
            print(string.format("[MapShaderRenderer] 地形图选用 %s（%.0f×%.0f，1/%d 档）",
                variants[1].path, tex.width, tex.height, self.terrainDiv_ or 1))
        end
        local pk = MapPack.getActive and MapPack.getActive() or MapPack
        local tb = tonumber(pk and pk.TERRAIN_BASE) or 0
        local tp = tonumber(pk and pk.TERRAIN_PURE) or 0
        -- ⚠️ 地形图拿不到时必须把开关压回 0：
        --   terrain_pure=1 而 terrain_map 没绑 → shader 采样空纹理 → 整片黑图，
        --   比"退回省份色"更糟（用户至少还能看见地图）。宁可退化，也不要黑屏。
        if not tex then
            tp, tb = 0, 0
        end
        mat:SetShaderParameter("terrain_base", Variant(tb))
        mat:SetShaderParameter("terrain_pure", Variant(tp))
        mat:SetShaderParameter("terrain_land_show", Variant(0.0))
        if tex then
            -- ⚠️ 枚举名是 FILTER_BILINEAR，**不是 FILTER_LINEAR**（后者不存在，
            --    写错会抛 "invalid type in variable assignment" 让整个 3D 层创建失败）
            tex.filterMode = FILTER_BILINEAR
            mat:SetSurfaceTexture("terrain_map", tex)
            self.hasTerrainMap_ = true
            local st = tonumber(MapPack.TERRAIN_STRENGTH) or 0.0
            mat:SetShaderParameter("terrain_strength", Variant(st))
            mat:SetShaderParameter("terrain_floor",
                Variant(tonumber(MapPack.TERRAIN_FLOOR) or 0.62))
            -- 地形色混入国家色的比例（2026-11-07 用户："保留地形"）
            mat:SetShaderParameter("terrain_tint",
                Variant(tonumber(MapPack.TERRAIN_TINT) or 0.0))
            print(string.format("[MapShaderRenderer] 地形明暗图已绑定 %s（强度 %.2f 着色 %.2f）",
                shadePath, st, tonumber(MapPack.TERRAIN_TINT) or 0.0))
            if tp > 0.5 then
                print("[MapShaderRenderer] 纯地形模式：只显示 terrain_map")
            elseif tb > 0.5 then
                print("[MapShaderRenderer] 无主/荒地省份将显示地形底图（复用 terrain_map）")
            end
        else
            print("[MapShaderRenderer] ⚠️ 地形明暗图未加载：" .. shadePath
                .. string.format("（terrain_pure=%d terrain_base=%d → 画面会退回省份色，"
                .. "若显示为纯色块请检查降级图是否随包发布）", tp, tb))
        end
    end
    Profile.mark("  └ 地形明暗图")

    -- ── 高程法线光照（2026-11-03 性能测试）──
    --   elevation_mode = 0（默认）→ shader 整段跳过，零开销，行为与旧版一致。
    --   开启需要包声明 ELEVATION_PATH；把 ELEVATION_MODE 置 1 即启用。
    --   ⚠️ 这是性能测试开关，正式采用前必须真机验收帧率。
    local elevPath = MapPack.ELEVATION_PATH
    local elevMode = tonumber(MapPack.ELEVATION_MODE) or 0
    -- 测试开关：环境变量 SHOT_ELEV_NORMAL=1 可强制开启（不必改地图包）
    if os.getenv and os.getenv("SHOT_ELEV_NORMAL") == "1" then
        elevMode = 1
    end
    if elevPath and elevPath ~= "" and elevMode > 0 then
        local etx = cache:GetResource("Texture2D", elevPath)
        local dimOK = etx
            and math.abs(etx.width - MapPack.BITMAP_W) < 1.5
            and math.abs(etx.height - MapPack.BITMAP_H) < 1.5
        if etx and dimOK then
            etx.filterMode = FILTER_BILINEAR
            mat:SetSurfaceTexture("elevation_map", etx)
            mat:SetShaderParameter("elevation_mode", Variant(1.0))
            mat:SetShaderParameter("elev_min", Variant(tonumber(MapPack.ELEV_MIN) or -500.0))
            mat:SetShaderParameter("elev_max", Variant(tonumber(MapPack.ELEV_MAX) or 9000.0))
            mat:SetShaderParameter("elev_exaggerate",
                Variant(tonumber(MapPack.ELEV_EXAGGERATE) or 260.0))
            print(string.format("[MapShaderRenderer] 高程法线光照已开启 %s（夸张 %.0f）",
                elevPath, tonumber(MapPack.ELEV_EXAGGERATE) or 260.0))
        else
            print("[MapShaderRenderer] ⚠️ 高程图不可用或尺寸不符：" ..
                tostring(elevPath) .. " → 法线光照关闭")
        end
    end
    Profile.mark("  └ 高程法线图")

    geom:SetMaterial(mat)
    self.mat_ = mat
    self.geom_ = geom

    -- 3. 正交相机
    --    逻辑 y 向下、世界 Y 向上；顶点已按"世界 Y=MAP_H = 逻辑顶部"放置，
    --    因此相机世界 Y = MAP_H - camY/SCALE（camY 为逻辑视口中心）
    self.camNode_ = scene:CreateChild("MapCam")
    self.camera_ = self.camNode_:CreateComponent("Camera")
    self.camera_.orthographic = true
    self.camera_.orthoSize = MAP_H
    self.camNode_:SetPosition(Vector3(MAP_W * 0.5, MAP_H - MAP_H * 0.5, -10.0))

    self:_applyUniforms()
    return self
end

---@return Camera 地图相机（用于 renderer:SetViewport）
function MapShaderRenderer:getCamera()
    return self.camera_
end

--- 全部 uniform 下发（重绑 shader 后必须重新调用）
function MapShaderRenderer:_applyUniforms()
    self.mat_:SetShaderParameter("lut_width", Variant(LUT_W))
    -- 判省图可能降级使用（1/2、1/4），texel 尺寸随之放大
    local div = self.texelDiv_ or 1
    -- 🔴 2026-12-01（用户："省份边界两层 / 放大后没有边界"）：
    --   map_texel 是「1 个 texel = 多少个 UV」——分母必须是**省 ID 纹理的真实尺寸**。
    --   区块模式下 ID 图是块分辨率（1536/8 = 192），原来用 BITMAP_W（1536）
    --   → map_texel 小了 8 倍 → shader 里 fract(mUV/map_texel) 算出的
    --   "格内位置"错 8 倍 → 硬边判定全部失效（放大后一条边界都画不出来）。
    local texW = tonumber(MapPack.ID_TEX_W)
        or tonumber(MapPack.BITMAP_W) or BITMAP_W
    local texH = tonumber(MapPack.ID_TEX_H)
        or tonumber(MapPack.BITMAP_H) or BITMAP_H
    self.mat_:SetShaderParameter("map_texel",
        Variant(Vector2(div / texW, div / texH)))
    -- ⚠️ 一律用 float Variant：实测 Variant(int) 绑不到 int uniform（shader 端保持 0）
    self.mat_:SetShaderParameter("hover_id", Variant(self.hoverId_ or -1))
    self.mat_:SetShaderParameter("selected_id", Variant(self.selectedId_ or -1))
    self.mat_:SetShaderParameter("selected_faction", Variant(self.selectedFaction_ or -1))
    self.mat_:SetShaderParameter("border_width", Variant(self.borderWidth_ or 1.0))
    self.mat_:SetShaderParameter("border_mix", Variant(self.borderMix_ or 0.55))
    -- 放大细线（2026-11-29）：线宽（物理像素）+ 每 texel 物理像素数
    self.mat_:SetShaderParameter("border_half_px", Variant(0.9))
    self.mat_:SetShaderParameter("coast_half_px", Variant(0.9))
    -- 🔴 2026-11-30：uniform 名是 texel_per_px（1 屏幕像素覆盖多少 texel），
    --   不是 px_per_texel。pxPerTexel_ 存的是 tpp（1 texel 覆盖多少屏幕像素），
    --   所以下发它的倒数。原来这行写 px_per_texel → 名字不存在，值被丢弃。
    local tppCached = self.pxPerTexel_ or 0.0
    local texelPerPx = (tppCached > 0.0001) and (1.0 / tppCached) or 1.0
    self.mat_:SetShaderParameter("texel_per_px", Variant(texelPerPx))
    -- 省界开关（2026-10-21）：「地区」模式下同国内部也画省界
    self.mat_:SetShaderParameter("province_border", Variant(self.provinceBorder_ or 0.0))
    -- ⚠️ 诊断结论（2026-10-21）：跳过 ACES 补偿会让**整体过亮/白蒙蒙**（用户实测），
    --   所以 ACES 逆变换是**必要**的，不能关。默认 0（正常走补偿）。
    self.mat_:SetShaderParameter("diag_raw", Variant(self.diagRaw_ or 0.0))
    -- 被占斜纹的屏幕尺度（2026-10-21）：位图 texel → 屏幕像素的倍率。
    --   屏幕像素 = zoom × 世界单位；1 位图 texel = (div/BITMAP_W) 世界单位…
    --   化简后 = zoom × (MAP_W / BITMAP_W) × div，MAP_W/BITMAP_W = 1（eu4 两值相同），
    --   所以就是 zoom × texelDiv。_occZoom 存的是原始 zoom（update 里写）。
    local occPx = (self._occZoom or 1.0) * (self.texelDiv_ or 1)
    self.mat_:SetShaderParameter("occ_screen_px", Variant(occPx))
    -- 一个**物理像素**覆盖多少 map texel（= texel_per_px），用于色块抗锯齿/边界半径。
    --
    -- 🔴 2026-11-30 合并（用户："缩小时边界线一直在变花"）：
    --   这里原来还有**第二份**下发，公式是 `(1/zoom)/dpr` ——
    --   少了 MAP_W/BITMAP_W 这个比值。对块网格地图（MAP_W 1536 / BITMAP_W 192 = 8），
    --   真实值应该是 8 倍，它却只算 1 倍 → 半径被严重高估 → 缩小后线条糊成花。
    --   而且它执行在 update() 里、晚于上面的 _applyUniforms，会直接覆盖正确值。
    --   现在这里不再重复下发：统一由 `pxPerTexel_`（update 里算好）驱动，
    --   _applyUniforms 只发一次，语义是 1 物理像素覆盖多少 texel。
    -- 被占斜纹的周期与"每省独立"开关（2026-10-25）：
    --   由 setStripeStyle 设置；默认周期 50 texel、全图连续（EU4 式）。
    self.mat_:SetShaderParameter("occ_stripe_period", Variant(self.stripePeriod_ or 14.0))
    self.mat_:SetShaderParameter("occ_stripe_per_province",
        Variant(self.stripePerProvince_ and 1.0 or 0.0))
    -- 暗带占周期的比例（2026-10-25）：0.58 时暗带比亮带还宽 → 用户看着"还是粗的"，
    --   0.30 才是细斜线。显式下发，不依赖 shader 里的初始值。
    self.mat_:SetShaderParameter("occ_stripe_duty", Variant(self.stripeDuty_ or 0.30))
end

--- 测试探针用：duty 的默认值。
--- ⚠️ 必须与 ParadoxMapV4.shader 里 occ_stripe_duty 的初始值一致，
---    改 shader 默认值时这里要跟着改（探针会比对）。
---@return number
function MapShaderRenderer.shapeDutyDefault()
    return 0.30
end

--- 测试探针用：复算 shader 里的抗锯齿带宽 aa。
--- ⚠️ 公式必须与 ParadoxMapV4.shader 的 occ_stripe() 完全一致：
---    aa = clamp(√2 / (screenPx * period), 1e-4, 0.5)
---    screenPx = 一个 texel 占多少屏幕像素（= zoom × texelDiv）。
---@param screenPx number 每 texel 的屏幕像素数
---@param period number 条纹周期（texel）
---@return number
function MapShaderRenderer.debugAntiAlias(screenPx, period)
    local denom = math.max(screenPx * period, 1e-4)
    local aa = 1.41421356 / denom
    if aa < 1e-4 then return 1e-4 end
    if aa > 0.5 then return 0.5 end
    return aa
end

--- 设置被占条纹样式（2026-10-25，设置页可改）
---@param period number|nil 周期（位图 texel），nil 保持当前值
---@param perProvince boolean|nil true=每个省各画一套（不连片）；nil 保持当前值
function MapShaderRenderer:setStripeStyle(period, perProvince)
    if period then self.stripePeriod_ = math.max(6.0, math.min(200.0, period)) end
    if perProvince ~= nil then self.stripePerProvince_ = perProvince end
    if self.mat_ then
        if period then
            self.mat_:SetShaderParameter("occ_stripe_period", Variant(self.stripePeriod_ or 14.0))
        end
        if perProvince ~= nil then
            self.mat_:SetShaderParameter("occ_stripe_per_province",
                Variant(self.stripePerProvince_ and 1.0 or 0.0))
        end
        self.mat_:SetShaderParameter("occ_stripe_duty", Variant(self.stripeDuty_ or 0.30))
    end
    print(string.format("[Map] 被占条纹：周期=%.0f texel，每省独立=%s",
        self.stripePeriod_ or 14.0, tostring(self.stripePerProvince_ or false)))
end

--- ⚠️ 临时诊断（2026-10-21）：切 ACES 补偿开关。验证完删。
---@param on boolean
function MapShaderRenderer:setDiagRaw(on)
    self.diagRaw_ = on and 1.0 or 0.0
    if self.mat_ then
        self.mat_:SetShaderParameter("diag_raw", Variant(self.diagRaw_))
    end
end

------------------------------------------------------------------------
-- LUT 重建（势力归属/地形/地图模式变化时调用）
--   ⚠️ SetData 之后必须重新 SetSurfaceShader：引擎对已渲染材质的采样器
--   绑定不会自动刷新（实测只 SetData / 只换纹理对象 / 换材质 → shader 采黑）
------------------------------------------------------------------------
---@param colorFn function|nil  省 id → {r,g,b} 显示色 0-255；nil 用默认米色
---@param factionKeyFn function|nil  省 id → 势力键（整数）；nil 全 0
---@param occupiedFn function|nil  省 id → boolean（被占领）；nil 全 false
function MapShaderRenderer:updateLUT(colorFn, factionKeyFn, occupiedFn, occupiedColorFn)
    if not self.lutTex_ or not self.factionTex_ then return end
    self.lutTex_:SetData(buildColorLutImage(colorFn, occupiedColorFn))
    self.factionTex_:SetData(buildFactionLutImage(factionKeyFn, occupiedFn))
    -- 关键一步：强制材质重建采样器绑定
    self.mat_:SetSurfaceShader(SHADER_PATH)
    self:_applyUniforms()
end

--- 换省 ID 纹理后重新绑定（2026-12-03）
---
--- 🔴 为什么需要单独一个方法：
---   本文件顶部注释写明「只 SetSurfaceTexture / 换新纹理对象都不行，
---   必须重绑 shader」。province_map 在 create() 里绑一次就再没动过 ——
---   所以「生成省份」换了新纹理后，shader 仍在采样**旧的 province_map**，
---   画面完全不变（实测两次不同种子切出 39/40 省，截图差异 0 像素）。
---
---@param idTex Texture2D|nil 新的省 ID 纹理；nil = 只重绑不换图
---@return boolean ok
function MapShaderRenderer:rebindProvinceMap(idTex)
    if not self.mat_ then return false end
    if idTex then
        idTex.filterMode = FILTER_NEAREST
        if idTex.SetNumLevels then idTex:SetNumLevels(1) end
        self.mat_:SetSurfaceTexture("province_map", idTex)
        self.idTexInfo_ = string.format("%.0fx%.0f", idTex.width, idTex.height)
    end
    -- 关键：强制材质重建采样器绑定，否则 shader 仍采旧纹理
    self.mat_:SetSurfaceShader(SHADER_PATH)
    self:_applyUniforms()
    print("[MapShaderRenderer] province_map 已重绑（" .. tostring(self.idTexInfo_) .. "）")
    return true
end

--- 地形/政治等静态 LUT（保留接口，供外部按需刷新）
---@param colorFn function
---@param factionKeyFn function
---@param occupiedFn function|nil
function MapShaderRenderer:setLutFunctions(colorFn, factionKeyFn, occupiedFn, occupiedColorFn)
    self:updateLUT(colorFn, factionKeyFn, occupiedFn, occupiedColorFn)
end

--- 省界开关（2026-10-21）：「地区」模式开（同国内部也画省界），「国家」模式关。
---@param on boolean
function MapShaderRenderer:setProvinceBorder(on)
    -- 🔴 2026-12-06：被外部 forceProvinceBorder 强制过就忽略 —— 否则
    --   MapRenderer.create 里的 setProvinceBorder(true) 会把「关像素省界」覆盖回去。
    if self.provinceBorderForced_ then return end
    local v = on and 1.0 or 0.0
    if self.provinceBorder_ == v then return end
    self.provinceBorder_ = v
    if self.mat_ then
        self.mat_:SetShaderParameter("province_border", Variant(v))
    end
end

--- 强制省界开关（2026-11-30）
---   与 setProvinceBorder 的区别：只改内部字段、不跳过相同值，
---   并额外记录「被外部强制」标记，供 update() 里的自动二选一逻辑让路。
---   ScenarioEditor.lua:911 的对照开关一直在调这个方法，但渲染器里从来没实现过
---   → 那行 pcall 静默失败，"SHOT_ED_NO_PROV=1 关省界"这个调试手段是坏的。
---@param on boolean
function MapShaderRenderer:forceProvinceBorder(on)
    local v = on and 1.0 or 0.0
    self.provinceBorder_ = v
    self.provinceBorderForced_ = true
    if self.mat_ then
        self.mat_:SetShaderParameter("province_border", Variant(v))
    end
end

--- 矢量填色模式开关（2026-11-18）
---   true  → shader 只画地形（terrain_pure=1），势力色由 MapRenderPass 的多边形填充画
---   false → shader 自己画势力色（terrain_pure 用包配置）
---
--- 🔴 必须走这个 setter：`terrain_pure` 原来只在 create() 里下发一次，
---   而调用方是在 create() **之后**才设 vectorFillMode_ 的 ——
---   直接写字段不会下发 uniform，shader 仍按"省份 LUT 色"渲染，
---   于是矢量填充盖不住底下的像素台阶（用户："这个重影还是怎么回事"）。
function MapShaderRenderer:setVectorFillMode(on)
    self.vectorFillMode_ = (on and true or false)
    if not self.mat_ then return end
    local pk = MapPack.getActive and MapPack.getActive() or MapPack
    local tp = tonumber(pk and pk.TERRAIN_PURE) or 0
    local tb = tonumber(pk and pk.TERRAIN_BASE) or 0
    if self.vectorFillMode_ then
        if self.hasTerrainMap_ then
            -- 有地形图：shader 画地形（有明暗），矢量色块半透明叠上去
            tp, tb = 1, 0
        else
            -- 🔴 无地形图（模组 100002 未启用）：terrain_pure = 2 → shader 只铺
            --   中性底色，不再画省份 LUT 色。否则位图省份色与矢量多边形形状不同
            --   （台阶 vs 平滑），边缘会露出像素台阶 = 重影。
            --   ⚠️ 不能退回 tp=0：那正是重影的来源。
            tp, tb = 2, 0
        end
    end
    self.mat_:SetShaderParameter("terrain_pure", Variant(tp))
    self.mat_:SetShaderParameter("terrain_base", Variant(tb))
    if not self.vectorFillMode_ then
        self.mat_:SetShaderParameter("terrain_land_show",
            Variant(tonumber(MapPack.TERRAIN_LAND_SHOW) or 0.0))
    else
        -- 矢量填色时地表由多边形盖住，无省陆地保持底图（不涂米黄）
        self.mat_:SetShaderParameter("terrain_land_show", Variant(1.0))
    end
end

--- 设备像素比（1 个逻辑像素 = 多少物理像素）
---   2026-10-27：用于把"逻辑像素线宽"换算成"物理像素线宽"，
---   让 3D 地图边界在不同 DPR 的设备上看起来一样粗。
---   取不到就退回 1.0（等于不补偿，与旧行为一致，不会更糟）。
---@return number
function MapShaderRenderer:_dpr()
    local d = 1.0
    local ok, v = pcall(function() return graphics:GetDPR() end)
    if ok and type(v) == "number" and v > 0 and v == v then d = v end
    -- 兜底：用物理宽 / UI 逻辑宽再算一次（某些平台 GetDPR 不准）
    if d <= 1.01 then
        local okUI, UI = pcall(require, "urhox-libs/UI")
        if okUI and UI and UI.GetWidth then
            local lw = UI.GetWidth()
            if type(lw) == "number" and lw > 0 and lw == lw then
                local s = graphics.width / lw
                if s == s and s > 0 then d = s end
            end
        end
    end
    return d
end

------------------------------------------------------------------------
-- 每帧同步：逻辑相机 → 3D 正交相机
-- camX/camY = 逻辑坐标视口中心；zoom = 逻辑像素→屏幕像素；viewW/H = widget 物理像素
------------------------------------------------------------------------
function MapShaderRenderer:update(camX, camY, zoom, viewW, viewH)
    local ortho = math.max(0.001, (viewH / zoom) / WORLD_SCALE)
    self.camera_.orthoSize = ortho
    -- 逻辑 y 向下、世界 Y 向上：世界 Y = MAP_H - camY/SCALE
    local mapH = self.mapH_ or MAP_H
    self.camNode_:SetPosition(Vector3(camX / WORLD_SCALE, mapH - camY / WORLD_SCALE, -10.0))

    -- 边界线宽：屏幕上保持细线，且**所有设备物理粗细一致**
    --
    -- ⚠️ 2026-10-27 DPR 补偿（手机日志实测 DPR=2.031）：
    --   物理线宽 = 2 × radius_texel × zoom × DPR
    --   原实现只算 2 × radius × zoom（逻辑像素）→ 手机上被 DPR 整体放大一倍。
    --   现在把 DPR 除进 radius，让两端物理线宽一致。
    --
    -- ⚠️ shader 下限（2026-10-27 从 0.8 降到 0.5）：
    --   NEAREST 采样必须跨 1 texel 才检测得到邻省 → 半径不能低于 0.5。
    --   补偿后若低于 0.5 就夹到 0.5（此时无法再细，属物理限制）。
    local texelDiv = self.texelDiv_ or 1
    local dpr = self:_dpr()
    -- texelDiv：位图被降级时的倍率（原图=1）。降级后 1 texel 覆盖更多世界单位。
    local texelPerWorld = texelDiv          -- 1 世界单位 = texelDiv 个 texel（降级图上）
    -- 目标：物理线宽恒定 ≈ 2.2 px（与旧电脑端观感一致）
    --   物理线宽 = 2 * bw * (zoom / texelDiv) * dpr
    --   → bw = TARGET_PX * texelDiv / (2 * zoom * dpr)
    local TARGET_PHYS_PX = 2.2
    local bw = TARGET_PHYS_PX * texelPerWorld / (2.0 * math.max(0.01, zoom) * dpr)
    -- 下限 1.0 texel：NEAREST 采样必须跨过 1 个 texel 才判得出邻省。
    if bw < 1.0 then bw = 1.0 end
    -- 上限（2026-11-08 截图对比确认）：缩小视图时 bw 会涨到 3.4 texel，
    --   8 点环采样要跨 3.4 texel 才摸到邻省 —— 判定在 3 texel 宽的带内摆动，
    --   边界因此"发虚、有毛边"。夹到 1.0 texel 后边界收成实线，色块界限分明。
    --   缩小视图（zoom < 0.35）才用 shader 边界，1.0 texel 足够实。
    local bwCap = 1.0
    if bw > bwCap then bw = bwCap end
    if math.abs(bw - (self.borderWidth_ or 0)) > 0.0005 then
        self.borderWidth_ = bw
        self.mat_:SetShaderParameter("border_width", Variant(bw))
    end

    -- 边界全部由 shader 逐像素画（2026-11-29 定案：线与色块同源位图，无多边形层）
    --   放大视图的线宽由 shader 的 border_half_px / px_per_texel 控制，与缩放无关。
    --
    -- 🔴 2026-12-06：国界也交给矢量层了（VectorBorderOverlay 里按 enbr 判归属）。
    --   这里把 border_mix 关掉，否则 shader 的像素国界会和矢量国界叠着画 ——
    --   位置略差 = 露出像素台阶（用户："金色国界还是像素、盖不住省界"）。
    --   海岸线（coast_color）保持 shader 不动：矢量层那边只在有 coast 数据时覆盖。
    local wantMix = 0.0
    if math.abs((self.borderMix_ or 0) - wantMix) > 0.002 then
        self.borderMix_ = wantMix
        self.mat_:SetShaderParameter("border_mix", Variant(wantMix))
    end
    local wantProv = 1.0
    -- 🔴 2026-11-30：被 forceProvinceBorder 强制过就让路。
    --   原来这里是每帧无条件写 1.0 → 外部设的 0 下一帧就被抹掉，
    --   "关省界"这类对照开关永远不生效（ScenarioEditor 的 SHOT_ED_NO_PROV）。
    if self.provinceBorderForced_ then
        wantProv = self.provinceBorder_ or 1.0
    end
    if math.abs((self._appliedProvinceBorder or -1) - wantProv) > 0.002 then
        self._appliedProvinceBorder = wantProv
        self.mat_:SetShaderParameter("province_border", Variant(wantProv))
    end

    -- 1 个位图 texel 占多少**物理**屏幕像素（2026-11-29）。
    --   px/texel = zoom × dpr × MAP_W × div / ID_TEX_W
    --
    -- 🔴 2026-12-01（用户："边界线缩小的时候断成虚线"）：
    --   分母必须是**省 ID 纹理的真实宽度**。区块模式下 ID 图是块分辨率
    --   （1536/8 = 192），而 BITMAP_W 是地图逻辑宽（1536）—— 用后者会让
    --   texel_per_px 偏小 8 倍 → 缩小时被误判成"放大"进硬边分支
    --   → 只画半格 → 线条断成虚线。
    --   MapPack.ID_TEX_W 由 RuntimeWorldPack.applyToGame 按实际纹理尺寸写入；
    --   磁盘地图包没有这个字段时退回 BITMAP_W（两者本来就相等）。
    do
        local packMAPW = tonumber(MapPack.MAP_W) or BITMAP_W
        local packTexW = tonumber(MapPack.ID_TEX_W)
            or tonumber(MapPack.BITMAP_W) or BITMAP_W
        local tpp = math.max(0.01, zoom or 0.01) * dpr * packMAPW * texelDiv
                    / math.max(1, packTexW)
        if tpp < 0.0 then tpp = 0.0 end
        if tpp > 200.0 then tpp = 200.0 end
        -- 🔴 2026-11-30（用户："缩小时边界线一直在变花"）：
        --   **名字写错了**。shader 声明的 uniform 是 `texel_per_px`
        --   （= 1 屏幕像素覆盖多少 texel），这里却下发 `px_per_texel`
        --   （= 1 texel 覆盖多少屏幕像素）—— 名字不存在，值被丢弃，
        --   shader 永远拿到默认值 1.0，于是半径恒为 0.75 texel、不随缩放变化。
        --   放大时碰巧还行，缩小时采样点时而跨格时而落回 → 线闪成花。
        --   现在下发**倒数**，语义对齐。
        if math.abs(tpp - (self.pxPerTexel_ or -1)) > 0.002 then
            self.pxPerTexel_ = tpp
            local texelPerPx = 1.0 / math.max(tpp, 0.001)
            self.mat_:SetShaderParameter("texel_per_px", Variant(texelPerPx))
        end
    end

    -- 被占斜纹的屏幕尺度（2026-10-21）：随缩放变化 → 每帧按需下发。
    --   _occZoom 存**原始 zoom**（不含 texelDiv），换算统一在 _applyUniforms 做。
    if math.abs(zoom - (self._occZoom or -1)) > 0.0005 then
        self._occZoom = zoom
        self.mat_:SetShaderParameter("occ_screen_px", Variant(zoom * (self.texelDiv_ or 1)))
    end

end

function MapShaderRenderer:setHover(id)
    local v = id or -1
    if self.hoverId_ == v then return end
    self.hoverId_ = v
    self.mat_:SetShaderParameter("hover_id", Variant(v))
end

function MapShaderRenderer:setSelected(id)
    local v = id or -1
    if self.selectedId_ == v then return end
    self.selectedId_ = v
    self.mat_:SetShaderParameter("selected_id", Variant(v))
end

--- 整国高亮：势力键等于此 id 的省统一染亮（nil/-1 关闭）
---@param factionId number|nil
function MapShaderRenderer:setSelectedFaction(factionId)
    local v = factionId or -1
    if self.selectedFaction_ == v then return end
    self.selectedFaction_ = v
    self.mat_:SetShaderParameter("selected_faction", Variant(v))
    print(string.format("[Shader] selected_faction=%s", tostring(v)))
end

return MapShaderRenderer
