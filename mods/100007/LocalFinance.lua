-- 地方公库属于公共机构，不属于县令；只借鉴已核规则，自写财政/授权事务。
-- 税仍由原经济系统全国结算一次。本批地方资金仅来自显式拨款，不复制私库/国库。
local Context = require("core.PlayerContext")
-- 逐省调用的函数不能每省 require 一次（governorTaxBonus 被 107 省 × 24 国调用）
local GameConfig_ = require("config.GameConfig")
local Finance = {}
-- 只缓存纯结构迁移是否已做，弱键不保留旧局；资格每次仍读当前人物/归属。
local prepared = setmetatable({}, { __mode = "k" })

--- 地方官账户玩法是否启用（跟「人物与官制」）。
---   🔴 2026-11-15：人物关闭时**只关"地方官管账"，不关国库**。
---     国库是建筑/职业/AI 的付款基础，必须保留。
---   关掉后：不能任命/罢免县令、不能拨款上缴、不能选账；本地公库对 payment() 不可见。
local function localOfficerOn()
    local okF, Features = pcall(require, "core.Features")
    if not okF or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "people")
    if not okOn then return true end
    return on == true
end

local function finite(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end
local function entityId(v)
    local n = tonumber(v)
    return n and finite(n) and n > 0 and n == math.floor(n) and n or nil
end
local function key(v) return string.format("%.0f", v) end
local function nationalId(fid) return "national:" .. key(fid) end
local function localId(fid, pid) return "local:" .. key(fid) .. ":" .. key(pid) end
local function now()
    local t = require("core.TimeSystem").getState()
    return math.floor(t.year * 12 + t.month)
end

-- JSON数字的2.0与字符串ID的2.0统一成2；账户ID不靠tostring浮点数拼接。
local function parse(accountId)
    if type(accountId) ~= "string" then return nil end
    local f, p = accountId:match("^local:([^:]+):([^:]+)$")
    if f then
        local fid, pid = entityId(f), entityId(p)
        if fid and pid then return localId(fid, pid), fid, pid end
        return nil
    end
    f = accountId:match("^national:([^:]+)$")
    local fid = f and entityId(f)
    if fid then return nationalId(fid), fid, nil end
    return nil
end

---@param gs table
function Finance.ensure(gs)
    if type(gs.localFinanceState) ~= "table" then gs.localFinanceState = { version = 1 } end
    local s = gs.localFinanceState
    s.version = 1
    s.accounts = s.accounts or {}
    s.appointments = s.appointments or {}
    s.history = s.history or {}
    s.selections = s.selections or {}
    s.nextAppointmentId = entityId(s.nextAppointmentId) or 1
    local cached = prepared[gs]
    if cached and cached.state == s and cached.buildings == gs.buildingState then return end
    prepared[gs] = { state = s, buildings = gs.buildingState }
    -- 只补结构/规范键，不发钱，不在普通ensure中改变任何真实钱包。
    local aliases = {}
    for raw, a in pairs(s.accounts) do
        if type(a) == "table" then
            local id, fid, pid = parse(a.id or raw)
            if id and pid then
                a.id, a.kind, a.factionId, a.provinceId = id, "local", fid, pid
                if a.gold == nil then a.gold = 0 end
                a.refundAccountId = nationalId(fid)
                if raw ~= id then aliases[#aliases + 1] = { raw = raw, id = id, account = a } end
            elseif id then
                -- 国库没有第二份持久余额；实际金额始终只有f.gold。
                aliases[#aliases + 1] = { raw = raw }
            end
        end
    end
    for _, item in ipairs(aliases) do
        if item.id and not s.accounts[item.id] then s.accounts[item.id] = item.account end
        s.accounts[item.raw] = nil
    end
    local appointmentAliases = {}
    for raw, a in pairs(s.appointments) do
        if type(a) == "table" then
            local pid = entityId(a.provinceId or raw)
            local fid, actor = entityId(a.factionId), entityId(a.actorId)
            if pid then
                a.provinceId, a.factionId, a.actorId = pid, fid, actor
                a.provinceIds = { pid }
                a.title, a.name = "县令", "县令"
                a.id = entityId(a.id) or s.nextAppointmentId
                s.nextAppointmentId = math.max(s.nextAppointmentId, a.id + 1)
                a.accountId = fid and localId(fid, pid) or nil
                if a.active == nil then a.active = true end
                if raw ~= key(pid) then appointmentAliases[#appointmentAliases + 1] = { raw = raw, id = key(pid), appointment = a } end
            end
        end
    end
    for _, item in ipairs(appointmentAliases) do
        if not s.appointments[item.id] then s.appointments[item.id] = item.appointment end
        s.appointments[item.raw] = nil
    end
    s.selectedActorId = entityId(s.selectedActorId)
    local selected = parse(gs.playerPublicAccountId)
    if selected then gs.playerPublicAccountId = selected end
    for actor, id in pairs(s.selections) do
        local canonical = parse(id)
        if canonical then s.selections[actor] = canonical end
    end
    -- 旧建设预付始终来自国库，不因后来任命县令而改换付款机构。
    for _, b in pairs(gs.buildingState and gs.buildingState.provinces or {}) do
        local q = b.queue
        if q then
            local id = parse(q.payerAccountId)
            local fid = entityId(q.payerId)
            q.payerAccountId = id or (fid and nationalId(fid))
            q.payerId = fid or select(2, parse(q.payerAccountId))
            q.ownerId = entityId(q.ownerId)
        end
        b.managerActorId = entityId(b.managerActorId)
        b.managerAppointmentId = entityId(b.managerAppointmentId)
        if b.managerAccountId then b.managerAccountId = parse(b.managerAccountId) end
    end
end

---@param gs table
---@param accountId string
---@return table|nil
function Finance.resolve(gs, accountId)
    Finance.ensure(gs)
    local id, fid, pid = parse(accountId)
    if not id then return nil end
    local f = gs.factions and gs.factions[fid]
    if not pid then
        if not f then return nil end
        -- 临时proxy供UI/测试统一读取；扣/入账绝不写proxy.gold。
        return { id = id, kind = "national", factionId = fid,
            name = (f.name or key(fid)) .. "国库", gold = f.gold or 0 }
    end
    local a = gs.localFinanceState.accounts[id]
    local p = gs.provinces and gs.provinces[pid]
    if not a or a.closed or not f or not p or p.ownerId ~= fid or p.isWasteland or p.isOcean then return nil end
    a.name = (p.name or ("省" .. key(pid))) .. "公库"
    return a
end

local function record(gs, fields)
    fields.month = now()
    local list = gs.localFinanceState.history
    list[#list + 1] = fields
end

---@param gs table
---@param accountId string
---@param amount number
---@param reason? string
---@return boolean
function Finance.debit(gs, accountId, amount, reason)
    if not finite(amount) or amount < 0 then return false end
    local a = Finance.resolve(gs, accountId)
    if not a or not finite(a.gold) or a.gold < amount then return false end
    local balance = a.gold - amount
    if a.kind == "national" then gs.factions[a.factionId].gold = balance else a.gold = balance end
    if amount > 0 then record(gs, { kind = "debit", accountId = a.id, amount = amount,
        balance = balance, reason = reason or "公共支出" }) end
    return true
end

---@param gs table
---@param accountId string
---@param amount number
---@param reason? string
---@return boolean, number
function Finance.credit(gs, accountId, amount, reason)
    if not finite(amount) or amount < 0 then return false, 0 end
    Finance.ensure(gs)
    local id, fid, pid = parse(accountId)
    if not id then return false, 0 end
    local target = Finance.resolve(gs, id)
    if not target and pid then
        -- 旧地方机构销户/割让：退款稳定返回原国家，而不是新县令或占领者。
        local old = gs.localFinanceState.accounts[id]
        if old then target = Finance.resolve(gs, old.refundAccountId or nationalId(fid)) end
    end
    if not target or not finite(target.gold) or not finite(target.gold + amount) then return false, 0 end
    local balance = target.gold + amount
    if target.kind == "national" then gs.factions[target.factionId].gold = balance else target.gold = balance end
    if amount > 0 then record(gs, { kind = "credit", accountId = target.id, sourceAccountId = id,
        amount = amount, balance = balance, reason = reason or "公共入账" }) end
    return true, amount
end

local function authority(gs, actorId)
    local c = Context.find(gs, entityId(actorId))
    if not c or c.alive == false or c.training_ then return nil, "仅存活在位国君可以执行财政任免与拨款" end
    local f = gs.factions and gs.factions[c.factionId]
    if not f or not Context.isGovernor(gs, c, f.id) then return nil, "仅存活实际国政代理可以执行财政任免与拨款" end
    return f, nil
end

local function district(gs, a)
    local p = a and gs.provinces and gs.provinces[a.provinceId]
    return p and not p.isOcean and not p.isWasteland and p.ownerId == a.factionId and p or nil
end
local function incumbent(gs, a)
    if not a or a.active == false then return nil end
    local c = Context.find(gs, a.actorId)
    local f = gs.factions and gs.factions[a.factionId]
    if not c or c.alive == false or c.training_ or (c.age or 0) < 18
        or c.factionId ~= a.factionId or not f or f.alive == false or not district(gs, a) then return nil end
    return c
end
local function nativeAccount(gs, p)
    if not p or not p.ownerId then return nil end
    -- 🔴 2026-11-15（人物模组关闭）：地方公库属于"官员管账"玩法，跟着人物一起关。
    --   关掉后 nativeAccount 恒 nil → payment() 自动回退国库（不影响建筑/职业/AI 付款）。
    local okF, Features = pcall(require, "core.Features")
    if okF and type(Features) == "table" and type(Features.on) == "function"
        and not Features.on("people") then
        return nil
    end
    local s = gs.localFinanceState
    local a = s and s.accounts and s.accounts[localId(p.ownerId, p.id)]
    return a and not a.closed and district(gs, a) and a or nil
end
local function revoke(gs, a, reason)
    if a.active == false then return end
    a.active, a.endedMonth, a.endReason = false, now(), reason
    -- 罢免同样改变该省县令税收加成 → 只失效这一省。
    require("systems.EconomySystem").dropProvince(gs, a.provinceId)
    record(gs, { kind = "dismiss", appointmentId = a.id, actorId = a.actorId,
        factionId = a.factionId, provinceId = a.provinceId, reason = reason })
end

-- 撤权/销户/退款同时在每次行动和月结重验，不能只依赖尚未接上的死亡/失地回调。
--- 进入批量模式（可嵌套）。批量期间 reconcile 直接跳过，由最外层结束时统一跑一次。
---@param gs table
function Finance.beginBatch(gs)
    gs._financeBatchDepth = (gs._financeBatchDepth or 0) + 1
end

--- 退出批量模式；减到 0 时真正退出（并统一 reconcile 一次）。
---@param gs table
---@return boolean 是否已完全退出（调用方据此决定要不要自己再 reconcile）
function Finance.endBatch(gs)
    local d = (gs._financeBatchDepth or 0) - 1
    if d < 0 then d = 0 end
    gs._financeBatchDepth = d
    return d == 0
end

---@param gs table
---@return table
function Finance.reconcile(gs)
    -- 诊断计数（只读）：用于确认 NPC 决策是否在重复触发全表扫描。
    Finance.reconcileCalls = (Finance.reconcileCalls or 0) + 1
    -- 批量模式（2026-10-20 性能）：批量期间跳过（调用方在结束时统一 reconcile 一次）。
    --   为什么：reconcile 是**全表扫描**（所有账户/任命/建筑队列），单次 ~1.4 ms；
    --   考课时逐人 promote/dismiss → 上百次 → 上百 ms。批量跑一次即可。
    --
    -- ⚠️ 2026-10-21 修：原为布尔 `_financeBatch`，**不支持嵌套** ——
    --   月结（MonthlyTick）开了批量，内部再跑考课（AssessmentSystem）时，
    --   考课结束时把它清成 nil → 外层月结剩下的几百次 reconcile 全部真实执行
    --   （实测 833 次 / 457 ms）。改成**计数器**：谁开的谁减，减到 0 才真正退出。
    if (gs._financeBatchDepth or 0) > 0 then
        return { revoked = 0, closed = 0, cancelled = 0, refunded = 0 }
    end
    Finance.ensure(gs)
    local s = gs.localFinanceState
    local stats = { revoked = 0, closed = 0, cancelled = 0, refunded = 0 }
    for _, a in pairs(s.accounts) do
        if a.kind == "local" then
            if not a.closed and not district(gs, a) then
                a.closed, a.closedMonth, a.closeReason = true, now(), "辖区正式归属变化或不再存在"
                stats.closed = stats.closed + 1
                record(gs, { kind = "close", accountId = a.id, reason = a.closeReason })
            end
            if a.closed and finite(a.gold) and a.gold > 0 then
                -- 若原国家记录缺失则留在关闭机构的托管余额，不能吞钱；恢复后再归还。
                if Finance.credit(gs, a.refundAccountId, a.gold, "旧地方公库销户归还原国库") then a.gold = 0 end
            end
        end
    end
    for _, a in pairs(s.appointments) do
        if a.active ~= false and not incumbent(gs, a) then
            revoke(gs, a, "任职人死亡、离任、历练、迁籍或辖区失效")
            stats.revoked = stats.revoked + 1
        end
    end
    for rawPid, b in pairs(gs.buildingState and gs.buildingState.provinces or {}) do
        local pid = entityId(rawPid)
        local p = pid and gs.provinces and gs.provinces[pid]
        local q = b.queue
        if q and (not p or p.ownerId ~= q.ownerId) then
            local duration = q.months
            if finite(duration) and duration > 0 and finite(q.cost) and finite(q.progress or 0) then
                local refund = q.refunded and 0 or q.cost * math.max(0, math.min(1, (duration - (q.progress or 0)) / duration))
                local ok = q.refunded == true or Finance.credit(gs, q.payerAccountId, refund, "正式转让取消施工，退未施工款")
                if ok then
                    q.refunded = true
                    local id, fid, paidPid = parse(q.payerAccountId)
                    local ledgers = gs.buildingState.accounts
                    local ledger = ledgers and ledgers[paidPid and id or (fid and key(fid))]
                    if ledger then
                        local field = q.kind == "build" and "construction" or "repairs"
                        ledger[field] = (ledger[field] or 0) - refund
                    end
                    record(gs, { kind = "queue_refund", provinceId = pid, accountId = q.payerAccountId,
                        amount = refund, reason = "正式归属变化取消施工，未施工款退回原付款公共机构" })
                    b.queue = nil
                    stats.cancelled, stats.refunded = stats.cancelled + 1, stats.refunded + refund
                end
            end
        end
        if b.autoMaintain then
            local valid = true
            if not p or (b.managerFactionId and b.managerFactionId ~= p.ownerId) then valid = false end
            local ap = pid and s.appointments[key(pid)]
            if b.managerAppointmentId then
                if not ap or ap.id ~= b.managerAppointmentId or not incumbent(gs, ap) then valid = false end
            end
            if b.managerActorId then
                local c = Context.find(gs, b.managerActorId)
                local f = c and gs.factions[c.factionId]
                if not c or c.alive == false or c.training_ or not f or f.alive == false
                    or c.factionId ~= (p and p.ownerId)
                    or (not Context.isGovernor(gs, c, f.id) and not (ap and incumbent(gs, ap) and ap.actorId == c.id)) then valid = false end
            end
            if not valid then
                b.autoMaintain = false
                b.managerAppointmentId, b.managerActorId, b.managerAccountId, b.managerFactionId = nil, nil, nil, nil
                record(gs, { kind = "auto_revoke", provinceId = pid, reason = "旧任期失效，停止自动新支出；既有预付施工保留" })
            end
        end
    end
    return stats
end

---@param gs table
---@param authorityId number
---@param actorId number
---@param pid number
---@return boolean, string|nil
function Finance.appoint(gs, authorityId, actorId, pid)
    if not localOfficerOn() then return false, "人物模块未启用（地方官制已关闭）" end
    Finance.reconcile(gs)
    local f, reason = authority(gs, authorityId)
    if not f then return false, reason end
    local c = Context.find(gs, entityId(actorId))
    if not c or c.alive == false then return false, "任命对象必须是当前世界存活人物" end
    if (c.age or 0) < 18 or c.factionId ~= f.id or c.training_ then return false, "须任命成年同国且未外出历练的人物" end
    pid = entityId(pid)
    local p = pid and gs.provinces and gs.provinces[pid]
    if not p or p.isOcean or p.isWasteland or p.ownerId ~= f.id
        or (p.occupiedBy and p.occupiedBy ~= f.id) then return false, "只能任命本国正式且未被敌占的现有省辖区" end
    if gs.battles and gs.battles[pid] then return false, "正在交战，不能新任县令" end
    local s = gs.localFinanceState
    local old = s.appointments[key(pid)]
    if old and old.active ~= false and old.actorId == c.id then return false, "此人已是该辖区县令" end
    if old and old.active ~= false then revoke(gs, old, "国君重新任命县令") end
    local id = localId(f.id, pid)
    local a = s.accounts[id]
    if a and a.closed then
        -- 同一省归还旧国时，历史关闭机构不重复取回已退国家的钱；新任期开新零余额。
        if finite(a.gold) and a.gold > 0 then return false, "旧机构托管余额尚未结清" end
        a.closed, a.closedMonth, a.closeReason = nil, nil, nil
    elseif not a then
        a = { id = id, kind = "local", factionId = f.id, provinceId = pid,
            name = (p.name or ("省" .. key(pid))) .. "公库", gold = 0, refundAccountId = nationalId(f.id) }
        s.accounts[id] = a
    end
    local ap = { id = s.nextAppointmentId, actorId = c.id, factionId = f.id,
        provinceId = pid, provinceIds = { pid }, title = "县令", name = "县令", active = true,
        accountId = id, appointedBy = entityId(authorityId), startedMonth = now() }
    s.nextAppointmentId = s.nextAppointmentId + 1
    s.appointments[key(pid)] = ap
    -- 任命影响该省县令税收加成 → 只失效这一省。
    require("systems.EconomySystem").dropProvince(gs, pid)
    -- 替换任期后立即关旧自动支出，不等下一帧/月；预付queue仍留在公共机构。
    Finance.reconcile(gs)
    record(gs, { kind = "appoint", appointmentId = ap.id, actorId = c.id, factionId = f.id,
        provinceId = pid, accountId = id, reason = "国君任命县令；公共余额不随人转移" })
    -- 2026-10-22 人物移动：任命县令 → 本人搬到该省赴任
    Context.relocate(gs, c, pid)
    print(string.format("[LocalFinance] 人物%s任县令，辖省%s，任期%s", key(c.id), key(pid), key(ap.id)))
    return true, "已任命县令；地方公库余额保留，未自动拨款"
end

---@param gs table
---@param authorityId number
---@param pid number
---@return boolean, string|nil
function Finance.dismiss(gs, authorityId, pid)
    if not localOfficerOn() then return false, "人物模块未启用（地方官制已关闭）" end
    Finance.reconcile(gs)
    local f, reason = authority(gs, authorityId)
    if not f then return false, reason end
    pid = entityId(pid)
    local a = pid and gs.localFinanceState.appointments[key(pid)]
    if not a or a.active == false or a.factionId ~= f.id then return false, "没有本国有效县令任命" end
    -- 2026-10-22 人物移动：记下被免者，免职后送回都城
    local dismissed = a.actorId and Context.find(gs, entityId(a.actorId))
    revoke(gs, a, "国君免去县令")
    if dismissed then Context.relocate(gs, dismissed, nil) end
    Finance.reconcile(gs)
    return true, "已免职，地方公款留在公共机构"
end

---@param gs table
---@param authorityId number
---@param pid number
---@param amount number 正数国库拨当地，负数当地上缴
---@return boolean, string|nil
function Finance.transfer(gs, authorityId, pid, amount)
    if not localOfficerOn() then return false, "人物模块未启用（地方官制已关闭）" end
    if not finite(amount) or amount == 0 then return false, "拨款金额须为有限非零数；正数拨款、负数上缴" end
    Finance.reconcile(gs)
    local f, reason = authority(gs, authorityId)
    if not f then return false, reason end
    pid = entityId(pid)
    local p = pid and gs.provinces and gs.provinces[pid]
    local a = p and nativeAccount(gs, p)
    if not a or a.factionId ~= f.id or (p.occupiedBy and p.occupiedBy ~= f.id) then return false, "辖区没有本国有效地方公库或正在敌占" end
    local source, target = amount > 0 and nationalId(f.id) or a.id, amount > 0 and a.id or nationalId(f.id)
    local value = math.abs(amount)
    local destination = Finance.resolve(gs, target)
    if not destination or not finite(destination.gold) or not finite(destination.gold + value) then return false, "收款账户金额无效" end
    if not Finance.debit(gs, source, value, amount > 0 and "国库拨地方公库" or "地方公库上缴") then return false, "付款公库不足；不能创造钱或取私库" end
    -- 两账户已共同校验且本事务没有异步插入，不允许中途改变归属。
    if not Finance.credit(gs, target, value, amount > 0 and "收到国库拨款" or "收到地方上缴") then
        Finance.credit(gs, source, value, "转账未完成退回付款账户")
        return false, "收款失败，已退回原公共账户"
    end
    record(gs, { kind = "transfer", sourceAccountId = source, accountId = target,
        amount = value, provinceId = pid, factionId = f.id, authorityId = entityId(authorityId), reason = "公共机构之间等额转账" })
    -- 上缴定额（2026-10-20 补）：当地上缴国库 → 记一笔本期实缴（考课「政」格用）
    if amount < 0 then
        require("systems.QuotaSystem").pay(gs, pid, value)
    end
    return true, amount > 0 and "国库已等额拨款当地" or "地方公库已等额上缴国库"
end

---@param gs table
---@param pid number
---@return table|nil
function Finance.appointment(gs, pid)
    -- 无人物模式（模组 100007）：地方任命系统整个关闭，
    --   localFinanceState 可能从未建立 → 直接当作"没有县令"。
    --   所有调用方拿 nil 都会走"无加成"分支，业务照常。
    if not gs.localFinanceState then return nil end
    Finance.reconcile(gs)
    pid = entityId(pid)
    local a = pid and gs.localFinanceState.appointments[key(pid)]
    return a and a.active ~= false and a or nil
end

--- 县令管理加成（2026-10-18，方案 A）：本省税收的乘性修正（0 = 无加成）。
---   照 CK3 Stewardship 的"基准 + 每点"结构（基准/系数按我们的 2~5 属性范围调，见 GameConfig）。
---   无县令 / 县令已死 → 0（不加不减）。
---@param gs table
---@param pid number
---@return number 例：0.10 = 本省金收入 +10%
function Finance.governorTaxBonus(gs, pid)
    local a = Finance.appointment(gs, pid)
    if not a or not a.actorId then return 0 end
    local c = Context.find(gs, entityId(a.actorId))
    if not c or c.alive == false then return 0 end
    local cfg = GameConfig_.Economy
    local base = cfg.GOVERNOR_TAX_BASE_MGMT or 3
    local per = cfg.GOVERNOR_TAX_PER_MGMT or 0.05
    return ((c.management or base) - base) * per
end

-- 🔴 2026-11-18：按势力的地方账户索引（惰性、按月失效）。
--
--   为什么需要：`Finance.available` 原来对**每个空闲人物**都 `pairs` 一遍全部
--   地方账户。人物 AI 每月要问上百次（实测 ProfessionSystem.decide 因此固定
--   花 3~7ms）。账户与所属势力的关系在月结内基本不变，可以索引一次复用。
--
--   ⚠️ 只在批量模式（月结）里启用：批外调用的人物/界面只有零星几次，建索引反而更贵。
--   ⚠️ 幂等失效：key = (accounts 表, 历法月份)；账户新增/关闭后 reconcile 会写
--      `a.closed`，这里按 closed 过滤，不必重建索引。
---@type { accounts: table, month: number, byFaction: table<number, table[]> }|nil
local factionAccounts_ = nil

--- 取某势力的地方账户列表（只读数组，调用方不得修改）。
---@param gs table
---@param factionId number
---@return table[]
local function accountsOf(gs, factionId)
    local s = gs.localFinanceState
    if not s then return {} end
    -- 批外：保持原来的"临时扫一遍"语义，避免为一次性调用建索引。
    if (gs._financeBatchDepth or 0) <= 0 then
        local out = {}
        for _, a in pairs(s.accounts) do
            if a.factionId == factionId then out[#out + 1] = a end
        end
        return out
    end
    local nowMonth
    do
        local ok, Time = pcall(require, "core.TimeSystem")
        if ok and Time and Time.getState then
            local t = Time.getState()
            nowMonth = (t.year or 0) * 12 + (t.month or 1)
        end
    end
    if factionAccounts_ and factionAccounts_.accounts == s.accounts
        and factionAccounts_.month == nowMonth then
        return factionAccounts_.byFaction[factionId] or {}
    end
    local byFaction = {}
    for _, a in pairs(s.accounts) do
        local fid = a.factionId
        if fid then
            local bucket = byFaction[fid]
            if not bucket then bucket = {}; byFaction[fid] = bucket end
            bucket[#bucket + 1] = a
        end
    end
    factionAccounts_ = { accounts = s.accounts, month = nowMonth, byFaction = byFaction }
    return byFaction[factionId] or {}
end

---@param gs table
---@param actorId number|nil
---@return table[]
function Finance.available(gs, actorId)
    Finance.reconcile(gs)
    local out = {}
    local c = Context.find(gs, entityId(actorId))
    if not c or c.alive == false or c.training_ then return out end
    local f = gs.factions and gs.factions[c.factionId]
    if not f or f.alive == false then return out end
    local ruler = Context.isGovernor(gs, c, f.id)
    if ruler then out[#out + 1] = Finance.resolve(gs, nationalId(f.id)) end
    for _, a in ipairs(accountsOf(gs, f.id)) do
        local p = not a.closed and district(gs, a)
        if p and (not p.occupiedBy or p.occupiedBy == f.id) then
            local ap = gs.localFinanceState.appointments[key(p.id)]
            -- 非本人任期不可能授权，先比ID；匹配后仍实时验证死亡/历练/归属。
            if ruler or (ap and ap.actorId == c.id and incumbent(gs, ap)) then out[#out + 1] = Finance.resolve(gs, a.id) end
        end
    end
    table.sort(out, function(a, b)
        if a.kind ~= b.kind then return a.kind == "national" end
        return (a.provinceId or 0) < (b.provinceId or 0)
    end)
    return out
end

---@param gs table
---@param actorId number|nil
---@return table|nil
function Finance.current(gs, actorId)
    local id = entityId(actorId)
    local list = Finance.available(gs, id)
    if not id or #list == 0 then return nil end
    local s = gs.localFinanceState
    local selected = s.selections[key(id)]
    local player = entityId(gs.playerCharacterId) == id
    if player and s.selectedActorId == id and gs.playerPublicAccountId ~= nil then selected = gs.playerPublicAccountId end
    local chosen = list[1]
    if selected then
        chosen = nil
        for _, a in ipairs(list) do if a.id == selected then chosen = a; break end end
        -- 同一个人选中的机构失效，不偷偷改用国库；须显式重选。
        if not chosen then return nil end
    end
    if player then gs.playerPublicAccountId, s.selectedActorId = chosen.id, id end
    return chosen
end

---@param gs table
---@param actorId number
---@param accountId string
---@return boolean, string|nil
function Finance.select(gs, actorId, accountId)
    if not localOfficerOn() then return false, "人物模块未启用（地方官制已关闭）" end
    local canonical = parse(accountId)
    local id = entityId(actorId)
    for _, a in ipairs(Finance.available(gs, id)) do
        if canonical and a.id == canonical then
            gs.localFinanceState.selections[key(id)] = canonical
            if entityId(gs.playerCharacterId) == id then
                gs.playerPublicAccountId, gs.localFinanceState.selectedActorId = canonical, id
            end
            return true, nil
        end
    end
    return false, "当前人物没有该公共账户的有效管理权限"
end

---@param gs table
---@param actorId number|nil
---@return table[]
function Finance.scope(gs, actorId)
    local a = Finance.current(gs, actorId)
    local out = {}
    if not a then return out end
    if a.kind == "local" then
        local p = gs.provinces[a.provinceId]
        if p then out[1] = p end
    else
        for _, p in pairs(gs.provinces or {}) do
            if p.ownerId == a.factionId and not p.isWasteland and not p.isOcean and not nativeAccount(gs, p) then out[#out + 1] = p end
        end
        table.sort(out, function(p, q) return p.id < q.id end)
    end
    return out
end

---@param gs table
---@param actorId number|nil
---@param pid number
---@param accountId? string 显式指定供NPC任务使用，不改变UI选账
---@return boolean, string|nil, table|nil
function Finance.authorize(gs, actorId, pid, accountId)
    ---@type table|nil
    local a = nil
    if accountId ~= nil then
        local id = parse(accountId)
        for _, candidate in ipairs(Finance.available(gs, actorId)) do
            if candidate.id == id then a = candidate; break end
        end
    else
        a = Finance.current(gs, actorId)
    end
    if not a then return false, "当前人物没有有效的所选公库管理权限", nil end
    pid = entityId(pid)
    local p = pid and gs.provinces and gs.provinces[pid]
    if not p or p.isWasteland or p.isOcean or p.ownerId ~= a.factionId
        or (p.occupiedBy and p.occupiedBy ~= a.factionId) then return false, "不是该公库本国正式辖区或正在敌占", nil end
    if gs.battles and gs.battles[pid] then return false, "正在交战，不能施工或维修", nil end
    if a.kind == "local" then
        if a.provinceId ~= pid then return false, "所选地方公库只授权其指定辖区", nil end
    elseif nativeAccount(gs, p) then
        return false, "此省已有地方公库，请明确选择该公库，不能偷偷扣国库", nil
    end
    return true, nil, a
end

-- 正常维护是机构义务，不因县令离任停账；敌占由占领国国库付，不能花旧主地方公款。
---@param gs table
---@param pid number
---@return table|nil
function Finance.payment(gs, pid)
    Finance.ensure(gs)
    pid = entityId(pid)
    local p = pid and gs.provinces and gs.provinces[pid]
    if not p or p.isWasteland or p.isOcean then return nil end
    local fid = entityId(p.occupiedBy or p.ownerId)
    local f = fid and gs.factions and gs.factions[fid]
    if not f or f.alive == false then return nil end
    if fid == p.ownerId then
        local a = nativeAccount(gs, p)
        if a then return a end
    end
    return Finance.resolve(gs, nationalId(fid))
end

return Finance
