-- 建筑实体、施工队列与维护事务；查询不扣款，效果只由现有经济/战斗/研究消费。
local Catalog = require("data.Buildings")
-- 2026-11-16：LocalFinance 已拆进人物模组 100007 —— 不能顶层 require。
--   改成懒加载：建筑模组可以脱离人物单独启用（只是扣不了钱，会明确报错）。
--   拿不到财政模块时，所有付款操作返回失败而不是静默成功
--   —— 否则会凭空白得一座建筑。
local Finance_
local FinanceFallback_
--- 取财政模块；缺失时返回一个"所有付款都明确失败"的替身，
--- 保证 getFinance().debit(...) 不会崩，而是返回 false（建筑就建不成，而不是白送）。
local function getFinance()
    if Finance_ == nil then
        local ok, mod = pcall(require, "systems.LocalFinance")
        Finance_ = (ok and type(mod) == "table") and mod or false
    end
    if Finance_ then return Finance_ end
    if not FinanceFallback_ then
        local no = function() return false, "财政模组未启用，无法付款" end
        FinanceFallback_ = {
            authorize = no,
            debit = no,
            payment = function() return false end,
            reconcile = function() return 0 end,
            appointment = function() return nil end,
            current = function() return nil end,
            scope = function() return {} end,
        }
    end
    return FinanceFallback_
end
-- effects() 每月被 2000+ 省各调一次，其中的静态省份表与时间状态提到模块级，
--   避免逐省 pcall(require)（市舶司分支每省每月走两次）。
local Provinces = require("data.Provinces")
local TimeSystem = require("core.TimeSystem")
local MonthWork = require("core.MonthWork")
local Buildings = {}

local function key(id) return string.format("%.0f", id) end
local function month(t)
    t = t or TimeSystem.getState()
    return math.floor(t.year * 12 + t.month)
end
local function clamp(v, low, high) return math.max(low, math.min(high, v)) end

---@param gs table
function Buildings.ensure(gs)
    gs.buildingState = gs.buildingState or { version = 1 }
    local s = gs.buildingState
    s.provinces = s.provinces or {}
    s.accounts = s.accounts or {}
    s.history = s.history or {}
end

---@param gs table
---@param pid number
---@return table
function Buildings.get(gs, pid)
    Buildings.ensure(gs)
    local provinces = gs.buildingState.provinces
    local id = key(pid)
    provinces[id] = provinces[id] or { buildings = {}, autoMaintain = false,
        maintenanceLimit = Catalog.maintenanceLimit, reserve = Catalog.reserve }
    local state = provinces[id]
    state.buildings = state.buildings or {}
    state.maintenanceLimit = state.maintenanceLimit or Catalog.maintenanceLimit
    state.reserve = state.reserve or Catalog.reserve
    return state
end

local function history(gs, pid, text, t)
    Buildings.ensure(gs)
    gs.buildingState.history[#gs.buildingState.history + 1] = { provinceId = pid, month = month(t), text = text }
end

---@param gs table
---@param actorId number|nil
---@param pid number
---@return boolean, string|nil, table|nil
function Buildings.canManage(gs, actorId, pid, accountId)
    local ok, reason, payer = getFinance().authorize(gs, actorId, pid, accountId)
    if not ok then return false, reason, nil end
    if gs.battles and gs.battles[pid] then return false, "正在交战，不能施工或维修", nil end
    return true, nil, payer
end

---@param gs table
---@param fid? number
---@return table[]
function Buildings.listProvinces(gs, fid)
    local out = {}
    -- 有国家时走该国省名单：避免扫全图（旧大陆 2457 省里仅约 200 可玩）。
    -- 名单可能含已不属于该国的省，仍逐个核对 ownerId；顺序与全表扫描按 id 升序一致。
    local roster = fid and gs.factionProvinces and gs.factionProvinces[fid]
    if roster and #roster > 0 then
        for _, pid in ipairs(roster) do
            local p = gs.provinces and gs.provinces[pid]
            if p and p.ownerId and not p.isWasteland and p.ownerId == fid then
                out[#out + 1] = p
            end
        end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end
    for id, p in pairs(gs.provinces or {}) do
        if p.ownerId and not p.isWasteland and (not fid or p.ownerId == fid) then
            out[#out + 1] = p
        end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

---@return table<string, number>
local function account(gs, payer)
    Buildings.ensure(gs)
    -- 保留旧national的数字国家字符串键；local单独账，国账不重复算地方维护。
    local id = payer.kind == "local" and payer.id or key(payer.factionId)
    gs.buildingState.accounts[id] = gs.buildingState.accounts[id] or { construction = 0, repairs = 0, upkeep = 0 }
    return gs.buildingState.accounts[id]
end

--- 该省能建几座建筑 + 已建几座（2026-10-26 槽位系统）
---@param gs table
---@param pid number
---@return number slots 总槽位
---@return number used 已占用
function Buildings.slotUsage(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    local slots = Catalog.slotsFor and Catalog.slotsFor(p and p.terrain) or 4
    local used = 0
    local s = gs and gs.buildingState
    local state = s and s.provinces and s.provinces[key(pid)]
    if state and state.buildings then
        for _, b in pairs(state.buildings) do
            if b then used = used + 1 end
        end
    end
    return slots, used
end

---@param gs table
---@param actorId number
---@param pid number
---@param defId string
---@return boolean, string|nil
function Buildings.build(gs, actorId, pid, defId, accountId)
    local ok, reason, payer = Buildings.canManage(gs, actorId, pid, accountId)
    if not ok then return false, reason end
    local def = Catalog.get(defId)
    if not def then return false, "建筑类型不存在" end
    local state = Buildings.get(gs, pid)
    if state.queue then return false, "此省已有施工任务（建设与修复共用一个施工位）" end
    if state.buildings[defId] then return false, "本省已建此建筑；首版每种一座" end
    -- 2026-10-26 槽位限制：地形决定这块地能建几座（沙漠 2 / 农田 6）
    local slots, used = Buildings.slotUsage(gs, pid)
    if used >= slots then
        return false, string.format("本地设施已满（%d / %d 槽，由地形决定）", used, slots)
    end
    if not getFinance().debit(gs, payer.id, def.cost, "建设" .. def.name) then return false, "所选公库不足，不能从其他公库或私库代扣" end
    local ledger = account(gs, payer)
    ledger.construction = ledger.construction + def.cost
    state.queue = { kind = "build", buildingId = def.id, months = def.months, progress = 0,
        lastMonth = month(), payerId = payer.factionId, payerAccountId = payer.id,
        cost = def.cost, ownerId = payer.factionId }
    history(gs, pid, "开始建设" .. def.name .. "，公库预付" .. def.cost .. "金")
    print(string.format("[Buildings] 省%s建设%s，费用%.2f，工期%d月", key(pid), def.name, def.cost, def.months))
    return true, "已排队施工，下个月开始推进"
end

--- 升级建筑（2026-10-26）
---   只有带 levels 的建筑能升级（集市 / 水利 / 衙署）。
---   费用与工期取**目标等级**的 cost/months（levels[i] 是该级要再花的钱）。
---@param gs table
---@param actorId number
---@param pid number
---@param defId string
---@param accountId number|nil
---@return boolean, string|nil
function Buildings.upgrade(gs, actorId, pid, defId, accountId)
    local ok, reason, payer = Buildings.canManage(gs, actorId, pid, accountId)
    if not ok then return false, reason end
    local def = Catalog.get(defId)
    if not def then return false, "建筑类型不存在" end
    if not def.levels then return false, def.name .. "没有等级，不能升级" end
    local state = Buildings.get(gs, pid)
    if state.queue then return false, "此省已有施工任务（建设/升级/修复共用一个施工位）" end
    local b = state.buildings[defId]
    if not b then return false, "本省尚未建造" .. def.name end
    local cur = math.max(1, math.floor(b.level or 1))
    local maxLv = #def.levels
    if cur >= maxLv then return false, string.format("%s 已是最高等级（%d 级）", def.name, maxLv) end
    local nextLv = cur + 1
    local target = def.levels[nextLv]
    if not target then return false, "目标等级不存在" end

    local cost, months = target.cost, target.months
    if not getFinance().debit(gs, payer.id, cost, "升级" .. def.name) then
        return false, "所选公库不足，不能从其他公库或私库代扣"
    end
    local ledger = account(gs, payer)
    ledger.construction = ledger.construction + cost
    state.queue = {
        kind = "upgrade", buildingId = def.id, targetLevel = nextLv,
        months = months, progress = 0, lastMonth = month(),
        payerId = payer.factionId, payerAccountId = payer.id,
        cost = cost, ownerId = payer.factionId,
    }
    history(gs, pid, string.format("开始升级%s → %s（%d 级），公库预付%d金",
        def.name, target.name or def.name, nextLv, cost))
    print(string.format("[Buildings] 省%s升级%s %d→%d，费用%.2f，工期%d月",
        key(pid), def.name, cur, nextLv, cost, months))
    return true, string.format("已排队升级到 %d 级，下个月开始推进", nextLv)
end

--- 该建筑当前的等级信息（给 UI 用）
---@param gs table
---@param pid number
---@param defId string
---@return table|nil info {level, maxLevel, name, nextName, nextCost, nextMonths, canUpgrade}
function Buildings.levelInfo(gs, pid, defId)
    local def = Catalog.get(defId)
    if not def then return nil end
    local state = Buildings.get(gs, pid)
    local b = state.buildings[defId]
    if not b then return nil end
    local cur = math.max(1, math.floor(b.level or 1))
    local maxLv = def.levels and #def.levels or 1
    local curDef = (def.levels and def.levels[cur]) or def
    local nxt = (def.levels and def.levels[cur + 1]) or nil
    return {
        level = cur,
        maxLevel = maxLv,
        name = curDef.name or def.name,
        nextName = nxt and (nxt.name or def.name) or nil,
        nextCost = nxt and nxt.cost or nil,
        nextMonths = nxt and nxt.months or nil,
        canUpgrade = (nxt ~= nil),
    }
end

---@param gs table
---@param actorId number
---@param defId string
---@return table
function Buildings.batchBuild(gs, actorId, defId)
    local payer = getFinance().current(gs, actorId)
    local def = Catalog.get(defId)
    local stats = { started = 0, skipped = 0, cost = 0 }
    if not payer or not def then stats.reason = "没有所选公库管辖权或建筑不存在"; return stats end
    -- 单次批量最多300金，留100金所选公库储备；严格只遍历当前账户scope。
    local budget = math.min(300, math.max(0, (payer.gold or 0) - Catalog.reserve))
    for _, p in ipairs(getFinance().scope(gs, actorId)) do
        if stats.cost + def.cost <= budget then
            local ok = Buildings.build(gs, actorId, p.id, defId)
            if ok then stats.started = stats.started + 1; stats.cost = stats.cost + def.cost
            else stats.skipped = stats.skipped + 1 end
        else stats.skipped = stats.skipped + 1 end
    end
    stats.reason = string.format("批量排队%d省，跳过%d省，支出%.2f金（单次上限300、保留100）", stats.started, stats.skipped, stats.cost)
    return stats
end

local function repairQuote(def, building)
    local missing = 100 - building.condition
    return math.ceil(def.cost * missing / 200), math.max(1, math.ceil(def.months * missing / 100)), missing
end

local function queueRepair(gs, pid, defId, payer, t, maxBudget)
    local state = Buildings.get(gs, pid)
    local def, b = Catalog.get(defId), state.buildings[defId]
    if not def or not b then return false, "尚未建此建筑" end
    if state.queue then return false, "已有建设或修复任务" end
    if b.condition >= 100 then return false, "建筑完好，不需要修复" end
    local cost, months, amount = repairQuote(def, b)
    if maxBudget then maxBudget = math.floor(maxBudget) end
    if maxBudget and cost > maxBudget then
        amount = math.min(amount, math.floor(maxBudget * 200 / def.cost))
        if amount <= 0 then return false, "本月自动修复预算不足" end
        cost = math.ceil(def.cost * amount / 200)
        months = math.max(1, math.ceil(def.months * amount / 100))
    end
    if not getFinance().debit(gs, payer.id, cost, "修复" .. def.name) then return false, "所选公库不足以修复，不能从其他账户代扣" end
    local ledger = account(gs, payer)
    ledger.repairs = ledger.repairs + cost
    state.queue = { kind = "repair", buildingId = defId, months = months, progress = 0,
        amount = amount, cost = cost, payerId = payer.factionId, payerAccountId = payer.id,
        ownerId = gs.provinces[pid].ownerId, lastMonth = month(t) }
    history(gs, pid, "开始修复" .. def.name .. "，费用" .. cost .. "金", t)
    return true, "已开始修复，完整度随施工完成恢复"
end

---@param gs table
---@param actorId number
---@param pid number
---@param defId string
function Buildings.repair(gs, actorId, pid, defId, accountId)
    local ok, reason, payer = Buildings.canManage(gs, actorId, pid, accountId)
    if not ok then return false, reason end
    return queueRepair(gs, pid, defId, payer)
end

---@param gs table
---@param actorId number
---@param pid number
---@param enabled boolean
function Buildings.setMaintenance(gs, actorId, pid, enabled, accountId)
    local ok, reason, payer = Buildings.canManage(gs, actorId, pid, accountId)
    if not ok then return false, reason end
    local state = Buildings.get(gs, pid)
    local ap = getFinance().appointment(gs, pid)
    state.autoMaintain = enabled == true
    state.managerFactionId = payer.factionId
    state.managerActorId, state.managerAccountId = actorId, payer.id
    -- 任命绑定地方机构的任期；国君管理local也不能把旧县令自动授权延续到新任。
    state.managerAppointmentId = ap and ap.id or nil
    history(gs, pid, enabled and "开启自动维护：每省每月10金、全国修复最多50金，保留100金储备" or "关闭自动维护")
    return true, enabled and "已开启有限预算自动修复；正常维护仍按实付运行" or "已关闭自动修复"
end

---@param gs table
---@param actorId number
---@param enabled boolean
function Buildings.batchMaintenance(gs, actorId, enabled)
    local payer = getFinance().current(gs, actorId)
    local count = 0
    if not payer then return false, "没有所选公库建设维护权限" end
    for _, p in ipairs(getFinance().scope(gs, actorId)) do
        if Buildings.setMaintenance(gs, actorId, p.id, enabled) then count = count + 1 end
    end
    return true, string.format("已对%d省%s自动维护", count, enabled and "开启" or "关闭")
end

---@param gs table
---@param pid number
---@return table
function Buildings.effects(gs, pid)
    ---@type table<string, number>
    local totals = { gold = 0, food = 0, defense = 0, research = 0, upkeep = 0,
                     orderBonus = 0, popCap = 0, recruit = 0, morale = 0, moodFlat = 0 }
    local s = gs.buildingState
    local state = s and s.provinces and s.provinces[key(pid)]
    if not state then return totals end
    for _, def in ipairs(Catalog.list) do
        local b = state.buildings[def.id]
        if b and b.active ~= false then
            local ratio = clamp(b.condition or 100, 0, 100) / 100
            -- 2026-10-26 等级支持：有 levels 的建筑，产出/效果取**该等级的最终值**；
            --   单级建筑（无 levels）取 def 自身。两种写法在下面统一成 `eff`。
            local eff = (def.levels and Catalog.levelOf(def.id, b.level or 1)) or def
            totals.gold = totals.gold + (eff.gold or 0) * ratio
            totals.food = totals.food + (eff.food or 0) * ratio
            totals.defense = totals.defense + (eff.defense or 0) * ratio
            totals.research = totals.research + (eff.research or 0) * ratio
            totals.upkeep = totals.upkeep + def.upkeep
            -- 2026-10-25：衙署等"治安恢复"类建筑（按完整度折算）
            if eff.orderBonus then
                totals.orderBonus = totals.orderBonus + eff.orderBonus * ratio
            end
            -- 2026-10-26 新增通道（扩充建筑种类）
            if eff.popCap then
                totals.popCap = totals.popCap + eff.popCap * ratio
            end
            if eff.recruit then
                totals.recruit = totals.recruit + eff.recruit * ratio
            end
            if eff.morale then
                totals.morale = totals.morale + eff.morale * ratio
            end
            if eff.moodFlat then
                totals.moodFlat = totals.moodFlat + eff.moodFlat * ratio
            end
            -- 市舶司：按**相邻省数**加金（沿海/交通枢纽收益更高）
            if def.tradeGold then
                local static = Provinces.byId and Provinces.byId[pid]
                local nb = static and static.neighbors and #static.neighbors or 0
                totals.gold = totals.gold + nb * ratio
            end
        end
    end
    return totals
end

---@param gs table
---@param p table
---@param t? table
---@return number, number
function Buildings.economicBonus(gs, p, t)
    local e = Buildings.effects(gs, p.id)
    return e.gold, e.food
end

---@param gs table
---@param fid number
---@return number
function Buildings.maintenanceCost(gs, fid)
    local s = gs.buildingState
    if not s then return 0 end
    local ledger = s.accounts and s.accounts[key(fid)]
    if s.lastMonth == month() then return ledger and ledger.monthUpkeep or 0 end
    local cost = 0
    for id in pairs(s.provinces or {}) do
        local pid = tonumber(id)
        local p = gs.provinces[pid]
        local payer = p and getFinance().payment(gs, pid)
        if payer and payer.kind == "national" and payer.factionId == fid then
            cost = cost + Buildings.effects(gs, pid).upkeep
        end
    end
    return cost
end

---@param gs table
---@param pid number
---@return number
function Buildings.defenseMultiplier(gs, pid)
    return 1 + Buildings.effects(gs, pid).defense
end

---@param gs table
---@param fid number
---@return number
function Buildings.researchBonus(gs, fid)
    local total = 0
    for id in pairs(gs.buildingState and gs.buildingState.provinces or {}) do
        local pid = tonumber(id)
        local p = gs.provinces[pid]
        if p and not p.isWasteland and (p.occupiedBy or p.ownerId) == fid then
            total = total + Buildings.effects(gs, pid).research
        end
    end
    return math.min(Catalog.researchCap, total)
end

--- 建筑状态变化 → 只失效该省的收入缓存（建筑只影响本省）。
--- 运行期 require，避免 BuildingSystem↔EconomySystem 顶部循环依赖。
---@param gs table
---@param pid any
local function touch(gs, pid)
    if not gs or pid == nil then return end
    require("systems.EconomySystem").dropProvince(gs, pid)
end

---@param gs table
---@param pid number
---@param amount number
---@param reason string
---@return number
function Buildings.damage(gs, pid, amount, reason)
    if type(amount) ~= "number" or amount <= 0 or amount ~= amount or amount == math.huge then return 0 end
    local s = gs.buildingState
    local state = s and s.provinces and s.provinces[key(pid)]
    if not state then return 0 end
    local count = 0
    for _, def in ipairs(Catalog.list) do
        local b = state.buildings[def.id]
        if b then
            b.condition = clamp((b.condition or 100) - amount, 0, 100)
            if b.condition == 0 then b.active = false end
            count = count + 1
        end
    end
    if count > 0 then
        touch(gs, pid)
        history(gs, pid, string.format("战损：%s，%d座建筑完整度-%g", reason or "交战", count, amount))
        print(string.format("[Buildings] 省%s战损%d座，完整度-%g", key(pid), count, amount))
    end
    return count
end

---@param gs table
---@param t table
---@return table
function Buildings.processMonth(gs, t)
    Buildings.ensure(gs)
    local reconciled = getFinance().reconcile(gs)
    local s, now = gs.buildingState, month(t)
    -- 记录本月实际变化的省；结束时只失效这些省的缓存，不连累其它省。
    local dirtyPids = {}
    if s.lastMonth == now then return { duplicate = true, completed = 0, upkeep = 0, repairs = 0, cancelled = tonumber(reconciled.cancelled) or 0 } end
    local ids = {}
    for id in pairs(s.provinces) do ids[#ids + 1] = tonumber(id) end
    table.sort(ids)
    ---@type table<string, number>
    local stats = { completed = 0, upkeep = 0, repairs = 0, cancelled = tonumber(reconciled.cancelled) or 0 }
    for _, ledger in pairs(s.accounts) do ledger.monthUpkeep = 0; ledger.monthRepairs = 0 end
    local repairSpent = {}
    for _, pid in ipairs(ids) do
        local state, p = Buildings.get(gs, pid), gs.provinces[pid]
        if p then
            local payer = getFinance().payment(gs, pid)
            local battle = gs.battles and gs.battles[pid]
            local q = state.queue
            if q then
                if p.ownerId ~= q.ownerId then
                    -- Finance.reconcile已按稳定payerAccountId退款；缺失付款机构的异常档只暂停，不吞钱。
                    state.pauseReason = "正式归属变化，付款账户退款待处理"
                elseif not battle and (p.occupiedBy or p.ownerId) == q.ownerId and q.lastMonth < now then
                    q.lastMonth = now
                    q.progress = q.progress + 1
                    if q.progress >= q.months then
                        if q.kind == "build" then
                            state.buildings[q.buildingId] = { level = 1, condition = 100, active = true }
                        elseif q.kind == "upgrade" then
                            -- 2026-10-26：升级完成 → 提升等级（效果由 effects() 按等级取值）
                            local b = state.buildings[q.buildingId]
                            if b then
                                b.level = math.max(b.level or 1, q.targetLevel or 2)
                                -- 升级顺带把完整度拉满（相当于翻修）
                                b.condition = 100
                            end
                        else
                            local b = state.buildings[q.buildingId]
                            if b then b.condition = math.min(100, b.condition + q.amount) end
                        end
                        local doneName = Catalog.get(q.buildingId)
                        local lvTag = ""
                        if q.kind == "upgrade" and q.targetLevel then
                            lvTag = string.format("（%d 级）", q.targetLevel)
                        end
                        history(gs, pid, "施工完成：" .. (doneName and doneName.name or "?") .. lvTag, t)
                        state.queue = nil; stats.completed = stats.completed + 1
                        dirtyPids[pid] = true
                    end
                end
            end
            -- 本月正常维护先实付，再决定建筑是否运行；缺钱只停用和缓慢失修，不负余额。
            for _, def in ipairs(Catalog.list) do
                local b = state.buildings[def.id]
                if b then
                    if payer and b.condition > 0 and getFinance().debit(gs, payer.id, def.upkeep, "正常维护" .. def.name) then
                        local ledger = account(gs, payer)
                        ledger.upkeep = ledger.upkeep + def.upkeep
                        ledger.monthUpkeep = (ledger.monthUpkeep or 0) + def.upkeep
                        stats.upkeep = stats.upkeep + def.upkeep
                        -- 从停用恢复为启用也是状态变化：效果会重新计入收入，必须失效该省缓存。
                        if b.active == false then dirtyPids[pid] = true end
                        b.active = true; b.lastPaidMonth = now
                    else
                        b.active = false
                        if b.condition > 0 then b.condition = math.max(0, b.condition - 1); dirtyPids[pid] = true end
                    end
                end
            end
        end
        MonthWork.checkpoint("building.upkeep")
    end
    -- 先付全国所有正常维护，再分配可选修复预算；不让后面的省费侵蚀修复储备。
    for _, pid in ipairs(ids) do
        local state, p = Buildings.get(gs, pid), gs.provinces[pid]
        local payer = p and getFinance().payment(gs, pid)
        local battle = gs.battles and gs.battles[pid]
        state.pauseReason = nil
        if not p then state.pauseReason = "省份不存在"
        elseif state.queue and p.ownerId ~= state.queue.ownerId then state.pauseReason = "正式归属变化，待月结取消与退款"
        elseif battle then state.pauseReason = "正在交战"
        elseif p.occupiedBy and p.occupiedBy ~= p.ownerId then state.pauseReason = "敌方占领，施工与自动修复暂停"
        end
        -- 自动维护仅本国正式领土；敌占与战斗中暂停，不自动开新建筑。
        local sameAccount = payer and (not state.managerAccountId or state.managerAccountId == payer.id)
        if p and state.autoMaintain and payer and sameAccount and p.ownerId == payer.factionId and not battle and not state.queue then
            local used = repairSpent[payer.factionId] or 0
            for _, def in ipairs(Catalog.list) do
                local b = state.buildings[def.id]
                if b and b.condition < 100 then
                    local budget = math.min(state.maintenanceLimit, 50 - used, math.max(0, (payer.gold or 0) - state.reserve))
                    if budget > 0 and queueRepair(gs, pid, def.id, payer, t, budget) then
                        local spent = state.queue.cost
                        repairSpent[payer.factionId] = used + spent
                        account(gs, payer).monthRepairs = (account(gs, payer).monthRepairs or 0) + spent
                        stats.repairs = stats.repairs + spent
                        dirtyPids[pid] = true
                    else state.pauseReason = "自动修复暂停：本月预算或公库储备不足" end
                    break
                end
            end
        end
        MonthWork.checkpoint("building.repair")
    end
    s.lastMonth = now
    s.lastStats = stats
    -- 只失效本月真正动过的省。
    for pid in pairs(dirtyPids) do
        touch(gs, pid)
        MonthWork.checkpoint("building.dirty")
    end
    if stats.completed > 0 or stats.upkeep > 0 or stats.repairs > 0 then
        print(string.format("[Buildings] 月序%s完工%d，维护%.2f金，自动修复%.2f金", key(now), stats.completed, stats.upkeep, stats.repairs))
    end
    return stats
end

---@param gs table
---@param pid number
---@return string
function Buildings.summary(gs, pid)
    local state = Buildings.get(gs, pid)
    local lines = {}
    for _, def in ipairs(Catalog.list) do
        local b = state.buildings[def.id]
        if b then lines[#lines + 1] = string.format("%sⅠ · 完整度 %.0f%% · %s", def.name, b.condition or 100, b.active == false and "停用" or "运行") end
    end
    if #lines == 0 then lines[1] = "暂无建筑" end
    if state.queue then
        local q = state.queue
        lines[#lines + 1] = string.format("%s%s：%d/%d月", q.kind == "repair" and "修复" or "建设", Catalog.get(q.buildingId).name, q.progress, q.months)
    end
    local p = gs.provinces and gs.provinces[pid]
    ---@type string|nil
    local paused = nil
    if p and state.queue and p.ownerId ~= state.queue.ownerId then paused = "正式归属变化，待月结取消与退款"
    elseif gs.battles and gs.battles[pid] then paused = "正在交战"
    elseif p and p.occupiedBy and p.occupiedBy ~= p.ownerId then paused = "敌方占领，施工与自动修复暂停" end
    if paused then lines[#lines + 1] = "暂停原因：" .. paused
    elseif state.autoMaintain and not state.queue and state.pauseReason == "自动修复暂停：本月预算或公库储备不足" then
        lines[#lines + 1] = "上次月结：自动修复预算或公库储备不足（下月重试）"
    end
    lines[#lines + 1] = state.autoMaintain and "自动维护：开（每省10金/月、全国修复50金/月，留100金）" or "自动维护：关"
    return table.concat(lines, "\n")
end

-- =========================================================================
-- 模组开关（2026-11-14）：关掉「建筑与营造」后整个建筑玩法不参与结算
--
--   关掉后：
--     ① 本节返回空代理 → 经济/军事/科研/治安/考课/建筑面板 一行都不用改
--     ② 建筑加成一律按"没有建筑"处理（见 EMPTY_RET 的中性值表）
--     ③ 存档里的 gs.buildingState **原样保留** —— 重新启用后已有的建筑自动恢复
--        （与政策模块同一口径：关模组 = 暂时不玩这套，不是删数据）
--
--   ⚠️ 返回类型必须逐个对（这里最容易写错）：
--        effects()            → 空结构体（**不是空表**：调用方直接读 .gold/.popCap 等字段）
--        economicBonus()      → 两个 0（金, 粮）
--        defenseMultiplier()  → 1（乘法，1 = 无加成）
--        researchBonus()      → 0（**加法**，不是 1）
--        maintenanceCost()    → 0
--        slotUsage()          → 两 0
-- =========================================================================

---@return boolean
function Buildings.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "buildings")
    if not okOn then return true end
    return on == true
end

--- 省面板要不要显示建筑区块（按钮 + 建筑列表）。
---   由**模组自己声明**，核心 UI 只照做 —— 这样关掉模组时核心不需要写
---   "如果模组关了就不显示"的特判，显示规则归模组所有。
---   ⚠️ 转发层（scripts/systems/BuildingSystem.lua）在模组缺失时会返回 nil，
---      调用方必须判空。
---@return table { showButton = boolean, showList = boolean }
function Buildings.provincePanel()
    return { showButton = true, showList = true }
end

--- 空的建筑效果结构体。**字段必须与真 effects() 完全一致**，
---   否则调用方读到 nil 再做算术会直接崩。
local function emptyEffects()
    return { gold = 0, food = 0, defense = 0, research = 0, upkeep = 0,
             orderBonus = 0, popCap = 0, recruit = 0, morale = 0, moodFlat = 0 }
end

local function makeDisabled()
    local proxy = {}
    for k, v in pairs(Buildings) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 查询类
    proxy.effects = emptyEffects
    proxy.economicBonus = function() return 0, 0 end
    proxy.defenseMultiplier = function() return 1 end
    proxy.researchBonus = function() return 0 end
    proxy.maintenanceCost = function() return 0 end
    --- 槽位 = f(地形)，**不是**建筑加成。关掉建筑后"这地能盖几座"这个地形属性仍然成立，
    ---   所以照常从 Catalog.slotsFor 取；used 必须是 0（一座都没启用）。
    proxy.slotUsage = function(gs, pid)
        local p = gs and gs.provinces and gs.provinces[pid]
        local slots = Catalog.slotsFor and Catalog.slotsFor(p and p.terrain) or 4
        return slots, 0
    end

    -- 结构查询：给"空但形状正确"的结果，面板/UI 照常能画
    proxy.listProvinces = function() return {} end
    proxy.levelInfo = function() return nil end
    proxy.canManage = function() return false, "建筑模块未启用", nil end

    --- get() 曾会**懒创建**省份建筑状态。关掉时返回一份临时空状态，
    ---   不写回 gs.buildingState（避免关闭期间污染存档）。
    proxy.get = function()
        return { buildings = {}, autoMaintain = false,
                 maintenanceLimit = Catalog.maintenanceLimit, reserve = Catalog.reserve }
    end

    -- 写入类：明确失败（调用方都判 ok，不会静默成功）
    local function refuse() return false, "建筑模块未启用" end
    proxy.build = refuse
    proxy.upgrade = refuse
    proxy.repair = refuse
    proxy.setMaintenance = refuse
    proxy.batchBuild = function() return { started = 0, skipped = 0, cost = 0, reason = "建筑模块未启用" } end
    proxy.batchMaintenance = function() return false, "建筑模块未启用" end
    proxy.damage = function() end

    -- 月结：不跑施工/维护
    proxy.processMonth = function() end
    -- ensure：保持存档结构存在（关掉后开回来不用迁移），但**不做任何事**
    proxy.ensure = function(gs)
        if gs and gs.buildingState == nil then gs.buildingState = { version = 1 } end
    end
    -- 说明文字：面板若被别处打开，给一句明确的话而不是 nil
    proxy.summary = function() return "（建筑模块未启用）" end

    return proxy
end

if not Buildings.isEnabled() then
    print("[BuildingSystem] 建筑模组未启用 → 空代理模式（加成按无建筑处理，存档中的建筑保留）")
    return makeDisabled()
end

return Buildings
