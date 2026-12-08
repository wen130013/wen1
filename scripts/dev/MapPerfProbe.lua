-- 地图渲染性能探针（2026-10-21，临时诊断）
--
-- 目的：**先量数据，再动手**。到现在为止"卡"只是体感，没有数字。
--
-- 两件事分开：
--   ① 数据采集 —— 在 MapRenderPass.render 外面包一层，测每帧渲染耗时
--   ② 显示     —— 走 UI.RegisterGlobalComponent（渲染在**最上层**）
--
-- ⚠️ 为什么显示要走全局组件：游戏内的地图在 gameRoot 里，而顶栏/面板等 UI
--   覆盖层在地图**上面**。叠字若画在地图层，会被顶栏挡住（选国页界面简单，
--   所以那里看得到；游戏内看不到）。全局组件渲染在所有 UI 之上，必定可见。
--
-- 屏幕左上角显示：
--   Perf 渲染 xx.x ms  (min xx / max xx)
--   zoom 0.123  → 占 60fps 预算 xx%
--
-- ⚠️ 局限：os.clock 量的是 Lua/CPU 提交耗时。若瓶颈在 GPU 光栅化，数字会偏小。
--
-- 用完把 ENABLE 改 false，或删掉 MapRenderer.create 里的 install 调用。

local M = {}

M.ENABLE = true

local UI = require("urhox-libs/UI")

local samples_ = {}
local frame_ = 0
local lastAvg_, lastMin_, lastMax_ = 0, 0, 0
local lastZoom_ = -1
local WINDOW = 60
local registered_ = false

local function stat(t)
    if #t == 0 then return 0, 0, 0 end
    local mn, mx, sum = t[1], t[1], 0
    for i = 1, #t do
        local v = t[i]
        if v < mn then mn = v end
        if v > mx then mx = v end
        sum = sum + v
    end
    return mn, sum / #t, mx
end

--- 最上层的叠字（每帧由 UI 系统调用）
---   2026-10-21：用户不拍照 → 屏幕显示已关，数据只走 print（日志记录器会捕获）
local function drawOverlay(nvg)
    -- 屏幕显示已停用；数据仍由 mapWidget.Render 里的 print 输出
end

--- 包装 render：只负责采集数据（显示交给全局组件）
---@param mapWidget table
function M.install(mapWidget)
    if not M.ENABLE then return end

    local orig = mapWidget.Render
    if not orig then
        print("[Perf] ⚠️ mapWidget.Render 不存在，探针未挂载")
        return
    end

    mapWidget.Render = function(self, nvg)
        local t0 = os.clock()
        orig(self, nvg)
        local dt = (os.clock() - t0) * 1000

        frame_ = frame_ + 1
        samples_[#samples_ + 1] = dt
        lastZoom_ = self.zoom or -1

        if frame_ % WINDOW == 0 then
            lastMin_, lastAvg_, lastMax_ = stat(samples_)
            samples_ = {}
            print(string.format("[Perf] 渲染 avg %.1f ms (min %.1f / max %.1f)｜zoom %.3f",
                lastAvg_, lastMin_, lastMax_, lastZoom_))
        end

        -- 显示层：懒注册（首次渲染时 UI 一定已初始化）→ 渲染在所有 UI 之上
        if not registered_ and UI.GetNVGContext and UI.GetNVGContext() then
            registered_ = true
            UI.RegisterGlobalComponent("map_perf_probe", {
                Render = function(_, ctx) drawOverlay(ctx) end,
            })
            print("[Perf] 叠字已注册（最上层）")
        end
    end

    print("[Perf] 地图渲染探针已挂载（屏幕左上角，最上层显示）")
end

return M
