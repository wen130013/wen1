-- P 社式 shader 地图 — 最小验证探针（2026-10-21）
--
-- 目的：**只验一件事** —— 归档的 ParadoxMapV4.shader 在当前引擎上还能不能跑出画面。
--   不接游戏状态、不接交互，用最简单的 LUT（按省号上彩虹色）。
--   能看到彩色地图 = shader 可用 → 值得接回游戏；全黑 = 归档代码已失效。
--
-- 复刻自 work_tmp/3d_map_parked/MapShaderRenderer.lua（2026-09-12 归档版）：
--   · 3D 正交相机 + CustomGeometry 全屏 quad + SurfaceShader
--   · 编号图（每像素 = 省号）→ shader 查 LUT → 上色 + 画边界
--
-- ⚠️ 用法：main.lua 的 Start() 里 require 并 install()；验证完删掉。
-- ⚠️ 必须在 UI.Init 之后（要用 3D，且验证时不建 UI 免得盖住）。

local M = {}

M.ENABLE = true

local SHADER_PATH = "Shaders/BLGL/ParadoxMapV4.shader"
local SEA_SHADER = "Shaders/BLGL/SeaColor.shader"

local WORLD_SCALE = 1000.0
local BITMAP_PATH = "image/eu4/province_id_half.png"   -- 2820×1920（原图 5640 超手机上限）
local MAP_W, MAP_H = 5.64, 3.84                        -- eu4 逻辑尺寸 / 1000
local BITMAP_W, BITMAP_H = 2820, 1920
local LUT_W = 4096
local SEA_COLOR = { 156, 183, 212 }
local DEFAULT_LAND = { 210, 196, 158 }

--- 按省号生成彩虹色（验证用；真实游戏按势力色）
---@param pid number
---@return number[]|nil
local function rainbowColor(pid)
    if pid <= 0 then return nil end
    -- 用黄金角散开色相，相邻省颜色明显不同
    local hue = (pid * 0.618033988749895) % 1.0
    local i = math.floor(hue * 6)
    local f = hue * 6 - i
    local q, t = 1 - f, f
    local r, g, b
    local seg = i % 6
    if seg == 0 then r, g, b = 1, t, 0
    elseif seg == 1 then r, g, b = q, 1, 0
    elseif seg == 2 then r, g, b = 0, 1, t
    elseif seg == 3 then r, g, b = 0, q, 1
    elseif seg == 4 then r, g, b = t, 0, 1
    else r, g, b = 1, 0, q end
    -- 压暗一点，别太刺眼
    return { math.floor(r * 200 + 40), math.floor(g * 200 + 40), math.floor(b * 200 + 40) }
end

--- 建 4096×1 颜色 LUT 图
local function buildLut()
    local img = Image()
    img:SetSize(LUT_W, 1, 4)
    for x = 0, LUT_W - 1 do
        local c
        if x == 0 then
            c = SEA_COLOR
        else
            c = rainbowColor(x) or DEFAULT_LAND
        end
        img:SetPixel(x, 0, Color(c[1] / 255, c[2] / 255, c[3] / 255, 1.0))
    end
    return img
end

function M.install()
    if not M.ENABLE then return end

    local scene = Scene()
    scene:CreateComponent("Octree")

    -- Zone：关色调映射 + 环境光归零（照归档做法）
    local zoneNode = scene:CreateChild("ProbeZone")
    local zone = zoneNode:CreateComponent("Zone")
    zone.tonemapMode = TONEMAP_MODE_NONE
    zone.ambientSource = AMBIENT_COLOR
    zone.ambientColor = Color(0.0, 0.0, 0.0, 1.0)
    zone.ambientStartColor = Color(0.0, 0.0, 0.0, 1.0)
    zone.ambientEndColor = Color(0.0, 0.0, 0.0, 1.0)
    zone.ambientIntensity = 0.0
    zone.boundingBox = BoundingBox(Vector3(-20, -20, -40), Vector3(30, 20, 10))
    zone:SetPriority(100)
    print("[ShaderProbe] Zone 已建")

    -- ① 编号图
    local idTex = cache:GetResource("Texture2D", BITMAP_PATH)
    if not idTex then
        print("[ShaderProbe] ✗ 编号图加载失败：" .. BITMAP_PATH)
        return true
    end
    idTex.filterMode = FILTER_NEAREST
    if idTex.SetNumLevels then idTex:SetNumLevels(1) end
    print(string.format("[ShaderProbe] 编号图 %.0fx%.0f 已加载", idTex.width, idTex.height))

    -- ② 海色底 quad（比地图大一圈）
    local seaNode = scene:CreateChild("SeaQuad")
    seaNode:SetPosition(Vector3(MAP_W * 0.5, MAP_H * 0.5, -0.5))
    seaNode:SetScale(Vector3(MAP_W + 2.0, MAP_H + 2.0, 0.1))
    local seaSm = seaNode:CreateComponent("StaticModel")
    seaSm.model = cache:GetResource("Model", "Models/Box.mdl")
    if seaSm.model then
        local seaMat = Material:new()
        if seaMat:SetSurfaceShader(SEA_SHADER) then
            seaMat:SetShaderParameter("sea_color",
                Variant(Color(SEA_COLOR[1] / 255, SEA_COLOR[2] / 255, SEA_COLOR[3] / 255, 1.0)))
            seaSm.material = seaMat
        end
    else
        print("[ShaderProbe] ⚠️ Models/Box.mdl 缺失（海色底跳过，不影响主验证）")
    end

    -- ③ 地图 quad（CustomGeometry，UV 精确 [0,1]²）
    local mapNode = scene:CreateChild("MapQuad")
    local geom = mapNode:CreateComponent("CustomGeometry")
    geom:BeginGeometry(0, TRIANGLE_LIST)
    local vn = Vector3(0.0, 0.0, -1.0)
    geom:DefineVertex(Vector3(0.0, MAP_H, 0.0)); geom:DefineNormal(vn); geom:DefineTexCoord(Vector2(0.0, 0.0))
    geom:DefineVertex(Vector3(MAP_W, MAP_H, 0.0)); geom:DefineNormal(vn); geom:DefineTexCoord(Vector2(1.0, 0.0))
    geom:DefineVertex(Vector3(MAP_W, 0.0, 0.0)); geom:DefineNormal(vn); geom:DefineTexCoord(Vector2(1.0, 1.0))
    geom:DefineVertex(Vector3(0.0, MAP_H, 0.0)); geom:DefineNormal(vn); geom:DefineTexCoord(Vector2(0.0, 0.0))
    geom:DefineVertex(Vector3(MAP_W, 0.0, 0.0)); geom:DefineNormal(vn); geom:DefineTexCoord(Vector2(1.0, 1.0))
    geom:DefineVertex(Vector3(0.0, 0.0, 0.0)); geom:DefineNormal(vn); geom:DefineTexCoord(Vector2(0.0, 1.0))
    geom:Commit()

    local mat = Material:new()
    if not mat:SetSurfaceShader(SHADER_PATH) then
        print("[ShaderProbe] ✗✗ shader 编译失败：" .. SHADER_PATH)
        return true
    end
    print("[ShaderProbe] ✓ shader 编译成功")

    -- ④ 绑定纹理与参数
    mat:SetSurfaceTexture("province_map", idTex)
    local lutTex = Texture2D:new()
    lutTex:SetData(buildLut())
    lutTex:SetNumLevels(1)
    lutTex.filterMode = FILTER_NEAREST
    mat:SetSurfaceTexture("province_lut", lutTex)
    -- faction_lut 也给一张（shader 声明了，不给可能采到黑）
    local facTex = Texture2D:new()
    facTex:SetData(buildLut())
    facTex:SetNumLevels(1)
    facTex.filterMode = FILTER_NEAREST
    mat:SetSurfaceTexture("faction_lut", facTex)

    mat:SetShaderParameter("lut_width", Variant(LUT_W))
    mat:SetShaderParameter("map_texel",
        Variant(Vector2(1.0 / BITMAP_W, 1.0 / BITMAP_H)))
    mat:SetShaderParameter("hover_id", Variant(-1.0))
    mat:SetShaderParameter("selected_id", Variant(-1.0))
    mat:SetShaderParameter("selected_faction", Variant(-1.0))
    mat:SetShaderParameter("border_width", Variant(1.0))
    mat:SetShaderParameter("border_mix", Variant(0.55))
    geom:SetMaterial(mat)

    -- ⑤ 正交相机（俯视地图）
    local camNode = scene:CreateChild("ProbeCam")
    camNode.position = Vector3(MAP_W * 0.5, MAP_H * 0.5, -5.0)
    local cam = camNode:CreateComponent("Camera")
    cam.orthographic = true
    cam.orthoSize = MAP_H
    cam.nearClip = 0.1
    cam.farClip = 50.0
    camNode:LookAt(Vector3(MAP_W * 0.5, MAP_H * 0.5, 0.0))

    renderer:SetViewport(0, Viewport:new(scene, cam))
    print("[ShaderProbe] ✓ 视口已挂 —— 应看到彩色地图（每省一色 + 深色边界）")
    print("[ShaderProbe]   全黑 = shader 失效；纯米色 = 编号图没读到；彩虹 = 成功")
    return true
end

return M
