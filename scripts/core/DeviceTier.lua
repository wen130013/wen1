-- ============================================================================
-- DeviceTier.lua — 设备性能实测与模拟周期自适应（2026-11-11 重写：连续调整）
--
-- ⚠️ 用户要求："不设任何固定档次/阈值，完全按手机性能连续调整。"
--   「我不接受固定卡几秒。性能差的手机月结长，玩家会卡死。」
--
-- 旧实现的三个问题：
--   ① 4 个固定档位（间隔 1/6/9/12 月）—— 实测值落在档位中间时会跳变，
--      比最高档还慢的手机也没有更长的间隔可用。
--   ② 常量 FAST_MS/MID_MS/SLOW_MS 是人为设定的门槛，与玩家实际感受无关。
--   ③ 需要 3 个样本才判档 → 开局前两次月结永远不降频，而它们恰恰最慢。
--
-- 新实现：**基准来自游戏自己的速度设置**，不引入任何人为毫秒常量。
--
--   游戏速度档（GameConfig.Time.SPEEDS）已经规定了一个游戏月占多少真实时间：
--     1/4速 = 6 小时/秒   → 一个月(720 游戏小时) = 120 秒真实时间
--     1速   = 24 小时/秒  → 一个月                = 30 秒
--     最快  = 480 小时/秒 → 一个月                = 1.5 秒
--
--   令 B = 该速度下一个月应有的真实毫秒数，T = 实测月结 CPU 毫秒数。
--   T > B 意味着这台手机连"把这个月算完"都跟不上游戏自己的节奏 → 必须摊销。
--
--   间隔用比例反馈连续求解（不是查表）：
--     N ← N × (T / B)   ，再向上取整
--   快机 T ≪ B → N 收敛到 1（不降频）；慢机 T > B → N 自动变大。
--   没有任何上限档位，也没有任何毫秒阈值。
--
--   为什么不会无限变大：每次加大间隔后对比 T 是否真的下降。
--   若加大间隔不再带来任何下降，说明瓶颈落在不可摊销的核心工作上，
--   此时退回原间隔并锁定，等 T 回落（换低速度/换设备）再解冻。
--   —— 上限由"测量是否还有收益"决定，不是拍出来的数字。
--
--   核心通道（战争/继承/任务兑现）恒为每月：延迟会改变游戏结果。
--
-- 🔴 时序约定：compute() 是**纯查询**，可在任意处高频调用；
--    决策只在 record() 里做一次 —— 每月月结结束时采一次样、调一次档。
--    （之前的实现在 compute 里改状态，而它被付循环按国家调用上千次/月。）
-- ============================================================================

local M = {}

local WINDOW = 5          -- 取最近 N 次实测的中位数，滤掉偶发抖动

-- 是否真的用间隔改变模拟周期（false 时只观测不生效）。
local APPLY = false
do
    local okCfg, cfg = pcall(require, "config.GameConfig")
    if okCfg and type(cfg) == "table" and type(cfg.AdaptiveSimulation) == "table" then
        APPLY = cfg.AdaptiveSimulation.ENABLED == true
    end
end

---@class DeviceTierState
---@field samples number[]      最近若干次月结实测 CPU（毫秒）
---@field total integer         累计采样次数（单调递增，不受滑动窗口影响）
---@field interval integer      当前生效的间隔（月）
---@field lastCpu number|nil    上次月结实测 CPU
---@field probe table|nil       { fromN, tBefore, atTotal, need, target }
---@field saturated boolean     加大间隔已无收益，暂停继续加大

---@type DeviceTierState
local st = { samples = {}, total = 0, interval = 1, lastCpu = nil, probe = nil, saturated = false }

--- 重置（新开局/读档时调用）。
function M.reset()
    st = { samples = {}, total = 0, interval = 1, lastCpu = nil, probe = nil, saturated = false }
end

--- 一个游戏月包含多少小时（TimeSystem.DAYS_PER_MONTH(30) × 24 小时）。
local MONTH_HOURS = 720

--- 当前速度下，一个游戏月应占多少毫秒真实时间。
--- 直接读 TimeSystem.getSpeed()，没有任何人为常量。
--- （getSpeed 已处理「最快」档的自适应速率，返回的是实测 hoursPerSec。）
---@return number|nil ms
local function monthRealMs()
    local okTime, TimeSystem = pcall(require, "core.TimeSystem")
    if not okTime or not TimeSystem or type(TimeSystem.getSpeed) ~= "function" then return nil end
    local okS, _, _, hps = pcall(TimeSystem.getSpeed)
    if not okS or type(hps) ~= "number" or hps <= 0 then return nil end
    return MONTH_HOURS / hps * 1000.0
end

--- 采样窗口的**平均值**（不是中位数）。
--- 摊销后大部分月份很轻、少数月份跑一次大结算，中位数会只看到轻的那侧，
--- 从而误判"已经很流畅"并把间隔收回去；平均值才是真实每月开销。
---@return number|nil
local function average()
    if #st.samples == 0 then return nil end
    local sum = 0.0
    for _, v in ipairs(st.samples) do sum = sum + v end
    return sum / #st.samples
end

--- 记录一次月结实测结果，并据此调整下个月的间隔。
--- 这是唯一会改变间隔的地方 —— 每月一次。
---@param cpuMs number 本次月结的 CPU 耗时（不含让出等待）
function M.record(cpuMs)
    if type(cpuMs) ~= "number" or cpuMs <= 0 or cpuMs ~= cpuMs then return end
    st.lastCpu = cpuMs
    st.samples[#st.samples + 1] = cpuMs
    st.total = st.total + 1
    -- 窗口至少覆盖一个完整摊销周期，否则平均只在"轻月份"里取样 → 系统性偏低；
    -- 或只在"重月份"里取到一次 → 抖动。cap = 当前间隔（>= 5）。
    local cap = math.max(WINDOW, st.interval)
    while #st.samples > cap do table.remove(st.samples, 1) end
    M.compute()
end

--- 连续推算间隔，并把结果落到 st.interval（决策）。
--- 纯查询请用 M.interval() / M.intervals()，它们不会改状态。
---@return integer interval
---@return number|nil cpuMs
---@return number|nil monthMs
function M.compute()
    local T = average()
    local B = monthRealMs()
    if not APPLY then
        st.interval = 1
        return 1, T, B
    end
    if not T or not B or B <= 0 then return st.interval, T, B end

    -- ① 先结算上一次"加间隔"的样本对照。
    --    必须等新采样完整覆盖一个周期再判：刚加大间隔时窗口里全是旧样本，
    --    平均值还停在旧水平，此时判"没变快"会误锁。
    if st.probe then
        local probe = st.probe
        -- 用单调递增的累计计数判断"之后又采了几个样本"。
        -- ⚠️ 不能用 #st.samples：它是滑动窗口长度，达到容量后不再增长，
        --    会导致这里永远不满足、决策永久卡死（2026-11-11 实测到的 bug）。
        if st.total - probe.atTotal < probe.need then
            return st.interval, T, B
        end
        st.probe = nil

        -- 两点拟合：总耗时 ≈ core + extra / N
        --   core  = 与间隔无关的固定开销（核心通道，每月必跑）
        --   extra = 可摊销部分的单月开销
        -- 解出 core 后就能直接判断"是否还有解"，不必靠试错碰运气。
        local f0, n0 = probe.tBefore, probe.fromN
        local f1, n1 = T, st.interval
        local denom = (1 / n0) - (1 / n1)
        local core, extra
        if math.abs(denom) > 1e-9 then
            extra = (f0 - f1) / denom
            core = f0 - extra / n0
        end

        if extra and core and extra > 0 and core < B then
            -- 有解：直接算出把总耗时压到预算下所需的间隔。
            local target = math.floor(extra / (B - core) + 1.0)
            if target > 1e6 then target = 1000000 end
            -- 只有目标确实是"更长的间隔"才继续调整；变短交给下面的回收逻辑。
            if target > st.interval then
                st.saturated = false
                st.probe = { fromN = st.interval, tBefore = T, atTotal = st.total,
                    need = math.min(64, math.max(WINDOW, target)), target = target }
                st.interval = target
                print(string.format(
                    "[DeviceTier] 拟合 core=%.0fms extra=%.0fms/月 → 间隔 %d 月", core, extra, target))
            else
                st.saturated = false
            end
            return st.interval, T, B
        end

        -- 无解（core ≥ B）或拟合结果不合理：停在上一次的间隔，不再加。
        st.interval = probe.fromN
        st.saturated = true
        print(string.format(
            "[DeviceTier] 加大间隔无收益（%.0fms → %.0fms，固定开销已占满预算 %.0fms），停在 %d 月",
            f0, f1, B, st.interval))
        return st.interval, T, B
    end

    local before = st.interval
    if T > B then
        if not st.saturated then
            -- 首次超预算还没有两点数据可拟合：按比例加大（至少前进 1 个月）取得第二个观测点。
            local cand = math.ceil(st.interval * (T / B))
            if not (cand > st.interval) then cand = st.interval + 1 end
            if cand ~= cand or cand == math.huge then cand = st.interval + 1 end
            st.probe = { fromN = st.interval, tBefore = T, atTotal = st.total,
                need = math.min(64, math.max(WINDOW, cand)) }
            st.interval = cand
        end
    else
        -- 未超预算：按比例收回间隔，至少退 1 个月，最低 1。
        if st.interval > 1 then
            local cand = math.floor(st.interval * (T / B))
            if cand >= st.interval then cand = st.interval - 1 end
            if not (cand >= 1) then cand = 1 end
            st.interval = cand
        end
        st.saturated = false
    end

    if st.interval ~= before then
        print(string.format("[DeviceTier] 月结 %.0fms / 该速度月份时长 %.0fms → 间隔 %d 月",
            T, B, st.interval))
    end
    return st.interval, T, B
end

--- 当前生效的间隔（月）。纯查询，不触发决策。
---@return integer
function M.interval()
    if not APPLY then return 1 end
    return st.interval
end

--- 当前推荐的可选通道周期表（直接喂给 SimulationLOD.new）。
---   core 恒为 1：战争/继承/任务兑现这类必须每月发生，延迟会改变游戏结果。
---   related / remote 都用同一个连续推算的 N —— 不人为区分档位。
---   N=1 表示全部按月，弱机 N 自动变大。
---@return table { core, related, remote }
function M.intervals()
    local n = M.interval()
    return { core = 1, related = n, remote = n }
end

--- 诊断信息（只读）。
---@return table
function M.getStatus()
    return { interval = st.interval, cpuMs = average(), monthMs = monthRealMs(),
        samples = #st.samples, lastCpu = st.lastCpu, saturated = st.saturated }
end

M.MONTH_HOURS = MONTH_HOURS

return M
