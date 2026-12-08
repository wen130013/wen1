-- ============================================================================
-- AdReward.lua — 激励视频广告入口（2026-10-27）
--
-- 只做一件事：播一次激励视频，看完 → 回调成功 → 发 1 卷轴。
--
-- 用法完全照 engine-docs/recipes/sdk.md：
--   sdk:ShowRewardVideoAd(callback) -> boolean
--   · 返回 true  = 请求被受理，最终结果看回调
--   · 返回 false = 未受理（防抖/冷却/SDK 不可用/无广告位）
--   · result.success == true 才发奖励
--   · result.msg == "embed manual close" = 用户提前关闭，不发奖励
--
-- ⚠️ 防重复发奖（文档明确要求）：
--   用一次性完成标志，回调可能同步触发，返回值与回调都要处理。
--
-- ⚠️ 每日上限：
--   达到上限后按用户文档 4.1 **直接发奖、不播广告**（玩家无感知）。
--   但文档同时说"服务端维护权威计数"——我们没有服务端，只能用本地计数。
--   这一点已在 ScrollWallet 头部注释里如实记录。
-- ============================================================================

local M = {}

local ScrollWallet = require("systems.ScrollWallet")

---@type boolean 是否有一次广告正在进行（防连点）
local busy_ = false

--- 广告是否可用（没有 sdk 或广告未配置）
---@return boolean
function M.isAvailable()
    if not sdk then return false end
    ---@type any
    local sdkAny = sdk
    if type(sdkAny.ShowRewardVideoAd) ~= "function" then return false end
    return true
end

--- 广告是否正在进行中
---@return boolean
function M.isBusy()
    return busy_
end

--- 播一次激励视频换卷轴
---@param onDone fun(ok: boolean, msg: string, newTotal: number)|nil
function M.watchForScroll(onDone)
    onDone = onDone or function() end

    if busy_ then
        onDone(false, "广告正在播放中", ScrollWallet.total())
        return
    end

    -- 每日上限：直接发奖，不播广告（用户设定文档 4.1）
    if ScrollWallet.dailyRemaining() <= 0 then
        local newTotal = ScrollWallet.add(1)
        ScrollWallet.markAdWatched()
        print("[Ad] 已达每日上限 → 不播广告，直接发 1 卷轴（余额 " .. newTotal .. "）")
        onDone(true, "今日观看已达上限，已直接发放", newTotal)
        return
    end

    if not M.isAvailable() then
        onDone(false, "当前环境不支持广告", ScrollWallet.total())
        return
    end

    busy_ = true
    local completed = false
    local callbackFired = false

    --- 一次性收尾：成功才发奖，且只发一次
    ---@param result table|nil
    local function finish(result)
        if completed then return end
        completed = true
        busy_ = false

        local ok = result and result.success == true
        if ok then
            local newTotal = ScrollWallet.add(1)
            ScrollWallet.markAdWatched()
            print(string.format("[Ad] 广告完整观看 → +1 卷轴（余额 %d，今日 %d/%d）",
                newTotal, ScrollWallet.dailyCount(), ScrollWallet.DAILY_AD_LIMIT))
            onDone(true, "获得 1 卷轴", newTotal)
        else
            local msg = tostring(result and result.msg or "广告暂不可用")
            print("[Ad] 广告未完成：" .. msg)
            onDone(false, msg, ScrollWallet.total())
        end
    end

    local accepted = false
    ---@type any
    local sdkAny = sdk
    local okCall, err = pcall(function()
        accepted = sdkAny:ShowRewardVideoAd(function(result)
            callbackFired = true
            finish(result)
        end)
    end)
    if not okCall then
        print("[Ad] 调用 SDK 异常：" .. tostring(err))
        finish({ success = false, msg = "广告调用失败" })
        return
    end

    -- 未被受理且回调也没同步触发 → 自己收尾（否则 busy_ 会一直卡住）
    if accepted == false and not callbackFired then
        finish({ success = false, msg = "广告暂不可用，请稍后重试" })
    end
end

return M
