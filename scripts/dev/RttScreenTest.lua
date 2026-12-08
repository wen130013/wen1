-- Render-to-Texture 全屏验证（2026-10-20）
--
-- 目的：在**手机上**确认「渲染到纹理」这条路能不能走通。
--   能走通 → 地图卡顿可以根治（把 2457 个省画一次进纹理，之后每帧只贴一张图）
--   走不通 → 这条路在手机上死掉，得另想办法
--
-- 原理（一句话）：**先在离屏画布上画好，再把画布当一张图贴到屏幕上。**
--   不是"弄一堆照片"，是"画一次、之后一直贴"。
--
-- 两个上下文分工（别搞混）：
--   ctxPaint —— 只用来往离屏画布上画内容，装完就不再动
--   UI 的上下文 —— 每帧把画布当一张图铺到屏幕上（走新 UI 系统，不用废弃的原生 UI）
--
-- 用法：main.lua 的 Start() 里 require 本文件并调 RttScreenTest.install()
--   扫码后：整个屏幕被四色块盖住 = 支持；红底 = 不支持。
--
-- ⚠️ 验证完把 M.ENABLE 改 false（或删掉 main.lua 里的 install 调用）。

local M = {}

-- 挂载开关：验证期间 true，验证完改 false
--   2026-10-20 验证完毕（手机支持 RTT，四色块正常显示）→ 已关。
--   真机结论：手机 2048×2048 render target 可建、nvgCreateVideo 可采样、贴图渲染正常。
M.ENABLE = false

-- 纹理边长。手机 GPU 常见上限 4096，但也有一批只到 2048 ——
-- 先拿 2048 试（"最坏情况"的下限，能过就说明大部分设备都行）。
local RT_SIZE = 2048
local HALF = 1024           -- RT_SIZE / 2
local FONT_BIG = 204        -- RT_SIZE / 10
local CIRCLE_R = 256        -- RT_SIZE / 8

local ALIGN_CENTER_MID = NVG_ALIGN_CENTER | NVG_ALIGN_MIDDLE
local ALIGN_LEFT_TOP = NVG_ALIGN_LEFT | NVG_ALIGN_TOP

local UI = require("urhox-libs/UI")

---@type NVGContextWrapper|nil
local ctxPaint = nil        -- 往画布上画的上下文
---@type Texture2D
local rt = Texture2D:new()  -- 离屏画布（render target）
local imgHandle = -1        -- 画布包成 NanoVG 图像后的句柄（-1 = 还没建）
local lines_ = {}           -- 屏幕上要显示的自检信息

local function log(fmt, ...)
    local s = string.format(fmt, ...)
    lines_[#lines_ + 1] = s
    print("[RTT] " .. s)
end

-- ① 建离屏画布
local function createRenderTarget()
    rt = Texture2D:new()
    rt:SetNumLevels(1)
    rt:SetSize(RT_SIZE, RT_SIZE, Graphics:GetRGBAFormat(), TEXTURE_RENDERTARGET)
    rt:SetFilterMode(FILTER_BILINEAR)

    local w, h = rt:GetWidth(), rt:GetHeight()
    log("请求 %dx%d，实际拿到 %dx%d", RT_SIZE, RT_SIZE, w, h)
    if w ~= RT_SIZE or h ~= RT_SIZE then
        log("✗ 尺寸不符：设备纹理上限可能 < %d", RT_SIZE)
        return false
    end
    log("√ 离屏画布建成 %dx%d", w, h)
    return true
end

-- ② 用独立上下文，往画布里画一次内容（四色块 + 白圈 + 大字）
local function paintRenderTarget()
    ctxPaint = nvgCreate(1)
    if not ctxPaint then
        log("✗ nvgCreate 失败")
        return false
    end
    nvgSetRenderTarget(ctxPaint, rt)

    -- 2026-11-16：不再按路径加载字体。
    --   构建器新增了"fs_path 歧义"检测：项目 assets/Fonts/MiSans-Regular.ttf 与
    --   引擎远端同名文件冲突，会阻断整个构建。本文件 ENABLE=false 早已验证完毕，
    --   删掉字体加载不影响当初的 RTT 结论（四色块 + 白圈足够判断）。
    local fontId = -1
    log("画布字体 id=%s（已跳过字体加载，避免构建期 fs_path 歧义）", tostring(fontId))

    nvgBeginFrame(ctxPaint, RT_SIZE, RT_SIZE, 1.0)

    -- 四色块
    nvgBeginPath(ctxPaint); nvgRect(ctxPaint, 0, 0, HALF, HALF)
    nvgFillColor(ctxPaint, nvgRGBA(230, 60, 60, 255)); nvgFill(ctxPaint)
    nvgBeginPath(ctxPaint); nvgRect(ctxPaint, HALF, 0, HALF, HALF)
    nvgFillColor(ctxPaint, nvgRGBA(60, 200, 90, 255)); nvgFill(ctxPaint)
    nvgBeginPath(ctxPaint); nvgRect(ctxPaint, 0, HALF, HALF, HALF)
    nvgFillColor(ctxPaint, nvgRGBA(70, 120, 235, 255)); nvgFill(ctxPaint)
    nvgBeginPath(ctxPaint); nvgRect(ctxPaint, HALF, HALF, HALF, HALF)
    nvgFillColor(ctxPaint, nvgRGBA(240, 200, 60, 255)); nvgFill(ctxPaint)

    -- 中央白圈（能看出缩放/过滤是否正常）
    nvgBeginPath(ctxPaint)
    nvgCircle(ctxPaint, HALF, HALF, CIRCLE_R)
    nvgFillColor(ctxPaint, nvgRGBA(255, 255, 255, 255)); nvgFill(ctxPaint)

    -- 大字（证明文字在画布里也能正常画）
    if fontId > 0 then
        nvgFontFaceId(ctxPaint, fontId)
        nvgFontSize(ctxPaint, FONT_BIG)
        nvgTextAlign(ctxPaint, ALIGN_CENTER_MID)
        nvgFillColor(ctxPaint, nvgRGBA(20, 20, 20, 255))
        nvgText(ctxPaint, HALF, HALF - FONT_BIG * 2, "RTT OK", nil)
    end

    nvgEndFrame(ctxPaint)
    log("√ 画布内容已绘制（四色块 + 白圈）")
    return true
end

-- ③ 每帧：把画布当一张图铺满整个屏幕
local function renderFullScreen(nvg)
    local w = UI.GetWidth()
    local h = UI.GetHeight()

    if imgHandle > 0 then
        local paint = nvgImagePattern(nvg, 0, 0, w, h, 0, imgHandle, 1)
        nvgBeginPath(nvg)
        nvgRect(nvg, 0, 0, w, h)
        nvgFillPaint(nvg, paint)
        nvgFill(nvg)
    else
        -- 画布没包成图 → 铺一层醒目红底，表示"这条路不通"
        nvgBeginPath(nvg); nvgRect(nvg, 0, 0, w, h)
        nvgFillColor(nvg, nvgRGBA(140, 20, 20, 255)); nvgFill(nvg)
    end

    -- 顶部自检信息（截图时能一起看到）
    nvgFontFace(nvg, "sans")
    nvgFontSize(nvg, 15)
    nvgTextAlign(nvg, ALIGN_LEFT_TOP)
    local y = 10
    for i = 1, #lines_ do
        local text = lines_[i]
        local _, bounds = nvgTextBounds(nvg, 0, 0, text, nil)
        local tw = (bounds and bounds[3]) or (#text * 9)
        nvgBeginPath(nvg)
        nvgRect(nvg, 8, y - 2, tw + 12, 21)
        nvgFillColor(nvg, nvgRGBA(0, 0, 0, 210)); nvgFill(nvg)
        nvgFillColor(nvg, nvgRGBA(255, 255, 120, 255))
        nvgText(nvg, 14, y, text, nil)
        y = y + 21
    end
end

function M.install()
    if not M.ENABLE then return end

    if not UI.GetNVGContext() then
        print("[RTT] ✗ UI 上下文还没建好（install 调用太早）")
        return
    end

    if not createRenderTarget() then
        print("[RTT] ✗ 离屏画布建不出来 —— 这条路在手机上不可行")
        return
    end

    if not paintRenderTarget() then
        print("[RTT] ✗ 画布内容画不进去")
        return
    end

    -- 把画布包成 NanoVG 图像（nvgCreateVideo 支持 render target 采样）
    imgHandle = nvgCreateVideo(UI.GetNVGContext(), rt)
    log("nvgCreateVideo → handle=%s", tostring(imgHandle))
    if imgHandle <= 0 then
        log("✗ 画布包不成图像 —— 这条路不通")
    else
        log("√ 已铺满屏幕：看到四色块 = 手机支持 RTT")
    end

    -- 注册成全局组件（渲染在最上层，盖住地图和所有面板）
    UI.RegisterGlobalComponent("rtt_screen_test", {
        Render = function(_, nvg) renderFullScreen(nvg) end,
    })
end

return M
