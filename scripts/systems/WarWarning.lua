-- ============================================================================
-- WarWarning.lua — AI 备战期与宣战预警（2026-10-27，用户第 2 步）
--
-- 用户诉求："情报系统可以提前让我知道别的国家要打我吗 那我可以快速召唤
--   一大批军队来使他改变这个决定吗"
--
-- 查证（2026-10-27）：
--   * EU4：**没有**开战倒计时；玩家只能靠观察（关系暴跌、出现 CB 图标、
--     边境堆兵、断盟）自己判断 —— 官方明确"AI 不会提前警告你"。
--   * HOI4：有明确的情报机制，能看到对方师团调动与战争目标。
--   * CK3：阴谋系统会弹事件"有人正在密谋对你不利" —— 用户点名要这个手感。
--   * GitHub：无可用实现（Paradox 系为 Clausewitz 脚本，非 Lua）。
--
-- 本项目选择（结合 CK3 的"有人要搞你" + HOI4 的"准备期"）：
--   AI 决定开战后**不立刻宣战**，先进入备战期（默认 4 个月）：
--     ① 备战期内每月重新评估 —— 对方堆兵了、自己变弱了 → 放弃
--     ② 玩家在自己被盯上时收到预警消息（顶栏通知 + 可选事件弹窗）
--     ③ 备战期满且仍占优 → 正式宣战
--   这样"看到预警 → 赶紧召兵 → 对方放弃"的循环才成立。
-- ============================================================================

local M = {}

--- 判断是否放弃备战。
---   ratio = 我方边境可动员兵力 / 对手可见兵力（BorderIntel.ratio）。
---   ⚠️ 方向：**对手堆兵 → 分母变大 → ratio 下降** → 我方优势变小 → 该放弃。
---   （第一版写反了：把"ratio 升高"当成危险，探针立刻抓到 1 FAIL。）
---@param entry table
---@param currentRatio number|nil 现价比（nil = 看不见，按不确定处理，不取消）
---@return boolean giveUp
local function shouldGiveUp(entry, currentRatio)
    if currentRatio == nil then return false end       -- 情报不足 → 不轻举妄动
    local cfg = require("config.GameConfig").AI or {}
    local cancelRatio = cfg.WAR_PREP_CANCEL_RATIO or 1.5
    local base = entry.ratioAtStart or 1.0
    if base <= 0 then return false end
    -- 优势缩水到"原来的 1/cancelRatio"以下 → 放弃
    return currentRatio <= base / cancelRatio
end

--- AI 侧：在备战期里重新评估一次。返回 true 表示"继续备战"。
---@param gs table
---@param factionId number
---@param targetId number
---@return boolean keep
local function reevaluate(gs, factionId, targetId)
    local okBI, BI = pcall(require, "systems.BorderIntel")
    if not okBI or not BI then return true end      -- 模块不可用 → 不打断
    local ratio = BI.ratio(gs, factionId, targetId)
    local D = nil
    local okD, mod = pcall(require, "systems.DiplomacySystem")
    if okD then D = mod end
    -- 目标已灭 / 已经打起来了 → 备战结束
    if not gs.factions[targetId] or gs.factions[targetId].alive == false then return false end
    if D and D.isAtWar and D.isAtWar(gs, factionId, targetId) then return false end
    -- 关系修好了 / 结盟了 → 放弃
    if D and D.isAlly and D.isAlly(gs, factionId, targetId) then return false end
    return ratio ~= nil
end

M.reevaluate = reevaluate
M.shouldGiveUp = shouldGiveUp

--- 玩家侧：AI 刚开始备战时立刻推一条预警（CK3 那种"有人正在密谋对你不利"）。
---   只在**目标是玩家**时触发，且同一次备战只报一次（entry.warned 标记）。
---@param gs table
---@param entry table 备战记录
function M.notifyStart(gs, entry)
    if not (gs and entry) then return end
    local me = gs.playerFactionId
    if not me or entry.targetId ~= me then return end
    if entry.warned then return end
    entry.warned = true
    local f = gs.factions[entry.attackerId]
    local name = (f and f.name) or tostring(entry.attackerId)
    local msg = string.format("【警讯】%s 正在边境集结兵马，似有图谋（约 %d 个月内可能动手）",
        tostring(name), math.max(0, entry.monthsLeft or 0))
    if gs.addMessage then gs.addMessage(msg, "war", true) end
    print("[WarWarning] " .. msg)
end

--- 玩家侧：备战推进中的进度提醒（每 WAR_PREP_REMIND_MONTHS 个月一次）。
---@param gs table
---@param entry table
function M.notifyProgress(gs, entry)
    if not (gs and entry) then return end
    local me = gs.playerFactionId
    if not me or entry.targetId ~= me then return end
    local cfg = require("config.GameConfig").AI or {}
    local every = cfg.WAR_PREP_REMIND_MONTHS or 2
    if every <= 0 then return end
    local left = entry.monthsLeft or 0
    -- 只在"倒计时为 every 的整数倍"时提醒，避免每月刷屏
    if left <= 0 or left % every ~= 0 then return end
    local f = gs.factions[entry.attackerId]
    local name = (f and f.name) or tostring(entry.attackerId)
    local msg = string.format("【警讯】%s 仍在集结，约 %d 个月后可能动手", tostring(name), left)
    if gs.addMessage then gs.addMessage(msg, "war", true) end
    print("[WarWarning] " .. msg)
end

--- 玩家侧：AI 放弃开战 → 告知玩家（"你把他吓退了"，正反馈）。
---@param gs table
---@param entry table
function M.notifyGiveUp(gs, entry)
    if not (gs and entry) then return end
    local me = gs.playerFactionId
    if not me or entry.targetId ~= me then return end
    local f = gs.factions[entry.attackerId]
    local name = (f and f.name) or tostring(entry.attackerId)
    local msg = string.format("【警讯】%s 见你增兵，已放弃动武的打算", tostring(name))
    if gs.addMessage then gs.addMessage(msg, "diplomacy", true) end
    print("[WarWarning] " .. msg)
end

--- 玩家侧：AI 备战期间，把"谁在盯我"整理成列表（供 UI 显示）。
---@param gs table
---@return table[]   { attackerId, attackerName, targetId, monthsLeft, ratio }
function M.pendingAgainstPlayer(gs)
    local out = {}
    if not gs or not gs.warPrep then return out end
    local me = gs.playerFactionId
    if not me then return out end
    for key, e in pairs(gs.warPrep) do
        if e.targetId == me then
            local f = gs.factions[e.attackerId]
            out[#out + 1] = {
                key = key,
                attackerId = e.attackerId,
                attackerName = (f and f.name) or tostring(e.attackerId),
                targetId = e.targetId,
                monthsLeft = e.monthsLeft or 0,
                ratio = e.ratioAtStart or 0,
            }
        end
    end
    table.sort(out, function(a, b) return (a.monthsLeft or 0) < (b.monthsLeft or 0) end)
    return out
end

--- 备战期文案（CK3 那种"有人正在密谋对你不利"的口吻）
---@param entry table
---@return string title
---@return string body
function M.warningText(entry)
    local title = string.format("%s 正在集结兵马", tostring(entry.attackerName or "某国"))
    local body = string.format(
        "细作回报：%s 已开始动员，目标很可能是你。\n\n" ..
        "预计 %d 个月后动手。若你在此期间向边境增兵，对方可能知难而退。",
        tostring(entry.attackerName or "某国"), math.max(0, entry.monthsLeft or 0))
    return title, body
end

return M
