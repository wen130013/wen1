-- 帧尖峰定位探针（只读）：真实开局跑 N 帧，逐帧量墙钟帧耗，按 FrameLoop 子步骤归因。
-- 不改玩法、不写存档；只为回答"那一帧的 100ms+ 花在哪"。退出0不等于通过，看打印。
--
-- 用法：
--   SHOT_MODE=1 PROBE_FRAMES=300 <runtime> tests/FrameSpikeProbe.lua -tool_mode -graphicsheadless -nosound
--   PROBE_GC=stop → 关掉自动 GC 做对照（判断尖峰是否与 Lua GC 相关）
--
-- 已知边界：
--   * 引擎按名字订阅时会**缓存函数引用**，事后替换 _G.HandleUpdate 无效 → 必须在
--     gameStart() 之前寄生（本文件 Start() 里的做法）。踩过：先前挂在模块表字段上，计数恒为 0。
--   * -graphicsheadless 不出像素，只能量 Lua/引擎侧帧耗；真实 GPU 渲染要用截图模式。
--   * 这里量的是**墙钟**帧间隔，含引擎渲染/提交，不等于纯 Lua 逻辑耗时。
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
require("main")
local gameStart = Start

local FRAMES = tonumber(os.getenv("PROBE_FRAMES") or "") or 240
local frames, done = 0, false
---@type { frame: number, ms: number, kb: number }[]
local samples = {}
---@type table<number, table<string, number>>
local parts = {}
---@type table<string, number>
local steps = {}
---@type number
local lastMs = 0

--- 墙钟毫秒；GetTimeSinceEpochMs 不可用时退回 CPU 时间
local function nowMs()
    local ok, v = pcall(function() return time:GetTimeSinceEpochMs() end)
    if ok and type(v) == "number" and v > 0 then return v end
    return os.clock() * 1000
end

local hooked_ = 0
---@type table<string, number>
local calls_ = {}
---@param label string
---@param tbl table<string, any>
---@param key string
local function wrapStep(label, tbl, key)
    local raw = tbl[key]
    if type(raw) ~= "function" then print("[Probe] 跳过缺失步骤 " .. label); return end
    hooked_ = hooked_ + 1
    tbl[key] = function(...)
        calls_[label] = (calls_[label] or 0) + 1
        local t0 = nowMs()
        local a, b, c = raw(...)
        local dt = nowMs() - t0
        -- 采样发生在这一帧逻辑**之前**，所以子步骤写进当前帧的桶。
        local bucket = parts[frames]
        if bucket then bucket[label] = (bucket[label] or 0) + dt end
        steps[label] = (steps[label] or 0) + dt
        return a, b, c
    end
end

local function install()
    wrapStep("TimeSystem.update", Time, "update")
    local Music = require("audio.MusicManager")
    wrapStep("Music.update", Music, "update")
    local Mil = require("systems.MilitarySystem")
    wrapStep("Mil.updateArmies", Mil, "updateArmies")
    wrapStep("Mil.processBattles", Mil, "processBattles")
    local PC = require("core.PlayerContext")
    wrapStep("PlayerContext.sync", PC, "sync")
    local UIPanelHost = require("ui.UIPanelHost")
    wrapStep("UIPanelHost.refresh", UIPanelHost, "refresh")
    local GameUI = require("ui.GameUI")
    wrapStep("GameUI.update", GameUI, "update")
    wrapStep("GameUI.updatePendingEvent", GameUI, "updatePendingEvent")
    -- 最外层：确认每帧确实进了 FrameLoop，以及它有没有提前 return。
    local FrameLoop = require("systems.FrameLoop")
    wrapStep("FrameLoop.handleUpdate", FrameLoop, "handleUpdate")
    print(string.format("[Probe] 已挂钩 %d 个子步骤", hooked_))
end

--- 采样一帧：寄生在全局 HandleUpdate 里被调用（在真实帧逻辑之前）。
---@param eventType string
---@param eventData UpdateEventData
function HandleFrameSpikeProbe(eventType, eventData)
    if done then return end
    frames = frames + 1
    local ms = nowMs()
    -- 用"本帧开始 − 上帧开始"作为上一帧的耗时，归到上一帧。
    if lastMs > 0 then
        samples[#samples + 1] = { frame = frames - 1, ms = ms - lastMs, kb = collectgarbage("count") }
    end
    lastMs = ms
    if frames >= FRAMES then
        done = true
        local ok, err = xpcall(report, debug.traceback)
        if not ok then print("[Probe] FAIL " .. tostring(err)) end
        engine:Exit()
        return
    end
    parts[frames] = parts[frames] or {}
    if frames % 30 == 0 then
        local out = {}
        for k, v in pairs(calls_) do out[#out + 1] = k .. "=" .. v end
        table.sort(out)
        print(string.format("[Probe] 帧%d 调用次数：%s", frames, #out > 0 and table.concat(out, " ") or "（空）"))
    end
end

local function pct(list, p)
    if #list == 0 then return 0 end
    local idx = math.max(1, math.min(#list, math.ceil(#list * p)))
    return list[idx]
end

function report()
    local sorted = {}
    for i, s in ipairs(samples) do sorted[i] = s.ms end
    table.sort(sorted)
    print(string.format("[Probe] 帧数=%d 采样=%d 中位=%.1fms p95=%.1fms p99=%.1fms 最大=%.1fms",
        frames, #samples, pct(sorted, 0.5), pct(sorted, 0.95), pct(sorted, 0.99), pct(sorted, 1.0)))

    ---@type { frame: number, ms: number, kb: number }[]
    local sortedWorst = {}
    for i, s in ipairs(samples) do sortedWorst[i] = { frame = s.frame, ms = s.ms, kb = s.kb } end
    table.sort(sortedWorst, function(a, b) return a.ms > b.ms end)
    print("[Probe] 最慢 5 帧（整帧 vs 已归因的 Lua 子步骤）：")
    for i = 1, math.min(5, #sortedWorst) do
        local s = assert(sortedWorst[i])
        local prev = nil
        for _, p in ipairs(samples) do if p.frame == s.frame - 1 then prev = p end end
        local lines, sub = {}, 0
        for k, v in pairs(parts[s.frame] or {}) do
            lines[#lines + 1] = string.format("%s=%.1f", k, v)
            sub = sub + v
        end
        table.sort(lines)
        local delta = ""
        if prev then delta = string.format(" (上一帧内存 %.1fKB, Δ%+.1f)", prev.kb, s.kb - prev.kb) end
        print(string.format("  帧%-4d 整帧%7.1fms  Lua子步骤%5.1fms (%.0f%%)  内存=%6.1fKB%s",
            s.frame, s.ms, sub, sub / math.max(s.ms, 1e-9) * 100, s.kb, delta))
        if #lines > 0 then print("        明细: " .. table.concat(lines, " ")) end
    end

    print("[Probe] 子步骤累计（占全部帧耗比例）：")
    for k, v in pairs(calls_) do print(string.format("  [调用次数] %-26s %d", k, v)) end
    for k, v in pairs(steps) do print(string.format("  [累计ms] %-26s %.1f", k, v)) end
    local total = 0
    for _, v in pairs(steps) do total = total + v end
    local names = {}
    for k in pairs(steps) do names[#names + 1] = k end
    table.sort(names, function(a, b) return steps[a] > steps[b] end)
    for _, k in ipairs(names) do
        print(string.format("  %-26s %8.1fms  %5.1f%%", k, steps[k], steps[k] / math.max(total, 1e-9) * 100))
    end

    -- 尖峰是否与 GC 同步：比较最慢 10 帧与全体的内存下降幅度
    local dropTop, dropAll, nAll = 0, 0, 0
    for i = 2, #samples do
        local a, b = samples[i - 1], samples[i]
        if a and b then
            local d = a.kb - b.kb
            if d > 0 then dropAll = dropAll + d; nAll = nAll + 1 end
        end
    end
    for i = 1, math.min(10, #sortedWorst) do
        local f = assert(sortedWorst[i]).frame
        for j = 2, #samples do
            local a, b = samples[j - 1], samples[j]
            if b and b.frame == f and a then
                local d = a.kb - b.kb
                if d > 0 then dropTop = dropTop + d end
            end
        end
    end
    print(string.format("[Probe] 内存回收：全体平均下降 %.1fKB/帧（%d 帧），最慢 10 帧合计下降 %.1fKB",
        dropAll / math.max(nAll, 1), nAll, dropTop))
    print("[Probe] NOT TESTED 手机、真实GPU渲染、像素、多年长局")
    print("[Probe] 判读：整帧远大于 Lua 子步骤合计 → 尖峰不在游戏逻辑里，往引擎渲染/资源加载方向查")
end

function Start()
    if os.getenv("PROBE_GC") == "stop" then
        collectgarbage("stop")
        print("[Probe] 已停用自动 GC（对照实验）")
    end
    -- 🔴 探针**寄生**在 main 的全局 HandleUpdate 上：包装它、转发原函数、顺带采样。
    --   不额外 SubscribeToEvent("Update", ...)，避免和 main 的订阅互相影响。
    --   必须在 gameStart()（里面才 SubscribeToEvent）之前装好。
    install()
    local rawHandle = _G.HandleUpdate
    if type(rawHandle) ~= "function" then
        print("[Probe] 找不到全局 HandleUpdate，无法采样")
        engine:Exit()
        return
    end
    _G.HandleUpdate = function(...)
        HandleFrameSpikeProbe(...)
        return rawHandle(...)
    end
    print("[Probe] 已寄生 HandleUpdate（采样 + 转发）")
    gameStart()
end
