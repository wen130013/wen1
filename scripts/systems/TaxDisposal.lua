-- ============================================================================
-- TaxDisposal.lua — 税收处置（2026-10-19，地方官考课制 · 批 2）
--
-- 干什么：县令**按性格**从本省税收里私吞一部分。钱进**县令个人私库**。
--
-- 两种形态（用户 2026-10-19 拍板 #12，两种都要做）：
--   私吞（siphon）—— 国库**少收**该省一部分，差额进私库；**民心不动**
--   加征（extort）—— 国库**照收**，额外向百姓多收一份进私库；**民心跌**
--     加征由 `extort()` 显式调用（国君定额催得太紧时，批 2b/批 3 接）；
--     本批默认只走「私吞」，加征提供接口与验证。
--
-- ⚠️ 两个设计约束（读 EconomySystem 后的结论）：
--   ① `EconomySystem.getProvinceIncome` 是**纯查询**，被 processMonth / getFactionSummary /
--      getBreakdown 三处调用。私吞**绝不能**写在那里（UI 每刷新一次数就变）。
--      改法：每月算一次、**存在省上**（`p.taxSiphon`），结算与 UI 都读这个预存值。
--   ② `processMonth` 与 `getBreakdown` 是**两套独立计算**，两边都要扣同一个 `p.taxSiphon`，
--      否则收支面板显示的国库收入会和实际对不上。
--
-- ⚠️ 暴露判定不在本批（批 3 考课时统一掷，见交接文档 2.0.1 ⑤）。
-- ============================================================================

local M = {}

-- ⚠️ 性能（2026-10-21）：这些模块**只取一次**。
--   原来 settle 的循环里每省 require 三次（QuotaSystem/Corruption/ProvinceOrderSystem），
--   2457 省 → 7000+ 次 require → 实测该步骤 850-1020 ms。
--   用延迟获取（首次用时缓存），避免与这些模块形成模块级循环依赖。
local MonthWork = require("core.MonthWork")
local GameConfig_ = require("config.GameConfig")
local EconomySystem_ = require("systems.EconomySystem")
local TimeSystem_ = require("core.TimeSystem")

local Corruption_, QuotaSystem_, ProvinceOrderSystem_
local function corruption()
    if not Corruption_ then Corruption_ = require("data.Corruption") end
    return Corruption_
end
local function quota()
    if not QuotaSystem_ then QuotaSystem_ = require("systems.QuotaSystem") end
    return QuotaSystem_
end
local function provinceOrder()
    if not ProvinceOrderSystem_ then ProvinceOrderSystem_ = require("systems.ProvinceOrderSystem") end
    return ProvinceOrderSystem_
end

local function cfg()
    return GameConfig_.Corruption or {}
end

local function num(v, d)
    if type(v) ~= "number" or v ~= v then return d end
    if v == math.huge or v == -math.huge then return d end
    return v
end

--- 幂等补齐字段
---@param gs table
function M.ensure(gs)
    for _, p in pairs(gs and gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland then
            if p.taxSiphon == nil then p.taxSiphon = 0 end
        end
    end
end

--- 该省现任县令人物（无则 nil）
---@param gs table
---@param pid number
---@return table|nil
local function governorOf(gs, pid)
    local Finance = require("systems.LocalFinance")
    local ap = Finance.appointment(gs, pid)
    if not ap or not ap.actorId then return nil end
    return require("core.PlayerContext").find(gs, ap.actorId)
end

--- 一次性建「省 → 县令人物」索引（2026-10-20 性能修复）
---   ⚠️ 为什么：`Finance.appointment()` 内部调 `reconcile()`（遍历**所有账户/任命/建筑队列**），
---   单次 1.43 ms。逐省调用 = 198 省 × 1.43 ≈ 283 ms（实测 settle 529 ms 的主因）。
---   改成**直读 appointments 表**建一次索引，省 200 倍。
---@param gs table
---@return table<number, table> pid → 人物
local function buildGovernorIndex(gs)
    local out = {}
    local Context = require("core.PlayerContext")
    local apps = gs.localFinanceState and gs.localFinanceState.appointments
    if not apps then return out end
    for _, ap in pairs(apps) do
        if ap.active ~= false and ap.actorId and ap.provinceId then
            local c = Context.find(gs, ap.actorId)
            if c and c.alive ~= false then out[ap.provinceId] = c end
        end
    end
    return out
end

--- 该省本月应私吞额（纯查询；不改状态）
---   私吞率 = 基础率 × 性格系数；私吞额 = 本月税收 × 私吞率
---@param gs table
---@param pid number
---@param taxGold number 该省本月**原始**税收（未套修正器，与 getProvinceIncome 同口径）
---@param gov table|nil 现任县令（可选；传了就不必再查，避免重复扫描）
---@return number
function M.siphonAmount(gs, pid, taxGold, gov)
    if num(taxGold, 0) <= 0 then return 0 end
    gov = gov or governorOf(gs, pid)
    if not gov or gov.alive == false then return 0 end
    local c = cfg()
    local mods = corruption().modsOf(gov)
    local rate = (c.BASE_SIPHON_RATE or 0.20) * mods.siphon
    rate = math.max(0, math.min(c.MAX_SIPHON_RATE or 0.8, rate))
    return taxGold * rate
end

--- 月度结算：为每个有县令的省算本月私吞额，写 `p.taxSiphon`，并把钱转入县令私库。
---   在 EconomySystem.processMonth **之前**调用（这样结算时能读到本月私吞额）。
---@param gs table
---@return table stats { siphons = 数, gold = 总额 }
function M.settle(gs)
    M.ensure(gs)
    local Economy = EconomySystem_
    local Time = TimeSystem_
    local QuotaSystem = quota()
    local Corruption = corruption()
    local ProvinceOrder = provinceOrder()
    local c = cfg()
    local EXTORT_MOOD_HIT = num(c.EXTORT_MOOD_HIT, -3)
    local EXTORT_MAX_RATIO = num(c.EXTORT_MAX_RATIO, 0.5)
    local season = Time.getSeason and Time.getSeason() or "春"
    local t = Time.getState and Time.getState() or nil
    local stats = { siphons = 0, gold = 0 }
    -- ⚠️ 性能（2026-10-20）：一次性建索引，别逐省调 Finance.appointment（内含 reconcile 全表扫描）
    local govIndex = buildGovernorIndex(gs)
    -- 2026-11-08 用户："所有的国家，玩家的国家也并不是逐月精算，具体怎样看设置"。
    --   远方国家（非玩家、非交战/盟友/边境）的省份按设备档位隔 N 月结算一次。
    --   跳过期间不写 taxSiphon（保持 0 = 本月无额外扣税），累积的私吞在
    --   下次结算时按 gap 倍一次补齐 —— 否则漏掉的月份永远不会发生私吞。
    local monthNow = EconomySystem_._monthNow or 0
    -- 两档间隔：RELATED（含玩家国/交战/盟友/边境）与 REMOTE 各用各的。
    local relatedEvery, remoteEvery = EconomySystem_.settleIntervals(gs)
    local attention, Attention
    local canSkip = relatedEvery > 1 or remoteEvery > 1
    if canSkip then
        local okA, mod = pcall(require, "systems.AttentionLayer")
        if okA and mod then
            Attention = mod
            attention = EconomySystem_._settleAttention or mod.snapshot(gs)
        else canSkip = false end
    end
    -- 每省上次私吞结算的月份（运行时，不入档；换局/读档后从 0 重新累积）。
    gs.taxSiphonMonth = gs.taxSiphonMonth or {}

    for _, p in pairs(gs.provinces or {}) do
        p.taxSiphon = 0
        -- 按该省所属势力的档位取间隔；未到间隔 → 完全跳过（不扣税、不转钱、不加征）。
        local gapMul = 1
        if canSkip and not p.isOcean and not p.isWasteland then
            local owner = p.occupiedBy or p.ownerId
            local tier = owner and Attention and Attention.settleTier(attention, owner) or nil
            local every = tier == Attention.REMOTE and remoteEvery or relatedEvery
            if every > 1 then
                local last = gs.taxSiphonMonth[p.id] or 0
                local gap = monthNow - last
                -- 相位错开（2026-11-11）：只看 gap 会让所有省同月开始、同月到期，
                --   每隔 every 个月全部省份挤在同一月私吞结算（和经济侧同一个毛病）。
                --   改成按省 id 的固定相位槽，均匀摊到 every 个月里。
                if last > 0 then
                    local okMP, MonthPhase = pcall(require, "core.MonthPhase")
                    local due
                    if okMP and MonthPhase and MonthPhase.isDue then
                        due = MonthPhase.isDue(p.id, "tax.siphon", every, monthNow)
                    else
                        due = gap >= every
                    end
                    if not due then
                        MonthWork.checkpoint("tax.siphon")
                        goto continueProvince
                    end
                end
                gapMul = math.max(1, gap)
            end
        end
        if not p.isOcean and not p.isWasteland then
            local gov = govIndex[p.id]
            if gov and gov.alive ~= false then
                -- 用 2 参形式取**纯基础税收**（不含建筑/巡查/县令加成），
                -- 避免私吞把县令自己的加成也算进去（加成是"能力"，不该被私吞放大）。
                local baseGold = Economy.getProvinceIncome(p, season, nil)
                -- 远方省跳过 N 月后一次结算：把漏掉的月数乘回去（gapMul=1 时不变）。
                local amt = M.siphonAmount(gs, p.id, baseGold, gov) * gapMul
                if amt > 0 then
                    p.taxSiphon = amt
                    -- 累计私吞（批 3 暴露判定用；考课后清零）
                    p.taxSiphonTotal = num(p.taxSiphonTotal, 0) + amt
                    gov.personal = gov.personal or {}
                    gov.personal.gold = num(gov.personal.gold, 0) + amt
                    stats.siphons = stats.siphons + 1
                    stats.gold = stats.gold + amt
                end

                -- 定额高压 → 逼搜刮（2026-10-20 补）：
                --   本期定额 > 该省基础税 → 缺口靠**税外加征**补齐。
                --   加征额记入 `quotaPaid`（所以「政」格能过），但民心跌（「酷」格可能不过）。
                --   这是"定额定高了，官员被迫搜刮百姓"的落点（照 Imperator 的榨干行省）。
                --   ⚠️ 2026-10-20 补：**按性格区分** —— 公正/清誉抗得住压力（搜得少），
                --      贪婪/野心勃勃借机多搜。用 Corruption 的 extort 系数。
                local target = num(p.quotaTarget, 0)
                if target > baseGold then
                    local paid = num(p.quotaPaid, 0)
                    local gap = target - math.max(baseGold, paid)
                    if gap > 0 then
                        local personality = Corruption.modsOf(gov).extort
                        local cap = baseGold * EXTORT_MAX_RATIO * personality
                        local ext = math.min(gap, cap)
                        if ext > 0 then
                            gov.personal = gov.personal or {}
                            gov.personal.gold = num(gov.personal.gold, 0) + ext
                            QuotaSystem.pay(gs, p.id, ext)          -- 记入实缴，「政」格因此能过
                            ProvinceOrder.adjust(gs, p.id, "mood", EXTORT_MOOD_HIT)
                            p.extortedThisMonth = ext
                            stats.extorts = (stats.extorts or 0) + 1
                            stats.extortGold = (stats.extortGold or 0) + ext
                        end
                    end
                else
                    p.extortedThisMonth = 0
                end
            end
            -- 远方省记下本次结算月，供下次算 gap。
            --   必须**总是**写（原来只在 gapMul>1 时写）：跳过判定靠 last>0，
            --   首次结算若 gapMul 恰好为 1 就不写 → last 永远 0 → 下次永远不跳过。
            if canSkip then gs.taxSiphonMonth[p.id] = monthNow end
        end
        ::continueProvince::
        MonthWork.checkpoint("tax.siphon")
    end
    return stats
end

--- 税外加征（**显式调用**；额外向百姓多收一份进县令私库，且民心跌）
---   本批提供接口与验证；触发时机（定额压力）在批 2b/批 3 接。
---@param gs table
---@param pid number
---@param amount number 加征金额（金）
---@return boolean, string|nil
function M.extort(gs, pid, amount)
    local c = cfg()
    local p = gs and gs.provinces and gs.provinces[pid]
    if not p or p.isOcean or p.isWasteland then return false, "不是可加征的陆地省" end
    local gov = governorOf(gs, pid)
    if not gov or gov.alive == false then return false, "该省无县令，无从加征" end
    amount = num(amount, 0)
    if amount <= 0 then return false, "加征金额须为正" end
    -- 单月上限（2026-10-20 补）：防"无限刷钱"。上限 = 该省基础税 × EXTORT_MAX_RATIO × 性格系数。
    --   月度自动搜刮（settle 里）已限额；这里是**手动调用**的兜底。
    --   ⚠️ 2026-10-20 补：性格也影响上限（公正/清誉抗得住压力）。
    local Time = require("core.TimeSystem")
    local season = Time.getSeason and Time.getSeason() or "春"
    local baseGold = require("systems.EconomySystem").getProvinceIncome(p, season, nil)
    local personality = require("data.Corruption").modsOf(gov).extort
    local cap = baseGold * (c.EXTORT_MAX_RATIO or 0.5) * personality
    if cap > 0 and amount > cap then return false, string.format("单月加征不得超过 %.1f 金", cap) end
    gov.personal = gov.personal or {}
    gov.personal.gold = num(gov.personal.gold, 0) + amount
    -- 民心下跌（走批 1 的 ProvinceOrderSystem）
    require("systems.ProvinceOrderSystem").adjust(gs, pid, "mood", c.EXTORT_MOOD_HIT or -3)
    print(string.format("[TaxDisposal] 省%s 县令加征 %.2f 金，民心跌 %d",
        tostring(pid), amount, c.EXTORT_MOOD_HIT or -3))
    return true, nil
end

--- 读该省本月已记的私吞额（UI / 结算用；纯读）
---@param gs table
---@param pid number
---@return number
function M.siphonOf(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not p then return 0 end
    return num(p.taxSiphon, 0)
end

return M
