---@class TimeSystem
---@field year integer
---@field month integer
---@field day integer
---@field hour integer
---@field speedIndex integer
---@field paused boolean
local TimeSystem = {}
local MonthWork = require("core.MonthWork")
local StartPreparation = require("core.StartPreparation")
local FrameBudget = require("core.FrameBudget")
---@type thread|nil
local pendingUpdate_ = nil
---@type table|nil
local pendingBatch_ = nil
---@type fun():boolean
local backpressure_ = function() return false end
---@type fun(hours:number, realSeconds:number)|nil
local hourAdvance_ = nil
local observedMaxRate_ = 480
local lastMaxFrame_ = -1
---@type string|nil
local failure_ = nil

local function waitForMonth()
    if MonthWork.isPending() then coroutine.yield() end
end

-- 速度档位数据源：config.GameConfig.Time.SPEEDS（2026-09-01 统一单一数据源，
-- 避免此处硬编码副本与 GameConfig 不同步导致"改了配置速度不变"）
local GameConfig = require("config.GameConfig")
local SPEEDS = GameConfig.Time and GameConfig.Time.SPEEDS or {
    { name = "1速", hoursPerSec = 24 },
}
--- 最高档索引（自适应档）——按数组长度算，不硬编码数字，
--- 否则改档位数（如 2026-12-06 由 7 档改 5 档）会让最高档判定失效。
local MAX_SPEED_INDEX = #SPEEDS

-- ---------------------------------------------------------------------------
-- Internal state
-- ---------------------------------------------------------------------------

local state = {
    year  = -770,
    month = 1,
    day   = 1,
    hour  = 6,

    speedIndex = 3,
    paused     = false,

    -- fractional hour accumulator (sub-hour precision between frames)
    accumulator = 0.0,
}

-- Callback registry --
-- Each key maps to an array of listener functions.
-- Listeners receive (timeState) as the sole argument.
---@type table<string, (fun(timeState: table))[]>
local listeners = {
    hour  = {},
    day   = {},
    month = {},
    year  = {},
}

-- 具名监听在读档时只替换自己的回调，保留插入顺序和其他模块的普通监听。
---@type table<string, { key: string, fn: fun(timeState: table) }[]>
local namedListeners = { hour = {}, day = {}, month = {}, year = {} }

-- Config reference (data source: GameConfig.Time.SPEEDS, see top of file)
local HOURS_PER_DAY   = 24
local DAYS_PER_MONTH  = 30
local MONTHS_PER_YEAR = 12

-- ---------------------------------------------------------------------------
-- Reign-era data (simple lookup for formatDate)
-- ---------------------------------------------------------------------------

-- Zhou Ping Wang: -770  ..  -720  (51 years on the throne)
local PING_WANG_START = -770
local PING_WANG_END   = -720

-- Season names indexed 1..4
local SEASON_NAMES = { "春", "夏", "秋", "冬" }

-- Chinese month names
local MONTH_NAMES = {
    "一月", "二月", "三月",
    "四月", "五月", "六月",
    "七月", "八月", "九月",
    "十月", "十一月", "十二月",
}

-- ---------------------------------------------------------------------------
-- Helpers (private)
-- ---------------------------------------------------------------------------

--- Build a read-only snapshot of the current time state for listeners.
---@return table
local function snapshot()
    return {
        year  = state.year,
        month = state.month,
        day   = state.day,
        hour  = state.hour,
    }
end

--- Fire all listeners registered under *event*.
---@param event string  "hour"|"day"|"month"|"year"
local function fire(event)
    local snap = snapshot()
    local cbs = listeners[event] or {}
    for i = 1, #cbs do
        cbs[i](snap)
        waitForMonth()
    end
    for _, entry in ipairs(namedListeners[event] or {}) do
        entry.fn(snap)
        waitForMonth()
    end
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

--- Initialise (or re-initialise) the time system.
--- Accepts an optional config table that mirrors GameConfig.Time.
---@param cfg? table
function TimeSystem.init(cfg)
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    pendingUpdate_, pendingBatch_, failure_ = nil, nil, nil
    observedMaxRate_, lastMaxFrame_ = 480, -1
    cfg = cfg or {}

    state.year  = cfg.START_YEAR  or -770
    state.month = cfg.START_MONTH or 1
    state.day   = cfg.START_DAY   or 1
    state.hour  = cfg.START_HOUR  or 6

    state.speedIndex = cfg.DEFAULT_SPEED or 3
    state.paused     = false
    state.accumulator = 0.0

    -- Reset listeners
    listeners.hour  = {}
    listeners.day   = {}
    listeners.month = {}
    listeners.year  = {}
    namedListeners = { hour = {}, day = {}, month = {}, year = {} }
end

-- 一小时的监听顺序保持year→month→day→hour；不能在半个监听列表中丢续点。
local function advanceHour()
    state.hour = state.hour + 1
    local newDay = false
    if state.hour >= HOURS_PER_DAY then
        state.hour, state.day = 0, state.day + 1
        newDay = true
        if state.day > DAYS_PER_MONTH then
            state.day, state.month = 1, state.month + 1
            if state.month > MONTHS_PER_YEAR then
                state.month, state.year = 1, state.year + 1
                fire("year")
            end
            fire("month")
        end
        fire("day")
    end
    fire("hour")
    return newDay
end

local function advance(batch)
    if batch.fastest then
        -- 不以现实dt乘固定速率，也不留下“欠了N小时”的无限追赶量。
        -- 没有真实帧预算的同步调用仍有确定的单次安全上限，不自建deadline。
        local cap = FrameBudget.isActive() and FrameBudget.maxHours() or 1
        while batch.ticks < cap do
            if state.paused or state.speedIndex ~= 7 or backpressure_() or not FrameBudget.canStart() then break end
            -- 低档上帧fractional军时已经提交；切最高时只补到下一整点，不重复它。
            local hours = 1 - state.accumulator
            state.accumulator = 0
            local crossedDay = advanceHour()
            batch.hours, batch.ticks = batch.hours + hours, batch.ticks + 1
            if hourAdvance_ then
                hourAdvance_(hours, batch.realGiven and 0 or batch.dt)
                batch.realGiven, batch.militaryHours = true, batch.hours
            end
            -- 月锁完成仍只能由FrameLoop原合同解锁；禁止锁内等待日AI而死锁。
            if MonthWork.isBusy() then break end
            if FrameBudget.checkpoint(crossedDay and "clock.day" or "clock.hour") then break end
        end
        return
    end

    local speed = SPEEDS[batch.speedIndex]
    local initialFraction = state.accumulator
    local requested = batch.dt * speed.hoursPerSec
    local consumed = 0
    state.accumulator = state.accumulator + requested
    while state.accumulator >= 1.0 do
        state.accumulator = state.accumulator - 1.0
        local crossedDay = advanceHour()
        consumed = consumed + 1
        -- 正常低档仍整dt军事一次；只有必须跨现实帧等日队列时，先把日界军事提交齐。
        -- 上帧已平滑交过initialFraction，不能把它再当当前dt军时重复提交。
        if crossedDay and not MonthWork.isBusy() and backpressure_() then
            local committed = math.min(requested, math.max(0, consumed - initialFraction))
            local delta = committed - batch.militaryHours
            local real = speed.hoursPerSec > 0 and delta / speed.hoursPerSec or 0
            if delta > 0 and hourAdvance_ then
                hourAdvance_(delta, real)
                batch.militaryHours, batch.militaryReal = committed, batch.militaryReal + real
            end
            while not MonthWork.isBusy() and backpressure_() do coroutine.yield("day.backpressure") end
        end
    end
    batch.hours, batch.realSeconds = requested - batch.militaryHours, batch.dt - batch.militaryReal
end

--- 在无月锁的日界等待到期工作；不改变1-6档目标或丢弃其原dt剩余量。
---@param fn fun():boolean
function TimeSystem.setBackpressure(fn) backpressure_ = fn end
---@param fn? fun(hours:number, realSeconds:number)
function TimeSystem.setHourAdvance(fn) hourAdvance_ = fn end

-- 第一个返回值保持兼容；后续返回本次实际可提交的军事小时、现实秒。
-- fastest hook已同步提交的小时不会再次作为返回值发给FrameLoop。
---@param dt number
---@return boolean complete
---@return number gameHours
---@return number realSeconds
function TimeSystem.update(dt)
    if failure_ or not StartPreparation.canMutate() or MonthWork.isPending() then return false, 0, 0 end
    if not pendingUpdate_ then
        -- 零dt只用于恢复既有监听续点；空泵不能凭空推进最高档一小时。
        if dt <= 0 or state.paused or backpressure_() then return true, 0, 0 end
        local speed = SPEEDS[state.speedIndex]
        if not speed then return true, 0, 0 end
        if state.speedIndex == MAX_SPEED_INDEX and FrameBudget.isActive() then
            local id = FrameBudget.getFrameId()
            if id == lastMaxFrame_ then return true, 0, 0 end
            lastMaxFrame_ = id
        end
        pendingBatch_ = { dt = math.max(0, dt), speedIndex = state.speedIndex,
            fastest = state.speedIndex == MAX_SPEED_INDEX, hours = 0, ticks = 0, militaryHours = 0, militaryReal = 0, realSeconds = 0, realGiven = false }
        local batch = pendingBatch_
        pendingUpdate_ = coroutine.create(function() advance(batch) end)
    elseif state.paused and not MonthWork.isBusy() then
        return false, 0, 0
    end
    local thread, batch = pendingUpdate_, assert(pendingBatch_)
    local ok, err = MonthWork.resumeClock(thread)
    if not ok then
        -- 监听/军事hook可能已写日期或事务，不能清续点后继续并允许保存半状态。
        -- 保留死亡协程作故障标记，不重试；只整局init/restore才能丢弃旧运行时。
        failure_ = debug.traceback(thread, tostring(err))
        if MonthWork.isBusy() then MonthWork.fail(failure_) end
        error(failure_)
    end
    if coroutine.status(thread) ~= "dead" then return false, 0, 0 end
    pendingUpdate_, pendingBatch_ = nil, nil
    if batch.fastest then
        if batch.dt > 0 then observedMaxRate_ = batch.hours / batch.dt end
        return true, batch.hours - batch.militaryHours, batch.realGiven and 0 or (batch.hours > 0 and batch.dt or 0)
    end
    return true, batch.hours, batch.realSeconds
end

function TimeSystem.hasContinuation() return pendingUpdate_ ~= nil end
function TimeSystem.isFailed() return failure_ ~= nil end

-- ---------------------------------------------------------------------------
-- Callback registration
-- ---------------------------------------------------------------------------

--- Register a listener for a time event.
---@param event string  "hour"|"day"|"month"|"year"
---@param fn    fun(timeState: table)
function TimeSystem.on(event, fn)
    if not listeners[event] then
        listeners[event] = {}
    end
    table.insert(listeners[event], fn)
end

--- 注册或替换具名拥有者的回调，读档不清除无关模块的监听。
---@param event string "hour"|"day"|"month"|"year"
---@param key string
---@param fn fun(timeState: table)
function TimeSystem.onNamed(event, key, fn)
    local entries = namedListeners[event]
    if not entries then
        entries = {}
        namedListeners[event] = entries
    end
    for _, entry in ipairs(entries) do
        if entry.key == key then
            entry.fn = fn
            return
        end
    end
    entries[#entries + 1] = { key = key, fn = fn }
end

--- Remove a previously registered listener.
---@param event string
---@param fn    fun(timeState: table)
function TimeSystem.off(event, fn)
    local cbs = listeners[event]
    if not cbs then return end
    for i = #cbs, 1, -1 do
        if cbs[i] == fn then
            table.remove(cbs, i)
            return
        end
    end
end

-- ---------------------------------------------------------------------------
-- Speed control
-- ---------------------------------------------------------------------------

--- Increase game speed by one level (clamped).
function TimeSystem.increaseSpeed()
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    if state.speedIndex < #SPEEDS then
        state.speedIndex = state.speedIndex + 1
    end
end

--- Decrease game speed by one level (clamped).
function TimeSystem.decreaseSpeed()
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    if state.speedIndex > 1 then
        state.speedIndex = state.speedIndex - 1
    end
end

--- Set speed to a specific index (1 .. 5).
---@param index integer
function TimeSystem.setSpeed(index)
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    if index >= 1 and index <= #SPEEDS then
        state.speedIndex = index
    end
end

--- Toggle between paused and running.
function TimeSystem.togglePause()
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    state.paused = not state.paused
end

--- Pause the clock explicitly.
function TimeSystem.pause()
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    state.paused = true
end

--- Resume the clock explicitly.
function TimeSystem.resume()
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    state.paused = false
end

-- ---------------------------------------------------------------------------
-- Queries
-- ---------------------------------------------------------------------------

---@return boolean
function TimeSystem.isPaused()
    return state.paused
end

---@return integer index, string name, number hoursPerSec
function TimeSystem.getSpeed()
    local s = SPEEDS[state.speedIndex]
    return state.speedIndex, s.name, state.speedIndex == MAX_SPEED_INDEX and observedMaxRate_ or s.hoursPerSec
end

---@return integer year, integer month, integer day, integer hour
function TimeSystem.getTime()
    return state.year, state.month, state.day, state.hour
end

--- Return the current season name.
---@return string  "春"|"夏"|"秋"|"冬"
function TimeSystem.getSeason()
    -- spring 1-3, summer 4-6, autumn 7-9, winter 10-12
    local idx = math.ceil(state.month / 3)
    return SEASON_NAMES[idx] or "春"
end

-- ---------------------------------------------------------------------------
-- Save / Restore（存档支持）
-- ---------------------------------------------------------------------------

--- 返回当前时间状态（可序列化）
---@return table {year, month, day, hour, speedIndex, paused}
function TimeSystem.getState()
    return {
        year       = state.year,
        month      = state.month,
        day        = state.day,
        hour       = state.hour,
        speedIndex = state.speedIndex,
        paused     = state.paused,
    }
end

--- 从存档恢复时间状态（不清除监听器）
---@param t table {year, month, day, hour, speedIndex, paused}
function TimeSystem.restore(t)
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    pendingUpdate_, pendingBatch_, failure_ = nil, nil, nil
    observedMaxRate_, lastMaxFrame_ = 480, -1
    if not t then return end
    state.year       = t.year  or -770
    state.month      = t.month or 1
    state.day        = t.day   or 1
    state.hour       = t.hour  or 6
    state.speedIndex = t.speedIndex or 3
    state.paused     = t.paused ~= nil and t.paused or false
    state.accumulator = 0.0
end

--- 返回精简数字纪年格式（顶栏/结算用，2026-09-01 定稿）：
---   "前770年 春 1月 15日"
--- 季节用汉字（放在月份头边）、公元前用"前"字、月日阿拉伯数字。
---@return string
function TimeSystem.getShortDate()
    local yearStr = state.year < 0
        and ("前" .. tostring(-state.year) .. "年")
        or (tostring(state.year) .. "年")
    return string.format("%s %s %d月 %d日", yearStr, TimeSystem.getSeason(), state.month, state.day)
end

--- Return a human-readable date string in classical Chinese style.
---
--- Examples:
---   "周平王元年 春一月"
---   "周平王二十年 秋七月"
---   "公元前500年 夏四月"
---@return string
function TimeSystem.formatDate()
    local season    = TimeSystem.getSeason()
    local monthName = MONTH_NAMES[state.month]

    -- Reign era string
    local eraStr
    if state.year >= PING_WANG_START and state.year <= PING_WANG_END then
        local reignYear = state.year - PING_WANG_START + 1
        if reignYear == 1 then
            eraStr = "周平王元年"
        else
            eraStr = "周平王" .. tostring(reignYear) .. "年"
        end
    else
        -- Generic "公元前X年" for years outside the Ping Wang era
        if state.year < 0 then
            eraStr = "公元前" .. tostring(-state.year) .. "年"
        else
            eraStr = "公元" .. tostring(state.year) .. "年"
        end
    end

    return eraStr .. " " .. season .. monthName
end

return TimeSystem
