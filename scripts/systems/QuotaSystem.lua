-- ============================================================================
-- QuotaSystem.lua — 上缴定额（2026-10-20，考课制 · 补做）
--
-- 干什么：给每省定一个「本期应缴定额」，考课时比对实缴，算「政」格。
--
-- 用户口径（交接文档 2.0）：
--   #14 定额 = 该省基准产出 × 系数；**皇帝性格定高低**（贪君定高）
--   定额**高于**实际产出时 → 县令要么搜刮（民心跌）、要么完不成（政绩差）
--
-- 设计：
--   * 定额 = 该省「基础金税」× `quotaRatio(皇帝性格)`（沿用 AssessmentSystem.quotaRatio）
--   * 每省记 `p.quotaTarget`（本期应缴）、`p.quotaPaid`（本期实缴）
--   * 实缴来源：① 该省上缴国库的钱（`Finance.transfer` 负数方向）② 玩家面板「上缴」
--   * 考课时：`quotaPaid < quotaTarget` → `p.quotaShort = true`（「政」格不过）
--   * 考课后清零，进入下一期
--
-- ⚠️ 本系统只记账，**不强制扣钱** —— 完不成定额的代价是「考课劣等」，不是自动罚款。
-- ============================================================================

local M = {}
local MonthWork = require("core.MonthWork")

-- ⚠️ 性能（2026-10-21）：这些模块**只取一次**。
--   原来 targetFor 里每省 require 三次（Time/Economy/Assessment），
--   refreshAll 跑 2457 省 → 7000+ 次 require → 实测该步骤 1221 ms。
--   ⚠️ AssessmentSystem 与本是**循环依赖**（它内部也用 QuotaSystem）
--   → 它延迟到首次用时再取（模块级 require 会死锁）。
local GameConfig_ = require("config.GameConfig")
local TimeSystem_ = require("core.TimeSystem")
local EconomySystem_ = require("systems.EconomySystem")
local AssessmentSystem_ = nil

local function assessment()
    if not AssessmentSystem_ then
        AssessmentSystem_ = require("systems.AssessmentSystem")
    end
    return AssessmentSystem_
end

local function cfg()
    return GameConfig_.Assessment or {}
end

local function num(v, d)
    if type(v) ~= "number" or v ~= v then return d end
    if v == math.huge or v == -math.huge then return d end
    return v
end

--- 幂等补齐
---@param gs table
function M.ensure(gs)
    for _, p in pairs(gs and gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland then
            if p.quotaPaid == nil then p.quotaPaid = 0 end
            if p.quotaTarget == nil then p.quotaTarget = 0 end
        end
    end
end

--- 本期定额 = 该省基础金税 × 皇帝性格系数
---@param gs table
---@param pid number
---@param ratioCache table|nil 按 ownerId 缓存皇帝系数（性能：避免每省重查国君）
---@return number
function M.targetFor(gs, pid, ratioCache)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not p or p.isOcean or p.isWasteland then return 0 end
    local season = TimeSystem_.getSeason and TimeSystem_.getSeason() or "春"
    local baseGold = EconomySystem_.getProvinceIncome(p, season, nil)
    -- ⚠️ 性能（2026-10-20）：quotaRatio 内部调 Context.actualGovernor（遍历所有国家所有人），
    --   逐省调用太慢 → 按 ownerId 缓存（同一国的国君系数一样）。
    local ratio
    if ratioCache then
        ratio = ratioCache[p.ownerId]
        if not ratio then
            ratio = assessment().quotaRatio(gs, p.ownerId)
            ratioCache[p.ownerId] = ratio
        end
    else
        ratio = assessment().quotaRatio(gs, p.ownerId)
    end
    return baseGold * ratio
end

--- 重算全部省的定额（换君主/换政策后调；幂等）
---@param gs table
---@return number 设定了几省
function M.refreshAll(gs)
    M.ensure(gs)
    local n = 0
    local ratioCache = {}
    local scanned = 0

    -- 🔴 2026-11-18：按国家降频（实测该步骤 5~9ms，逐省重算 2457 次）。
    --
    --   为什么可以跳过：`p.quotaTarget` 是**纯派生量**
    --     （= 该省基础金税 × 国君性格系数），不跨月累积、不参与任何结算的增量，
    --     跳过的月份沿用上月值即可 —— 定额本来就是个"本期应缴"的静态门槛，
    --     晚几个月跟着收入/换君更新不会出错。
    --
    --   相位错开复用 MonthPhase，避免所有国家同月一起重算。
    local every = 1
    do
        local okDT, DT = pcall(require, "core.DeviceTier")
        if okDT and DT and type(DT.interval) == "function" then
            local okN, v = pcall(DT.interval)
            if okN and type(v) == "number" and v >= 1 then every = math.floor(v) end
        end
        -- 离屏验证钩子（同 TechSystem）：测试环境一个月 30 秒，永不降频。
        local forced = os.getenv and tonumber(os.getenv("SHOT_QUOTA_INTERVAL"))
        if forced and forced >= 1 then every = math.floor(forced) end
    end
    local MonthPhase, nowMonth
    if every > 1 then
        MonthPhase = require("core.MonthPhase")
        local t = TimeSystem_.getState()
        nowMonth = t.year * 12 + t.month
    end
    local skipped = 0

    for _, p in pairs(gs.provinces or {}) do
        scanned = scanned + 1
        if not p.isOcean and not p.isWasteland and p.ownerId then
            -- 按"省主国"的相位决定本月是否重算该省
            if every <= 1 or MonthPhase.isDue(p.ownerId, "quota.refresh", every, nowMonth) then
                p.quotaTarget = M.targetFor(gs, p.id, ratioCache)
                n = n + 1
            else
                skipped = skipped + 1
            end
            MonthWork.checkpoint("quota.province")
        elseif scanned % 16 == 0 then
            -- 空省只做只读筛选，分组检查预算，避免每省触发单位上限空等。
            MonthWork.checkpoint("quota.scan")
        end
    end
    MonthWork.checkpoint("quota.complete")
    M._last = { refreshed = n, skipped = skipped, interval = every }
    return n
end

--- 记一笔实缴（供上缴/面板调用）
---@param gs table
---@param pid number
---@param amount number
---@return number 记入后的本期实缴
function M.pay(gs, pid, amount)
    M.ensure(gs)
    local p = gs.provinces and gs.provinces[pid]
    if not p then return 0 end
    p.quotaPaid = num(p.quotaPaid, 0) + math.max(0, num(amount, 0))
    return p.quotaPaid
end

--- 本期是否欠缴（考课「政」格用）
---@param gs table
---@param pid number
---@return boolean
function M.short(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not p then return false end
    if num(p.quotaTarget, 0) <= 0 then return false end   -- 无定额 → 视为完成
    return num(p.quotaPaid, 0) < num(p.quotaTarget, 0)
end

--- 考课结算：把欠缴写进 `p.quotaShort`，然后清零本期计数
---@param gs table
function M.settle(gs)
    M.ensure(gs)
    for _, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland then
            p.quotaShort = M.short(gs, p.id)
            p.quotaPaid = 0
        end
    end
end

--- 该省定额进度文案（UI 用）
---@param gs table
---@param pid number
---@return string
function M.progressText(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not p then return "" end
    return string.format("定额 %.1f / 已缴 %.1f", num(p.quotaTarget, 0), num(p.quotaPaid, 0))
end

return M
