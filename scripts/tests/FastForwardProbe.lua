-- 快速推进探针（只读诊断）：脱离帧循环，直接连调 OnNewMonth 推进 N 年，测纯计算耗时。
-- 目的：回答"跑 200 年要多久"，并验证"不渲染直接月结"这条路是否成立。
-- 不改玩法、不写存档。用法：
--   SHOT_MODE=1 PROBE_YEARS=200 <runtime> tests/FastForwardProbe.lua -tool_mode -graphicsheadless -nosound
--
-- ⚠️ 边界：这是**把月结函数连着调**，不是真实帧循环。能测逻辑与耗时，
--    但测不到渲染/帧调度；也不代表手机表现。
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
require("main")
local gameStart = Start

local YEARS = tonumber(os.getenv("PROBE_YEARS") or "") or 200
local frames, started = 0, false

-- 静音高频调试输出（不改生产代码）：200 年跑下来 [PersonBudget] 占 74% 的日志量，
--   而 headless 下每行 print 都要落盘 → 是"越跑越慢"的主因之一。
--   PROBE_QUIET=0 可关闭静音（排查问题时用）。
local QUIET = os.getenv("PROBE_QUIET") ~= "0"
if QUIET then
    local rawPrint = print
    local MUTE = { "[PersonBudget]", "[PersonAI]", "[Month]", "[Tech]", "[WarDBG]", "[Supply]" }
    _G.print = function(...)
        local first = tostring((...))
        for _, p in ipairs(MUTE) do
            if first:sub(1, #p) == p then return end
        end
        return rawPrint(...)
    end
end

--- 统计当前局面：存活国家、各省归属分布
local function snapshot()
    local alive, owned = 0, {}
    for _, f in pairs(GS.factions) do
        if f.alive then alive = alive + 1 end
    end
    for _, p in pairs(GS.provinces) do
        if p.ownerId then owned[p.ownerId] = (owned[p.ownerId] or 0) + 1 end
    end
    local topId, topN, total = nil, 0, 0
    for fid, n in pairs(owned) do
        total = total + n
        if n > topN then topId, topN = fid, n end
    end
    return alive, topId, topN, total
end

---@param eventType string
---@param eventData UpdateEventData
function HandleFastForward(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end          -- 等开局稳定
    started = true

    local y0, m0 = Time.getTime()
    local n0 = snapshot()
    print(string.format("[FastForward] 起点 %d年%d月 | 国家=%d", y0, m0, n0))

    local t0 = os.clock()
    local months = YEARS * 12
    Time.setSpeed(1)                        -- 速度档位不影响月结逻辑
    Time.resume()
    -- ⚠️ updateArmies/processBattles 只在帧循环里跑；脱离帧必须自己补推，
    --    否则军队永远在路上、AI 打不起来（踩过：occupy 恒为 0）。
    local Mil = require("systems.MilitarySystem")
    local HOURS_PER_MONTH = 30 * 24
    -- 200 年上限（用户规则）：到点按"占最多领土者"结算，并记录谁先统一（若发生）。
    local winnerId, winnerMonth = nil, nil
    local ok, err = xpcall(function()
        for i = 1, months do
            local y, m = Time.getTime()
            Time.restore({ year = y, month = m, day = 1, hour = 0,
                speedIndex = 1, paused = false })
            _G.OnNewMonth(Time.getState())
            Mil.updateArmies(GS, HOURS_PER_MONTH, 1)
            Mil.processBattles(GS, HOURS_PER_MONTH)
            -- 进度（每 5 年一行）：静音关掉了 [Month] 日志，需要自己报进度。
            if i % 60 == 0 then
                local el = os.clock() - t0
                local alive, topId, topN, total = snapshot()
                print(string.format("[FastForward] 进度 %d/%d 年 | 用时 %.0f 秒 | %.0f ms/月 | 存活=%d 最大占有=%s(%d) 有主=%d",
                    i // 12, YEARS, el, el * 1000 / i, alive, tostring(topId), topN, total))
            end
            -- 统一判定：有人占下所有"可占领省"（非海/非废土）即胜。
            --   每 12 个月才判一次（snapshot 要遍历全省，逐月判会拖慢长局）。
            if not winnerId and i % 12 == 0 then
                local alive, topId, topN, total = snapshot()
                if alive <= 1 or (topN > 0 and topN >= total) then
                    winnerId, winnerMonth = topId, i
                end
            end
            local ny, nm = y, m + 1
            if nm > 12 then ny, nm = ny + 1, 1 end
            Time.restore({ year = ny, month = nm, day = 1, hour = 0,
                speedIndex = 1, paused = false })
        end
    end, debug.traceback)
    local dt = os.clock() - t0

    if not ok then
        print("[FastForward] FAIL " .. tostring(err))
    else
        local y1, m1 = Time.getTime()
        local alive, topId, topN, total = snapshot()
        print(string.format("[FastForward] 推进 %d 年（%d 月）耗时 %.1f 秒（%.2f ms/月）",
            YEARS, months, dt, dt * 1000 / months))
        print(string.format("[FastForward] 终点 %d年%d月 | 存活国家=%d | 最大占有=%s(%d省) | 有主省=%d",
            y1, m1, alive, tostring(topId), topN, total))
        if winnerId then
            local wf = GS.factions[winnerId]
            print(string.format("[FastForward] ★ 统一者：%s（第 %d 个月，约 %.1f 年）",
                (wf and wf.name) or tostring(winnerId), winnerMonth, winnerMonth / 12))
        else
            print(string.format("[FastForward] 未在 %d 年内统一 → 按占最多领土者结算：%s(%d省)",
                YEARS, tostring(topId), topN))
        end
    end
    Time.pause()
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleFastForward")
end
