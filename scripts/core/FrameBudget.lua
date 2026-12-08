-- 一个真实Update一份wall deadline；协作软限，不测CPU利用率/温度、不抢占长事务。
-- 仅FrameLoop调用beginFrame/endFrame；各作业只读canStart/checkpoint，不得自行续杯。
local M = {}
local settings_ = {
    -- 2026-11-11：maxMs 从 10 放开到 24。
    --   原 10ms 是硬编码上限，把 ceiling 里的 `cadence * 0.40` 压死了：
    --   实测 25 FPS（40ms 帧）只肯给 6~10ms 干活 ≈ 15~25% 利用率，
    --   于是 3.8 秒的月结活被拉成 17 秒、开局 3.8 秒被拉成 39.8 秒。
    --   帧率本来就已经被渲染吃满，少干这点活换不来帧率，只换来更长的卡住。
    --   24ms 只是防失控的绝对上限，真正的闸门仍是下面的 cadence 比例。
    initialMs = 6, minMs = 1, maxMs = 24, targetMs = 1000 / 60,
    reserveMs = 4, growAfter = 16, growMs = 0.25, dropFactor = 0.65,
    maxHours = 512,
}
local function runtimeClock() return time:GetElapsedTime() * 1000 end
---@type fun():number
local clock_ = runtimeClock
---@type table
local frame_ = { active = false, serial = 0, budgetMs = 6, stable = 0, intervalMs = 0, spentMs = 0,
    workMs = 0, pressure = 0, cooldown = 0, samples = {}, sampleCount = 0, sampleNext = 1 }

function M.clock() return clock_() end
function M.isActive() return frame_.active end
function M.getFrameId() return frame_.serial end
function M.maxHours() return settings_.maxHours end

--- 是否有协作式后台作业（月结/开局准备）在跑。
--- 由 FrameLoop 在 beginFrame 前设置；这类作业每个 checkpoint 都会让出，
--- 不存在"超了就被抢占"的问题，只有"给太少就卡很久"。
---   没有它们时维持慢升/快降的保守策略（保护日常帧）。
---@type fun():boolean
local busy_ = function() return false end
---@param fn fun():boolean
function M.setBusyProbe(fn) busy_ = fn or function() return false end end

-- 配置仅用于空闲启动/可控时钟专项；不能在一帧中途重置deadline。
---@param options? table
function M.configure(options)
    assert(not frame_.active, "现实帧期间不能重配预算")
    local opts = options or {}
    for key, value in pairs(opts) do
        if key == "clock" then
            -- 外部注入时钟
        elseif key == "busy" then
            busy_ = type(value) == "function" and value or function() return false end
        else
            assert(settings_[key] ~= nil and type(value) == "number" and value > 0, "无效帧预算配置 " .. tostring(key))
            settings_[key] = value
        end
    end
    assert(settings_.minMs <= settings_.initialMs and settings_.initialMs <= settings_.maxMs)
    assert(settings_.dropFactor < 1 and settings_.maxHours >= 1)
    clock_ = opts.clock or runtimeClock
    frame_ = { active = false, serial = 0, budgetMs = settings_.initialMs, stable = 0, intervalMs = 0, spentMs = 0,
        workMs = 0, pressure = 0, cooldown = 0, samples = {}, sampleCount = 0, sampleNext = 1 }
end

-- 32个有效样本只存毫秒数；较低四分位过滤偶发慢帧，不把30FPS机误判为永久超载。
local function cadenceSample(interval)
    frame_.samples[frame_.sampleNext] = interval
    frame_.sampleNext = frame_.sampleNext % 32 + 1
    frame_.sampleCount = math.min(32, frame_.sampleCount + 1)
    local sorted = { table.unpack(frame_.samples) }
    table.sort(sorted)
    return sorted[math.max(1, math.ceil(#sorted * 0.25))]
end

--- 只在真实Update入口调用一次；同frameId重复调用绝不续给预算。
---@param dt number 原始timeStep，不能拿此接口夹低档游戏dt
---@param frameId? number
---@return boolean fresh
function M.beginFrame(dt, frameId)
    local id = frameId
    if id == nil then id = time:GetFrameNumber() end
    if frame_.engineFrame == id then
        frame_.active = true
        return false
    end
    local now = clock_()
    local interval = frame_.startMs and math.max(0, now - frame_.startMs) or math.max(0, dt * 1000)
    local budget = frame_.budgetMs
    local cadence = frame_.cadenceMs or settings_.targetMs
    -- 间隔同时含渲染/显示等待/系统调度，不是精确CPU余量。孤立恢复尖峰不参与学习或惩罚。
    local valid = interval > 0 and interval <= math.max(250, cadence * 4)
    local previousWork = frame_.workMs
    -- 只有协作任务确实接近预算才把持续帧恶化作为压力；尾UI或不可切长原子不能越降越罚。
    local participating = previousWork >= budget * 0.75 and previousWork <= budget + math.max(2, budget * 0.5)
    local pressured = valid and frame_.sampleCount >= 8 and interval > cadence * 1.30 and participating
    frame_.cooldown = math.max(0, frame_.cooldown - 1)
    if valid then
        local candidate = cadenceSample(interval)
        if not frame_.cadenceMs or frame_.sampleCount <= 8 then
            cadence = candidate
        elseif candidate < cadence then
            cadence = candidate
        elseif not pressured then
            -- 相对基线只慢升；当前确有任务压力时冻结，不能学慢来抹掉超载证据。
            cadence = cadence + math.min(0.1, (candidate - cadence) * 0.02)
        end
        frame_.cadenceMs = cadence
    end
    if pressured then
        frame_.pressure, frame_.stable = frame_.pressure + 1, 0
        if frame_.pressure >= 3 and frame_.cooldown == 0 then
            budget = math.max(settings_.minMs, budget * settings_.dropFactor)
            frame_.pressure, frame_.cooldown = 0, 8
        end
    elseif valid and interval <= cadence * 1.15 then
        frame_.pressure = math.max(0, frame_.pressure - 1)
        frame_.stable = frame_.stable + 1
        if frame_.stable >= settings_.growAfter and frame_.cooldown == 0 then
            local ceiling = math.max(settings_.minMs, math.min(settings_.maxMs,
                cadence - math.max(4, settings_.reserveMs), cadence * 0.40))
            budget = math.min(ceiling, budget + settings_.growMs)
            frame_.stable = 0
        end
    else
        -- 抖动不要求重新获得16连胜；但必须连续三次相对压力才快降。
        frame_.pressure = 0
    end
    local ceiling = math.max(settings_.minMs, math.min(settings_.maxMs,
        cadence - math.max(4, settings_.reserveMs), cadence * 0.40))
    -- 有协作作业在跑时，不走慢升：直接给到上限。
    --   这些作业每个 checkpoint 都会让出，给少了只会把总时长拉长
    --   （实测：6ms/帧 × 40ms 帧 = 15% 利用率 → 3.8 秒的活拖成 17 秒）。
    --   真正的失控保护仍是 ceiling 本身（按实测帧长算，不是固定值）。
    if busy_() then
        budget = math.max(budget, ceiling)
    end
    budget = math.min(budget, ceiling)
    frame_.intervalMs = frame_.serial == 0 and interval or frame_.intervalMs * 0.85 + interval * 0.15
    frame_.serial = frame_.serial + 1
    frame_.engineFrame, frame_.active = id, true
    frame_.budgetMs, frame_.startMs, frame_.deadlineMs = budget, now, now + budget
    frame_.spentMs, frame_.workMs, frame_.stage = 0, 0, "begin"
    return true
end

function M.timeLeft()
    if not frame_.active then return math.huge end
    return math.max(0, frame_.deadlineMs - clock_())
end
function M.canStart() return not frame_.active or clock_() < frame_.deadlineMs end

--- 安全边界的停止建议；不yield、不重置计时、不强行打断业务。
---@param stage? string
---@return boolean shouldStop
function M.checkpoint(stage)
    if not frame_.active then return false end
    local now = clock_()
    frame_.spentMs = math.max(frame_.spentMs, now - frame_.startMs)
    if stage ~= "end" then frame_.workMs = math.max(frame_.workMs, now - frame_.startMs) end
    frame_.stage = stage or frame_.stage
    return now >= frame_.deadlineMs
end

function M.endFrame()
    if not frame_.active then return end
    M.checkpoint("end")
    -- deadline保留至下一真实帧；同frameId重新begin也只能看旧deadline。
    frame_.active = false
end
function M.getStatus()
    return { active = frame_.active, frameId = frame_.serial, engineFrame = frame_.engineFrame,
        budgetMs = frame_.budgetMs, deadlineMs = frame_.deadlineMs, intervalMs = frame_.intervalMs,
        spentMs = frame_.spentMs, workMs = frame_.workMs, cadenceMs = frame_.cadenceMs,
        pressure = frame_.pressure, cooldown = frame_.cooldown, samples = frame_.sampleCount,
        stable = frame_.stable, stage = frame_.stage }
end

return M
