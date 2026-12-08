-- 开局主线程协作作业：只在显式安全点让出，不是线程池，也不回滚半建世界。
-- start只排队；默认后续Update每帧最多pump一次，全作业共享6ms软预算。
local M = {}
local FrameBudget = require("core.FrameBudget")
---@type table|nil
local job_ = nil
---@type fun(locked: boolean)|nil
local barrier_ = nil
local budgetMs_ = 6
local last_ = {}

function M.wallClock() return time:GetElapsedTime() * 1000 end
local function frameNumber() return time:GetFrameNumber() end
function M.isBusy() return job_ ~= nil end
function M.isOwner() return job_ ~= nil and coroutine.running() == job_.thread end
function M.canMutate() return not job_ or M.isOwner() end
function M.isFailed() return job_ ~= nil and job_.status == "failed" end

-- 累计owner片CPU；排除两次pump之间的渲染、下载和外部Lua工作。
function M.clock()
    if M.isOwner() then return job_.cpuMs / 1000 + os.clock() - job_.sliceStart end
    return os.clock()
end

---@param fn fun(locked: boolean)
function M.setBarrier(fn)
    assert(not job_, "准备期间不能更换输入屏障")
    barrier_ = fn
end

function M.configure(budgetMs)
    assert(not job_, "准备期间不能重配预算")
    assert(type(budgetMs) == "number" and budgetMs > 0, "开局预算必须为正数")
    budgetMs_ = budgetMs
end

local function fail(j, message)
    j.status, j.error = "failed", tostring(message)
    print("[StartPreparation:v1] 失败，保持准备保护，不回滚/不进入playing：" .. j.error)
    if j.onError then
        local ok, err = pcall(j.onError, j.error)
        if not ok then print("[StartPreparation] 失败通知也失败：" .. tostring(err)) end
    end
end

--- 接受后立刻持有保护；业务与onComplete都只在owner协程执行。
--- synchronous仅供显式旧专项，不由SHOT_MODE自动开启。
---@param label string
---@param fn function
---@param options? table {onComplete, onError, synchronous}
---@return boolean
---@return string|nil
function M.start(label, fn, options)
    if job_ then return false, "开局准备尚未完成或已经失败，拒绝重复开始" end
    assert(type(fn) == "function", "开局作业必须为函数")
    local opts = options or {}
    local j = { label = label, status = "queued", cpuMs = 0, slices = 0, units = 0,
        maxSliceMs = 0, maxUnitMs = 0, stage = "排队", wallStart = M.wallClock(),
        startFrame = frameNumber(), synchronous = opts.synchronous == true, onError = opts.onError }
    j.thread = coroutine.create(function()
        fn()
        -- 提交仍持owner和busy：外部save/start/load不能挤进完成回调窗口。
        j.stage = "提交完整世界"
        if opts.onComplete then opts.onComplete() end
    end)
    job_ = j
    print(string.format("[StartPreparation:v1] 排队 %s；下一帧开始，共享%.2fms软预算%s",
        label, budgetMs_, j.synchronous and "（显式同步专项）" or ""))
    if barrier_ then
        local ok, err = pcall(barrier_, true)
        if not ok then fail(j, err); return false, j.error end
    end
    return true, nil
end

-- 已完成的纯Lua子表/省/关系/完整事务之后才调用；不在owner时零副作用。
---@param stage string
---@param force? boolean
function M.checkpoint(stage, force)
    if not M.isOwner() then return end
    local j = assert(job_)
    local now = os.clock()
    local elapsed = (now - j.unitStart) * 1000
    if elapsed > j.maxUnitMs then j.maxUnitMs, j.maxUnitStage = elapsed, stage end
    j.units, j.stage = j.units + 1, stage
    -- 不按细几何点数强制空等；只有整个开局共享预算或显式边界触发让出。
    local timeDue = FrameBudget.isActive() and FrameBudget.checkpoint(stage)
        or (not FrameBudget.isActive() and (now - j.sliceStart) * 1000 >= budgetMs_)
    if not j.synchronous and (force or timeDue) then
        coroutine.yield(stage)
    end
    j.unitStart = os.clock()
end

---@return boolean progressed
function M.pump()
    local j = job_
    if not j or j.status == "failed" or M.isOwner() then return false end
    local frame = frameNumber()
    if not j.synchronous and (frame <= j.startFrame or j.lastPumpFrame == frame) then return false end
    if not j.synchronous and FrameBudget.isActive() and not FrameBudget.canStart() then return false end
    j.lastPumpFrame, j.status = frame, "running"
    j.sliceStart, j.unitStart = os.clock(), os.clock()
    local ok, err = coroutine.resume(j.thread)
    local now = os.clock()
    local elapsed = (now - j.sliceStart) * 1000
    j.cpuMs, j.slices = j.cpuMs + elapsed, j.slices + 1
    j.maxSliceMs = math.max(j.maxSliceMs, elapsed)
    if coroutine.status(j.thread) == "dead" then
        local tail = (now - j.unitStart) * 1000
        if tail > j.maxUnitMs then j.maxUnitMs, j.maxUnitStage = tail, j.stage end
    end
    if not ok then
        fail(j, debug.traceback(j.thread, tostring(err)))
    elseif coroutine.status(j.thread) == "dead" then
        -- 解锁本身失败也不得报成功；重新请求保护并保持failed。
        local unlocked, unlockErr = true, nil
        if barrier_ then unlocked, unlockErr = pcall(barrier_, false) end
        if not unlocked then
            if barrier_ then pcall(barrier_, true) end
            fail(j, unlockErr)
            return true
        end
        j.status, j.wallMs = "finished", M.wallClock() - j.wallStart
        j.readyWall = M.wallClock()
        last_ = M.getStatus()
        print(string.format("[StartPreparation:v1] 完成 %s CPU=%.2fms 墙钟=%.2fms 切片%d 最长片=%.2fms 最长单元=%.2fms 标签=%s；不是GPU呈现",
            j.label, j.cpuMs, j.wallMs, j.slices, j.maxSliceMs, j.maxUnitMs, tostring(j.maxUnitStage)))
        job_ = nil
    end
    return true
end

---@return table
function M.getStatus()
    local j = job_
    if not j then return { status = "idle" } end
    return { label = j.label, status = j.status, cpuMs = j.cpuMs,
        wallMs = j.wallMs or (M.wallClock() - j.wallStart), wallStart = j.wallStart,
        readyWall = j.readyWall, slices = j.slices, units = j.units,
        maxSliceMs = j.maxSliceMs, maxUnitMs = j.maxUnitMs, maxUnitStage = j.maxUnitStage,
        stage = j.stage, error = j.error, synchronous = j.synchronous }
end
function M.getLastStatus()
    local out = {}
    for k, v in pairs(last_) do out[k] = v end
    return out
end

-- 只是CPU事件回调边界，不等于GPU提交、屏幕首帧或手机输入响应。
function M.noteFirstUpdate()
    if job_ or last_.status ~= "finished" or last_.firstUpdateMs then return end
    last_.firstUpdateMs = M.wallClock() - last_.wallStart
    print(string.format("[StartPreparation:v1] 首playing Update回调 点击后墙钟=%.2fms（非GPU呈现）", last_.firstUpdateMs))
end
function M.noteFirstRender()
    if job_ or last_.status ~= "finished" or last_.firstRenderMs then return end
    last_.firstRenderMs = M.wallClock() - last_.wallStart
    print(string.format("[StartPreparation:v1] 首就绪NanoVGRender回调 点击后墙钟=%.2fms（非GPU呈现）", last_.firstRenderMs))
end

-- 仅Stop/卸载：丢弃整局未完成运行时，不作为“取消后继续半世界”的通道。
function M.stop()
    local j = job_
    if j and coroutine.status(j.thread) ~= "running" then pcall(coroutine.close, j.thread) end
    if barrier_ and j then pcall(barrier_, false) end
    job_, barrier_, last_ = nil, nil, {}
end

return M
