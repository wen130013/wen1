-- ============================================================================
-- MoodRevoltSystem.lua — 民心民变（2026-10-22）
--
-- 背景：GameConfig.ProvinceOrder.MOOD_REVOLT 早就定义好（"民心低于此 → 叛乱风险"），
--   但**全项目零引用** —— 民心再低也不会造反。本模块把它接上。
--
-- 做什么：
--   每月扫一遍所有有人口的省，民心低于 MOOD_REVOLT 时按概率触发起义：
--     ① 民心越低 → 概率越高（线性插值，不是固定值）
--     ② 触发 = fire 已有的 "rebellion" 钩子（由 CoreSystem 处理：复国 / 自立）
--     ③ 触发后民心临时回升（把气撒出来了），否则会连续每月爆
--     ④ 玩家自己的省份额外发消息提醒
--
-- ⚠️ 历史分工（2026-11-12 文化系统已取消，民心是唯一叛乱来源）：
--   原 CultureSystem 负责异族统治引起的叛乱 —— 已移除
--   本模块看的是**民心**（苛政 / 战乱 / 抽丁 → 民变）
--   两者都走同一个 rebellion 钩子，CoreSystem 统一处理。
-- ============================================================================

local M = {}

local GameConfig_ = nil
local function cfg()
    if not GameConfig_ then
        GameConfig_ = require("config.GameConfig")
    end
    return GameConfig_.ProvinceOrder or {}
end

--- 民心民变月度检查
---
--- 2026-10-24 收紧（用户："民心民变确实太频繁了"）：
---   原版每省独立按 25% 上限掷骰，2457 省里只要有一批低民心省，每月必然冒出好几个新国，
---   而且新国继承同一批低民心省 → 下月接着爆，两年滚出几十个叛军政权。
---   现在加五道闸：
---     ① 单省概率上限降到 MOOD_REVOLT_CHANCE（0.25 → 0.08）
---     ② **全世界每月最多 MOOD_REVOLT_MAX_PER_MONTH 次**（关键闸门）
---     ③ 同一省 24 个月内不二次民变
---     ④ 交战中不触发（同 EU4 estate disaster）
---     ⑤ 新建的叛军政权有 MOOD_REVOLT_NEW_STATE_GRACE 个月宽限期
---@param gameState table
function M.processMonth(gameState)
    if not gameState or not gameState.provinces then return end
    local c = cfg()
    local threshold = c.MOOD_REVOLT or 20
    if threshold <= 0 then return end    -- 0 = 关闭该机制

    local Hooks = require("systems.Hooks")
    local Order = require("systems.ProvinceOrderSystem")

    local maxChance = c.MOOD_REVOLT_CHANCE or 0.08
    local maxPerMonth = c.MOOD_REVOLT_MAX_PER_MONTH or 1
    local cooldown = c.MOOD_REVOLT_COOLDOWN or 0
    local warBlock = c.MOOD_REVOLT_WAR_BLOCK ~= false
    local grace = c.MOOD_REVOLT_NEW_STATE_GRACE or 0
    local afterRise = c.MOOD_REVOLT_AFTER_RISE or 30

    -- 冷却用的"当前月序"
    local now = 0
    do
        local ok, TimeSystem = pcall(require, "core.TimeSystem")
        if ok and TimeSystem and TimeSystem.getState then
            local st = TimeSystem.getState()
            if st then now = math.floor((st.year or 0) * 12 + (st.month or 0)) end
        end
    end

    -- 先收集候选省，**按民心升序**（最该爆的先掷骰，配额有限时不浪费在"刚好跌破"的省上）
    local cands = {}
    for pid, p in pairs(gameState.provinces) do
        if p and not p.isWasteland and not p.isOcean
            and (p.ownerId or p.occupiedBy) then
            local mood = p.mood or c.MOOD_DEFAULT or 60
            if mood < threshold then
                -- ④ 交战中不触发
                local atWar = warBlock and gameState.battles and gameState.battles[pid]
                -- ③ 同省冷却
                local cdUntil = p.moodRevoltUntil
                local onCooldown = cdUntil ~= nil and now < cdUntil
                -- ⑤ 新政权的宽限期：看这块地的现主是不是"叛乱出身 + 还很新"
                local ownerId = p.occupiedBy or p.ownerId
                local owner = gameState.factions[ownerId]
                local youngRebel = false
                if owner and owner._isRebel and owner.foundedYear and grace > 0 then
                    local yearNow = math.floor(now / 12)
                    if yearNow - owner.foundedYear < math.ceil(grace / 12) then youngRebel = true end
                end
                if not atWar and not onCooldown and not youngRebel then
                    cands[#cands + 1] = { pid = pid, mood = mood, ownerId = ownerId }
                end
            end
        end
    end
    if #cands == 0 then return end
    table.sort(cands, function(a, b)
        if a.mood ~= b.mood then return a.mood < b.mood end
        return a.pid < b.pid
    end)

    local fired = 0
    for _, cand in ipairs(cands) do
        if maxPerMonth > 0 and fired >= maxPerMonth then break end
        local pid, mood = cand.pid, cand.mood
        local p = gameState.provinces[pid]
        if p then
            local ratio = 1.0 - (mood / threshold)    -- 0（刚跌破）→ 1（民心归零）
            -- 核心整合度修正（2026-11-12）：
            --   刚打下来的地（进度 0）→ ×1.5，更容易炸；
            --   长期经营（进度 1）→ ×0.5，百姓认你了，不容易反。
            --   读的是 CoreSystem 每月维护的 _coreProgress，纯读不写。
            local coreProg = p._coreProgress or 0
            if coreProg < 0 then coreProg = 0 elseif coreProg > 1 then coreProg = 1 end
            local coreMul = 1.5 - coreProg
            local chance = maxChance * ratio * coreMul
            if math.random() < chance then
                fired = fired + 1
                local oldOwner = cand.ownerId
                local ownerName = (gameState.factions[oldOwner] or {}).name or "无主"
                local provName = p.name or ("省" .. tostring(pid))
                local moodInt = math.floor(mood)

                -- 触发民变：走已有的 rebellion 钩子（CoreSystem 统一处理）
                --   处理完会：选复国者 / 建新政权 → 该省脱离原主成为独立势力
                --   → MilitarySystem.occupy 把军队换上 → **地图上真的出现叛军政权**
                Hooks.fire("rebellion", {
                    gameState = gameState,
                    factionId = oldOwner,
                    provinceId = pid,
                    culture = p.culture,
                    reason = "mood",           -- 标记来源：民心民变（区别于文化叛乱）
                })

                -- 把气撒出来：民心抬到 afterRise，否则下个月还会接着爆
                local cur = gameState.provinces[pid]
                if cur then
                    local target = afterRise
                    if target > (cur.mood or 0) then
                        Order.adjust(gameState, pid, "mood", target - (cur.mood or 0))
                    end
                    -- ③ 记冷却（写在**该省**上，随存档保存）
                    if cooldown > 0 then cur.moodRevoltUntil = now + cooldown end
                end

                -- ── 全局公告（2026-10-22 用户："做成一个全局公告事件，
                --    显示具体省份和原因，不要只扣数值"）──
                --   与 CoreSystem 的"XX 自立"消息**不同**：那条只说结果，
                --   这条说**为什么**（民心低到多少）。
                if gameState.addMessage then
                    gameState.addMessage(string.format(
                        "【民变】%s 民心仅 %d（%s治下），百姓揭竿而起！",
                        tostring(provName), moodInt, tostring(ownerName)),
                        "war",
                        true)   -- notify=true：全局公告，不只是玩家自己的省
                end
                print(string.format("[MoodRevolt] %s 民心%d → 民变（%s 治下，概率 %.0f%%）",
                    tostring(provName), moodInt, tostring(ownerName), chance * 100))
            end
        end
    end
end

--- 强制触发一次民变（调试用，2026-10-22）
---   与 processMonth 的概率判定不同：**跳过概率**，直接触发。
---   用途：验证「全局公告 + 叛军国家」显示是否正常，不用等几个月。
---@param gameState table
---@param pid number
---@return boolean ok
function M.forceRevolt(gameState, pid)
    local p = gameState and gameState.provinces and gameState.provinces[pid]
    if not p then
        print("[MoodRevolt] forceRevolt 失败：省不存在 " .. tostring(pid))
        return false
    end
    if p.isWasteland or p.isOcean then
        print("[MoodRevolt] forceRevolt 失败：该省是荒地/海洋")
        return false
    end
    local oldOwner = p.occupiedBy or p.ownerId
    if not oldOwner then
        print("[MoodRevolt] forceRevolt 失败：该省无主")
        return false
    end

    local ownerName = (gameState.factions[oldOwner] or {}).name or "无主"
    local provName = p.name or ("省" .. tostring(pid))
    local mood = math.floor(p.mood or 0)

    print(string.format("[MoodRevolt] === 强制民变：%s（%s 治下，民心 %d）===",
        tostring(provName), tostring(ownerName), mood))

    require("systems.Hooks").fire("rebellion", {
        gameState = gameState,
        factionId = oldOwner,
        provinceId = pid,
        culture = p.culture,
        reason = "mood",
    })

    if gameState.addMessage then
        gameState.addMessage(string.format(
            "【民变】%s 民心仅 %d（%s治下），百姓揭竿而起！",
            tostring(provName), mood, tostring(ownerName)),
            "war", true)
    end

    -- 检查结果：该省是否真的易主了
    local after = gameState.provinces[pid]
    local newOwner = after and after.ownerId
    if newOwner and newOwner ~= oldOwner then
        local nf = gameState.factions[newOwner]
        print(string.format("[MoodRevolt] ✓ 叛乱成功：%s → %s（%s）",
            tostring(ownerName), tostring(nf and nf.name), tostring(newOwner)))
    else
        print("[MoodRevolt] ⚠️ 叛乱未产生新势力（钩子可能没接上）")
    end
    return true
end

--- 供 UI 查询：某个省当前的民变风险（0~1，0 = 不会爆）
---@param gameState table
---@param pid number
---@return number risk
function M.revoltRisk(gameState, pid)
    local c = cfg()
    local threshold = c.MOOD_REVOLT or 20
    if threshold <= 0 then return 0 end
    local p = gameState and gameState.provinces and gameState.provinces[pid]
    if not p or p.isWasteland or p.isOcean or not (p.ownerId or p.occupiedBy) then return 0 end
    local mood = p.mood or c.MOOD_DEFAULT or 60
    if mood >= threshold then return 0 end
    return 0.25 * (1.0 - mood / threshold)
end

return M
