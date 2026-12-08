-- 月结协作作业：只有显式安全点可让出；不是后台线程，不自动回滚半结算。
local M = {}
local FrameBudget = require("core.FrameBudget")
---@type table|nil
local job_ = nil
---@type fun(locked: boolean)|nil
local barrier_ = nil
local budgetMs_ = 6
-- AI候选/队列节点成为细单元后，32点会无谓拖长锁定；仍优先按6ms时间预算让出。
local maxUnits_ = 256
local last_ = {}

local function wallMs()
    -- 使用UI输入计时同源的单调运行时钟；EpochMs在当前运行器绑定不可调用。
    return time:GetElapsedTime() * 1000
end

function M.isBusy() return job_ ~= nil end
function M.isFailed() return job_ ~= nil and job_.status == "failed" end
function M.isOwner()
    return job_ ~= nil and (coroutine.running() == job_.thread or coroutine.running() == job_.clockThread)
end
-- 完整月结结束后，只授权原历法协程继续剩余监听，不向外部UI授予写权限。
function M.resumeClock(thread)
    if job_ then job_.clockThread = thread end
    local result = table.pack(coroutine.resume(thread))
    if job_ then job_.clockThread = nil end
    return table.unpack(result, 1, result.n)
end
function M.canMutate() return not job_ or M.isOwner() end
function M.clock()
    if job_ and coroutine.running() == job_.thread then
        return (job_.cpuMs / 1000) + (os.clock() - job_.sliceStart)
    end
    return os.clock()
end
function M.isPending() return job_ ~= nil and job_.status ~= "finished" end

---@param fn fun(locked: boolean)
function M.setBarrier(fn) barrier_ = fn end

-- 仅用于配置预算/专项控制；不修改玩法状态。
function M.configure(budgetMs, maxUnits)
    assert(not job_, "月结期间不能重配预算")
    assert(type(budgetMs) == "number" and budgetMs > 0 and type(maxUnits) == "number" and maxUnits >= 1)
    budgetMs_, maxUnits_ = budgetMs, math.floor(maxUnits)
end

---@param label string
---@param fn function
function M.start(label, fn)
    local locked = job_ ~= nil
    assert(not job_ or (job_.status == "finished" and M.isOwner()), "拒绝重入月结")
    job_ = { label = label, thread = coroutine.create(fn), status = "running", cpuMs = 0,
        wallStart = wallMs(), slices = 0, maxSliceMs = 0, maxUnitMs = 0, units = 0, stage = "开始",
        yieldsTime = 0, yieldsUnits = 0, yieldsForced = 0, gapMs = 0, maxGapMs = 0,
        sliceBuckets = { 0, 0, 0, 0, 0, 0 } }
    print("[MonthWork:v1] 开始 " .. label .. "；保护历法/输入/存档，预算" .. budgetMs_ .. "ms")
    if barrier_ and not locked then barrier_(true) end
end

---@param message string
function M.fail(message)
    if job_ then
        job_.status, job_.error = "failed", message
        print("[MonthWork] 失败，保持保护锁，禁止继续半结算：" .. message)
    end
end

-- 业务完成一个原子步骤后调用；未在作业内时零副作用，不改变同步接口。
---@param stage string
---@param force? boolean
---@return boolean yielded 是否实际让出过，用于恢复后丢弃短期查询缓存
function M.checkpoint(stage, force)
    if not job_ or coroutine.running() ~= job_.thread then return false end
    local j = assert(job_)
    local now = os.clock()
    local unitMs = (now - j.unitStart) * 1000
    if unitMs > j.maxUnitMs then j.maxUnitMs, j.maxUnitStage = unitMs, stage end
    j.units, j.sliceUnits, j.stage = j.units + 1, j.sliceUnits + 1, stage
    -- 2026-11-07：去掉每 16 单元一次的 wallMs() 采样。
    --   wallMs() 走 time:GetElapsedTime()（引擎调用），经济月结每月 750+ 次 checkpoint
    --   里约 47 次会触发它，单次在手机上远贵于 os.clock()。
    --   原来的用意是"CPU 时间短但墙上时间长（被抢占）时也要让出"，
    --   但上半句 (now - sliceStart) 已经用 os.clock() 覆盖了正常情况；
    --   真被抢占时 os.clock 不动，最多多跑一点，不会卡死。
    local timeDue = FrameBudget.isActive() and FrameBudget.checkpoint(stage)
        or (not FrameBudget.isActive() and (now - j.sliceStart) * 1000 >= budgetMs_)
    if force or j.sliceUnits >= maxUnits_ or timeDue then
        local reason = force and "yieldsForced" or (timeDue and "yieldsTime" or "yieldsUnits")
        j[reason] = j[reason] + 1
        coroutine.yield(stage)
        -- 恢复后重取起点，片间CPU不能计入连续业务单元。
        j.unitStart = os.clock()
        return true
    else
        -- 未让出时复用本次采样，避免每个细点调用两次时钟。
        j.unitStart = now
        return false
    end
end

function M.pump()
    local j = job_
    if not j or j.status ~= "running" then return end
    if M.isOwner() then return end
    if FrameBudget.isActive() then
        local frameId = FrameBudget.getFrameId()
        if j.lastBudgetFrame == frameId or not FrameBudget.canStart() then return end
        j.lastBudgetFrame = frameId
    end
    local wallStart = wallMs()
    if j.sliceWallEnd then
        local gap = math.max(0, wallStart - j.sliceWallEnd)
        j.gapMs, j.maxGapMs = j.gapMs + gap, math.max(j.maxGapMs, gap)
    end
    j.sliceStart, j.unitStart, j.sliceUnits = os.clock(), os.clock(), 0
    j.sliceWallStart = wallStart
    local ok, err = coroutine.resume(j.thread)
    local elapsed = (os.clock() - j.sliceStart) * 1000
    j.sliceWallEnd = wallMs()
    local bucket = elapsed <= 6 and 1 or elapsed <= 8 and 2 or elapsed <= 12 and 3
        or elapsed <= 20 and 4 or elapsed <= 50 and 5 or 6
    j.sliceBuckets[bucket] = j.sliceBuckets[bucket] + 1
    j.cpuMs, j.slices = j.cpuMs + elapsed, j.slices + 1
    j.maxSliceMs = math.max(j.maxSliceMs, elapsed)
    if j.stage:find("economy.", 1, true) == 1 or j.stage:find("经济:", 1, true) == 1
        or j.stage == "月结:经济" then
        j.maxEconomySliceMs = math.max(j.maxEconomySliceMs or 0, elapsed)
    end
    if j.stage:find("person.", 1, true) == 1 or j.stage == "月结:人物AI" then
        j.maxPersonSliceMs = math.max(j.maxPersonSliceMs or 0, elapsed)
    elseif j.stage:find("faction.", 1, true) == 1 or j.stage == "月结:AI决策" then
        j.maxFactionSliceMs = math.max(j.maxFactionSliceMs or 0, elapsed)
    end
    local tailMs = (os.clock() - j.unitStart) * 1000
    if coroutine.status(j.thread) == "dead" and tailMs > j.maxUnitMs then
        j.maxUnitMs, j.maxUnitStage = tailMs, "作业收尾"
    end
    if not ok then
        M.fail(debug.traceback(j.thread, tostring(err)))
    elseif j.status == "running" and coroutine.status(j.thread) == "dead" then
        j.status, j.wallMs = "finished", wallMs() - j.wallStart
        print(string.format("[MonthWork:v2] 完成 %s CPU=%.2fms 墙钟=%.0fms 切片%d 最长切片=%.2fms 最长单元=%.2fms[%s]；让出时间%d/单元%d/强制%d 片间隔累计%.0fms/最长%.0fms；非硬实时预算",
            j.label, j.cpuMs, j.wallMs, j.slices, j.maxSliceMs, j.maxUnitMs, tostring(j.maxUnitStage),
            j.yieldsTime, j.yieldsUnits, j.yieldsForced, j.gapMs, j.maxGapMs))
    end
end

---@return table
function M.getStatus()
    local j = job_
    if not j then return { status = "idle" } end
    return { status = j.status, label = j.label, cpuMs = j.cpuMs, wallMs = j.wallMs,
        slices = j.slices, maxSliceMs = j.maxSliceMs, maxUnitMs = j.maxUnitMs, units = j.units,
        stage = j.stage, maxUnitStage = j.maxUnitStage, maxEconomySliceMs = j.maxEconomySliceMs or 0,
        maxPersonSliceMs = j.maxPersonSliceMs or 0, maxFactionSliceMs = j.maxFactionSliceMs or 0,
        yieldsTime = j.yieldsTime, yieldsUnits = j.yieldsUnits, yieldsForced = j.yieldsForced,
        gapMs = j.gapMs, maxGapMs = j.maxGapMs, unlockWallMs = j.unlockWallMs,
        overCpu = j.cpuMs > 1200, overWall = (j.unlockWallMs or j.wallMs or 0) > 8000,
        sliceBuckets = { table.unpack(j.sliceBuckets) }, error = j.error }
end

-- 只有完整完成才能正常解锁；异常不提供“清锁继续”接口。
function M.getLastStatus()
    local out = {}
    for key, value in pairs(last_) do
        out[key] = type(value) == "table" and { table.unpack(value) } or value
    end
    return out
end

function M.release()
    local j = job_
    assert(j and j.status == "finished", "半结算不能解锁")
    if barrier_ then barrier_(false) end
    j.unlockWallMs = wallMs() - j.wallStart
    last_ = M.getStatus()
    job_ = nil
    print(string.format("[MonthBudget] %s 最终解锁=%.0fms CPU=%.2fms CPU门槛1200/墙钟8000=%s/%s；桶≤6/8/12/20/50/>50ms=%s",
        j.label, j.unlockWallMs, j.cpuMs, last_.overCpu and "超标" or "以内",
        last_.overWall and "超标" or "以内", table.concat(j.sliceBuckets, "/")))
end

-- 仅引擎Stop时丢弃整个运行时；不继续旧世界，不结束其财政batch或伪造完成。
function M.shutdown()
    job_ = nil
    barrier_ = nil
end

return M
