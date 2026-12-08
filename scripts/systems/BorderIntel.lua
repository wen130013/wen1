-- ============================================================================
-- BorderIntel.lua — 边境可见兵力评估（2026-10-27，用户第 1 步）
--
-- 为什么需要：AI 原来用 `calcStrength`（全国总兵力 + 人口 + 省数）判断该不该打，
--   与"兵摆在哪"完全无关 → 用户把兵调离边境，AI 的判断毫无变化。
--
-- 现在改成：AI 只看**边境一圈能看见的兵力**。
--   有迷雾 → 只算看得见的（自己省 + 接壤一圈）
--   无迷雾 → 全图可见（等于回到国力对比，沙盒模式合理）
--
-- 查证依据（2026-10-27）：
--   * EU4 Wiki："Armies seen by an enemy will be known by all enemy AIs."
--     看见即知晓，进迷雾后淡忘 → 我们这里只取"当前看得见的部分"
--   * HOI4：情报是 0~100 的独立数值，会衰减 → 留作第 3 步
--   * GitHub 无可用实现（Paradox 系是 Clausewitz 脚本，非 Lua）
-- ============================================================================

local M = {}
local Work = require("core.MonthWork")

-- 模块级惰性解析：ratioFrom 在月结热路径上被逐目标调用，不再每次 pcall(require)。
local diplomacy_ = nil
local function getDiplomacy()
    if diplomacy_ then return diplomacy_ end
    local ok, mod = pcall(require, "systems.DiplomacySystem")
    if ok then diplomacy_ = mod end
    return diplomacy_
end

-- 🔴 2026-11-18：无迷雾时的**全图敌情聚合**缓存。
--
--   为什么需要：`visibleEnemyStrength` 对每个观察国都全扫一遍 2457 省。
--   实测战争月有 9 个备战国 → 9 次全图扫描 → war-preparation 单步 60ms。
--
--   关键观察：**迷雾关闭时** `visible()` 恒为真，于是"哪个控制方有多少驻军"
--   是**与观察方无关**的聚合。每个观察国只需要按自己的 `isEnemy` 过滤这份聚合，
--   不必再扫地图。迷雾开启时没有这个性质（可见性取决于观察方），走原路径。
--
--   ⚠️ 只在一个月结内有效：key = (gameState, 历法月份)。
--     不写 gameState、不进存档；月结内关系/归属变化后由调用方显式清空。
---@type { gs: table, month: number, garrisons: table<number, number>, armies: table<number, number> }|nil
local sharedAgg_ = nil

--- 清空共享聚合（关系/归属变化后调用；月份变化时自动失效）。
function M.invalidateShared()
    sharedAgg_ = nil
end

--- 建/取本月共享聚合。只在迷雾关闭时可用。
---@param gs table
---@param month number
---@return table|nil agg
local function sharedAggregate(gs, month)
    if gs.fogOfWar then return nil end
    if sharedAgg_ and sharedAgg_.gs == gs and sharedAgg_.month == month then
        return sharedAgg_
    end
    local garrisons, armies = {}, {}
    for _, p in pairs(gs.provinces or {}) do
        if not (p.isWasteland or p.isOcean) then
            local g = p.garrison or 0
            if g > 0 then
                local ctrl = p.occupiedBy or p.ownerId
                if ctrl then garrisons[ctrl] = (garrisons[ctrl] or 0) + g end
            end
        end
    end
    for _, army in ipairs(gs.armies or {}) do
        local fid, size = army.factionId, army.size or 0
        -- ⚠️ 与慢路径保持一致：`at` 为空的行军记录不计（慢路径判的是
        --   `at and visible(at)`；迷雾关闭时 visible 恒真，只剩 `at` 这个条件）。
        local at = army.to or army.toProvinceId or army.from or army.fromProvinceId
        if fid and size > 0 and at then armies[fid] = (armies[fid] or 0) + size end
    end
    sharedAgg_ = { gs = gs, month = month, garrisons = garrisons, armies = armies }
    return sharedAgg_
end

-- 仅显式采样时计数/计时；不进存档。CPU按每协程最外层查询算一次，
-- ratio内的border/visible仍分别计调用和扫描，不能把包含式计时重复相加。
-- maxCallMs同样只采最外层完整查询；扫描计数完成后批量入账，异常中断不保证部分计数。
---@type table|nil
local profile_ = nil
---@type table<thread, number>
local depths_ = setmetatable({}, { __mode = "k" })
local function profileStart(kind)
    local p = profile_
    if not p then return nil end
    p.calls, p[kind] = p.calls + 1, p[kind] + 1
    local thread = coroutine.running()
    local depth = depths_[thread] or 0
    depths_[thread] = depth + 1
    return { profile = p, thread = thread, outer = depth == 0,
        started = depth == 0 and Work.clock() or 0 }
end
local function profileEnd(sample)
    if not sample then return end
    depths_[sample.thread] = math.max(0, (depths_[sample.thread] or 1) - 1)
    if not sample.outer then return end
    local elapsed = math.max(0, (Work.clock() - sample.started) * 1000)
    local p = sample.profile
    p.cpuMs = p.cpuMs + elapsed
    p.maxCallMs = math.max(p.maxCallMs, elapsed)
end

--- 开始一轮运行时采样；false关闭，默认开启并清零。不要在未完成查询中重开。
---@param enabled? boolean
function M.beginProfile(enabled)
    depths_ = setmetatable({}, { __mode = "k" })
    if enabled == false then profile_ = nil; return end
    profile_ = { calls = 0, ratioCalls = 0, borderCalls = 0, prepareCalls = 0,
        visibleCalls = 0, scanPasses = 0, provincesVisited = 0, armiesVisited = 0,
        adjacencyBuilds = 0, neighborsVisited = 0, allyQueries = 0, allyHits = 0,
        cpuMs = 0, maxCallMs = 0, aggHits = 0 }
end

--- 返回数值副本；调用方改它不会污染正在累计的样本。
---@return table
function M.getProfile()
    local out = {}
    for key, value in pairs(profile_ or {}) do out[key] = value end
    return out
end

---@return table
function M.endProfile()
    local out = M.getProfile()
    profile_ = nil
    return out
end

--- 某势力对某省的视野：是否看得见（迷雾关 → 永远 true）
---   注意这里问的是"**观察方**能不能看见该省"，不是玩家。
---   现在复用 GameState 的可见性缓存（那套是给玩家算的），
---   所以只有观察方 == 玩家时才是精确的；AI 一律按"接壤可见"重算。
---@param gs table
---@param observerId number
---@param provinceId number
---@return boolean
local function canSee(gs, observerId, provinceId)
    if not (gs and observerId and provinceId) then return false end
    -- 迷雾关闭 → 全图可见
    if not gs.fogOfWar then return true end
    local p = gs.provinces and gs.provinces[provinceId]
    if not p then return false end
    -- 自己的省永远可见
    local ctrl = p.occupiedBy or p.ownerId
    if ctrl == observerId then return true end
    -- 接壤一圈（观察方任意一个省的邻居）
    local idx = gs.factionProvinces and gs.factionProvinces[observerId]
    for _, pid in ipairs(idx or {}) do
        local mine = gs.provinces[pid]
        if mine then
            for _, nid in ipairs(mine.neighbors or {}) do
                if nid == provinceId then return true end
            end
        end
    end
    return false
end

--- 某势力能看见的**对手**兵力合计。
---   只统计"不是自己、不是盟友"的势力驻军 + 在途军队。
---@param gs table
---@param observerId number
---@param opts table|nil { onlyAdjacent = true, month = number } 只看与自己接壤的省
---@return number total
---@return table<number, number> byFaction 分国明细
function M.visibleEnemyStrength(gs, observerId, opts)
    opts = opts or {}
    local sample = profileStart("visibleCalls")
    local perf = profile_
    local total = 0
    ---@type table<number, number>
    local byFaction = {}
    if not (gs and observerId) then profileEnd(sample); return 0, byFaction end

    -- 🔴 2026-11-18 快速路径：迷雾关闭 + 调用方给了月份 → 复用共享聚合。
    --   迷雾关闭时 visible() 恒真，聚合与观察方无关，只需按 isEnemy 过滤。
    --   ⚠️ onlyAdjacent 语义不同（要按接壤裁），此路径必须跳过它。
    if not gs.fogOfWar and opts.month and not opts.onlyAdjacent then
        local agg = sharedAggregate(gs, opts.month)
        if agg then
            local D0 = getDiplomacy()
            for fid, amount in pairs(agg.garrisons) do
                if fid ~= observerId and amount > 0 then
                    local ally = D0 and D0.isAlly and D0.isAlly(gs, observerId, fid)
                    if not ally then
                        total = total + amount
                        byFaction[fid] = (byFaction[fid] or 0) + amount
                    end
                end
            end
            for fid, amount in pairs(agg.armies) do
                if fid ~= observerId and amount > 0 then
                    local ally = D0 and D0.isAlly and D0.isAlly(gs, observerId, fid)
                    if not ally then
                        total = total + amount
                        byFaction[fid] = (byFaction[fid] or 0) + amount
                    end
                end
            end
            if perf then perf.scanPasses = perf.scanPasses + 1; perf.aggHits = (perf.aggHits or 0) + 1 end
            profileEnd(sample)
            return total, byFaction
        end
    end

    local D = nil
    local okD, mod = pcall(require, "systems.DiplomacySystem")
    if okD then D = mod end
    ---@type table<number, boolean>|nil
    local adjacent = nil
    local cacheAdjacent = getmetatable(gs) == nil
        and getmetatable(gs.provinces or {}) == nil and getmetatable(gs.armies or {}) == nil
    local cacheAlly = cacheAdjacent
    local allyByFaction = {}
    local defaultAlly = D and D.defaultIsAlly_
    local neighborsVisited = 0
    local function disableCache()
        -- 一次降级，后续不逐候选新建表；同步段外或有getter/公开回调不假定纯读。
        cacheAlly, cacheAdjacent, adjacent = false, false, nil
    end

    local function isEnemy(fid)
        if not fid or fid == observerId then return false end
        if D and D.isAlly then
            if D.isAlly ~= defaultAlly then disableCache() end
            if cacheAlly then
                local cached = allyByFaction[fid]
                if cached ~= nil then
                    if perf then perf.allyHits = perf.allyHits + 1 end
                    return not cached
                end
                local rows = gs.relations
                local lo, hi = math.min(observerId, fid), math.max(observerId, fid)
                if rows and getmetatable(rows) ~= nil then disableCache() end
                local row = cacheAlly and rows and rows[lo]
                if row and getmetatable(row) ~= nil then disableCache() end
                local record = cacheAlly and row and row[hi]
                if record and getmetatable(record) ~= nil then disableCache() end
            end
            if perf then perf.allyQueries = perf.allyQueries + 1 end
            local ally = D.isAlly(gs, observerId, fid)
            -- 首次仍公开调用，保lazy创建；仅纯默认无回调的同步扫描段复用bool。
            if cacheAlly then allyByFaction[fid] = ally and true or false end
            if ally then return false end
        end
        return true
    end

    -- 邻接仅单查询惰性展开；不跨目标/备战/宣战/hooks保存。
    local function visible(provinceId)
        if not gs.fogOfWar then return true end
        if not cacheAdjacent then return canSee(gs, observerId, provinceId) end
        local p = gs.provinces and gs.provinces[provinceId]
        if not p then return false end
        if getmetatable(p) ~= nil then disableCache(); return canSee(gs, observerId, provinceId) end
        if (p.occupiedBy or p.ownerId) == observerId then return true end
        if not adjacent then
            adjacent = {}
            if perf then perf.adjacencyBuilds = perf.adjacencyBuilds + 1 end
            if getmetatable(gs.factionProvinces or {}) ~= nil then
                disableCache(); return canSee(gs, observerId, provinceId)
            end
            local idx = gs.factionProvinces and gs.factionProvinces[observerId]
            if getmetatable(idx or {}) ~= nil then
                disableCache(); return canSee(gs, observerId, provinceId)
            end
            for _, pid in ipairs(idx or {}) do
                local mine = gs.provinces[pid]
                if mine then
                    if getmetatable(mine) ~= nil then
                        disableCache(); return canSee(gs, observerId, provinceId)
                    end
                    if getmetatable(mine.neighbors or {}) ~= nil then
                        disableCache(); return canSee(gs, observerId, provinceId)
                    end
                    for _, nid in ipairs(mine.neighbors or {}) do
                        adjacent[nid] = true
                        neighborsVisited = neighborsVisited + 1
                    end
                end
                -- 这里处在isEnemy→visible→累加的半个计兵项中，禁止让出。
                -- 邻接构建是完整单元；超预算需单独量，不用半项暂停掩盖。
            end
        end
        return adjacent[provinceId] == true
    end
    local function checkpoint(stage)
        if Work.checkpoint(stage) then
            adjacent = nil; allyByFaction = {}
            -- Render不保证纯读：恢复后重验容器；已因特殊getter/回调降级不重新启用。
            if getmetatable(gs) ~= nil or getmetatable(gs.provinces or {}) ~= nil
                or getmetatable(gs.armies or {}) ~= nil then disableCache() end
        end
    end

    -- ① 驻军：按省的实控方归户，完整累加后每64项检查共享预算。
    -- ⚠️ 荒地/海洋的 garrison 在 GameState.init 与沙漠化时恒为 0，
    --   不可能贡献兵力；旧大陆地图里它们占 92%，跳过不改变结果。
    local visited = 0
    if perf then perf.scanPasses = perf.scanPasses + 1 end
    for pid, p in pairs(gs.provinces or {}) do
        if p.isWasteland or p.isOcean then
            visited = visited + 1
            if visited % 64 == 0 then checkpoint("faction.intel.visible-provinces") end
            goto continueProvince
        end
        if cacheAlly and getmetatable(p) ~= nil then disableCache() end
        local ctrl = p.occupiedBy or p.ownerId
        local g = p.garrison or 0
        if g > 0 and isEnemy(ctrl) and visible(pid) then
            total = total + g
            byFaction[ctrl] = (byFaction[ctrl] or 0) + g
        end
        visited = visited + 1
        if visited % 64 == 0 then checkpoint("faction.intel.visible-provinces") end
        ::continueProvince::
    end
    if perf then perf.provincesVisited = perf.provincesVisited + visited end
    if visited % 64 ~= 0 then checkpoint("faction.intel.visible-provinces") end

    -- ② 在途军队；保原坐标优先级、数组次序及小数累加。
    visited = 0
    if perf then perf.scanPasses = perf.scanPasses + 1 end
    for _, army in ipairs(gs.armies or {}) do
        if cacheAlly and getmetatable(army) ~= nil then disableCache() end
        local fid = army.factionId
        local size = army.size or 0
        local at = army.to or army.toProvinceId or army.from or army.fromProvinceId
        if size > 0 and isEnemy(fid) and at and visible(at) then
            total = total + size
            byFaction[fid] = (byFaction[fid] or 0) + size
        end
        visited = visited + 1
        if visited % 64 == 0 then checkpoint("faction.intel.visible-armies") end
    end
    if perf then
        perf.armiesVisited = perf.armiesVisited + visited
        perf.neighborsVisited = perf.neighborsVisited + neighborsVisited
    end
    if visited % 64 ~= 0 then checkpoint("faction.intel.visible-armies") end

    profileEnd(sample)
    return total, byFaction
end

--- 某势力**自己的**边境可动员兵力（用于和对手对比）。
---   定义：首都 + 与外部势力接壤的省里的驻军，加上在途军队的一半
---   （在途军队算进来是因为增援迟早会到，但打折扣表示"来不及全部投入"）。
---@param gs table
---@param factionId number
---@return number total
function M.borderStrength(gs, factionId)
    local sample = profileStart("borderCalls")
    local perf = profile_
    if not (gs and factionId) then profileEnd(sample); return 0 end
    local f = gs.factions[factionId]
    if not f then profileEnd(sample); return 0 end
    local total, visited = 0, 0
    local neighborsVisited = 0
    if perf then perf.scanPasses = perf.scanPasses + 1 end
    for _, pid in ipairs(f.provinces or {}) do
        local p = gs.provinces[pid]
        if p then
            local isBorder = pid == f.capitalId
            if not isBorder then
                for _, nid in ipairs(p.neighbors or {}) do
                    local np = gs.provinces[nid]
                    local oid = np and (np.occupiedBy or np.ownerId)
                    neighborsVisited = neighborsVisited + 1
                    if oid and oid ~= factionId then isBorder = true; break end
                end
            end
            if isBorder then total = total + (p.garrison or 0) end
        end
        visited = visited + 1
        if visited % 64 == 0 then Work.checkpoint("faction.intel.border-provinces") end
    end
    if perf then
        perf.provincesVisited = perf.provincesVisited + visited
        perf.neighborsVisited = perf.neighborsVisited + neighborsVisited
    end
    if visited % 64 ~= 0 then Work.checkpoint("faction.intel.border-provinces") end
    local marching = 0
    visited = 0
    if perf then perf.scanPasses = perf.scanPasses + 1 end
    for _, army in ipairs(gs.armies or {}) do
        if army.factionId == factionId then marching = marching + (army.size or 0) end
        visited = visited + 1
        if visited % 64 == 0 then Work.checkpoint("faction.intel.border-armies") end
    end
    if perf then perf.armiesVisited = perf.armiesVisited + visited end
    if visited % 64 ~= 0 then Work.checkpoint("faction.intel.border-armies") end
    profileEnd(sample)
    return total + math.floor(marching * 0.5)
end

--- AI 用来评估"打这个对手划不划算"的兵力比。
---   分子 = 自己的边境可动员兵力（+ 盟友的）
---   分母 = 该对手在自己视野内可见的兵力
---   对手完全看不见时返回 nil —— 调用方据此走"不确定"分支，**不能当成 0**
---@param gs table
---@param factionId number
---@param targetId number
---@return number|nil ratio  nil = 情报不足
---@return number mySide
---@return number theirSide
function M.ratio(gs, factionId, targetId)
    local sample = profileStart("ratioCalls")
    if not (gs and factionId and targetId) then profileEnd(sample); return nil, 0, 0 end
    local ctx = M.prepare(gs, factionId)
    profileEnd(sample)
    return M.ratioFrom(ctx, gs, factionId, targetId)
end

--- 预先算好“本方边境兵力 + 各国可见兵力”，供同一回合内多个 target 复用。
--- ⚠️ 不缓存到 gameState、不跨月；调用方在一次评估内用完即弃。
---@param gs table
---@param factionId number
---@param month? number 历法月份；给了就能在无迷雾时复用共享聚合（省一次全图扫描）
---@return table
function M.prepare(gs, factionId, month)
    local sample = profileStart("prepareCalls")
    local mine = M.borderStrength(gs, factionId)
    local _, byFaction = M.visibleEnemyStrength(gs, factionId, { month = month })
    profileEnd(sample)
    return { mine = mine, byFaction = byFaction }
end

--- 用 prepare 的结果算单个对手的兵力比，语义与 M.ratio 完全一致。
---@param ctx table
---@param gs table
---@param factionId number
---@param targetId number
---@return number|nil ratio
---@return number mine
---@return number theirs
function M.ratioFrom(ctx, gs, factionId, targetId)
    local sample = profileStart("ratioCalls")
    if not (ctx and gs and factionId and targetId) then profileEnd(sample); return nil, 0, 0 end
    local mine = ctx.mine
    local D = getDiplomacy()
    if D and D.isAlly then
        if profile_ then profile_.allyQueries = profile_.allyQueries + 1 end
        if D.isAlly(gs, factionId, targetId) then
            profileEnd(sample)
            return nil, mine, 0
        end
    end
    local theirs = ctx.byFaction[targetId] or 0
    profileEnd(sample)
    if theirs <= 0 then return nil, mine, 0 end
    return mine / theirs, mine, theirs
end

M.canSee = canSee

return M
