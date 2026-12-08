-- ============================================================================
-- ScrollWallet.lua — 卷轴账户（2026-10-27）
--
-- 卷轴 = 看激励视频广告得到的跨局货币，用于解锁模组。
--   1 个广告 = 1 卷轴（见用户设定文档《广告系统与经济系统》）
--   免费解锁按天数计算，具体换算在模组商店层做，本模块只管"有多少卷轴"。
--
-- ⚠️ 为什么不用游戏内的钱（personal.gold）：
--   模组面板在**主菜单**，此时没有 GameState、没有人物。
--   卷轴必须是**跨局持久**的账户 → 存 clientCloud。
--
-- ⚠️ 已知边界（如实记录，不掩饰）：
--   clientCloud 的数据以客户端为准，**防不了篡改**。
--   玩家清数据/换账号 → 卷轴清零。这是设计接受的代价（用户 2026-10-27 确认）。
--   真正的广告频次上限应依赖平台侧；我们没有找到平台侧的每日上限参数。
--
-- 存储布局（key 加前缀避免与其他云变量冲突）：
--   "cq_scroll_total"   整数，累计卷轴余额
--   "cq_ad_daily_date"  字符串，"YYYY-MM-DD"，用于跨天清零计数
--   "cq_ad_daily_count" 整数，当日已看广告次数
-- ============================================================================

local M = {}

local KEY_TOTAL = "cq_scroll_total"
local KEY_DATE = "cq_ad_daily_date"
local KEY_COUNT = "cq_ad_daily_count"

-- 每日广告上限（用户设定文档 2.1：预设 20 次/天，待官方工单最终确认）
M.DAILY_AD_LIMIT = 20

---@type number 内存缓存，UI 直接读它（避免每帧异步请求）
local total_ = 0
---@type number 当日已看次数
local dailyCount_ = 0
---@type string 当日日期标记
local dailyDate_ = ""
---@type boolean 是否已完成首次加载
local loaded_ = false
---@type fun()[] 数据变化时的通知回调
local listeners_ = {}

--- 本地日期串 YYYY-MM-DD（用游戏时间的替代：本地系统时间）
---   为什么用系统时间而不是 GameState.TimeSystem：主菜单里没有 GameState。
---@return string
local function todayKey()
    ---@type any
    local t = os.date("*t")
    if not t then return "" end
    return string.format("%04d-%02d-%02d", t.year, t.month, t.day)
end

--- 注册变化回调（UI 用它刷新显示）
---@param fn fun()
function M.onChange(fn)
    if type(fn) == "function" then listeners_[#listeners_ + 1] = fn end
end

local function notify()
    for i = 1, #listeners_ do
        pcall(listeners_[i])
    end
end

--- 当前余额（同步读缓存）
---@return number
function M.total()
    return total_
end

--- 今日已看次数
---@return number
function M.dailyCount()
    -- 跨天时先本地归零（服务端数据在 fetch 时也会校正）
    if dailyDate_ ~= "" and dailyDate_ ~= todayKey() then
        dailyCount_ = 0
        dailyDate_ = todayKey()
    end
    return dailyCount_
end

--- 今日还能看几次
---@return number
function M.dailyRemaining()
    local left = M.DAILY_AD_LIMIT - M.dailyCount()
    return left > 0 and left or 0
end

--- 是否已加载过云端数据
---@return boolean
function M.isLoaded()
    return loaded_
end

--- 从云端拉取（登录/打开模组面板时调）
---   失败不阻塞：保持上次缓存（或 0），并在打印里说明。
function M.fetch()
    if not clientCloud then
        print("[Scroll] clientCloud 不可用 → 卷轴用内存值（仅本次运行有效）")
        loaded_ = true
        notify()
        return
    end
    local ok, err = pcall(function()
        clientCloud:Get(KEY_TOTAL, {
            ok = function(values, iscores)
                local v = nil
                if iscores and iscores[KEY_TOTAL] ~= nil then v = iscores[KEY_TOTAL]
                elseif values and values[KEY_TOTAL] ~= nil then v = values[KEY_TOTAL] end
                if type(v) == "number" then total_ = math.floor(v) end
                loaded_ = true
                print(string.format("[Scroll] 云端读取卷轴 = %d", total_))
                notify()
            end,
        })
    end)
    if not ok then
        print("[Scroll] 读取卷轴失败：" .. tostring(err))
        loaded_ = true
        notify()
    end
end

--- 增加卷轴（看广告成功后调用）
---@param n number
---@return number 新余额
function M.add(n)
    n = math.floor(tonumber(n) or 0)
    if n == 0 then return total_ end
    total_ = math.max(0, total_ + n)
    if clientCloud then
        pcall(function()
            clientCloud:SetInt(KEY_TOTAL, total_, {
                ok = function() print(string.format("[Scroll] 已保存卷轴 = %d", total_)) end,
            })
        end)
    end
    notify()
    return total_
end

--- 记一次广告观看（成功后调用），并做跨天归零
---@return number 今日已看次数
function M.markAdWatched()
    local today = todayKey()
    if dailyDate_ ~= today then
        dailyDate_ = today
        dailyCount_ = 0
    end
    dailyCount_ = dailyCount_ + 1
    if clientCloud then
        pcall(function()
            clientCloud:Set(KEY_DATE, today)
            clientCloud:SetInt(KEY_COUNT, dailyCount_)
        end)
    end
    notify()
    return dailyCount_
end

--- 从云端拉取今日广告计数（跨设备/跨会话恢复）
function M.fetchDaily()
    if not clientCloud then return end
    pcall(function()
        clientCloud:Get(KEY_DATE, {
            ok = function(values)
                local savedDate = values and values[KEY_DATE]
                if type(savedDate) ~= "string" then return end
                if savedDate ~= todayKey() then
                    -- 昨天或更早的数据 → 今日从 0 开始
                    dailyDate_ = todayKey()
                    dailyCount_ = 0
                    return
                end
                dailyDate_ = savedDate
                clientCloud:Get(KEY_COUNT, {
                    ok = function(_, iscores)
                        local v = iscores and iscores[KEY_COUNT]
                        if type(v) == "number" then dailyCount_ = math.floor(v) end
                        notify()
                    end,
                })
            end,
        })
    end)
end

--- 重置缓存（新局/测试用）
function M.reset()
    total_, dailyCount_, dailyDate_ = 0, 0, ""
    loaded_ = false
    notify()
end

return M
