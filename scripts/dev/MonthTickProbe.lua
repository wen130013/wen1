-- 月度结算逐步骤计时探针（2026-10-21，临时诊断）
--
-- 目的：定位"待办出现前卡 2-3 秒"——月结要跑 13+ 个系统，得知道哪一步慢。
--
-- 做法：包装各系统在月结里调用的方法（wrapStep），累计各步骤耗时，
--   每月结算完打印一次排名。**不改任何逻辑**，只包一层计时。
--
-- 用法：main.lua 里 require 并 install()。验证完删掉。
--
-- ⚠️ 与 FrameSpikeProbe 的区别：那个量"整帧"，这个量"月结内部的哪一步"。

local M = {}

M.ENABLE = true

local steps_ = {}       -- label -> 累计 ms
local calls_ = {}       -- label -> 调用次数
local monthCount_ = 0

local function nowMs()
    local ok, v = pcall(function() return time:GetTimeSinceEpochMs() end)
    if ok and type(v) == "number" and v > 0 then return v end
    return os.clock() * 1000
end

--- 包装某表上的方法，累计耗时
---@param label string
---@param tbl table
---@param key string
local function wrapStep(label, tbl, key)
    local raw = tbl[key]
    if type(raw) ~= "function" then
        print("[MonthProbe] 跳过缺失步骤 " .. label)
        return
    end
    tbl[key] = function(...)
        calls_[label] = (calls_[label] or 0) + 1
        local t0 = nowMs()
        local a, b, c, d = raw(...)
        steps_[label] = (steps_[label] or 0) + (nowMs() - t0)
        return a, b, c, d
    end
end

--- 屏幕叠字已停用（用户不拍照）→ 数据只走 print
function M.install()
    if not M.ENABLE then return end

    -- 月结里的各步骤（对应 MonthlyTick.onNewMonth 的 require(...).xxx）
    local function W(mod, key, label)
        local ok, m = pcall(require, mod)
        if ok and type(m) == "table" then
            wrapStep(label or (mod .. "." .. key), m, key)
        else
            print("[MonthProbe] require 失败 " .. mod)
        end
    end

    W("systems.CharacterSystem", "processRegency", "1 摄政")
    W("systems.PersonSuccession", "process", "2 继承")
    W("core.PlayerContext", "sync", "3 玩家上下文")
    W("systems.CharacterSystem", "processMonthTraining", "4 人物历练")
    W("systems.CharacterSystem", "processMonthSchemes", "5 阴谋冷却")
    W("systems.BuildingSystem", "processMonth", "6 建筑")
    W("systems.MilitaryLedger", "buildIndex", "7 军账索引")
    W("systems.TaxDisposal", "settle", "8 税收处置")
    W("systems.QuotaSystem", "refreshAll", "9 定额重算")
    W("systems.CommanderySystem", "processMonth", "10 郡州分组")
    W("systems.EconomySystem", "processMonth", "11 经济")
    W("systems.PersonAI", "processMonth", "12 人物AI")
    W("systems.ProvinceOrderSystem", "processMonth", "13 治安民心")
    W("systems.DiplomacySystem", "processMonthlyDiplomacy", "14 外交")
    W("ai.AIManager", "processAI", "15 国家AI")
    W("systems.PolicySystem", "processMonthly", "16 变法副作用")
    W("systems.TechSystem", "monthlyTick", "17 科技")
    W("systems.WarSystem", "getWars", "18 取战争列表")
    W("systems.MilitarySystem", "launchOffensive", "19 前线推进")
    W("systems.CoreSystem", "processMonthly", "21 核心")
    W("systems.EventSystem", "processMonthly", "22 事件抽取")
    W("systems.LocalFinance", "reconcile", "23 财务reconcile")

    -- 包装月结本身，结算完打印排名
    --   ⚠️ 回调是闭包 `function(t) OnNewMonth(t) end`，调的是**全局 OnNewMonth**
    --   → 必须包装全局（MonthlyTick.onNewMonth 改了没用）
    local rawOnNewMonth = _G.OnNewMonth
    if type(rawOnNewMonth) ~= "function" then
        print("[MonthProbe] ⚠️ 找不到全局 OnNewMonth，探针未挂载")
        return
    end
    _G.OnNewMonth = function(t)
        monthCount_ = monthCount_ + 1
        local t0 = nowMs()
        local r = rawOnNewMonth(t)
        local total = nowMs() - t0

        -- 排名输出
        local names = {}
        for k in pairs(steps_) do names[#names + 1] = k end
        table.sort(names, function(a, b) return steps_[a] > steps_[b] end)
        print(string.format("[MonthProbe] ===== 第 %d 次月结：总计 %.0f ms =====", monthCount_, total))
        local sum = 0
        for _, k in ipairs(names) do sum = sum + steps_[k] end
        for i = 1, math.min(#names, 12) do
            local k = names[i]
            print(string.format("[MonthProbe]   %-18s %8.1f ms  x%d", k, steps_[k], calls_[k] or 0))
        end
        print(string.format("[MonthProbe]   已归因子步骤合计 %.0f ms（占 %.0f%%），未归因 %.0f ms",
            sum, sum / math.max(total, 1e-9) * 100, total - sum))

        -- 屏幕显示已停用（用户不拍照）→ 数据只走 print，日志记录器会捕获
        steps_, calls_ = {}, {}
        return r
    end

    print("[MonthProbe] 月结逐步骤探针已挂载（数据走 print）")
end

return M
