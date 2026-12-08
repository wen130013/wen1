-- ============================================================================
-- WandererHost.lua — 侠客部曲（私人武装）（2026-10-24）
--
-- 用户口径（2026-10-24）：
--   "武装就是类似 CK3 招人" —— 花钱招募兵种，每月发饷，养不起就走人。
--
-- 为什么不直接进 gs.armies：
--   战斗系统深度依赖 factionId（UnitsData.mainOf(faction)、controlledProvinces、
--   occupy 都要求有国家）。侠客没有国家 → 塞进 gs.armies 会处处 nil 崩。
--   所以侠客部曲是**独立数据**，存 c.personal.host，后续做劫掠时单独结算。
--
-- 设计（照 CK3 Men-at-Arms）：
--   · 招募要一次付「招募金」；之后每月付「维护费」
--   · 付不起维护费 → 逃兵（士气流散）
--   · 部曲有规模上限（看军事属性）
--   · 兵种沿用 data/Units 的定义（damage/toughness/maintenance/size）
--
-- ⚠️ 本批只做"招人 + 养人 + 显示"。真打（劫掠/被剿）在后续批次接。
-- ============================================================================

local M = {}

--- 招募价 = 兵种维护费 × 这个倍数（一次性）
M.RECRUIT_COST_MULT = 12

--- 每月维护费的额外系数（侠客没有国家后勤，比正规军贵）
M.UPKEEP_MULT = 1.2

--- 规模上限基数（每点军事 + 这个数）
M.CAP_PER_MILITARY = 20
M.CAP_BASE = 60

--- 每「团」人数（与 Units.defs[i].size 对齐）
---@param unitId string
---@return number
function M.unitSize(unitId)
    local Units = require("data.Units")
    local def = Units.defs[unitId]
    return (def and def.size) or 100
end

--- 招募一个兵团要多少钱
---@param unitId string
---@return number|nil cost
function M.recruitCost(unitId)
    local Units = require("data.Units")
    local def = Units.defs[unitId]
    if not def then return nil end
    return math.max(1, math.floor((def.maintenance or 0.5) * def.size * M.RECRUIT_COST_MULT))
end

--- 一团的月维护费
---@param unitId string
---@return number
function M.upkeepOf(unitId)
    local Units = require("data.Units")
    local def = Units.defs[unitId]
    if not def then return 0 end
    return (def.maintenance or 0.5) * (def.size or 100) * M.UPKEEP_MULT
end

--- 部曲规模上限
---@param c table
---@return number cap
function M.capacityOf(c)
    local mil = (c and c.military) or 3
    return M.CAP_BASE + mil * M.CAP_PER_MILITARY
end

--- 按兵种取实际人数；host 仍存团数，残兵允许不足一团。
---   浮点团数乘回人数时容忍计算尾差，不把 63 人误截成 62 人。
---@param c table
---@return table<string, number>
function M.detailOf(c)
    local Units = require("data.Units")
    local host = (c and c.personal and c.personal.host) or {}
    local out = {}
    for _, def in ipairs(Units.defs) do
        local cnt = host[def.id]
        if type(cnt) == "number" and cnt == cnt and cnt > 0 and cnt < math.huge then
            out[def.id] = math.floor(cnt * def.size + 0.0000001)
        end
    end
    return out
end

--- 当前部曲总人数（整数）；未知兵种和非法团数不计入可战斗部曲。
---@param c table
---@return number
function M.totalOf(c)
    local n = 0
    for _, men in pairs(M.detailOf(c)) do n = n + men end
    return n
end

--- 按人数比例分摊战损，最大余数法保证恰好减掉 count 人。
---   只更新私人部曲，不接国家兵力账；兵种顺序作为余数相等时的稳定顺序。
---@param c table
---@param count number
---@return number lost 实际损失
function M.applyLoss(c, count)
    local host = c and c.personal and c.personal.host
    if not host then return 0 end
    local Units = require("data.Units")
    local detail = M.detailOf(c)
    local total = M.totalOf(c)
    local wanted = math.min(total, math.max(0, math.floor(count or 0)))
    if wanted <= 0 then return 0 end
    local rows, assigned = {}, 0
    for i, def in ipairs(Units.defs) do
        local men = detail[def.id] or 0
        if men > 0 then
            local share = wanted * men / total
            local loss = math.floor(share)
            rows[#rows + 1] = { id = def.id, size = def.size, men = men,
                loss = loss, remainder = share - loss, order = i }
            assigned = assigned + loss
        end
    end
    table.sort(rows, function(a, b)
        if a.remainder ~= b.remainder then return a.remainder > b.remainder end
        return a.order < b.order
    end)
    for i = 1, wanted - assigned do rows[i].loss = rows[i].loss + 1 end
    for _, row in ipairs(rows) do
        local remaining = row.men - row.loss
        host[row.id] = remaining > 0 and (remaining / row.size) or nil
    end
    return wanted
end

--- 当前部曲总月饷
---@param c table
---@return number
function M.upkeepTotal(c)
    local host = c and c.personal and c.personal.host
    if not host then return 0 end
    local sum = 0
    local Units = require("data.Units")
    for unitId, men in pairs(M.detailOf(c)) do
        sum = sum + M.upkeepOf(unitId) * men / Units.defs[unitId].size
    end
    return sum
end

--- 可招募的兵种（有定义、且没超上限）
---@param c table
---@return table[] opts { id, name, cost, upkeep, size, current }
function M.recruitOptions(c)
    local Units = require("data.Units")
    local out = {}
    local host = (c and c.personal and c.personal.host) or {}
    for _, def in ipairs(Units.defs) do
        out[#out + 1] = {
            id = def.id,
            name = def.name,
            cost = M.recruitCost(def.id),
            upkeep = M.upkeepOf(def.id),
            size = def.size,
            current = host[def.id] or 0,
        }
    end
    return out
end

--- 招募一团
---@param gs table
---@param c table 侠客
---@param unitId string
---@return boolean ok
---@return string msg
function M.recruit(gs, c, unitId)
    if not c or not c.isWanderer then return false, "只有布衣之身才能招募私人部曲" end
    local Units = require("data.Units")
    local def = Units.defs[unitId]
    if not def then return false, "没有这种兵" end
    if c.personal.travel then return false, "旅途中不能募兵" end

    local cap = M.capacityOf(c)
    local total = M.totalOf(c)
    local add = def.size or 100
    if total + add > cap then
        return false, string.format("部曲已满（%d / %d），带不动更多人了", total, cap)
    end

    local cost = M.recruitCost(unitId)
    local gold = c.personal.gold or 0
    if gold < cost then
        return false, string.format("盘缠不足（需 %d，现有 %d）", cost, math.floor(gold))
    end

    c.personal.gold = gold - cost
    c.personal.host = c.personal.host or {}
    c.personal.host[unitId] = (c.personal.host[unitId] or 0) + 1

    local newTotal = M.totalOf(c)
    if gs.addMessage then
        gs.addMessage(string.format("%s 募得一团%s（%d 人），部曲共 %d 人。",
            tostring(c.name), def.name, add, newTotal), "system", true)
    end
    print(string.format("[Host] %s 募 %s（%d 人，花 %d 金），共 %d 人",
        tostring(c.name), def.name, add, cost, newTotal))
    return true, string.format("募得%s一团（%d 人），共 %d 人",
        def.name, add, newTotal)
end

--- 遣散一团
---@param gs table
---@param c table
---@param unitId string
---@return boolean ok
---@return string msg
function M.dismiss(gs, c, unitId)
    local host = c and c.personal and c.personal.host
    if not host or not host[unitId] then return false, "没有这个兵种" end
    local Units = require("data.Units")
    local def = Units.defs[unitId]
    host[unitId] = host[unitId] - 1
    if host[unitId] <= 0 then host[unitId] = nil end
    if gs.addMessage then
        gs.addMessage(string.format("%s 遣散一团%s。",
            tostring(c.name), def and def.name or unitId), "system", true)
    end
    return true, string.format("已遣散%s一团", def and def.name or unitId)
end

--- 月度结算：发饷；发不出就逃兵
---   逃兵按比例：发不出全额 → 走一半（按团数向上取整）
---@param gs table
---@return table stats { paid, deserted }
function M.processMonth(gs)
    local stats = { paid = 0, deserted = 0 }
    if not gs then return stats end

    local function settle(c)
        local host = c and c.personal and c.personal.host
        if not host or next(host) == nil then return end

        local due = M.upkeepTotal(c)
        local gold = c.personal.gold or 0
        if gold >= due then
            c.personal.gold = gold - due
            c.personal.hostMorale = math.min(100, (c.personal.hostMorale or 80) + 2)
            stats.paid = stats.paid + 1
        else
            -- 发不出饷：付得起多少算多少，其余逃兵
            c.personal.gold = 0
            c.personal.hostMorale = math.max(0, (c.personal.hostMorale or 80) - 25)
            -- 每个兵种走一团
            local fled = {}
            for unitId in pairs(host) do fled[#fled + 1] = unitId end
            for _, unitId in ipairs(fled) do
                host[unitId] = host[unitId] - 1
                if host[unitId] <= 0 then host[unitId] = nil end
                stats.deserted = stats.deserted + 1
            end
            if gs.addMessage then
                gs.addMessage(string.format("%s 发不出军饷，部曲逃散！",
                    tostring(c.name)), "warning", true)
            end
            print(string.format("[Host] %s 欠饷，逃散 %d 团", tostring(c.name), #fled))
        end
    end

    local Context = require("core.PlayerContext")
    local me = Context.getPerson(gs)
    if me and me.isWanderer then settle(me) end
    for _, c in ipairs(gs.wanderers or {}) do
        if not me or c.id ~= me.id then
            Context.ensurePerson(gs, c)
            settle(c)
        end
    end
    return stats
end

--- 部曲摘要（给 UI）
---@param c table
---@return string
function M.summary(c)
    local total = M.totalOf(c)
    if total <= 0 then return "无部曲" end
    local upkeep = M.upkeepTotal(c)
    return string.format("%d 人 · 月饷 %.1f 金", total, upkeep)
end

-- =========================================================================
-- 模组开关（2026-11-15）：侠客部曲**归属「人物与官制」**（模组 100007）
--   关掉后：不能招募/解散部曲，月结不发月饷（也就不会逃亡）。
-- =========================================================================

---@return boolean
function M.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "people")
    if not okOn then return true end
    return on == true
end

local function makeDisabled()
    local proxy = {}
    for k, v in pairs(M) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end
    -- 数值/容量：0
    proxy.unitSize = function() return 0 end
    proxy.recruitCost = function() return 0 end
    proxy.upkeepOf = function() return 0 end
    proxy.capacityOf = function() return 0 end
    proxy.totalOf = function() return 0 end
    proxy.upkeepTotal = function() return 0 end
    -- 查询
    proxy.detailOf = function() return {} end
    proxy.recruitOptions = function() return {} end
    proxy.summary = function() return "（人物模块未启用）" end
    proxy.applyLoss = function() end
    -- 动作：明确失败
    local function refuse() return false, "人物模块未启用" end
    proxy.recruit = refuse
    proxy.dismiss = refuse
    -- 月结：不发月饷
    proxy.processMonth = function() end

    return proxy
end

if not M.isEnabled() then
    print("[WandererHost] 人物模组未启用 → 空代理模式（无部曲）")
    return makeDisabled()
end

return M
