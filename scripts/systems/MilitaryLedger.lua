-- 真实兵力账本：纯 Lua、无游戏模块依赖，供经济与兵种构成共用。
-- 只修改人数和国家总账；不删除军令/战斗，不改变士气、兵种、路线或战斗状态。
local MilitaryLedger = {}

---@class MilitaryLedgerEntry
---@field source table 驻军省、在途军令或战斗一方的原始记录
---@field field string garrison 或 size
---@field size number 快照人数

--- 键表的排序比较器：先检测一次是否全为数字键。
--- 省 ID / 战斗省 ID 实际都是数字，纯数字比较器避免每次比较都做 type() 检查
--- （2457 键排序约 2.7 万次比较，实测 3.96ms → 1.13ms）；含字符串键的旧档仍走兼容分支。
---@param keys table
---@return fun(a:any, b:any):boolean
local function keyComparator(keys)
    for i = 1, #keys do
        if type(keys[i]) ~= "number" then
            return function(a, b)
                if type(a) == "number" and type(b) == "number" then return a < b end
                return tostring(a) < tostring(b)
            end
        end
    end
    return function(a, b) return a < b end
end

---@param records table
---@return table keys
local function sortedKeys(records)
    local keys = {}
    for key in pairs(records) do keys[#keys + 1] = key end
    table.sort(keys, keyComparator(keys))
    return keys
end

---@class MilitaryLedgerIndex
---@field gameState table 所属世界；只在本次同步结算内使用，不存入世界或存档
---@field sources table<any, MilitaryLedgerEntry[]> 按国家分组的原始记录，人数在查询时重读
---@field controlledProvinceIds table<any, any[]> 实控省键，保留原 pairs 补入顺序
---@field ownedProvinceIds table<any, any[]> 正式归属省键（ownerId 口径，宣战快照用）
---@field supplyProvinceIds table<any, number[]> 非海洋/废土实控省，按省键排序
---@field provinceKeys table 按省 ID 排序，供快照和安全返人口共用

--- 当月共享索引（2026-10-27 性能）
---   ⚠️ 用途：`getFactionSummary` 这类**纯查询**不接 monthIndex 参数，
---   但内部 snapshot 每次都要 sortedKeys(provinces) 全图排序（2457 键）。
---   月结里这类查询会调很多次 → 实测「军账索引」一项 414ms。
---   这里记住**本月最后一次 buildIndex 的结果**，同 gameState 就复用。
---   ⚠️ 只在月内有效：MonthlyTick 开头重建 → 自动刷新；
---      控制权/实体变动需要新索引的路径仍应显式传 index，不依赖这个缓存。
---@type MilitaryLedgerIndex|nil
MilitaryLedger._monthIndex = nil

--- 一次收集全图，供本次月结所有国家共用。省/军令/战斗成员变更后须重建；
--- 人数、混编和人口从原记录实时读取，因此两次减员之间不会复用旧人数。
---@param gameState table
---@return MilitaryLedgerIndex index
function MilitaryLedger.buildIndex(gameState)
    ---@type MilitaryLedgerIndex
    local index = {
        gameState = gameState, sources = {}, controlledProvinceIds = {}, supplyProvinceIds = {}, provinceKeys = {},
        -- 🔴 2026-11-18：按 **ownerId**（正式归属）归类的省表。
        --   `WarSystem.startWar` 要的是"拥有"而不是"实控"，原来每次宣战对双方
        --   各扫一遍全图 2457 省并排序（实测含在 3 次宣战 22.9ms 里）。
        --   occupiedBy 与 ownerId 只在有占领时不同，两条链各自独立。
        ownedProvinceIds = {},
    }
    local provinces = gameState.provinces or {}
    local function add(fid, source, field)
        if fid == nil then return end
        local sources = index.sources[fid]
        if not sources then sources = {}; index.sources[fid] = sources end
        sources[#sources + 1] = { source = source, field = field, size = 0 }
    end

    -- 2026-10-27 性能：原实现是「先遍历全图收 provinceKeys → 排序 2457 键 → 再按排序后
    --   的键遍历一次」。实测 buildIndex 8ms，但在手机上被放大到 300+ms。
    --   现在改成**单趟**：遍历一次就把 provinceKeys / controlledProvinceIds /
    --   supplyProvinceIds / sources 全建好，排序只保留在 provinceKeys（给
    --   安全返人口的确定性顺序用）。省掉了「按排序键再来一遍 pairs」的整轮开销。
    for pid, p in pairs(provinces) do
        index.provinceKeys[#index.provinceKeys + 1] = pid
        if p.ownerId ~= nil then
            local oids = index.ownedProvinceIds[p.ownerId]
            if not oids then oids = {}; index.ownedProvinceIds[p.ownerId] = oids end
            oids[#oids + 1] = pid
        end
        local fid = p.occupiedBy or p.ownerId
        if fid ~= nil then
            local ids = index.controlledProvinceIds[fid]
            if not ids then ids = {}; index.controlledProvinceIds[fid] = ids end
            ids[#ids + 1] = pid
            add(fid, p, "garrison")
            if not p.isOcean and not p.isWasteland then
                local sids = index.supplyProvinceIds[fid]
                if not sids then sids = {}; index.supplyProvinceIds[fid] = sids end
                sids[#sids + 1] = pid
            end
        end
    end
    -- provinceKeys 仍排序（返人口要确定性顺序），但 controlled/supply/sources
    -- 的**加入顺序变了**（现在按 pairs 顺序）。快照顺序的确定性由调用方排序保证。
    table.sort(index.provinceKeys, keyComparator(index.provinceKeys))
    for _, army in ipairs(gameState.armies or {}) do add(army.factionId, army, "size") end
    local battles = gameState.battles or {}
    for _, pid in ipairs(sortedKeys(battles)) do
        local battle = battles[pid]
        if battle.att then add(battle.att.factionId, battle.att, "size") end
        if battle.def then add(battle.def.factionId, battle.def, "size") end
    end
    -- 记为"当月共享索引"，供不接 index 参数的纯查询（getFactionSummary 等）复用
    MilitaryLedger._monthIndex = index
    return index
end

--- 只读快照；固定顺序为省 ID、军令数组顺序、战斗省 ID（att 先于 def）。
--- 驻军归实控方 occupiedBy or ownerId，军令/战斗方归 factionId。
---@param gameState table|nil
---@param faction table|nil
---@param index MilitaryLedgerIndex|nil 本次同步结算索引；不传时仍即时扫描
---@return MilitaryLedgerEntry[] entries
---@return number total
function MilitaryLedger.snapshot(gameState, faction, index)
    ---@type MilitaryLedgerEntry[]
    local entries = {}
    local total = 0
    if not gameState or not faction or faction.id == nil then return entries, total end
    local function add(source, field)
        local size = math.max(0, source[field] or 0)
        if size > 0 then
            entries[#entries + 1] = { source = source, field = field, size = size }
            total = total + size
        end
    end
    if index and index.gameState == gameState then
        for _, entry in ipairs(index.sources[faction.id] or {}) do add(entry.source, entry.field) end
        return entries, total
    end
    ---@type table<number, table>
    local provinces = gameState.provinces or {}
    for _, pid in ipairs(sortedKeys(provinces)) do
        local p = provinces[pid]
        if (p.occupiedBy or p.ownerId) == faction.id then add(p, "garrison") end
    end
    for _, army in ipairs(gameState.armies or {}) do
        if army.factionId == faction.id then add(army, "size") end
    end
    ---@type table<number, table>
    local battles = gameState.battles or {}
    for _, pid in ipairs(sortedKeys(battles)) do
        local battle = battles[pid]
        if battle.att and battle.att.factionId == faction.id then add(battle.att, "size") end
        if battle.def and battle.def.factionId == faction.id then add(battle.def, "size") end
    end
    return entries, total
end

--- 月度维护费前对齐总账；旧档低估/高估都以真实部队为准。
---@param gameState table
---@param faction table
---@param index MilitaryLedgerIndex|nil
---@return number total
---@return MilitaryLedgerEntry[] entries 同次对账快照，可直接计算维护费构成
function MilitaryLedger.reconcile(gameState, faction, index)
    local entries, total = MilitaryLedger.snapshot(gameState, faction, index)
    if faction then faction.armySize = total end
    return total, entries
end

--- 返人口只去本国仍控制、脱战且非海洋/废土的省。
--- 安全首都优先，否则按省 ID 取首个安全本省；没有安全本省则不返。
---@param gameState table
---@param faction table
---@param count number
---@param index MilitaryLedgerIndex|nil
---@return number returned
local function returnPopulation(gameState, faction, count, index)
    ---@type table<number, table>
    local provinces = gameState.provinces or {}
    local battles = gameState.battles or {}
    local function isSafe(p, pid)
        return p and p.ownerId == faction.id and (p.occupiedBy or p.ownerId) == faction.id
            and not p.isOcean and not p.isWasteland and not battles[pid]
    end
    local capitalId = faction.capitalId
    if capitalId and isSafe(provinces[capitalId], capitalId) then
        local capital = provinces[capitalId]
        capital.population = (capital.population or 0) + count
        return count
    end
    local provinceKeys = (index and index.gameState == gameState and index.provinceKeys)
        or sortedKeys(provinces)
    for _, pid in ipairs(provinceKeys) do
        local p = provinces[pid]
        if isSafe(p, pid) then
            p.population = (p.population or 0) + count
            return count
        end
    end
    return 0
end

--- 按各支真实人数比例扣兵，最大余数法精确分摊整数减员。
--- 余数相同时使用快照序号打破平局，不受 pairs 遍历顺序影响。
--- 先对齐真实总账，再减员；count 超过实兵则至多全员减完。
---@param gameState table
---@param faction table
---@param count number
---@param index MilitaryLedgerIndex|nil
---@return number reduced 实际减员数
---@return number returned 实际返人口数（无安全本省为 0）
function MilitaryLedger.reduceTroops(gameState, faction, count, index)
    local entries, total = MilitaryLedger.snapshot(gameState, faction, index)
    if not gameState or not faction then return 0, 0 end
    faction.armySize = total
    local wanted = math.min(math.max(0, math.floor(count or 0)), total)
    if wanted <= 0 then return 0, 0 end

    local allocations, order = {}, {}
    local assigned = 0
    for i, entry in ipairs(entries) do
        local share = wanted * entry.size / total
        local loss = math.floor(share)
        allocations[i] = loss
        assigned = assigned + loss
        order[#order + 1] = { index = i, remainder = share - loss }
    end
    table.sort(order, function(a, b)
        if a.remainder ~= b.remainder then return a.remainder > b.remainder end
        return a.index < b.index
    end)
    local remaining = wanted - assigned
    for i = 1, remaining do
        local index = order[i].index
        allocations[index] = allocations[index] + 1
    end
    for i, entry in ipairs(entries) do
        entry.source[entry.field] = entry.size - allocations[i]
    end
    faction.armySize = total - wanted
    return wanted, returnPopulation(gameState, faction, wanted, index)
end

return MilitaryLedger
