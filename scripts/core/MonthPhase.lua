-- ============================================================================
-- MonthPhase.lua — 按月任务的相位错开（2026-11-11）
--
-- 问题：多个实体（势力/省份/人物）按"每 N 个月结算一次"降频时，
--   若都用 `now - lastRun >= N` 判定，它们会同时开始、同时到期，
--   于是每 N 个月出现一次"全体挤在同一个月"的尖峰。
--   实测日志：间隔已调到 9 月，仍是"本月补算 24 国，经济段 796.4ms"。
--   —— 平均值降了，峰值一点没降。
--
-- 解法：相位错开（phase staggering / deterministic work distribution）。
--   给每个实体一个固定相位槽 slot(id) ∈ [0, period)，
--   只在 `now % period == slot(id)` 时执行。
--   每个实体仍是每 period 个月执行一次，但均匀摊到 period 个月里。
--
--   周期 9、24 个实体：
--     错开前：8 个月没事，第 9 个月 24 国一起算
--     错开后：每个月约 3 国在算
--
-- 为什么用确定性哈希而不是轮转游标：
--   · 无状态、可复现，读档/重放不丢相位
--   · 实体增删不会让其他实体的相位漂移
--   · 与 SimulationLOD 的既有实现完全同源（本模块即从那里抽出）
-- ============================================================================

local M = {}

--- 相位槽：实体 id 在周期 period 内应该落在哪个月（0..period-1）。
--- 先散列通道名再加 id：周期含 31 因子时也不会抹掉 id，连续 id 仍均匀错峰。
---@param id number|string 实体 id（数字优先；非数字按字符串散列）
---@param channel string 通道名（同实体不同用途可用不同通道错开）
---@param period number 周期（月），必须 >= 1
---@return number slot
function M.slot(id, channel, period)
    period = math.floor(tonumber(period) or 1)
    if period <= 1 then return 0 end
    local value = 0
    local ch = tostring(channel or "")
    for i = 1, #ch do value = (value * 31 + string.byte(ch, i)) % period end
    local n
    if type(id) == "number" then
        n = math.floor(id)
    else
        local s = tostring(id or "")
        local h = 0
        for i = 1, #s do h = (h * 31 + string.byte(s, i)) % period end
        n = h
    end
    return (value + n % period) % period
end

--- 本月是否轮到该实体执行。
---@param id number|string
---@param channel string
---@param period number
---@param now number 当前月份序号（TimeSystem 的 year*12+month）
---@return boolean
function M.isDue(id, channel, period, now)
    period = math.floor(tonumber(period) or 1)
    if period <= 1 then return true end
    now = math.floor(tonumber(now) or 0)
    return now % period == M.slot(id, channel, period)
end

return M
