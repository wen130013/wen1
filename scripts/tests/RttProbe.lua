-- Render-to-Texture 可行性验证（2026-10-20）
-- 目的：手机能不能建 2048×2048 的 render target 并显示出来？
--   · 能 → 分块 RTT 缓存方案可行（根治地图卡顿）
--   · 不能 → 该方案在手机上死掉，需另想办法
--
-- 用法：扫码后看屏幕 —— 左上角应该有一块 512×512 的彩色方块（画在 RT 里，再贴到屏幕）
--   SHOT_MODE=1 ./.cli/UrhoXRuntime tests/RttProbe.lua -tapcode_dir=/workspace -tool_mode -nosound

local RT_SIZE = 2048        -- 关键：验证 2048（手机常见上限），不是小尺寸

local nvg = nil
local rt = nil
local panel = nil
local done = false

function Start()
    print("[RTT] ===== 开始验证 =====")

    -- ① 建 render target（**这一步是手机上的关键风险**）
    rt = Texture2D:new()
    rt:SetNumLevels(1)
    rt:SetSize(RT_SIZE, RT_SIZE, Graphics:GetRGBAFormat(), TEXTURE_RENDERTARGET)
    rt:SetFilterMode(FILTER_BILINEAR)

    local w, h = rt:GetWidth(), rt:GetHeight()
    print(string.format("[RTT] 请求 %dx%d，实际拿到 %dx%d", RT_SIZE, RT_SIZE, w, h))
    if w ~= RT_SIZE or h ~= RT_SIZE then
        print(string.format("[RTT] ❌ 尺寸不符！设备纹理上限可能 < %d（实际 %dx%d）", RT_SIZE, w, h))
    else
        print("[RTT] ✅ render target 建成")
    end

    -- ② 建 NanoVG 上下文并指向 RT
    nvg = nvgCreate(1)
    if not nvg then
        print("[RTT] ❌ nvgCreate 失败")
        return
    end
    nvgSetRenderTarget(nvg, rt)
    print("[RTT] ✅ nvg 已指向 RT")

    -- ③ 用 BorderImage 显示这张 RT（引擎自带组件，示例同款）
    panel = BorderImage:new()
    panel:SetTexture(rt)
    panel:SetFullImageRect()
    panel:SetSize(512, 512)          -- 显示成 512×512（左上角）
    panel:SetPosition(20, 20)
    ui.root:AddChild(panel)
    print("[RTT] ✅ BorderImage 已挂上（应显示在左上角）")

    -- ④ 画一次内容进 RT
    nvgBeginFrame(nvg, RT_SIZE, RT_SIZE, 1.0)
    -- 四色块，方便一眼看出"RT 内容是否真的显示出来"
    nvgBeginPath(nvg); nvgRect(nvg, 0, 0, RT_SIZE/2, RT_SIZE/2)
    nvgFillColor(nvg, nvgRGBA(230, 60, 60, 255)); nvgFill(nvg)
    nvgBeginPath(nvg); nvgRect(nvg, RT_SIZE/2, 0, RT_SIZE/2, RT_SIZE/2)
    nvgFillColor(nvg, nvgRGBA(60, 200, 90, 255)); nvgFill(nvg)
    nvgBeginPath(nvg); nvgRect(nvg, 0, RT_SIZE/2, RT_SIZE/2, RT_SIZE/2)
    nvgFillColor(nvg, nvgRGBA(70, 120, 235, 255)); nvgFill(nvg)
    nvgBeginPath(nvg); nvgRect(nvg, RT_SIZE/2, RT_SIZE/2, RT_SIZE/2, RT_SIZE/2)
    nvgFillColor(nvg, nvgRGBA(240, 200, 60, 255)); nvgFill(nvg)
    -- 中间一个白圈（能看出缩放/过滤是否正常）
    nvgBeginPath(nvg)
    nvgCircle(nvg, RT_SIZE/2, RT_SIZE/2, RT_SIZE/8)
    nvgFillColor(nvg, nvgRGBA(255, 255, 255, 255)); nvgFill(nvg)
    nvgEndFrame(nvg)
    print("[RTT] ✅ RT 内容已绘制（四色块 + 白圈）")

    print("[RTT] ===== 请看屏幕左上角：应有 512×512 四色块 =====")
    print("[RTT] 看到 = 方案可行；看不到 = 该方案在手机上不可行")
end

function Stop()
    if nvg then nvgDelete(nvg) end
end
