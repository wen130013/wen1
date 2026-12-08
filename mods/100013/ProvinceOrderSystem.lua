-- ============================================================================
-- ProvinceOrderSystem.lua — 省级治安与民心（2026-10-19，地方官考课制 · 批 1）
--
-- 两个**独立**的省级值（用户 2026-10-19 拍板："民心和治安这是两个值"）：
--   治安 order = p.stability（复用旧字段；原为死数据，全项目没人读）
--   民心 mood  = p.mood（新字段）
--
-- 链条（用户口径）：
--   花钱维护治安 → 治安↑ → 民心↑
--   战乱 → 治安↓（且要花更多钱才压得住）
--   收税 / 征粮 / 招兵 → 直接压民心（不经过治安）
--
-- 设计约束：
--   * 治安维护**手动开**（用户拍板）——开了才每月从该省付款账户扣钱。
--     付款账户走 Finance.payment（与建筑维护同一口径），不自造账户。
--   * 本系统只读/写省级值；不碰势力级 f.stability（那是 GameConfig.Stability）。
--   * 纯查询函数（getOrder/getMood）不 ensure、不写状态，供 UI/其他系统安全调用。
-- ============================================================================

local M = {}
local MonthWork = require("core.MonthWork")

---@type table<string, any>
local deps = {}

-- ⚠️ 性能（2026-10-21）：配置**只取一次**。
--   原来 cfg() 每次都 require + 取字段，而它在 processMonth 里被调近万次
--   （2457 省 × 每省最多 4 次 adjust）→ 实测该步骤 2081 ms。
--
-- 2026-11-16：删掉 `local Finance_ = require("systems.LocalFinance")` ——
--   它是死引用（只 require 从不使用），却造成 100013 对 100007 的硬依赖，
--   让治安模组无法脱离人物模组单独启用。付款实际走 ProvinceOrderSystem 自己的
--   adjust/processMonth，不经 Finance。
local GameConfig_ = require("config.GameConfig")

--- 取配置（缓存；测试/模组若改配置，调 M.reloadConfig() 刷新）
local function cfg()
    return GameConfig_.ProvinceOrder or {}
end

local function num(v, d)
    if type(v) ~= "number" or v ~= v then return d end
    if v == math.huge or v == -math.huge then return d end
    return v
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- 省份是否参与本系统（陆上、非废土）
---@param p table|nil
---@return boolean
local function isLand(p)
    return p ~= nil and not p.isOcean and not p.isWasteland
end

--- 幂等补齐字段；不改变已有值
---@param gs table
function M.ensure(gs)
    local c = cfg()
    local provinces = gs and gs.provinces
    if not provinces then return end
    for _, p in pairs(provinces) do
        if isLand(p) then
            if num(p.stability, nil) == nil then p.stability = c.ORDER_DEFAULT or 60 end
            if num(p.mood, nil) == nil then p.mood = c.MOOD_DEFAULT or 60 end
            if p.orderMaintain == nil then p.orderMaintain = false end
        end
    end
end

--- 治安（纯读；不 ensure、不写）
---@param gs table
---@param pid number
---@return number
function M.getOrder(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not isLand(p) then return 0 end
    return num(p.stability, cfg().ORDER_DEFAULT or 60)
end

--- 民心（纯读；不 ensure、不写）
---@param gs table
---@param pid number
---@return number
function M.getMood(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not isLand(p) then return 0 end
    return num(p.mood, cfg().MOOD_DEFAULT or 60)
end

--- 直接增减治安/民心（供他系统调用：收税/征粮/招兵/战乱）
---   key = "order" | "mood"；delta 可正可负；就地夹到 [MIN, MAX]
---@param gs table
---@param pid number
---@param key string
---@param delta number
---@return number 新值
function M.adjust(gs, pid, key, delta)
    local c = cfg()
    local p = gs and gs.provinces and gs.provinces[pid]
    if not isLand(p) or type(delta) ~= "number" or delta ~= delta then
        return key == "order" and M.getOrder(gs, pid) or M.getMood(gs, pid)
    end
    if key == "order" then
        p.stability = clamp(num(p.stability, c.ORDER_DEFAULT or 60) + delta,
            c.ORDER_MIN or 0, c.ORDER_MAX or 100)
        return p.stability
    elseif key == "mood" then
        p.mood = clamp(num(p.mood, c.MOOD_DEFAULT or 60) + delta,
            c.MOOD_MIN or 0, c.MOOD_MAX or 100)
        return p.mood
    end
    return 0
end

--- 开关该省的治安维护（手动；开了才扣钱涨治安）
---@param gs table
---@param pid number
---@param on boolean
---@return boolean, string|nil
function M.setMaintain(gs, pid, on)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not isLand(p) then return false, "不是可维护的陆地省" end
    p.orderMaintain = on and true or false
    -- 手动关掉 → 记标记，避免 AUTO_MAINTAIN 下个月又给他打开
    p.orderMaintainOff = (on and false) or true
    return true, nil
end

--- 该省治安维护是否开着
---@param gs table
---@param pid number
---@return boolean
function M.isMaintain(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    return isLand(p) and p.orderMaintain == true
end

--- 该省治安维护月费（按人口 × 档位倍率）
---@param gs table
---@param pid number
---@return number
function M.maintenanceCost(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not isLand(p) then return 0 end
    local lv = M.maintainLevel(gs, pid)
    if lv <= 0 then return 0 end
    local levels = cfg().ORDER_MAINTAIN_LEVELS or {}
    local def = levels[(lv + 1) --[[@as integer]]]   -- id 即下标（0 关闭 → [1]）
    local mul = def and def.costMul or 1.0
    return (num(p.population, 0)) * (cfg().UPKEEP_PER_POP or 0) * mul
end

--- 该省治安维护档位（0 关闭 / 1 轻 / 2 中 / 3 重）
---@param gs table
---@param pid number
---@return number
function M.maintainLevel(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not isLand(p) then return 0 end
    if p.orderMaintain ~= true then return 0 end
    return math.max(1, math.min(3, num(p.orderLevel, cfg().ORDER_MAINTAIN_DEFAULT or 2)))
end

--- 设置该省治安维护档位（0~3）
---@param gs table
---@param pid number
---@param level number 0 关闭 / 1 轻 / 2 中 / 3 重
---@return boolean, string|nil
function M.setMaintainLevel(gs, pid, level)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not isLand(p) then return false, "不是可维护的陆地省" end
    local lv = math.max(0, math.min(3, math.floor(tonumber(level) or 0)))
    p.orderLevel = lv
    p.orderMaintain = lv > 0
    -- 手动关闭 → 记标记，避免 AUTO_MAINTAIN 下个月又打开
    p.orderMaintainOff = (lv == 0)
    return true, nil
end

--- 该省治安月增益（档位增益 × 衙署加成）
---@param gs table
---@param pid number
---@return number
function M.orderGain(gs, pid)
    local lv = M.maintainLevel(gs, pid)
    if lv <= 0 then return 0 end
    local c = cfg()
    local levels = c.ORDER_MAINTAIN_LEVELS or {}
    local def = levels[(lv + 1) --[[@as integer]]]
    local base = (def and def.gainMul or 1.0) * (c.UPKEEP_ORDER_GAIN or 1)
    -- 衙署等建筑：恢复速度 ×(1+bonus)
    local bonus = 0
    local ok, Buildings = pcall(require, "systems.BuildingSystem")
    if ok and Buildings and Buildings.effects then
        local e = Buildings.effects(gs, pid)
        bonus = (e and e.orderBonus) or 0
    end
    return base * (1 + bonus)
end

--- 月度结算（MonthlyTick 挂载点，位置：经济结算之后）
---@param gs table
---@param t table|nil 时间状态（保留；本系统暂不按季节变化）
function M.processMonth(gs, t)
    M.ensure(gs)
    local c = cfg()
    local stats = { war = 0, suppressed = 0 }

    -- ⚠️ 性能（2026-10-21）：把每省会重复查的量**提到循环外**。
    -- 2026-11-06：取消省级治安后，只保留民心相关的量。
    local MOOD_DEFAULT = num(c.MOOD_DEFAULT, 60)
    local MOOD_MIN, MOOD_MAX = num(c.MOOD_MIN, 0), num(c.MOOD_MAX, 100)
    local WAR_MOOD_HIT = num(c.MOOD_WAR_HIT, -3)
    local MOOD_NEUTRAL = num(c.MOOD_NEUTRAL, 50)
    local MOOD_RECOVERY = num(c.MOOD_RECOVERY, 1)
    -- 驻军回流民心的上限（/月）。每 1000 驻军 +0.5，封顶 15。
    local SUP_MAX = num(c.MOOD_SUPPRESS_MAX, 15)

    for _, p in pairs(gs.provinces or {}) do
        if isLand(p) then
            local pid = p.id
            local war = gs.battles and gs.battles[pid] ~= nil

            -- 2026-11-06（用户）：取消省级治安，民心只由「驻军数量」与「战乱」决定。
            --   原来治安每月维护/松弛 → 再折算成民心，是一条需要付费的间接通道；
            --   现在直接省掉，玩家想保民心就派兵驻守。
            --   p.stability 字段保留不再更新（旧档/存档格式不变）。

            -- ① 驻军 → 民心：兵越多，每月回升越多。
            --   每 1000 驻军 → +0.5/月，上限 +15/月（原上限 +5，用户要求"越多提升越多"）。
            local garrison = num(p.garrison, 0)
            if garrison > 0 then
                local sup = garrison / 1000 * 0.5
                if sup > SUP_MAX then sup = SUP_MAX end
                p.mood = clamp(num(p.mood, MOOD_DEFAULT) + sup, MOOD_MIN, MOOD_MAX)
                stats.suppressed = (stats.suppressed or 0) + 1
            end

            -- ② 战乱：民心下跌（原为治安与民心双跌，治安已取消）
            if war then
                p.mood = clamp(num(p.mood, MOOD_DEFAULT) + WAR_MOOD_HIT, MOOD_MIN, MOOD_MAX)
                stats.war = stats.war + 1
            end

            -- ③ 无驻军且非战时：民心缓慢自然回升到中位（不无限涨）
            if garrison <= 0 and not war and num(p.mood, MOOD_DEFAULT) < MOOD_NEUTRAL then
                p.mood = clamp(num(p.mood, MOOD_DEFAULT) + MOOD_RECOVERY, MOOD_MIN, MOOD_MAX)
            end
            MonthWork.checkpoint("order.province")
        end
    end
    MonthWork.checkpoint("order.complete")

    return stats
end

--- 注入依赖（main.lua 调用；当前无强制依赖，保留装配口）
---@param t table
function M.setDeps(t)
    for k, v in pairs(t or {}) do deps[k] = v end
end

-- =========================================================================
-- 模组开关（2026-11-15）：关掉「治安与民心」后不再有治安/民心玩法
--
--   关掉后：
--     ① 不再算治安松弛、不再扣维护费、不再民心→民变
--     ② getMood / getOrder 返回**中性值 60**（"不好不坏"）
--        ⚠️ 不能返回 0：AssessmentSystem:248 用民心算官员政绩，
--           返回 0 会让所有官员政绩崩掉；经济公式里民心也是加法项。
--     ③ 存档里的 p.mood / p.stability **保留**（重新启用后自动恢复）
-- =========================================================================

---@return boolean
function M.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "order")
    if not okOn then return true end
    return on == true
end

---中性值：与 GameConfig 的 ORDER_DEFAULT / MOOD_DEFAULT 一致（都是 60）
local NEUTRAL = 60

local function makeDisabled()
    local proxy = {}
    for k, v in pairs(M) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 读值：中性 60（见上方 ⚠️）
    proxy.getOrder = function() return NEUTRAL end
    proxy.getMood = function() return NEUTRAL end
    -- 改值：不改，返回中性（调用方拿返回值当"新值"用）
    proxy.adjust = function() return NEUTRAL end

    -- 维护：全都关
    proxy.setMaintain = function() return false, "治安模块未启用" end
    proxy.isMaintain = function() return false end
    proxy.maintenanceCost = function() return 0 end
    proxy.maintainLevel = function() return 0 end
    proxy.setMaintainLevel = function() return false, "治安模块未启用" end
    proxy.orderGain = function() return 0 end

    -- 月结：不跑治安松弛/民心变化
    proxy.processMonth = function() end
    -- ensure：不初始化字段（关掉时不需要）
    proxy.ensure = function() end

    return proxy
end

if not M.isEnabled() then
    print("[ProvinceOrderSystem] 治安模组未启用 → 空代理模式（治安/民心恒为中性 60，不民变）")
    return makeDisabled()
end

M.deps = deps

return M
