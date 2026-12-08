-- 3D 全屏验证 v3（2026-10-21）—— 方案 A：零外部资源依赖
--
-- 为什么会有 v3：
--   v1/v2 引用 `Models/Box.mdl`、`LightGroup/Daytime.xml`、`Techniques/*.xml` ——
--   这些是**引擎资源库**里的东西，我们的 `assets/` 里没有，dist 里也没打包。
--   电脑 Web 预览能从引擎完整资源库取到 → 能显示；
--   手机真机只加载 dist 里的资源 → 取不到 → 黑屏。
--
-- v3 把外部资源依赖**全部去掉**：
--   · 几何体 → `BoxGeometry()`（引擎 C++ 内置，three.js 兼容 API，无需任何资源文件）
--   · 材质   → 只用**我们自己打包进 dist 的 shader**（Shaders/BLGL/Probe3D.shader）
--   · 贴图   → 项目 assets 里的 PNG（已打包）
--   · 相机   → 透视（对齐能跑的 examples/12）
--
-- 判读：屏幕上三根彩色柱子（左品红=纯色 shader / 右=采样纹理的 shader）
--   能看到 = 手机上 3D 完全可用
--   看不到 = 看日志（屏幕尺寸、每帧心跳）定位

local M = {}

M.ENABLE = true

local SHADER = "Shaders/BLGL/Probe3D.shader"
local SAMPLE_TEX = "image/menu_bg_strategy_bright_20260901151528.png"

---@type Scene|nil
local scene_ = nil
---@type Camera|nil
local camera_ = nil

function M.install()
    if not M.ENABLE then return end

    -- ① 屏幕尺寸诊断（v1 全黑的头号嫌疑）
    local gw = graphics:GetWidth()
    local gh = graphics:GetHeight()
    print(string.format("[3D] 屏幕 %dx%d", gw, gh))

    scene_ = Scene()
    scene_:CreateComponent("Octree")

    -- ② 透视相机（对齐 examples/12；v1 用了正交）
    local camNode = scene_:CreateChild("ProbeCam")
    camNode.position = Vector3(0.0, 1.0, -6.0)
    camera_ = camNode:CreateComponent("Camera")
    camera_.fov = 60.0
    camera_.nearClip = 0.1
    camera_.farClip = 100.0
    camNode:LookAt(Vector3(0.0, 0.0, 0.0))
    print("[3D] 相机已建（透视 fov=60）")

    -- ③ 几何体：BoxGeometry —— 引擎内置，无需任何资源文件
    local boxModel = nil
    local okGeo, geoErr = pcall(function()
        boxModel = BoxGeometry(1.2, 2.0, 1.2):ToModel()
    end)
    print(string.format("[3D] BoxGeometry：%s %s", tostring(okGeo), tostring(geoErr or "")))
    if not okGeo or not boxModel then
        print("[3D] ✗ BoxGeometry 失败 —— 引擎几何体 API 不可用")
        return true
    end

    -- ④ 材质：只用我们自己的 shader（已打包进 dist）
    local pakTex = cache:GetResource("Texture2D", SAMPLE_TEX)
    print("[3D] 贴图 " .. SAMPLE_TEX .. "：" .. (pakTex and "已加载" or "缺失"))

    -- 左柱：纯色 shader
    local matSolid = Material:new()
    local okS = matSolid:SetSurfaceShader(SHADER)
    matSolid:SetShaderParameter("probe_mode", Variant(0.0))
    if pakTex then matSolid:SetSurfaceTexture("pak_tex", pakTex) end
    print("[3D] 纯色 shader：" .. (okS and "OK" or "失败"))

    -- 右柱：采样纹理的 shader
    local matTex = Material:new()
    local okT = matTex:SetSurfaceShader(SHADER)
    matTex:SetShaderParameter("probe_mode", Variant(1.0))
    if pakTex then matTex:SetSurfaceTexture("pak_tex", pakTex) end
    print("[3D] 采样 shader：" .. (okT and "OK" or "失败"))

    local function makePillar(x, mat)
        local node = scene_:CreateChild("Pillar")
        node.position = Vector3(x, 0.0, 0.0)
        local sm = node:CreateComponent("StaticModel")
        sm.model = boxModel
        sm.material = mat
    end
    makePillar(-1.6, matSolid)
    makePillar(1.6, matTex)

    renderer:SetViewport(0, Viewport:new(scene_, camera_))

    -- ⑤ 每帧心跳：手机黑屏时靠日志判断 3D 有没有在跑
    local frames = 0
    SubscribeToEvent("Update", function()
        frames = frames + 1
        if frames == 1 or frames % 120 == 0 then
            print(string.format("[3D] 帧 %d｜视口 %s", frames, tostring(renderer:GetNumViewports())))
        end
    end)

    print("[3D] 已挂 3D 视口：左=品红(纯色 shader) 右=贴图(采样 shader)")
    return true
end

return M
