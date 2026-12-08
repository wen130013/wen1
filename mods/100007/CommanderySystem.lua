-- ============================================================================
-- CommanderySystem.lua — 郡 / 州分组与地方官阶任命（2026-10-19，考课制 · 批 4）
--
-- 干什么：
--   ① 把每国领地按 `neighbors` 邻接 BFS 聚成「郡」（地理连片）
--   ② 郡再聚成「州」
--   ③ 按官阶任命/罢免郡守、刺史；县令考课优等 → 升迁
--
-- 用户拍板（交接文档 2.0）：
--   #3 官阶一次性做完（县令→郡守→刺史→入朝）
--   #4 郡按 `neighbors` 邻接聚类
--
-- ⚠️ 分组规则（重要）：
--   * **只在同一势力领地内**聚类（不跨国界）
--   * 用 BFS 从若干"种子省"扩散，每满 COMMANDERY_SIZE 个省成 1 郡
--   * 残余（不足一郡）并入最近已成的郡；若一国只有 1~2 省 → 直接成 1 郡
--   * 分组**确定性**（按省 id 排序取种子）→ 读档/重算结果一致
-- ============================================================================

local M = {}
-- 逐省调用：不能每省 require 一次
local GameConfig_ = require("config.GameConfig")
local MonthWork = require("core.MonthWork")
-- 郡县变更会触发经济缓存失效；批处理里按次调用，惰性缓存避免反复 pcall(require)。
local EconomySystemCache
local function economySystem()
    if not EconomySystemCache then EconomySystemCache = require("systems.EconomySystem") end
    return EconomySystemCache
end

---@type table<string, any>
local deps = {}

local function num(v, d)
    if type(v) ~= "number" or v ~= v then return d end
    if v == math.huge or v == -math.huge then return d end
    return v
end

--- 考课状态（存在 gs.commanderyState）
---@param gs table
---@return table
function M.ensure(gs)
    if type(gs.commanderyState) ~= "table" then gs.commanderyState = { version = 1 } end
    local s = gs.commanderyState
    s.version = 1
    s.groupings = s.groupings or {}     -- factionId → { provinces = {…}, commanderies = {…}, prefectures = {…} }
    s.appointments = s.appointments or {} -- factionId → { [rankId] = { [groupIdx] = actorId } }
    return s
end

--- 某势力的全部陆地省（按 id 升序，保证确定性）
---@param gs table
---@param factionId number
---@return number[]
local function ownedProvinces(gs, factionId)
    -- ⚠️ 2026-10-27 性能：原来是**全图扫描**（pairs 2457 省 + filter + sort），
    --   而 processMonth 对**每个国家**调一次 → 24 国 = 24 次全图扫，
    --   实测郡州分组月结 172~416ms 主要来自这里。
    --   改用已有的反向索引 factionProvinces；只在索引缺失时退回全表扫。
    local out = {}
    local idx = gs.factionProvinces and gs.factionProvinces[factionId]
    if idx and #idx > 0 then
        for i = 1, #idx do
            local pid = idx[i]
            local p = gs.provinces and gs.provinces[pid]
            if p and not p.isOcean and not p.isWasteland and p.ownerId == factionId then
                out[#out + 1] = pid
            end
        end
        table.sort(out)
        return out
    end
    for _, p in pairs(gs.provinces or {}) do
        if not p.isOcean and not p.isWasteland and p.ownerId == factionId then
            out[#out + 1] = p.id
        end
    end
    table.sort(out)
    return out
end

--- 按邻接 BFS 把一组省切成若干「郡」（地理连片，每组 ≤ size 个省）
---@param gs table
---@param pids number[]
---@param size number
---@return table[] groups（每组是 pid 数组）
function M.cluster(gs, pids, size)
    size = math.max(1, math.floor(num(size, 3)))
    local inSet = {}
    for _, pid in ipairs(pids) do inSet[pid] = true end
    local used = {}
    local groups = {}

    for _, seed in ipairs(pids) do
        if not used[seed] then
            local group = {}
            local queue = { seed }
            local queued = { [seed] = true }
            -- ⚠️ `used` 只在**出队（真正加入 group）**时标记。
            --   若在入队时就标记，group 提前满时队列里剩余的省会被永久丢弃（曾丢 10/27 省）。
            while #queue > 0 and #group < size do
                local cur = table.remove(queue, 1)
                used[cur] = true
                group[#group + 1] = cur
                local p = gs.provinces[cur]
                -- 邻接省里挑同势力、未用的，按 id 升序入队（确定性）
                local nbs = {}
                for _, nb in ipairs((p and p.neighbors) or {}) do
                    if inSet[nb] and not used[nb] and not queued[nb] then nbs[#nbs + 1] = nb end
                end
                table.sort(nbs)
                for _, nb in ipairs(nbs) do
                    queued[nb] = true
                    queue[#queue + 1] = nb
                end
            end
            if #group > 0 then groups[#groups + 1] = group end
        end
    end
    return groups
end

--- 重新计算某势力的郡 / 州分组（幂等，可随时重算）
---@param gs table
---@param factionId number
---@return table { provinces, commanderies, prefectures }
function M.regroup(gs, factionId)
    local s = M.ensure(gs)
    local Ranks = require("data.Ranks")
    local pids = ownedProvinces(gs, factionId)

    -- ① 郡：3 省一组（地理连片）
    local cmdGroups = M.cluster(gs, pids, Ranks.COMMANDERY_SIZE)
    -- ② 州：把「郡」当成单位，按"郡内第一个省"的邻接关系聚 3 郡一组
    local preGroups = M.cluster(gs, pids, Ranks.COMMANDERY_SIZE * Ranks.PREFECTURE_SIZE)

    local g = {
        provinces = pids,
        commanderies = cmdGroups,     -- 每组 = 省 id 数组
        prefectures = preGroups,      -- 每组 = 省 id 数组（粗粒度）
    }
    -- ⚠️ 反向索引（2026-10-20 性能修复）：pid → 郡号/州号。
    --   原先 commanderyOf/prefectureOf 是**线性扫描**（遍历所有组的所有省），
    --   考课时逐省调用 → 每次都要重扫一遍，慢。
    g.cmdOf, g.prefOf = {}, {}
    for i, grp in ipairs(cmdGroups) do
        for _, pid in ipairs(grp) do g.cmdOf[pid] = i end
    end
    for i, grp in ipairs(preGroups) do
        for _, pid in ipairs(grp) do g.prefOf[pid] = i end
    end
    s.groupings[factionId] = g
    return g
end

--- 取某势力分组（无则现算）
---@param gs table
---@param factionId number
---@return table
function M.grouping(gs, factionId)
    local s = M.ensure(gs)
    local g = s.groupings[factionId]
    if not g or #(g.provinces or {}) == 0 then
        g = M.regroup(gs, factionId)
    end
    return g
end

--- 月度维护（2026-10-20 补）：领土变化后重算分组，并清理越界的郡守/刺史任命。
---   为什么要月结做：领土变化路径很多（占领/割让/独立/灭亡），
---     只有 `province_conquered` 一个钩子盖不全；月结一次最稳（领土最快也是每月变）。
---   清理规则：某郡/州的**省集合变了** → 原任者不再对应 → 卸任（避免"郡守管着已不属于他的郡"）。
---@param gs table
---@return table stats { regrouped, cleared }
function M.processMonth(gs)
    local s = M.ensure(gs)
    local stats = { regrouped = 0, cleared = 0, skipped = 0 }
    local Context = require("core.PlayerContext")

    for _, f in pairs(gs.factions or {}) do
        if f.alive ~= false then
            local fid = f.id
            ---@type table|nil
            local before = s.groupings[fid]

            -- ⚠️ 2026-10-27 性能（用户："月末会卡一下"，实测本段 172ms）：
            --   原来每月对**每个国家**无条件跑一次 BFS 聚类（regroup）。
            --   绝大多数月份领土没变 → 结果必然一致，白算。
            --   现在先比对"领土签名"（省数 + 首末省 ID），没变就跳过重算，
            --   直接用上次的分组。领土变了的国家仍完整重算。
            local ownedNow = ownedProvinces(gs, fid)
            local sigNow = #ownedNow .. ":" .. tostring(ownedNow[1]) .. ":" .. tostring(ownedNow[#ownedNow])
            local after = before
            if not before or before.sig ~= sigNow then
                after = M.regroup(gs, fid)
                after.sig = sigNow
                stats.regrouped = stats.regrouped + 1
                -- 分组重排会改变“某省属于哪个郡/州”，郡守加成随之变化；
                -- 且这种变化没有单独的人物事件可挂，只能整表失效。
                economySystem().invalidateAll(gs)
            else
                stats.skipped = stats.skipped + 1
            end

            -- 清理越界任命：郡/州的**省集合**变了 → 卸任
            local function sameList(a, b)
                if not a or not b or #a ~= #b then return false end
                for i = 1, #a do if a[i] ~= b[i] then return false end end
                return true
            end
            local byFaction = s.appointments[fid]
            if byFaction and before and after ~= before then
                for rankId, byGroup in pairs(byFaction) do
                    local oldList = rankId == "junshou" and before.commanderies or before.prefectures
                    local newList = rankId == "junshou" and after.commanderies or after.prefectures
                    for gi, actorId in pairs(byGroup) do
                        -- 越界判定：该序号不存在，或**该组的省集合变了**
                        local oldG = oldList and oldList[gi]
                        local newG = newList and newList[gi]
                        if not sameList(oldG, newG) then
                            byGroup[gi] = nil
                            stats.cleared = stats.cleared + 1
                            -- 郡守/刺史卸任影响整郡/州多省收入加成 → 整表失效。
                            economySystem().invalidateAll(gs)
                            local c = Context.find(gs, actorId)
                            print(string.format("[Commandery] 领土变化：卸 %s 第%d位（%s）",
                                rankId == "junshou" and "郡守" or "刺史", gi,
                                tostring(c and c.name or actorId)))
                        end
                    end
                end
            end
        end
        MonthWork.checkpoint("commandery.faction")
    end
    return stats
end

--- 某省所属的郡序号（1-based）；找不到返回 nil
---   2026-10-20 性能修复：改走反向索引 `g.cmdOf`（原为线性扫描）
---@param gs table
---@param factionId number
---@param pid number
---@return number|nil
function M.commanderyOf(gs, factionId, pid)
    local g = M.grouping(gs, factionId)
    return g.cmdOf and g.cmdOf[pid] or nil
end

--- 某省所属的州序号；找不到返回 nil
---   2026-10-20 性能修复：改走反向索引 `g.prefOf`
---@param gs table
---@param factionId number
---@param pid number
---@return number|nil
function M.prefectureOf(gs, factionId, pid)
    local g = M.grouping(gs, factionId)
    return g.prefOf and g.prefOf[pid] or nil
end

--- 某官阶的现任者（rankId = "junshou" / "cishi"）
---@param gs table
---@param factionId number
---@param rankId string
---@param groupIdx number
---@return table|nil
function M.holderOf(gs, factionId, rankId, groupIdx)
    local s = M.ensure(gs)
    local byFaction = s.appointments[factionId]
    local byRank = byFaction and byFaction[rankId]
    local actorId = byRank and byRank[groupIdx]
    if not actorId then return nil end
    return require("core.PlayerContext").find(gs, actorId)
end

--- 任命某官阶（就地写 state）
---@param gs table
---@param factionId number
---@param rankId string
---@param groupIdx number
---@param actorId number
function M.setHolder(gs, factionId, rankId, groupIdx, actorId)
    local s = M.ensure(gs)
    s.appointments[factionId] = s.appointments[factionId] or {}
    s.appointments[factionId][rankId] = s.appointments[factionId][rankId] or {}
    local previous = s.appointments[factionId][rankId][groupIdx]
    s.appointments[factionId][rankId][groupIdx] = actorId
    -- 郡守/刺史影响整个郡/州的多省；无法精确定位时就整表失效（保守但正确）。
    if previous ~= actorId then
        economySystem().invalidateAll(gs)
    end
end

--- 罢免某官阶
---@param gs table
---@param factionId number
---@param rankId string
---@param groupIdx number
function M.clearHolder(gs, factionId, rankId, groupIdx)
    local s = M.ensure(gs)
    local byFaction = s.appointments[factionId]
    local byRank = byFaction and byFaction[rankId]
    if byRank and byRank[groupIdx] ~= nil then
        byRank[groupIdx] = nil
        -- 罢免郡守/刺史 → 影响整郡/州，整表失效。
        economySystem().invalidateAll(gs)
    end
end

--- 给某人的地方官阶（县令/郡守/刺史；都没有返回 nil）
---@param gs table
---@param actorId number
---@return string|nil rankId, number|nil groupIdx
function M.rankOf(gs, actorId)
    local s = M.ensure(gs)
    for fid, byFaction in pairs(s.appointments) do
        for rankId, byGroup in pairs(byFaction) do
            for gi, aid in pairs(byGroup) do
                if aid == actorId then return rankId, gi end
            end
        end
    end
    return nil, nil
end

--- 升迁：把某人从当前官阶升到下一阶
---   县令 → 郡守 → 刺史 → 入朝（入朝由调用方接 CharacterSystem.appoint）
---@param gs table
---@param factionId number
---@param actorId number
---@return boolean ok, string|nil rankId, string|nil reason
function M.promote(gs, factionId, actorId)
    local Context = require("core.PlayerContext")
    local c = Context.find(gs, actorId)
    if not c or c.alive == false then return false, nil, "人物不存在或已亡故" end
    local Finance = require("systems.LocalFinance")

    -- 当前是县令？（有县令任命）
    local ap = nil
    for _, a in pairs(gs.localFinanceState and gs.localFinanceState.appointments or {}) do
        if a.active ~= false and a.actorId == actorId and a.factionId == factionId then ap = a break end
    end

    if ap then
        -- 县令 → 郡守：找一个空郡
        local gi = M.commanderyOf(gs, factionId, ap.provinceId)
        if not gi then return false, nil, "找不到所属郡" end
        if M.holderOf(gs, factionId, "junshou", gi) then return false, nil, "该郡已有郡守" end
        M.setHolder(gs, factionId, "junshou", gi, actorId)
        -- 卸县令（一人一地方职；升官后不再兼县令）
        local ruler = Context.actualGovernor(gs, factionId)
        if ruler then Finance.dismiss(gs, ruler.id, ap.provinceId) end
        return true, "junshou", string.format("升任第 %d 郡郡守", gi)
    end

    -- 郡守 → 刺史
    local rankId, gi = M.rankOf(gs, actorId)
    if rankId == "junshou" and gi then
        -- 找该郡所属的州
        local g = M.grouping(gs, factionId)
        local cmd = g.commanderies[gi]
        local seed = cmd and cmd[1]
        local pi = seed and M.prefectureOf(gs, factionId, seed)
        if not pi then return false, nil, "找不到所属州" end
        if M.holderOf(gs, factionId, "cishi", pi) then return false, nil, "该州已有刺史" end
        M.clearHolder(gs, factionId, "junshou", gi)
        M.setHolder(gs, factionId, "cishi", pi, actorId)
        return true, "cishi", string.format("升任第 %d 州刺史", pi)
    end

    -- 刺史 → 入朝（2026-10-20 补：**真授中央官职**，不再只卸地方职）
    if rankId == "cishi" and gi then
        local ok, postId, why = M.promoteToCourt(gs, factionId, actorId)
        if not ok then return false, nil, why end
        M.clearHolder(gs, factionId, "cishi", gi)
        return true, "rutchao", string.format("入朝为%s", tostring(why or "官"))
    end

    return false, nil, "无更高官阶可升"
end

--- 入朝：给某人授一个**空缺的中央官职**（2026-10-20 补）
---   2026-10-20 再补（朝官升迁链）：改按**层级**找空缺 ——
---     ① 若此人已有朝职 → 找比他更高的空缺（照 tier/order，同 tier 先升 order）
---     ② 若还没朝职 → 从最低空缺起授
---   优先御史大夫（与刺史同属监察）仅用于"初入朝"时。
---   ⚠️ **先查空缺再动**：无更高空缺则返回失败（不卸其原职）。
---@param gs table
---@param factionId number
---@param actorId number
---@return boolean ok, string|nil postName, string|nil reason
function M.promoteToCourt(gs, factionId, actorId)
    local Context = require("core.PlayerContext")
    local CS = require("systems.CharacterSystem")
    local c = Context.find(gs, actorId)
    if not c or c.alive == false then return false, nil, "人物不存在或已亡故" end

    local cur = CS.highestPost(c)
    local vacant = CS.vacantAbove(gs, factionId, cur and cur.id or nil)
    if #vacant == 0 then return false, nil, "朝中无更高空缺" end

    -- ① 初入朝（还没朝职）→ 优先御史大夫（与刺史同为监察，史实上顺）
    if not cur then
        for _, p in ipairs(vacant) do
            if p.id == "censor" then
                if CS.appoint(gs, factionId, p.id, actorId) then return true, p.name, nil end
            end
        end
    end
    -- ② 按 (tier, order) 升序取**最接近的更高空缺**（照汉唐"逐级迁转"）
    local p0 = vacant[1]
    if p0 and CS.appoint(gs, factionId, p0.id, actorId) then
        -- 若已有旧朝职，授新职后卸旧的（一人一中央职，逐级迁转）
        if cur then CS.dismiss(gs, factionId, cur.id) end
        return true, p0.name, nil
    end
    return false, nil, "朝中无更高空缺"
end

-- ===========================================================================
-- 治理效果（2026-10-20 补）
--   郡守 = 行政（加税/粮，照《汉书》"掌治其郡"）；刺史 = 监察（抓贪，照"掌奉诏条察州"）。
-- ===========================================================================

--- 郡守税收加成（纯查询）：该省所属郡的郡守，给该省加税/粮的系数。
---   与县令加成**取最高**（用户拍板），不累加。
---@param gs table
---@param pid number
---@return number 例 0.08 = +8%
function M.junshouTaxBonus(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not p or not p.ownerId then return 0 end
    local gi = M.commanderyOf(gs, p.ownerId, pid)
    if not gi then return 0 end
    local c = M.holderOf(gs, p.ownerId, "junshou", gi)
    if not c or c.alive == false then return 0 end
    local cfg = GameConfig_.Economy or {}
    local base = cfg.JUNSHOU_TAX_BASE_MGMT or 3
    local per = cfg.JUNSHOU_TAX_PER_MGMT or 0.04
    return ((c.management or base) - base) * per
end

--- 刺史监察加成（纯查询）：该省所属州的刺史，提高考课时查出贪腐的暴露率。
---   照《汉书》"掌奉诏条察州"（刺史是监察官，不是行政官）。
---@param gs table
---@param pid number
---@return number 例 0.05 = 暴露率 +5%
function M.cishiInspectBonus(gs, pid)
    local p = gs and gs.provinces and gs.provinces[pid]
    if not p or not p.ownerId then return 0 end
    local pi = M.prefectureOf(gs, p.ownerId, pid)
    if not pi then return 0 end
    local c = M.holderOf(gs, p.ownerId, "cishi", pi)
    if not c or c.alive == false then return 0 end
    local cfg = GameConfig_.Assessment or {}
    local base = cfg.CISHI_INSPECT_BASE_INTRIGUE or 3
    local per = cfg.CISHI_INSPECT_PER_INTRIGUE or 0.05
    return ((c.intrigue or base) - base) * per
end

--- 该国地方官阶的编制统计（UI/报告用）
---@param gs table
---@param factionId number
---@return table { commanderies, prefectures, junshouFilled, cishiFilled }
function M.stats(gs, factionId)
    local g = M.grouping(gs, factionId)
    local s = M.ensure(gs)
    local byFaction = s.appointments[factionId] or {}
    local function filled(rankId, n)
        local c = 0
        local byGroup = byFaction[rankId] or {}
        for i = 1, n do if byGroup[i] then c = c + 1 end end
        return c
    end
    return {
        commanderies = #g.commanderies,
        prefectures = #g.prefectures,
        junshouFilled = filled("junshou", #g.commanderies),
        cishiFilled = filled("cishi", #g.prefectures),
    }
end

--- 注入依赖
---@param t table
function M.setDeps(t)
    for k, v in pairs(t or {}) do deps[k] = v end
end

M.deps = deps

-- =========================================================================
-- 模组开关（2026-11-15）：郡县**归属「人物与官制」**（模组 100007），不单独设 id
--
--   用户定："考课和郡县应该算作人物里的" —— 郡县管的就是郡守/刺史的任免与辖区，
--   没有人物就没有官可任。所以跟 Features.on("people")。
--
--   关掉后：没有郡/州分组、没有郡守刺史加成；存档里的任命记录保留。
--   ⚠️ grouping() 的返回值会被调用方按 `.cmdOf[pid]` 直接索引，所以空代理
--      必须给**形状正确的空表**，不能返回 nil。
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

--- 空分组：字段必须与真 regroup() 返回值**完全一致**
---   （provinces / commanderies / prefectures / cmdOf / prefOf）
---   调用方会按 .cmdOf[pid]、#(g.provinces) 直接索引，少一个就崩。
local function emptyGrouping()
    return { provinces = {}, commanderies = {}, prefectures = {}, cmdOf = {}, prefOf = {} }
end

local function makeDisabled()
    local proxy = {}
    for k, v in pairs(M) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 分组查询：必须是空表结构（cmdOf/prefOf 会被直接索引）
    proxy.grouping = emptyGrouping
    proxy.cluster = function() return {} end
    -- 月结：不重排郡州
    proxy.processMonth = function() end
    proxy.regroup = function() end
    -- ensure：保持存档结构存在（关掉后开回来不用迁移）
    proxy.ensure = function(gs)
        if gs and gs.commanderyState == nil then
            gs.commanderyState = { appointments = {} }
        end
        return gs and gs.commanderyState or { appointments = {} }
    end

    -- 归属查询：没有郡/州
    proxy.commanderyOf = function() return nil end
    proxy.prefectureOf = function() return nil end
    proxy.holderOf = function() return nil end
    proxy.rankOf = function() return nil end

    -- 任命类：明确失败（调用方判 ok）
    proxy.setHolder = function() return false, "人物模块未启用" end
    proxy.clearHolder = function() return false, "人物模块未启用" end
    proxy.promote = function() return false, "人物模块未启用" end
    proxy.promoteToCourt = function() return false, "人物模块未启用" end

    -- 加成类：0 = 无加成（调用方直接参与算术）
    proxy.junshouTaxBonus = function() return 0 end
    proxy.cishiInspectBonus = function() return 0 end

    -- 统计：给形状正确的空统计
    proxy.stats = function()
        return { commanderies = 0, prefectures = 0, junshouFilled = 0, cishiFilled = 0 }
    end

    return proxy
end

if not M.isEnabled() then
    print("[CommanderySystem] 人物模组未启用 → 空代理模式（无郡州分组、无郡守刺史加成）")
    return makeDisabled()
end

return M
