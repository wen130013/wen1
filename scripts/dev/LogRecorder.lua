-- 通用日志记录器 + 一键复制（2026-10-21）
--
-- 目的：手机上看不到日志，截图又常常来不及。本模块**接管全局 print**，
--   把游戏里所有输出（月结、待办、错误、操作…）自动记进内存缓冲区，
--   再给一个按钮把全部日志复制到剪贴板 —— 粘到微信/记事本即可发出来。
--
-- 设计要点：
--   · 替换全局 print（保留原函数转发）→ 无需逐个埋点，覆盖一切输出
--   · 环形缓冲（MAX_LINES 上限）→ 长时间玩不会撑爆内存
--   · 按钮画在**屏幕底部中央**（避开顶栏/面板/其他探针），并同时监听
--     鼠标与触摸 —— 手机只有 TouchBegin，桌面只有 MouseButtonDown
--
-- 用法：main.lua 里 require 并 install()。验证完删掉。

local M = {}

M.ENABLE = true

local UI = require("urhox-libs/UI")

local MAX_LINES = 2000
local lines_ = {}
local head_ = 0
local total_ = 0

local origPrint_ = print
local installed_ = false
local registered_ = false
local toastUntil_ = 0
local toastText_ = ""

-- 卡顿自动检测（2026-10-21）：不靠用户判断时机，卡了自动留痕
local SPIKE_MS = 400              -- 单帧超过这个毫秒数 → 判定为卡顿
local spikes_ = {}                -- 卡顿记录（**独立存放，不会被环形缓冲冲掉**）
local MAX_SPIKES = 60
local lastFrameClock_ = 0
local spikeCount_ = 0

--- 墙钟毫秒（卡顿检测必须用墙钟，os.clock 是 CPU 时间，量不出"卡住"）
local function nowMs()
    local ok, v = pcall(function() return time:GetTimeSinceEpochMs() end)
    if ok and type(v) == "number" and v > 0 then return v end
    return os.clock() * 1000
end

local t0_ = os.clock()
local function stamp()
    local t = os.clock() - t0_
    local m = math.floor(t / 60)
    local s = t - m * 60
    return string.format("[%02d:%04.1f]", m, s)
end

local function pushLine(s)
    total_ = total_ + 1
    head_ = head_ % MAX_LINES + 1
    lines_[head_] = s
end

--- 按时间顺序取出全部日志
local function allLines()
    local out = {}
    if total_ <= MAX_LINES then
        for i = 1, #lines_ do out[#out + 1] = lines_[i] end
    else
        for i = 1, MAX_LINES do
            local idx = (head_ + i - 1) % MAX_LINES + 1
            if lines_[idx] then out[#out + 1] = lines_[idx] end
        end
    end
    return out
end

--- 每帧检测卡顿：某帧墙钟间隔 > SPIKE_MS → 记一条醒目标记
---   为什么用"帧间隔"而不是"渲染耗时"：卡顿可能是任何原因（月结/GC/资源加载），
---   帧间隔变长 = 玩家真的感觉卡了，这才是要抓的。
local function tickSpike()
    local now = nowMs()
    if lastFrameClock_ > 0 then
        local dt = now - lastFrameClock_
        if dt >= SPIKE_MS then
            spikeCount_ = spikeCount_ + 1
            -- 记卡顿前最后几条日志（极可能是元凶，如"触发事件"）
            local recent = allLines()
            local tail = {}
            for i = math.max(1, #recent - 3), #recent do
                tail[#tail + 1] = recent[i]
            end
            local msg = string.format("### 卡顿 #%d：帧间隔 %.0f ms（%.1f 秒）｜卡前最后日志：%s",
                spikeCount_, dt, dt / 1000, table.concat(tail, " ｜ "))
            if #spikes_ >= MAX_SPIKES then table.remove(spikes_, 1) end
            spikes_[#spikes_ + 1] = stamp() .. " " .. msg
            origPrint_("[LogRec] " .. msg)
        end
    end
    lastFrameClock_ = now
end

local function copyAll()
    local out = {}
    -- ① 卡顿汇总放最前（一眼可见，不用在几千行里翻）
    out[#out + 1] = "========== 卡顿汇总（帧间隔 ≥ " .. SPIKE_MS .. "ms）=========="
    if #spikes_ == 0 then
        out[#out + 1] = "（本次未检测到卡顿）"
    else
        for i = 1, #spikes_ do out[#out + 1] = spikes_[i] end
    end
    out[#out + 1] = ""
    out[#out + 1] = "========== 完整日志（最近 " .. tostring(#lines_) .. " 行）=========="
    local all = allLines()
    for i = 1, #all do out[#out + 1] = all[i] end

    local text = table.concat(out, "\n")

    -- ⚠️ 关键：必须先开 useSystemClipboard，否则只写引擎内部剪贴板，系统剪贴板里没有
    --   （依据：urhox-libs/UI/Widgets/TextField.lua 的 OnFocus 里就是这么开的）
    local ok = pcall(function()
        local u = GetUI()
        u.useSystemClipboard = true
        u:SetUseSystemClipboard(true)
        u:SetClipboardText(text)
    end)

    -- 回读校验（同 TextField 的做法）：读回来一致才算真进了系统剪贴板
    local readBack = ""
    pcall(function() readBack = GetUI():GetClipboardText() or "" end)
    local matched = (readBack == text)

    if ok and matched then
        toastText_ = "已复制 " .. tostring(#lines_) .. " 行 + " .. tostring(#spikes_) .. " 条卡顿"
    elseif ok then
        toastText_ = string.format("写入完成但回读不一致（%d vs %d 字符）",
            #readBack, #text)
    else
        toastText_ = "复制失败"
    end
    toastUntil_ = os.clock() + 6
    origPrint_("[LogRec] " .. toastText_)

    -- 复制不成功 → 屏幕上显示卡顿摘要（手动抄的兜底）
    if not (ok and matched) then
        local dump = { "卡顿摘要（复制失败，手动抄）" }
        if #spikes_ == 0 then
            dump[#dump + 1] = "（未检测到卡顿）"
        else
            for i = 1, math.min(#spikes_, 20) do dump[#dump + 1] = spikes_[i] end
        end
        M._dumpLines = dump
        M._showDump = true
        M._dumpUntil = os.clock() + 30
    end

    return ok and matched
end

-- 按钮矩形（逻辑坐标，每帧更新）
local btnRect_ = { x = 0, y = 0, w = 0, h = 0 }

--- 左上角国旗下方的大按钮 + 状态（渲染在所有 UI 之上）
local function drawOverlay(nvg)
    local W = UI.GetWidth()

    local bw, bh = 190, 52
    local bx, by = 14, 76          -- 左上角，顶栏（国旗）正下方
    btnRect_.x, btnRect_.y, btnRect_.w, btnRect_.h = bx, by, bw, bh

    nvgBeginPath(nvg)
    nvgRoundedRect(nvg, bx, by, bw, bh, 10)
    nvgFillColor(nvg, nvgRGBA(200, 50, 50, 240))
    nvgFill(nvg)
    nvgStrokeColor(nvg, nvgRGBA(255, 220, 220, 230))
    nvgStrokeWidth(nvg, 2)
    nvgStroke(nvg)
    nvgFontFace(nvg, "sans")
    nvgFontSize(nvg, 19)
    nvgTextAlign(nvg, NVG_ALIGN_CENTER + NVG_ALIGN_MIDDLE)
    nvgFillColor(nvg, nvgRGBA(255, 255, 255, 255))
    nvgText(nvg, bx + bw / 2, by + bh / 2, "复制日志 (" .. tostring(#lines_) .. ")", nil)

    if os.clock() < toastUntil_ then
        nvgFontSize(nvg, 19)
        nvgTextAlign(nvg, NVG_ALIGN_LEFT + NVG_ALIGN_TOP)
        nvgFillColor(nvg, nvgRGBA(120, 255, 160, 255))
        nvgText(nvg, bx, by + bh + 8, toastText_, nil)
    end

    -- 兜底：复制失败时，把日志摘要显示在屏幕上（手机可手动抄）
    if M._showDump and os.clock() < (M._dumpUntil or 0) then
        local d = M._dumpLines or {}
        nvgFontSize(nvg, 15)
        nvgTextAlign(nvg, NVG_ALIGN_LEFT + NVG_ALIGN_TOP)
        local dy = by + bh + 40
        for i = 1, math.min(#d, 24) do
            nvgFillColor(nvg, i == 1 and nvgRGBA(255, 120, 120, 255) or nvgRGBA(220, 230, 255, 235))
            nvgText(nvg, bx, dy, d[i], nil)
            dy = dy + 20
        end
    end
end

--- 命中判定（事件给物理像素 → 换算成逻辑坐标）
---@param px number
---@param py number
---@return boolean
local function hitButton(px, py)
    local W = UI.GetWidth()
    if W <= 0 then return false end
    local scale = graphics:GetWidth() / W
    local lx, ly = px / scale, py / scale
    local r = btnRect_
    return r.w > 0 and lx >= r.x and lx <= r.x + r.w and ly >= r.y and ly <= r.y + r.h
end

local function onMouseDown(_, eventData)
    if eventData:GetInt("Button") ~= MOUSEB_LEFT then return end
    if hitButton(eventData:GetInt("X"), eventData:GetInt("Y")) then copyAll() end
end

local function onTouchBegin(_, eventData)
    if hitButton(eventData:GetInt("X"), eventData:GetInt("Y")) then copyAll() end
end

--- 注册按钮组件（必须 UI.Init 之后调用；由 main.lua 显式调）
function M.register()
    if registered_ then return end
    if not (UI.GetNVGContext and UI.GetNVGContext()) then
        origPrint_("[LogRec] ⚠️ register 时 UI 尚未就绪")
        return
    end
    registered_ = true
    UI.RegisterGlobalComponent("log_recorder", {
        Render = function(_, nvg) drawOverlay(nvg) end,
    })
    SubscribeToEvent("MouseButtonDown", onMouseDown)
    SubscribeToEvent("TouchBegin", onTouchBegin)
    -- 卡顿检测：每帧量墙钟间隔
    SubscribeToEvent("Update", function() tickSpike() end)
    origPrint_("[LogRec] 按钮已注册（国旗下方，触摸/鼠标均可）+ 卡顿自动检测已开")
end

function M.install()
    if not M.ENABLE or installed_ then return end
    installed_ = true

    -- 接管全局 print（这一步不依赖 UI，可立即做）
    _G.print = function(...)
        local n = select("#", ...)
        local parts = {}
        for i = 1, n do parts[i] = tostring((select(i, ...))) end
        pushLine(stamp() .. " " .. table.concat(parts, " "))
        origPrint_(...)
    end

    origPrint_("[LogRec] 日志记录器已挂载（接管 print）")
end

return M
